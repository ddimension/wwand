// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — per-PDP-context state machine for NCM (cdc_ncm / cdc_ether, AT-driven).
//
// A context maps to a PDP context id on the AT channel and the single cdc_ncm
// netdev. up() programs the context + auth (CGDCONT + vendor auth), issues the
// vendor "dial" that binds the netdev to the bearer (Quectel: AT+QNETDEVCTL=1,
// <cid>,1), reads the assigned IP with AT+CGCONTRDP=<cid> and produces the SAME
// neutral settings object as the QMI/MBIM contexts so the netifd shim and ubus
// stay protocol-neutral.
//
// The netdev carrier does NOT follow the bearer on cdc_ncm (as on cdc_mbim), so
// — like context_mbim — liveness is an AT poll: the vendor netdev-status query
// (QNETDEVCTL?) detects a dropped bearer, byte counters (QGDCNT) feed the
// zero-rx watchdog.
//
// IP-source note: stock ncm.sh brings the address up via a DHCP sub-interface;
// wwand instead reports a STATIC config from AT+CGCONTRDP so the datapath stays
// uniform with QMI/MBIM (VRF/PD dependencies preserved). The proto shim adds the
// v4 default route with NO gateway on the /32 p2p link, so a modem-internal
// CGCONTRDP gateway is harmless. A modem that does not populate CGCONTRDP must
// switch to the DHCP path (proto shim 'dhcp' sub-interface) — see the README.

'use strict';

import * as uloop from 'uloop';
import { once as timer_once } from 'wwand.timer';
import * as context_common from 'wwand.context_common';
import * as ncm from 'wwand.modem_ncm';
import * as netlink from 'wwand.netlink';

// how long to wait before asking for the assigned address a second time. Long
// enough for a PDP context that is still coming up after a re-registration,
// short enough that a modem which genuinely has no address costs one second
// before the bring-up fails honestly (context_ncm read_rdp).
const IP_CONFIG_RETRY_MS = 1000;

