// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — per-PDP-context state machine for MBIM.
//
// A context maps to an MBIM session on the shared control channel. Session 0
// is the untagged parent netdev (wwan0); sessions > 0 use a VLAN sub-device
// (wwan0.N) created on the cdc_mbim netdev, which tags egress and matches the
// session id. The session id is taken from the context's mux_id so existing
// configuration carries over.
//
// up() produces the same settings object as the QMI context (ipv4{addr,
// prefix,gateway,dns[]}, ipv6{...}, mtu) so the netifd shim and ubus stay
// protocol-neutral.

'use strict';

import * as uloop from 'uloop';
import * as context_common from 'wwand.context_common';
import * as bc from 'wwand.codec.mbim_schema.basic_connect';
import * as mbimmod from 'wwand.codec.mbim';
import * as cfgmod from 'wwand.config';

// pdp_type/auth -> MBIM enum maps live in basic_connect.uc (shared with
// modem_mbim's LTE attach path — bc.IP_TYPE_FROM_PDP / bc.AUTH_FROM_CFG)

export function create(opts)
{
	let self = {
		name: opts.name,
		modem: opts.modem,
		config: opts.config ?? {},
		state: 'IDLE',
		settings: null,
		last_error: null,  // { stage, text, code, nw_error } from the last failure
		session_id: +(opts.config?.mux_id ?? 0),
	};

	let deps = opts.deps ?? {};
	let log = deps.log ?? ((l, m) => warn(sprintf('%s: interface %s: %s\n', l, self.name, m)));
	let up_cb = null;
	// Bring-up generation. Every asynchronous re-entry of the activation path
	// checks it, because `up_cb` is ONE slot: a reply belonging to an attempt
	// that was aborted (registration lost, modem gone — see modem_event
	// 'lost'/'suspend', which clear up_cb and drop the context to IDLE) would
	// otherwise set CONNECTED behind the daemon's back, and if a new attempt had
	// already started, complete THAT attempt's callback with the old result.
	// Same guard context.uc has carried since the QMI path; NCM checks the
	// state. This is the parity fix.
	// The session id ON THE WIRE is not always the configured channel number.
	// A datapath that adopts a driver's own children inherits that driver's
	// numbering, and netlink.setup() reports the mapping as `map_ids` — the QMI
	// context binds BIND_MUX_DATA_PORT to it, and here it is the MBIM session
	// id. Identity for every datapath that creates its own children (the
	// built-in vlan declares no map_id), so this changes nothing on the paths
	// that exist today.
	// THE SESSION THIS CONTEXT DIALS. Two translations, in order.
	//
	// First the EFFECTIVE channel, which is what every other reader of a mux id
	// uses (derive_netdev, the status children list, the QMI WDS binding in
	// context.uc). `self.session_id` is the number the config allocated, and on
	// MBIM a lone `auto` channel resolves to session 0 — the untagged parent —
	// so the allocated 1 is not what goes on the wire. Dialling the allocated
	// number against an untagged parent is the classic shape: the session comes
	// up, netifd gets an address, and not one frame arrives, because the modem
	// tags session 1 and nothing is listening for the tag. (HW-seen on the
	// GL-X3000/RM520N, 2026-09-20 — this line was the whole bug.)
	//
	// Then the datapath's own remap, for a backend that renumbers channels.
	let wire_session = () => {
		let dp = self.modem?.datapath;
		let eff = cfgmod.effective_mux_id(self.config, dp);

		return dp?.map_ids?.[sprintf('%d', eff)] ?? eff;
	};

	// exposed: modem_mbim routes an unsolicited CONNECT indication to the owning
	// context BY SESSION ID, and the indication carries the wire value
	self.wire_session = () => wire_session();

	let up_gen = 0;

	// End the in-flight attempt, if any. Bumping the generation is what makes
	// the guards reliable — a state check alone is not enough, because a new
	// attempt can put the context back into ACTIVATING before an old reply
	// lands. Settles `up_cb` in the same breath so it can never be stranded and
	// then overwritten by the next up().
	let abort_attempt = (reason) => {
		up_gen++;

		let cb = up_cb;
		up_cb = null;

		if (cb)
			cb({ error: reason });
	};
	// true once our CONNECT activated the session — the modem then holds it, so a
	// failure/retry path must DEACTIVATE first or the next CONNECT hits MBIM
	// status 13 (max activated contexts).
	let activated = false;

	// zero-rx watchdog (parity with the QMI context): sample MBIM
	// PACKET_STATISTICS while CONNECTED; if received packets stall for
	// zero_rx_timeout while packets go out (context_common rx_stall_watch),
	// emit 'zero_rx' so the daemon recovers the modem.
	// cdc_mbim's carrier does not reflect a silent bearer stall, so this is the
	// only backstop for a wedged-but-"connected" data path.
	let stats_timer = null;
	let stats_interval = opts.timing?.stats_interval ?? 60000;
	let rx_watch = context_common.rx_stall_watch({
		limit_ms: () => context_common.zero_rx_limit_ms(self.modem.config, opts.timing),
		interval_ms: stats_interval,
	});

	// stats controls forward-declared BEFORE the scaffolding arrow that
	// captures stop_stats (ucode resolves lexical refs only for bindings
	// already declared at definition time)
	let start_stats, stop_stats, sample_stats, refresh_settings;
	let refresh_refused = false;   // the modem refused the last settings refresh
	// which counters this connection reads: 'modem' (PACKET_STATISTICS),
	// 'netdev' (the kernel's, under opts.net_root — /sys/class/net unless a
	// test points it elsewhere), or null while neither has shown a packet
	let stats_src = null;

	// the netdev this context's traffic crosses — derive_netdev's rule: session
	// 0 is the parent, a session > 0 its VLAN child
	let stats_dev = () => {
		let parent = self.modem?.datapath?.netdev ?? self.modem?.netdev;
		let eff = cfgmod.effective_mux_id(self.config, self.modem?.datapath);

		return (eff > 0 && parent) ? (self.config?.mux_link ?? sprintf('%s.%d', parent, eff)) : parent;
	};

	// shared emit/set_state/fail_finish (context_common.ctx_scaffolding)
	let sc = context_common.ctx_scaffolding(self, {
		deps: deps, log: log, stop_stats: () => stop_stats(),
	});
	let emit = sc.emit, set_state = sc.set_state;

	let netmask_to_prefix = (p) => p;   // MBIM already gives the prefix length

	let build_settings = (cfg) => {
		let out = { ipv4: null, ipv6: null, mtu: null };

		if (cfg.ipv4_available && length(cfg.ipv4_addresses ?? [])) {
			let a = cfg.ipv4_addresses[0];
			let prefix = context_common.v4_prefix(self.config, a.prefix, log);

			out.ipv4 = {
				addr: a.address, prefix: prefix, pushed_prefix: a.prefix,
				gateway: cfg.ipv4_gateway,
				dns: cfg.ipv4_dns ?? [],
				mtu: cfg.ipv4_mtu,
			};
		}

		if (cfg.ipv6_available && length(cfg.ipv6_addresses ?? [])) {
			let a = cfg.ipv6_addresses[0];

			out.ipv6 = {
				addr: context_common.apply_iface_id(a.address,
					context_common.conn_cfg(self, 'ip6ifaceid')),
				plen: a.prefix,
				gateway: cfg.ipv6_gateway,
				dns: cfg.ipv6_dns ?? [],
				mtu: cfg.ipv6_mtu,
			};
		}

		out.mtu = out.ipv4?.mtu ?? out.ipv6?.mtu;

		return out;
	};


	start_stats = () => {
		// a new session starts a new run of refusals (apply_refresh)
		refresh_refused = false;
		stats_src = null;
		rx_watch.reset();
		self.connected_since = context_common.mono();
		stats_timer = uloop.timer(0, sample_stats);   // rearmed: sample_stats set()s it; first sample immediately
	};

	stop_stats = () => {
		if (stats_timer) {
			stats_timer.cancel();
			stats_timer = null;
		}
	};

	sample_stats = () => {
		if (self.state != 'CONNECTED' || !self.modem.mbim)
			return;   // torn down (control channel gone) — let the timer lapse

		// device-wide counters (MBIM PACKET_STATISTICS has no session id); for
		// the common single-session setup that is exactly this context's traffic
		self.modem.command('PACKET_STATISTICS', 'query', {}, (err, d) => {
			if (self.state != 'CONNECTED')
				return;

			let s = (!err && d != null) ? {
				tx_bytes: d.out_octets, rx_bytes: d.in_octets,
				tx_packets: d.out_packets, rx_packets: d.in_packets,
				tx_errors: d.out_errors, rx_errors: d.in_errors,
				tx_dropped: d.out_discards, rx_dropped: d.in_discards,
			} : null;

			// A MODEM THAT COUNTS NOTHING IS NOT A LINK THAT CARRIES NOTHING.
			// A Huawei ME906s (11.617.00.00.11, 2026-11-18) answers
			// PACKET_STATISTICS with every counter at zero while wwand0 moves
			// traffic, so the zero-rx watchdog read a frozen 0 and would have
			// reset a working modem after zero_rx_timeout. An rx of zero — or no
			// answer at all — sends the reader to the kernel's counters; the
			// first source to show a packet is then kept for the connection,
			// because the two count over different spans and a switch would
			// make the published totals jump (the same latch, and the same
			// reasons, as context_monitor_qmi's WDS/netdev pair).
			if (s && stats_src == null && s.rx_packets)
				stats_src = 'modem';

			if (stats_src == 'netdev' || (stats_src == null && !s?.rx_packets)) {
				let nd = context_common.netdev_stats(stats_dev(), opts.net_root);

				if (nd) {
					s = nd;

					if (stats_src == null && (nd.rx_packets || nd.tx_packets))
						stats_src = 'netdev';
				}
			}

			if (s != null) {
				self.stats = s;

				let total = +(s.rx_packets ?? 0);
				let stalled = rx_watch.feed(total, s.tx_packets);

				if (stalled != null) {
					log('err', sprintf('no rx packets for %dms (rx %d tx %d from %s), tripping zero-rx recovery',
						stalled, total, s.tx_packets ?? -1, s.source ?? 'modem'));
					stop_stats();
					emit('zero_rx', { stalled_ms: stalled, rx_total: total });
					return;
				}
			}

			// after the statistics answer, not beside it, and the next tick
			// only after the refresh answer: one request at a time on the
			// control channel. Whether two in flight are what an RM520N
			// refuses the refresh for is unproven (ddimension/wwand#51); in
			// sequence the question does not arise.
			refresh_settings(() => {
				if (stats_timer)
					stats_timer.set(stats_interval);
			});
		});
	};

	// live IP-settings refresh (QMI parity via context_monitor_qmi): re-query
	// the assigned IP config on the stats tick and, if the network pushed a
	// changed address/prefix/DNS/MTU, emit 'settings' so the daemon renews the
	// interface in place. Cheap (one query per stats interval, default 60 s).
	// what a refresh answer does to the settings; refresh_settings below
	let apply_refresh = (err, cfg) => {
		if (self.state != 'CONNECTED')
			return;

		// A REFRESH THE MODEM REFUSES IS NOT A BROKEN SESSION. An RM520N
		// (MBIMEx 3.0) answered the query at connect and Failure (status 2)
		// to every refresh after it, with traffic flowing throughout; fed to
		// the recovery counter, each refusal and the next success drew a
		// sawtooth in proto_errors (evidence: ddimension/wwand#51). The
		// settings stay as they are; said once per run of refusals.
		if (err) {
			if (!refresh_refused)
				log('info', sprintf('the modem refuses the IP settings refresh (%J) — keeping the current settings',
					err));
			refresh_refused = true;
			return;
		}

		if (refresh_refused)
			log('info', 'the modem answers the IP settings refresh again');
		refresh_refused = false;

		let next = build_settings(cfg);

		if (!next.ipv4 && !next.ipv6)
			return;   // transient empty read — keep the current settings

		// A RE-RANDOMIZED IPv6 INTERFACE IDENTIFIER IS NOT A NEW ADDRESS.
		// Some firmware hands back a different low 64 bits on every query
		// while prefix/gateway/DNS stay put (RG502Q). The flat %J compare
		// below read every one of those as a change and renewed the
		// interface — every 60 s by default, long enough to break anything
		// holding a v6 connection. The QMI monitor has guarded this since
		// its keep_stable_v6; the comment at :217 claimed parity with it
		// and there was none.
		if (next.ipv6 && self.settings?.ipv6)
			next.ipv6 = context_common.keep_stable_v6(self.settings.ipv6, next.ipv6);

		if (sprintf('%J', next) == sprintf('%J', self.settings))
			return;

		log('debug', sprintf('session %d: network pushed new IP settings, renewing',
			self.session_id));
		self.settings = next;
		emit('settings', self.settings);
	};

	refresh_settings = (done) => {
		done ??= () => null;

		if (self.state != 'CONNECTED' || !self.modem.mbim)
			return done();

		self.modem.command('IP_CONFIGURATION', 'query',
			{ session_id: wire_session() }, (err, cfg) => {
			apply_refresh(err, cfg);
			done();
		}, { no_recovery: true });
	};

	// EVERY CONNECT goes through here, in the form the modem agreed to speak.
	// MBIMEx v3 redefines CID 12 — reordered fixed fields, a MediaPreference
	// u32, and the three strings as TLVs instead of offset/length pairs — so a
	// v3 modem answers the v1 form with MBIM_STATUS_ERROR_INVALID_PARAMETERS
	// (21) (HW-observed, RM520N-GL, 2026-09-19). That applies to the DEACTIVATE
	// as much as to the activation: branching only the up path would leave a
	// session the modem still holds, while the context reports itself down.
	// The v1 fields of a v3 Connect answer, plus the APN the modem reports for
	// the session (the tail's AccessString). For a session dialled without
	// one that is the network's default APN/DNN, which under 5G SA nothing
	// else reports (ddimension/luci-app-wwand#19). Whether a firmware fills it
	// in, or echoes the empty request, is the firmware's.
	let v3_answer = (info) => {
		let d = mbimmod.decode_info(bc.commands.CONNECT.response, info);

		if (d)
			d.access_string = mbimmod.connect_v3_access_string(info);

		return d;
	};

	let send_connect = (args, cb, opts) => {
		if (!mbimmod.mbimex_v3(self.modem.mbim))
			return self.modem.command('CONNECT', 'set', args, cb, opts);

		// The v1 RESPONSE spec, on purpose. v3's Connect response is
		// SessionId, ActivationState, VoiceCallState, IpType, ContextType,
		// NwError + MediaPreference, AccessString, UnnamedIes — so the v1 six
		// are an exact byte prefix of it (libmbim 1.32.0,
		// mbim-service-ms-basic-connect-v3.json vs -basic-connect.json,
		// checked 2026-09-20); v3_answer adds the AccessString from the tail.
		// The REQUEST is the half that genuinely differs.
		return self.modem.mbim.command_raw(bc.service, bc.commands.CONNECT.cid,
			mbimmod.encode_connect_v3(args),
			(err, info) => cb(err, err ? null
				: v3_answer(info)),
			{ timeout: opts?.timeout, name: 'CONNECT' });
	};

	// The modem's view of this session: cb(err, { activation_state, ... }).
	// MBIMEx v3 takes the session id alone as the query (libmbim 1.32.0,
	// mbim_message_ms_basic_connect_v3_connect_query_new, used by
	// mbimcli-basic-connect.c:2727-2736 when the device speaks 3.0); the v1
	// form is the full structure (basic_connect.uc CONNECT query). The answer
	// is read with the v1 response either way, for the reason send_connect
	// gives.
	let query_connect = (cb) => {
		if (!mbimmod.mbimex_v3(self.modem.mbim))
			return self.modem.command('CONNECT', 'query', {
				session_id: wire_session(), activation_state: 0, voice_call_state: 0,
				ip_type: bc.IP_TYPE_DEFAULT, context_type: bc.CONTEXT_TYPE_INTERNET,
				nw_error: 0,
			}, cb, { timeout: 10000 });

		return self.modem.mbim.command_raw(bc.service, bc.commands.CONNECT.cid,
			mbimmod.encode_info({ session_id: 'u32' }, { session_id: wire_session() }),
			(err, info) => cb(err, err ? null
				: v3_answer(info)),
			{ timeout: 10000, name: 'CONNECT', cmd_type: mbimmod.CMD_QUERY });
	};

	// best-effort DEACTIVATE of this session (shared by admin down + failure
	// cleanup). ip_type DEFAULT / empty strings per the MBIM deactivate form.
	let deactivate = (cb) => {
		send_connect({
			session_id: wire_session(),
			activation_command: bc.ACTIVATION_CMD_DEACTIVATE,
			access_string: '', user_name: '', password: '',
			compression: 0, auth_protocol: bc.AUTH_NONE,
			ip_type: bc.IP_TYPE_DEFAULT,
			context_type: bc.CONTEXT_TYPE_INTERNET,
		}, (err) => { if (cb) cb(err); }, { timeout: 30000 });
	};

	self.up = function(cb) {
		if (self.state != 'IDLE')
			return cb({ error: 'busy', state: self.state });

		if (self.modem.state != 'READY')
			return cb({ error: 'modem_not_ready', modem_state: self.modem.state });

		up_cb = cb;
		activated = false;

		let gen = ++up_gen;

		self.net_apn = null;   // a new session reports its own
		set_state('ACTIVATING');

		// empty APN = network default: MBIM CONNECT with a blank access string
		// lets the network assign the default PDN (no blank APN written anywhere).
		// The carrier bundle resolves through the per-SIM override (wwand_sim
		// wins over the interface — context_common.conn_cfg).
		let profile = context_common.conn_cfg(self, 'apn') ?? '';
		let ip_type = bc.IP_TYPE_FROM_PDP[context_common.effective_pdp(self)];

		let args = {
			session_id: wire_session(),
			activation_command: bc.ACTIVATION_CMD_ACTIVATE,
			access_string: profile,
			user_name: context_common.conn_cfg(self, 'username') ?? '',
			password: context_common.conn_cfg(self, 'password') ?? '',
			compression: 0,
			auth_protocol: bc.AUTH_FROM_CFG[context_common.conn_cfg(self, 'auth')] ?? bc.AUTH_NONE,
			ip_type: ip_type,
			context_type: bc.CONTEXT_TYPE_INTERNET,
		};

		// the WIRE session, and the configured channel beside it when the two
		// differ — a lone `auto` channel is allocated 1 and dials 0, and a log
		// naming only one of them sends the reader looking for the other.
		let ws = wire_session();

		log('notice', sprintf('connecting session %d%s: apn %s, ip-type %d',
			ws, (ws != self.session_id) ? sprintf(' (mux %d, untagged on the parent)', self.session_id) : '',
			profile == '' ? '(network default)' : sprintf('\'%s\'', profile), ip_type));

		// v3 IS A DIFFERENT STRUCTURE, not a variant: reordered fixed fields, an
		// extra MediaPreference, and the three strings as TLVs. A modem serving
		// v3 answers the v1 form with INVALID_PARAMETERS (21). The RESPONSE needs
		// no such split — v3 only appends fields after NwError, so the v1 schema
		// reads the prefix this code uses. Found on an RM520N-GL, 2026-09-19;
		// ModemManager makes the same choice at mm-bearer-mbim.c:1340.
		let adopt_tried = false;
		let on_connect;

		on_connect = (err, data) => {
			let took = !err && (data?.activation_state == bc.ACTIVATION_ACTIVATED ||
			                    data?.activation_state == bc.ACTIVATION_ACTIVATING);

			// Attempt aborted while the modem was answering — drop the late
			// reply, but NOT the fact it carries: if it succeeded, the modem is
			// holding this session now and only `activated` makes down() tear it
			// down. Without this the session leaks until some later attempt
			// happens to adopt it, which is not a teardown.
			if (gen != up_gen || self.state != 'ACTIVATING') {
				if (took)
					activated = true;

				return;
			}

			// OperationNotAllowed (28) on an ACTIVATE can mean the session is
			// already up: a wwand restart is non-destructive, so the session
			// the previous daemon dialled is still held by the modem, and the
			// FM350-GL refuses to activate it a second time where other
			// firmware answers with the live state (HW-observed on the J3455,
			// FM350-GL 81600.0000.00.29.23.06_GC, 2026-12-13). Treating it as a
			// failure retried at once, never tore anything down (this attempt
			// activated nothing), and ran into the ladder's radio cycle after
			// eight tries — the restart cost the session after all. Ask the
			// modem; a session it reports active is adopted as if this CONNECT
			// had brought it up, anything else stays the failure it was.
			if (err?.status == 28 && !adopt_tried) {
				adopt_tried = true;

				return query_connect((qerr, q) => {
					if (gen != up_gen || self.state != 'ACTIVATING')
						return;

					if (!qerr && q?.activation_state == bc.ACTIVATION_ACTIVATED) {
						log('notice', sprintf('session %d is already active on the modem — adopting it',
							wire_session()));

						return on_connect(null, q);
					}

					self._fail({ stage: 'connect', err: err });
				});
			}

			if (err)
				return self._fail({ stage: 'connect', err: err });

			if (data.activation_state != bc.ACTIVATION_ACTIVATED &&
			    data.activation_state != bc.ACTIVATION_ACTIVATING)
				return self._fail({ stage: 'connect', activation_state: data.activation_state,
				                    nw_error: data.nw_error });

			// the modem now holds the session — any later failure must deactivate
			activated = true;
			self.net_apn = data.access_string;   // v3 only; null on v1

			// query the assigned IP configuration
			self.modem.command('IP_CONFIGURATION', 'query',
				{ session_id: wire_session() }, (e2, cfg) => {
				if (gen != up_gen || self.state != 'ACTIVATING')
					return;   // attempt aborted — drop the late reply

				if (e2)
					return self._fail({ stage: 'ip_config', err: e2 });

				self.settings = build_settings(cfg);

				if (!self.settings.ipv4 && !self.settings.ipv6)
					return self._fail({ stage: 'ip_config', err: 'no address assigned' });

				if (self.settings.ipv4)
					log('notice', sprintf('ipv4 config: %s/%d gw %s dns [%s] mtu %J',
						self.settings.ipv4.addr, self.settings.ipv4.prefix,
						self.settings.ipv4.gateway, join(' ', self.settings.ipv4.dns),
						self.settings.ipv4.mtu));

				if (self.settings.ipv6)
					log('notice', sprintf('ipv6 config: %s/%d gw %s dns [%s]',
						self.settings.ipv6.addr, self.settings.ipv6.plen,
						self.settings.ipv6.gateway, join(' ', self.settings.ipv6.dns)));

				self.last_error = null;   // a good connection clears the last failure
				set_state('CONNECTED');
				start_stats();
				emit('up', self.settings);

				let cb2 = up_cb;
				up_cb = null;

				if (cb2)
					cb2(null, self.settings);
			});
		};

		send_connect(args, on_connect, { timeout: 60000 });

	};

	// `reason` lands in the 'down' event ('admin' when not given): 'reattach'
	// is a stop the modem's detach follows (netsel_ops release_sessions)
	self.down = function(cb, reason) {
		let was = self.state;
		let held = activated;

		stop_stats();
		abort_attempt('down');
		set_state('IDLE');
		self.settings = null;
		activated = false;

		// `was == IDLE` is not the same as "the modem holds nothing": an
		// activation aborted by lost/suspend can have been followed by a late
		// successful CONNECT, which sets `activated` on an IDLE context. Tear
		// that down instead of returning early and leaking it.
		if ((was == 'IDLE' && !held) || !self.modem.mbim)
			return cb ? cb(null) : null;

		deactivate((err) => {
			log('notice', sprintf('session %d deactivated', self.session_id));
			emit('down', { reason: reason ?? 'admin' });

			if (cb)
				cb(null);
		});
	};

	self._fail = function(err) {
		log('err', sprintf('bring-up failed: %J', err));

		// LuCI-visible failure reason (daemon status `last_error` — QMI parity;
		// stayed null on MBIM before). nw_error carries the 3GPP cause when the
		// network refused the attach/activation.
		//
		// LOOK INSIDE THE WRAPPER. Every caller here passes { stage, err: <the
		// real error> } (:386, :403, :408), and this read error/status off the
		// OUTER object, which has neither — so text and code were null for
		// every MBIM-status and every timeout, which is precisely the reason
		// this field exists to show. One site (:408) puts a bare string in
		// `err`, so that shape is handled too.
		let inner = err?.err;
		let inner_text = (type(inner) == 'string') ? inner : inner?.error;

		self.last_error = {
			stage: err?.stage ?? 'activation',
			text:  err?.error ?? inner_text ?? null,
			code:  err?.status ?? err?.nw_error ?? inner?.status ?? inner?.code ?? null,
			nw_error: err?.nw_error ?? inner?.nw_error,
		};

		let cb = up_cb;
		up_cb = null;

		// DEACTIVATE is asynchronous, and by the time it answers the context may
		// have been dropped and re-activated. fail_finish() forces IDLE, clears
		// settings and emits 'error' — landing that on a NEWER attempt would
		// take a healthy session down. Pin the generation here and check it
		// there. (`up_gen` is not bumped: this attempt is already the current
		// one, and bumping would invalidate nothing that is not ours.)
		let fgen = up_gen;
		let finish = () => {
			if (fgen != up_gen)
				return;   // a newer attempt owns the context now

			sc.fail_finish(err, cb);
		};

		// if our CONNECT already activated the session the modem still holds it;
		// deactivate first so the daemon's retry doesn't hit MBIM status 13.
		if (activated && self.modem.mbim) {
			activated = false;
			log('notice', sprintf('deactivating session %d after failed activation',
				self.session_id));
			deactivate((e) => finish());
		}
		else {
			finish();
		}
	};

	// Unsolicited MBIM_CID_CONNECT indication for this session: the network
	// (de)activated the data context. This is the MBIM analogue of QMI's
	// PACKET_SERVICE_STATUS_IND (context.uc _connection_lost) — the primary
	// signal that a *live* data session dropped. It matters because on cdc_mbim
	// the netdev carrier does NOT follow the session (a radio/bearer loss leaves
	// wwan0 carrier up), so netifd never notices; without this we stay
	// stale-CONNECTED. Emitting 'down'/'disconnected' routes into the same
	// daemon reconnect-in-place path QMI uses.
	self.connect_indication = function(data) {
		let active = (data.activation_state == bc.ACTIVATION_ACTIVATED ||
		              data.activation_state == bc.ACTIVATION_ACTIVATING);

		if (self.state != 'CONNECTED' || active)
			return;

		log('warn', sprintf('session %d deactivated by network (state %J, nw_error %J)',
			self.session_id, data.activation_state, data.nw_error));

		activated = false;   // the network already tore it down
		stop_stats();
		set_state('IDLE');
		self.settings = null;
		emit('down', { reason: 'disconnected', data: data });
	};

	self.modem_event = function(event, data) {
		switch (event) {
		case 'ready':
			emit('modem_ready', {});
			break;

		case 'lost':
			activated = false;   // device/registration gone — nothing to deactivate
			stop_stats();

			if (self.state != 'IDLE') {
				set_state('IDLE');
				self.settings = null;
				emit('down', { reason: 'modem_lost' });
			}

			// bumps the generation as well, so a reply still in flight cannot
			// land on the attempt that follows this one
			abort_attempt('modem_lost');

			break;

		case 'suspend':
			// registration lost mid-attempt: abort an in-flight activation so
			// the daemon requeues it (parity with context.uc / context_ncm —
			// without this netifd's setup gets a hard failure mid-flap)
			if (self.state == 'ACTIVATING') {
				set_state('IDLE');
				self.settings = null;

				// same as 'lost': the generation moves, so the aborted attempt's
				// reply can no longer complete a later one
				abort_attempt('suspended');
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
			protocol: 'mbim',
			session_id: self.session_id,
			// what the modem is actually tagged with, when a datapath remaps it
			wire_session_id: (wire_session() != self.session_id) ? wire_session() : null,
			settings: self.settings,
			// the APN the modem reports for the session (MBIMEx v3 Connect
			// answer): see v3_answer
			net_apn: (self.state == 'CONNECTED') ? self.net_apn : null,
			// AND THE REASON THE LAST BRING-UP FAILED. _fail has maintained
			// this since MBIM got QMI parity, and status() never carried it —
			// so the field was built, twice over (see _fail), and nothing
			// could ever read it. context.uc:1410 has surfaced the QMI twin
			// all along.
			last_error: self.last_error,
			stats: (self.state == 'CONNECTED') ? self.stats : null,
			uptime: (self.state == 'CONNECTED' && self.connected_since)
				? (context_common.mono() - self.connected_since) : null,
		};
	};

	self.modem.attach_context(self);

	return self;
};