export function create(opts)
{
	let self = {
		name: opts.name,
		modem: opts.modem,
		config: opts.config ?? {},
		state: 'IDLE',
		settings: null,
		last_error: null,  // { stage, text, code } from the last failure
		// PDP context id: '#N' apn selects modem context N as-is; else the
		// configured profile, else the mux id, else 1 (parity with context.uc)
		cid: null,
	};

	let deps = opts.deps ?? {};
	let log = deps.log ?? ((l, m) => warn(sprintf('%s: interface %s: %s\n', l, self.name, m)));
	let up_cb = null;
	let activated = false;   // our dial bound the netdev — down() must unbind it

	// zero-rx watchdog + bearer-liveness poll (parity with the QMI/MBIM
	// contexts): while CONNECTED, sample the vendor byte counters and netdev
	// status; a stalled rx byte count while tx bytes go out trips 'zero_rx'
	// (context_common rx_stall_watch), a lost netdev binding
	// tears the session down as 'disconnected'.
	let stats_timer = null;
	// the one-shot address-read retry (read_rdp_activating). Tracked and
	// cancelled with the rest, because a timer that outlives its context is the
	// bug this file has already been bitten by twice.
	let ip_config_retry_timer = null;
	let stats_interval = opts.timing?.stats_interval ?? 60000;
	// the vendor byte-counter command, once the modem has refused it for good.
	// Unlike the C5GREG probe (a bare ERROR = "unknown command", latched on the
	// first refusal), a CME error can be a passing condition, so this needs a
	// run of them before giving up. The netdev counter takes over — it feeds the
	// same zero-rx watchdog, so nothing but a wasted round-trip is lost.
	let vendor_stats_refused = false;
	let vendor_stats_errors = 0;
	// A dial-status query that SUCCEEDS and lists no row for our cid means "no
	// contexts" — the same shape `confirm_session_gone` already acts on. There
	// it is safe on the first sight because the modem's own ^DEND is already on
	// the record; here nothing corroborates it, so one sample is not enough and
	// `st === 0` alone misses the drop entirely. Firmware that reports the loss
	// with NO urc at all leaves the context CONNECTED until someone restarts
	// the interface by hand: field-seen on a Fibocom FM350-GL whose operator
	// renumbers every 2 h (AT+CGACT? answered empty and AT+CGCONTRDP=1 ERROR
	// once a minute for minutes on end, ddimension/wwand#23, 2026-09-13).
	// So take a RUN of them, and only while the data plane agrees: the rx byte
	// count must not have moved across the whole run. Two independent planes,
	// neither of which can look like this while the bearer is actually
	// carrying traffic. The zero-rx watchdog is no help here — it is a 6 h
	// backstop by default, not a reconnect path.
	let empty_status_run = 0;
	let empty_status_rx = null;
	// resolved per poll: the modem config can change under a running context
	// pending ^DEND verification (see modem_event 'session_urc')
	let session_confirm_timer = null;
	let session_confirm_ms = opts.timing?.session_confirm_ms ?? 10000;
	let rx_watch = context_common.rx_stall_watch({
		limit_ms: () => context_common.zero_rx_limit_ms(self.modem.config, opts.timing),
		interval_ms: stats_interval,
	});

	// A MODEM CAN VANISH BETWEEN TWO HOPS OF A CHAIN. Every AT call below runs
	// from the callback of the one before it, and modem.stop() — which a SIM
	// slot switch calls, and which closes the AT engine and nulls modem.at —
	// can land in that gap. Reading `.send` off that null throws, and the throw
	// happens inside a uloop callback, where it does not fail the context: it
	// takes the whole daemon down. Field-traced on an FM350-GL five seconds
	// after `sim_slot 2: switched, modem re-enumerating` (ddimension/wwand#34).
	//
	// Reported to the caller as an ordinary AT error instead. Every callback
	// here already branches on `err` and treats an unknown answer as "keep the
	// context up", which is the right reading: the modem is being replaced, not
	// the bearer lost, and the modem's own lifecycle drives what happens next.
	let at_send = (cmd, cb, o) => {
		if (!self.modem.at)
			return cb({ error: 'modem_gone' });

		return self.modem.at.send(cmd, cb, o);
	};

	// stats controls forward-declared BEFORE the scaffolding arrow that
	// captures stop_stats (ucode resolves lexical refs only for bindings
	// already declared at definition time)
	let start_stats, stop_stats, sample_stats, refresh_settings, with_delegated;
	let clear_session_confirm, confirm_session_gone;

	// shared emit/set_state/fail_finish (context_common.ctx_scaffolding)
	let sc = context_common.ctx_scaffolding(self, {
		deps: deps, log: log, stop_stats: () => stop_stats(),
	});
	let emit = sc.emit, set_state = sc.set_state;

	// effective connection config for a dial: carrier bundle (apn/auth/username/
	// password) resolved through the per-SIM override (context_common.conn_cfg,
	// wwand_sim wins over the interface); everything else straight from the config
	let eff_config = () => {
		let e = { ...self.config };

		// the shared list, not a copy of it: this one silently lost pdp_type
		// when that became overridable (ddimension/wwand#35)
		for (let f in context_common.SIM_OVERRIDABLE) {
			let v = context_common.conn_cfg(self, f);

			if (v != null)
				e[f] = v;
		}

		return e;
	};

	// resolve the PDP context id (mirrors context.uc resolve_profile)
	let resolve_cid = (ccfg) => {
		let apn = ccfg.apn;

		if (apn != null && substr(apn, 0, 1) == '#')
			return { index: +substr(apn, 1), pass_through: true };

		let index = +(ccfg.profile ?? 0);

		if (!index)
			index = +(self.config.mux_id ?? 0) || 1;

		return { index: index, pass_through: false };
	};

	let build_settings = (rdp) => {
		let out = { ipv4: null, ipv6: null, mtu: null };

		if (rdp.ipv4?.addr && rdp.ipv4.addr != '0.0.0.0') {
			// /32 point-to-point unless the pushed prefix is explicitly wanted
			// (parity with context.uc / context_mbim.uc — shared rule)
			let pushed = rdp.ipv4.prefix;
			let prefix = context_common.v4_prefix(self.config, pushed, log);

			out.ipv4 = {
				addr: rdp.ipv4.addr, prefix: prefix, pushed_prefix: pushed,
				gateway: rdp.ipv4.gateway,
				dns: rdp.ipv4.dns ?? [],
				mtu: rdp.ipv4.mtu,
			};
		}

		// a PDP-reported v6 must be a real HOST address to be pushed: global
		// unicast (2000::/3) or ULA (fc00::/7). Everything else is dropped —
		// the literal '::' (CGPADDR before the v6 assignment settles) AND the
		// NAT64/DNS64-embedded junk some networks misreport in the address
		// slot (field: ::9b3c:bbac:ae08:b741 pushed as /128 next to the real
		// RA GUA on ByteSIM). A dropped address falls back to the DNS-only /
		// unmanaged bucket below — the RA-provided host address is untouched.
		let valid_host_v6 = (a) => {
			let m = match(a ?? '', /^([0-9a-fA-F]{1,4}):/);

			if (!m)
				return false;

			let h = hex('0x' + m[1]);

			return (h & 0xE000) == 0x2000 || (h & 0xFE00) == 0xFC00;
		};

		let v6_addr = (rdp.ipv6?.addr && valid_host_v6(rdp.ipv6.addr)) ? rdp.ipv6.addr : null;

		// AN IPv4 PDP HAS NO v6 HALF, whatever CGCONTRDP still remembers. This
		// is the one backend where that has to be said. QMI builds only the
		// requested family's clients (context.uc:188 wanted_families), so a
		// v4-only context has no v6 client to report anything at all. MBIM
		// sends the effective type as CONNECT's ip_type (context_mbim.uc:417)
		// and a conforming modem answers in kind — though its builder would
		// take a v6 half if one came back anyway (context_mbim.uc:155), so that
		// is protocol trust rather than a structural guarantee. Codex review
		// was right to narrow that claim, 2026-09-22.
		// The AT path reads the context back instead, and a modem that carried
		// IPV4V6 a minute ago keeps answering with the v6 DNS it was given —
		// so wwand handed netifd a v6 resolver on a link with no v6 route, the
		// stub resolver tried it first, and name resolution stalled until it
		// timed out. Reported by xsetiadi on an FM350-GL after switching the
		// interface to ipv4 (ddimension/wwand#35, 2026-09-22); invisible on a
		// carrier whose v6 happens to work.
		let v4_only = (context_common.effective_pdp(self) == 'ipv4');

		// SAY SO WHEN IT HAPPENS. The suppression above was silent, and a
		// suppression that logs nothing is indistinguishable from a build that
		// does not have it — which is exactly where the reporter ended up, unable
		// to tell a working fix from a missing one and with no string to grep for
		// either, because the change was a condition and carried no new text
		// (ddimension/wwand#35, 2026-09-24). One line per connect, beside the
		// `ipv4 config:` line it belongs with.
		if (v4_only && rdp.ipv6 && (v6_addr || length(rdp.ipv6.dns ?? [])))
			log('notice', sprintf('ipv6 half suppressed: the PDP is ipv4, but the modem still reports %s%s from an earlier context',
				v6_addr ? sprintf('address %s', v6_addr) : '',
				length(rdp.ipv6.dns ?? [])
					? sprintf('%sdns [%s]', v6_addr ? ' and ' : '', join(' ', rdp.ipv6.dns))
					: ''));

		if (!v4_only && rdp.ipv6 && (v6_addr || length(rdp.ipv6.dns ?? []))) {
			out.ipv6 = {
				addr: context_common.apply_iface_id(v6_addr,
					context_common.conn_cfg(self, 'ip6ifaceid')),
				plen: rdp.ipv6.plen,
				gateway: rdp.ipv6.gateway,
				dns: rdp.ipv6.dns ?? [],
				mtu: rdp.ipv6.mtu,
			};

			// addr-less = the host v6 is NOT managed here (RNDIS v6 model:
			// RA/SLAAC on the netdev + the dhcpv6 subinterface) — mark it so
			// status renders "unmanaged" instead of null/0
			if (out.ipv6.addr == null)
				out.ipv6.unmanaged = true;
		}

		out.mtu = out.ipv4?.mtu ?? out.ipv6?.mtu;

		// no MTU from the modem (the FM350-GL's CGCONTRDP carries none): the
		// netdev's own MTU is what the datapath actually uses — surface it
		// instead of reporting an empty MTU
		if (out.mtu == null) {
			let nd = self.modem.datapath?.netdev;
			let fx = self.modem.datapath?.fx;

			if (nd && fx) {
				let m = fx.read(sprintf('/sys/class/net/%s/mtu', nd));

				if (m != null && +m > 0)
					out.mtu = +m;
			}
		}

		return out;
	};

	// --- zero-rx watchdog / liveness ---------------------------------------


	// --- v6 SLAAC re-solicit ------------------------------------------------
	//
	// The T700's internal router announces the host v6 via RA; after a PDP
	// re-establishment its v6 forwarding can go stale until the host sends a
	// fresh router solicitation (field-observed: v6 stopped answering until a
	// disable_ipv6 toggle re-triggered SLAAC). Toggle the sysctl once per
	// connect — cheap, idempotent, and the RA state then refreshes itself.
	// RNDIS-ONLY: the modem RA model only exists there. On cdc_ncm/cdc_ether
	// the v6 address is a pushed STATIC one — the 1s disable window would
	// flush it mid-update and nothing there re-solicits.
	let nudge_rs = () => {
		if (self.modem.datapath?.backend != 'rndis_host')
			return;

		let nd = self.modem.datapath?.netdev;
		let fx = self.modem.datapath?.fx;

		if (!nd || !fx)
			return;

		let path = sprintf('/proc/sys/net/ipv6/conf/%s/disable_ipv6', nd);

		if (!fx.exists(path))
			return;

		fx.write(path, '1');
		timer_once(1000, () => {
			// restore unconditionally: a teardown within the 1s window must
			// not leave v6 disabled on the netdev (the write is idempotent)
			fx.write(path, '0');
		});
	};

	start_stats = () => {
		rx_watch.reset();
		self.connected_since = context_common.mono();
		stats_timer = uloop.timer(0, sample_stats);   // rearmed: sample_stats set()s it; first sample immediately
		nudge_rs();
	};

	stop_stats = () => {
		// every teardown path funnels through here, so a pending ^DEND
		// verification cannot outlive the session it was asking about
		clear_session_confirm();

		if (ip_config_retry_timer) {
			ip_config_retry_timer.cancel();
			ip_config_retry_timer = null;
		}

		if (stats_timer) {
			stats_timer.cancel();
			stats_timer = null;
		}
	};

	// URC pokes (modem-side +CGEV notifications): the modem pushes the
	// session events unsolicited; DEACT runs the liveness probe immediately
	// (the probe's own result decides, not the URC), ACT re-reads the
	// settings (the network may have reassigned IPs on re-activation)
	self.liveness_poke = () => {
		if (self.state == 'CONNECTED')
			sample_stats();
	};

	self.settings_poke = () => {
		if (self.state == 'CONNECTED')
			refresh_settings();
	};

	// per-vendor ip_config hook (ncm_vendors): vendors whose CGCONTRDP does not
	// carry the assigned address (Fibocom T700 — empty local fields, CGPADDR
	// instead) supply their own reader. The default is the generic CGCONTRDP
	// path, byte-identical to the previous behavior.
	// ONE RETRY, AFTER A WAIT, BEFORE GIVING UP ON THE ADDRESS READ.
	//
	// Right after a re-registration the modem answers AT but its PDP context is
	// not fully up yet, and the address query comes back a bare ERROR. That
	// fails the whole bring-up: ACTIVATING -> IDLE, netifd sees the interface
	// go down, and the context's own retry brings it back two seconds later and
	// succeeds. Measured by a reporter across six deliberate SIM-slot switches:
	// three of them failed exactly once on `AT+CGPADDR=1 -> ERROR` and came up
	// on the next attempt (ddimension/wwand#32).
	//
	// So the information was there a moment later, and the cost of asking twice
	// is one round trip against a visible interface bounce. Not a settle delay
	// on every bring-up and not an `AT+CGACT?` probe before each read — both
	// spend on every modem what only some need, and neither is any more certain
	// than asking the question again.
	let read_rdp_once = (cb) => {
		// THE VENDOR BRANCH NEEDS THE SAME GUARD. It dereferences modem.at
		// itself (ncm_vendors.uc:1428, :1666 and friends) instead of going
		// through at_send, and the NCM teardown nulls modem.at without
		// notifying the contexts — so an ACTIVATING context whose retry fires a
		// second later used to call `.send` on null. A throw inside a uloop
		// callback ends the program (measured 2026-09-19): the daemon dies and
		// procd respawns it. Same class as ddimension/wwand#34, found by a full
		// review, 2026-09-19.
		if (!self.modem.at)
			return cb({ error: 'modem_gone' });

		if (self.modem.vendor?.ip_config)
			return self.modem.vendor.ip_config(self.modem, self.cid, self.config, cb);

		at_send(sprintf('AT+CGCONTRDP=%d', self.cid), (err, res) => {
			if (err)
				return cb(err);

			cb(null, ncm.parse_cgcontrdp(res?.lines));
		}, { timeout: 15000 });
	};

	// ACTIVATION ONLY. A live settings refresh runs while CONNECTED, where the
	// state guard below would skip the retry anyway — so wrapping it there only
	// delays an error by a second before discarding it, and lets a second read
	// start on top of the first. It keeps the single-shot read.
	let read_rdp_activating = (cb) => read_rdp_once((err, rdp) => {
		if (!err)
			return cb(err, rdp);

		// THE ENGINE, not just its presence. The NCM modem has no generation
		// counter — modem_common.make_fail says so in as many words — so the
		// only handle on "is this still the same incarnation" is the AT engine
		// object itself, which a restart replaces. Same discriminator the QMI
		// side uses for a client it re-allocates (modem.uc: `self.uim != uim`).
		let eng = self.modem.at;

		ip_config_retry_timer = timer_once(opts.timing?.ip_config_retry ?? IP_CONFIG_RETRY_MS, () => {
			ip_config_retry_timer = null;

			// no longer activating: the context moved on and whoever asked has
			// already been answered — saying anything now would be noise.
			if (self.state != 'ACTIVATING')
				return;

			// ...but a MODEM that went away while we waited is different. The
			// context state does not change when the modem is stopped
			// administratively (its stop() does not notify the contexts), so
			// the state alone said nothing about whether there is still an
			// engine to ask — and the retry walked into a null one. ANSWER
			// here rather than returning: the caller is still waiting, and a
			// silent return hangs the activation instead of failing it.
			// ...and a modem that came BACK is not the one we asked. A stop
			// followed by a start inside the retry window leaves the context
			// in ACTIVATING with a non-null engine, so both guards above pass
			// and the old activation would read CGCONTRDP on the new session
			// and answer its caller with it.
			if (!self.modem.at || self.modem.at != eng)
				return cb(err);

			read_rdp_once(cb);
		});
	});

	// live IP-settings refresh (QMI/MBIM parity): re-read the assigned IP on
	// the stats tick and, if the network pushed changed IP config, emit
	// 'settings' so the daemon renews the interface in place.
	refresh_settings = () => {
		if (self.state != 'CONNECTED' || !self.modem.at)
			return;

		read_rdp_once((err, rdp) => {
			if (err || self.state != 'CONNECTED')
				return;

			let next = build_settings(rdp);

			if (!next.ipv4 && !next.ipv6)
				return;   // transient/empty read — keep current settings

			if (rdp?.apn != null)
				self.net_apn = rdp.apn;

			with_delegated(next, () => {
				if (self.state != 'CONNECTED')
					return;

				if (sprintf('%J', next) == sprintf('%J', self.settings))
					return;

				log('debug', sprintf('cid %d: network pushed new IP settings, renewing', self.cid));
				self.settings = next;
				emit('settings', self.settings);
			});
		});
	};

	// The prefix delegated to this connection's cid, from a vendor `pd`
	// recipe (ncm_vendors.uc; Quectel AT+QIP6CFG="PD_addr"), into
	// settings.ipv6.delegated — the field the shim turns into the netifd
	// prefix (QMI parity: context.uc read_delegated). Only when the interface
	// asked for PD and the settings carry IPv6. Read on every settings refresh,
	// so a prefix delegated later, or withdrawn, reaches netifd by the
	// ordinary renew. cb() always.
	with_delegated = (st, cb) => {
		let want = context_common.pd_want(self.config, context_common.effective_pdp(self));

		if (want != 1 || !st?.ipv6 || !self.modem.vendor?.pd)
			return cb();

		ncm.read_pd_prefix(self.modem.vendor, (c, k) => at_send(c, (e, r) => k(e, r?.lines)),
			self.cid, (p) => {
				if (p != self._pd_last) {
					if (p)
						log('notice', sprintf('cid %d: ipv6 delegated prefix %s', self.cid, p));
					else if (self._pd_last)
						log('notice', sprintf('cid %d: ipv6 delegated prefix %s withdrawn', self.cid, self._pd_last));

					self._pd_last = p;
				}
				else if (!self._pd_read && !p)
					log('debug', sprintf('cid %d: ipv6 delegated prefix: none (the network delegated nothing)', self.cid));

				self._pd_read = true;

				if (p)
					st.ipv6.delegated = p;

				cb();
			});
	};

	sample_stats = () => {
		if (self.state != 'CONNECTED' || !self.modem.at)
			return;   // torn down — let the timer lapse

		refresh_settings();

		let vendor = self.modem.vendor;
		let dial = self.modem.dial;

		// bearer liveness: the resolved dial's netdev-status query. state 0 while
		// we think we are connected means the network/modem dropped the binding.
		//
		// netdev byte counters (the QMI/MBIM datapath_stats source): the
		// universal NCM counter — vendors without a stats AT command (fibocom:
		// none) still surface rx/tx on the status page / wwandctl and feed the
		// zero-rx watchdog from the netdev statistics.
		let sample_netdev = (done) => {
			let nd = self.modem.datapath?.netdev;

			if (!nd)
				return done();

			let st = netlink.datapath_stats(self.modem.datapath?.fx, nd, []);
			let p = st?.parent;

			if (p && (p.rx_bytes != null || p.tx_bytes != null)) {
				self.stats = {
					tx_bytes: p.tx_bytes ?? self.stats?.tx_bytes ?? 0,
					rx_bytes: p.rx_bytes ?? self.stats?.rx_bytes ?? 0,
				};

				if (p.rx_bytes != null) {
					let total = +p.rx_bytes;
					let stalled = rx_watch.feed(total, p.tx_bytes);

					if (stalled != null) {
						log('err', sprintf('no rx bytes for %dms, tripping zero-rx recovery', stalled));
						stop_stats();
						emit('zero_rx', { stalled_ms: stalled, rx_total: total });
						return;
					}
				}
			}

			done();
		};

		let after_status = () => {
			if (self.state != 'CONNECTED')
				return;

			if (!vendor.stats || vendor_stats_refused) {
				// no byte counter AND no dial status query = zero liveness. Poll the
				// assigned address (AT+CGPADDR — every 3GPP modem answers); a clearly
				// empty reply for our cid is a dropped bearer. Conservative: an AT
				// error, an unparsable line, or any non-zero address keep the context up.
				if (!dial.status) {
					at_send(sprintf('AT+CGPADDR=%d', self.cid), (err, res) => {
						if (self.state != 'CONNECTED')
							return;

						if (!err) {
							let seen = false, alive = false;

							for (let l in (res?.lines ?? [])) {
								let m = match(l, /\+CGPADDR:\s*([0-9]+),(.*)/);

								if (!m || +m[1] != self.cid)
									continue;

								seen = true;

								for (let a in split(m[2], ',')) {
									a = trim(replace(a, /"/g, ''));
									if (length(a) && a != '0.0.0.0' && a != '::')
										alive = true;
								}
							}

							if (seen && !alive)
								return self._connection_lost({ reason: 'no_address' });
						}

						sample_netdev(() => {
							if (stats_timer) stats_timer.set(stats_interval);
						});
					});
					return;
				}

				sample_netdev(() => {
					if (stats_timer) stats_timer.set(stats_interval);
				});
				return;
			}

			at_send(vendor.stats, (err, res) => {
				if (self.state != 'CONNECTED')
					return;

				// count only a REFUSAL (ERROR / +CME / +CMS); a timeout or a
				// closed port says nothing about whether the modem knows the
				// command, and must not retire it
				if (err && (err.error == 'ERROR' || err.error == 'cme' || err.error == 'cms')) {
					if (++vendor_stats_errors >= 3) {
						vendor_stats_refused = true;
						log('notice', sprintf('%s refused %d times (%s%s) — falling back to the netdev byte counter',
							vendor.stats, vendor_stats_errors, err.error,
							err.code ? sprintf(' %s', err.code) : ''));
					}
				}
				else if (!err) {
					vendor_stats_errors = 0;
				}

				let s = err ? null : vendor.parse_stats(res?.lines);

				if (s) {
					self.stats = { tx_bytes: s.tx_bytes, rx_bytes: s.rx_bytes };

					let total = +(s.rx_bytes ?? 0);
					let stalled = rx_watch.feed(total, s.tx_bytes);

					if (stalled != null) {
						log('err', sprintf('no rx bytes for %dms, tripping zero-rx recovery', stalled));
						stop_stats();
						emit('zero_rx', { stalled_ms: stalled, rx_total: total });
						return;
					}

					if (stats_timer)
						stats_timer.set(stats_interval);
					return;
				}

				// the vendor AT counter read/parse failed — the netdev counter
				// is the universal fallback (and the sole source where the
				// vendor defines no stats command at all)
				sample_netdev(() => {
					if (stats_timer) stats_timer.set(stats_interval);
				});
			});
		};

		if (dial.status)
			at_send(dial.status, (err, res) => {
				if (self.state != 'CONNECTED')
					return;

				// An AT ERROR says nothing about the bearer (parity with
				// confirm_session_gone) — it neither counts nor clears the run.
				if (err)
					return after_status();

				let st = dial.status_state(res?.lines, self.cid);

				if (st === 0)
					return self._connection_lost({ reason: 'netdev_unbound' });

				if (st == null) {
					let rx = self.stats?.rx_bytes ?? null;

					if (empty_status_run == 0)
						empty_status_rx = rx;

					// any rx since the run began: the bearer carries traffic,
					// whatever the control plane failed to report. Start over.
					if (empty_status_run > 0 && rx != empty_status_rx) {
						empty_status_run = 0;
						empty_status_rx = rx;
					}

					let limit = context_common.bearer_lost_polls(self.modem.config, opts.timing);

					if (++empty_status_run >= limit) {
						log('warn', sprintf('dial status listed no context for cid %d on %d consecutive polls and rx did not move (%J) — bearer gone',
							self.cid, empty_status_run, rx));
						return self._connection_lost({ reason: 'session_ended' });
					}
				}
				else {
					empty_status_run = 0;
					empty_status_rx = null;
				}

				after_status();
			});
		else
			after_status();
	};

	// --- public API --------------------------------------------------------

	self.up = function(cb) {
		if (self.state != 'IDLE')
			return cb({ error: 'busy', state: self.state });

		if (self.modem.state != 'READY' || !self.modem.at)
			return cb({ error: 'modem_not_ready', modem_state: self.modem.state });

		// NCM has ONE shared cdc_ncm/cdc_ether netdev — a second parallel
		// context would silently share it (no per-PDP mux like QMAP/MBIM
		// sessions). Reject the extra context with a clear error instead of
		// two interfaces fighting over the same netdev.
		let other = filter(self.modem.contexts,
			(c) => c != self && c.state != 'IDLE');

		if (length(other))
			return cb({ error: 'unsupported_multi_context',
			            detail: 'NCM modems support a single active context (one shared netdev)' });

		let ccfg = eff_config();

		// Refuse before the first write. These values are interpolated into
		// QUOTED AT strings, which have no escape mechanism: the command answers
		// ERROR, the setup sequence is best-effort and steps on, and the dial
		// then connects on whatever PDP profile was already programmed — the
		// wrong APN, no error surfaced, a session that looks fine. config.uc
		// warns about the INTERFACE fields, but a per-SIM override is what wins
		// here and it reaches this point unchecked, so the check belongs on the
		// EFFECTIVE config, which is what eff_config() just produced.
		let bad = ncm.unsendable_conn(ccfg);

		if (bad)
			return cb({ error: 'invalid_at_argument', field: bad,
			            detail: sprintf('%s contains a quote or control character and cannot be sent in a quoted AT command', bad) });

		up_cb = cb;
		activated = false;

		let prof = resolve_cid(ccfg);
		self.cid = prof.index;

		let vendor = self.modem.vendor;
		let dial = self.modem.dial;

		self.net_apn = null;   // a new session reports its own
		set_state('ACTIVATING');

		// 1. program the PDP context + auth (CGDCONT + vendor auth carrying
		//    username/password). Skipped for a '#N' pass-through apn.
		let setup = prof.pass_through ? [] : ncm.build_pdp_setup(vendor, self.cid, ccfg);

		log('notice', sprintf('connecting cid %d: apn %J, pdp-type %s%s',
			self.cid, ccfg.apn ?? '', ccfg.pdp_type ?? 'ipv4v6',
			(ccfg.apn == null || ccfg.apn == '') ? ' (network default)' : ''));

		// dial-time idempotency guard: when the PDP context already matches the
		// config (and no auth is configured — those cannot be read back), skip the
		// CGDCONT/auth NV writes. Saves NV wear and avoids upsetting firmwares that
		// dislike context rewrites while a bearer is being set up (MeiG ECMDUP).
		// run_sequence's callback takes no error, so the modem-gone check cannot
		// be reported through it the way at_send does — fail the activation here
		// instead of walking into a null (see the at_send note above).
		let run_setup = (cmds) => {
			if (!self.modem.at)
				return self._fail({ stage: 'pdp_setup', err: { error: 'modem_gone' } });

			// `return` so the reformat from an expression-bodied arrow is exact:
			// nothing reads run_setup's value today, and that is not a reason to
			// change it silently.
			return self.modem.at.run_sequence(cmds, () => {
				if (self.state != 'ACTIVATING')
					return;   // aborted (modem lost) while configuring

				// 3. read the assigned IP configuration (shared by the fresh-dial
				//    and the adopt-existing paths below)
				let read_ip_config = () => {
					activated = true;

					read_rdp_activating((e2, rdp) => {
						if (self.state != 'ACTIVATING')
							return;

						if (e2)
							return self._fail({ stage: 'ip_config', err: e2 });

						self.settings = build_settings(rdp);
						// the APN CGCONTRDP reports (ncm_vendors parse_cgcontrdp);
						// a vendor reader that has none leaves it null
						self.net_apn = rdp?.apn;

						// an ipv6-only PDP legitimately carries no static address
						// (host v6 = the modem's RA/SLAAC, host v4 = the separate
						// 464xlat package) — only a v4-capable PDP with empty
						// settings is an error
						if ((!self.settings.ipv4 && !self.settings.ipv6) &&
						    ccfg.pdp_type != 'ipv6')
							return self._fail({ stage: 'ip_config', err: 'no address assigned' });

						if (self.settings.ipv4)
							log('notice', sprintf('ipv4 config: %s/%d gw %s dns [%s] mtu %J',
								self.settings.ipv4.addr, self.settings.ipv4.prefix,
								self.settings.ipv4.gateway ?? '-', join(' ', self.settings.ipv4.dns),
								self.settings.ipv4.mtu));

						if (self.settings.ipv6?.addr)
							log('notice', sprintf('ipv6 config: %s/%d gw %s dns [%s]',
								self.settings.ipv6.addr, self.settings.ipv6.plen,
								self.settings.ipv6.gateway ?? '-', join(' ', self.settings.ipv6.dns)));
						// NOT "ipv6-only": this branch is about the v6 half alone and
						// says nothing about v4, which was logged above if present.
						// The old wording claimed the PDP was v6-only even on a
						// dual-stack context that had just printed its v4 address
						// one line earlier, and a reporter read it as the cause of a
						// missing v4 address (ddimension/wwand#32) — it never was.
						else if (self.settings.ipv6)
							log('notice', sprintf('ipv6 dns: [%s] (no static v6 address — host v6 via RA/SLAAC)',
								join(' ', self.settings.ipv6.dns)));

						if (!self.settings.ipv4 && !self.settings.ipv6)
							log('notice', 'ip config: none (ipv6-only PDP — host v6 via RA/SLAAC, host v4 via 464xlat)');

						self.last_error = null;   // a good connection clears the last failure
						set_state('CONNECTED');
						start_stats();
						emit('up', self.settings);

						// a delegated prefix is read on the settings refresh;
						// ask once now rather than a stats interval later
						if (context_common.pd_want(ccfg, context_common.effective_pdp(self)) == 1)
							refresh_settings();

						let cb2 = up_cb;
						up_cb = null;

						if (cb2)
							cb2(null, self.settings);
					}, { timeout: 15000 });
				};

				// 2. the PD flag on the dialled cid (vendor `pd` recipe only),
				//    then dial: bind the cdc_ncm netdev to the bearer. The flag
				//    acts at PDN setup, so it goes in before the dial.
				let want_pd = prof.pass_through ? null
					: context_common.pd_want(ccfg, context_common.effective_pdp(self));

				// a cancelled activation must not still write the flag between
				// sync_pd's read and its write
				let pd_send = (c, k) => (self.state != 'ACTIVATING')
					? k({ error: 'activation_cancelled' })
					: at_send(c, (e, r) => (self.state != 'ACTIVATING')
						? k({ error: 'activation_cancelled' }) : k(e, r?.lines));

				ncm.sync_pd(vendor, pd_send, self.cid, want_pd, log, () => {
				if (self.state != 'ACTIVATING')
					return;

				at_send(dial.connect(self.cid, ccfg), (err) => {
					if (self.state != 'ACTIVATING')
						return;

					if (!err)
						return read_ip_config();

					// some modems auto-dial (or keep a previous bearer) and reject a
					// dial while it is up (MeiG ECMDUP returns bare ERROR) — probe the
					// dial status and adopt the live session instead of failing
					if (dial.status && dial.status_state) {
						return at_send(dial.status, (serr, sres) => {
							if (self.state != 'ACTIVATING')
								return;

							let st = serr ? null : dial.status_state(sres?.lines, self.cid);

							if (st != 1)
								return self._fail({ stage: 'connect', err: err });

							log('notice', sprintf('cid %d already connected, adopting live session', self.cid));
							read_ip_config();
						});
					}

					self._fail({ stage: 'connect', err: err });
				}, { timeout: 60000 });
				});
			});
		};

		if (!length(setup) || ccfg.username || ccfg.password)
			return run_setup(setup);

		at_send('AT+CGDCONT?', (gerr, gres) => {
			if (self.state != 'ACTIVATING')
				return;

			if (!gerr && ncm.pdp_setup_matches(self.cid, ccfg, gres?.lines)) {
				log('info', sprintf('cid %d already configured (pdp-type + apn match) — skipping context write',
					self.cid));
				return run_setup([]);
			}

			run_setup(setup);
		}, { timeout: 8000 });
	};

	// best-effort unbind of the netdev + deactivate the bearer
	let disconnect = (cb) => {
		at_send(self.modem.dial.disconnect(self.cid, self.config), (err) => {
			// also deactivate the PDP context (CGACT) unless the vendor dial
			// already does (Quectel QNETDEVCTL=0 tears the bearer down)
			if (cb)
				cb(err);
		}, { timeout: 30000 });
	};

	// `reason` lands in the 'down' event ('admin' when not given): 'reattach'
	// is a stop the modem's detach follows (netsel_ops release_sessions)
	self.down = function(cb, reason) {
		let was = self.state;

		stop_stats();
		set_state('IDLE');
		self.settings = null;

		if (was == 'IDLE' || !self.modem.at || !activated) {
			activated = false;
			return cb ? cb(null) : null;
		}

		activated = false;

		disconnect(() => {
			log('notice', sprintf('cid %d disconnected', self.cid));
			emit('down', { reason: reason ?? 'admin' });

			if (cb)
				cb(null);
		});
	};

	self._fail = function(err) {
		log('err', sprintf('bring-up failed: %J', err));

		// LuCI-visible failure reason (daemon status `last_error` — QMI parity;
		// stayed null on NCM before)
		self.last_error = {
			stage: err?.stage ?? 'activation',
			text:  err?.error ?? null,
			code:  err?.code ?? null,
		};

		let cb = up_cb;
		up_cb = null;

		let finish = () => sc.fail_finish(err, cb);

		// if our dial already bound the netdev, unbind before the daemon retries
		if (activated && self.modem.at) {
			activated = false;
			disconnect((e) => finish());
		}
		else {
			finish();
		}
	};

	// bearer dropped underneath us (netdev-status poll saw state 0). The MBIM
	// analogue of context_mbim.connect_indication — routes into the daemon's
	// reconnect-in-place path.
	self._connection_lost = function(data) {
		if (self.state != 'CONNECTED')
			return;

		log('warn', sprintf('cid %d bearer lost (%s)', self.cid, data?.reason));
		activated = false;
		stop_stats();
		set_state('IDLE');
		self.settings = null;
		emit('down', { reason: 'disconnected', data: data });
	};

	// The modem's own bearer notification (MeiG ^DCONN/^DEND) is a HINT, not a
	// verdict — the same rule the registration URCs follow: the probe stays the
	// authority. A ^DEND is verified by an actual dial-status query after a
	// grace period, because the SLM770A has been seen re-establishing the
	// bearer on its own five seconds later (2026-08-23: ^DEND 21:05:54,
	// ^DCONN 21:05:59). Tearing down on the notification alone would kill a
	// session that was about to heal; ignoring it altogether costs up to a full
	// stats interval (60 s) to notice a drop that is real.
	clear_session_confirm = () => {
		if (session_confirm_timer) {
			session_confirm_timer.cancel();
			session_confirm_timer = null;
		}
	};

	confirm_session_gone = () => {
		session_confirm_timer = null;

		let dial = self.modem?.dial;

		if (self.state != 'CONNECTED' || !dial?.status || !self.modem?.at)
			return;

		at_send(dial.status, (err, res) => {
			if (self.state != 'CONNECTED')
				return;

			// An AT ERROR leaves the session alone — it says nothing about the
			// bearer. A successful query does, in two shapes: our cid listed as
			// down (=== 0), or NO ROW AT ALL (null). The second one is not an
			// unparsable answer, it is how the MeiG reports "no contexts" —
			// field-seen 2026-08-23: ^DEND at 21:51:13, and the verification's
			// AT+ECMDUP? came back completely empty, so an === 0 test did
			// nothing and the drop was only noticed 53 s later by the stats
			// poll. Accepting the empty answer is safe HERE and only here: we
			// arrive with the modem's own ^DEND already on the record, so two
			// independent signals agree before anything is torn down.
			if (err)
				return;

			let st = dial.status_state(res?.lines, self.cid);

			if (st === 0 || st == null) {
				log('warn', sprintf('modem reported the bearer down and the status probe agrees (%s)',
					(st === 0) ? 'cid down' : 'no context listed'));
				self._connection_lost({ reason: 'session_ended' });
			}
		});
	};

	self.modem_event = function(event, data) {
		switch (event) {
		case 'session_urc':
			// not ours (the modem announces every cid it dials)
			if (data?.cid != null && data.cid != self.cid)
				break;

			if (data?.up) {
				// the bearer is back before we even asked — drop the doubt
				clear_session_confirm();
				break;
			}

			if (self.state == 'CONNECTED' && self.modem?.dial?.status && !session_confirm_timer)
				session_confirm_timer = timer_once(session_confirm_ms, confirm_session_gone);

			break;

		case 'ready':
			emit('modem_ready', {});
			break;

		case 'lost':
			activated = false;
			stop_stats();

			if (self.state != 'IDLE') {
				set_state('IDLE');
				self.settings = null;
				emit('down', { reason: 'modem_lost' });
			}

			if (up_cb) {
				let cb = up_cb;
				up_cb = null;
				cb({ error: 'modem_lost' });
			}

			break;

		case 'suspend':
			// registration lost mid-attempt: abort an in-flight activation so
			// the daemon requeues it (parity with context.uc)
			if (self.state == 'ACTIVATING') {
				let cb = up_cb;
				up_cb = null;

				set_state('IDLE');
				self.settings = null;

				if (cb)
					cb({ error: 'suspended' });
			}

			emit('suspend', data);
			break;

		case 'sim_blocked':
			if (up_cb) {
				let cb = up_cb;
				up_cb = null;
				cb({ error: 'sim_blocked', detail: data });
			}

			break;
		}
	};

	self.status = function() {
		return {
			name: self.name,
			state: self.state,
			protocol: 'ncm',
			cid: self.cid,
			settings: self.settings,
			net_apn: (self.state == 'CONNECTED') ? self.net_apn : null,
			stats: (self.state == 'CONNECTED') ? self.stats : null,
			uptime: (self.state == 'CONNECTED' && self.connected_since)
				? (context_common.mono() - self.connected_since) : null,
		};
	};

	self.modem.attach_context(self);

	return self;
};
