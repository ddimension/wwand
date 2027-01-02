// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — per-modem state machine for NCM control (cdc_ncm / cdc_ether driver,
// AT-controlled).
//
// NCM modems have NO rich control protocol (no QMI/MBIM): the whole modem is
// driven over an AT channel (atcmd.uc, the same engine the QMI/MBIM backends use
// as a side channel); the datapath is a plain cdc_ncm/cdc_ether netdev. There is
// no message transport to open. Bring-up:
//   open AT -> identify (CGMI/CGMM/CGMR/CGSN/CIMI/CCID) -> SIM/PIN (CPIN?) ->
//   program attach PDP context + auth (CGDCONT + vendor auth) -> wait for
//   registration (CEREG?/CREG?) -> READY. Polled while READY.
//
// Exposes the SAME contract as modem.uc / modem_mbim.uc so daemon.uc, the netifd
// shim and ubus stay protocol-neutral. Contexts use context_ncm.uc.

'use strict';

import * as uloop from 'uloop';
import { once as timer_once } from 'wwand.timer';
import * as modem_common from 'wwand.modem_common';
import * as context_common from 'wwand.context_common';
import * as telemetry_ncm from 'wwand.telemetry_ncm';
import * as netlink from 'wwand.netlink';
import * as sim from 'wwand.sim';
import * as ncm_vendors from 'wwand.ncm_vendors';
import * as atcmd_parse from 'wwand.atcmd_parse';
import * as hexmod from 'wwand.codec.hex';

// The two answers that SELECT THE VENDOR RECIPE, and the only ones an ERROR is
// worth waiting for. Every other command in step_identify is best-effort and
// may legitimately be absent (AT+QCCID on a non-Quectel, AT+GTRNDIS on a
// non-Fibocom): parking bring-up a second for each of those buys nothing.
const IDENT_CMDS = [ 'AT+CGMI', 'AT+CGMM' ];

const TIMING_DEFAULTS = {
	...modem_common.TIMING_BASE,   // settle/reg_timeout/backoff_min/backoff_max
	reg_poll: 2000,
	at_drain: 60000,
	// grace period for the USB re-enumeration a slot-switch CFUN reset
	// triggers (step_simslot's watchdog). Generous on purpose: a real
	// re-enumeration must always win the race (the T700 comes back slowly),
	// and the watchdog only has to self-heal a firmware that keeps the
	// device across the reset — where nothing else would ever fire.
	reenum: 60000,
	// how long to wait before re-asking for the identity after an ERROR: long
	// enough for a modem that is still coming up from AT+CFUN=1,1, short
	// enough that a modem which simply has no CGMI costs one second at
	// bring-up (step_identify, ddimension/wwand#32).
	ident_retry: 1000,
	// how long to wait for the AT port to answer ATI with content before the
	// identity is asked for (step_identify's ready gate), and how often to ask
	ready_timeout: 30000,
	ready_poll: 1000,
};

// The vendor model (PDP/auth builders, per-vendor dial tables + recipes,
// CGDCONT parsers) moved to ncm_vendors.uc — re-exported so the existing
// `modem_ncm.*` consumers (context_ncm, tests) are unchanged, same pattern as
// atcmd.uc re-exporting atcmd_parse.
export const vendor_for = ncm_vendors.vendor_for;
export const build_pdp_setup = ncm_vendors.build_pdp_setup;
export const unsendable_conn = ncm_vendors.unsendable_conn;
export const parse_cgdcont = ncm_vendors.parse_cgdcont;
export const pdp_setup_matches = ncm_vendors.pdp_setup_matches;
export const sync_pd = ncm_vendors.sync_pd;
export const read_pd_prefix = ncm_vendors.read_pd_prefix;

// --- CGCONTRDP parsing (shared with context_ncm.uc) --------------------------
//
// AT+CGCONTRDP=<cid> reports the dynamic parameters of an active context. The
// 3GPP layout is:
//   +CGCONTRDP: <cid>,<bearer>,<apn>,<local_addr_and_subnet_mask>,<gw>,
//               <dns1>,<dns2>[,<p-cscf1>,<p-cscf2>,<im_cn>,<lipa>,<ipv4_mtu>...]
// but firmwares diverge wildly for a dual-stack (ipv4v6) context. HW-seen on
// RG650E-EU: BOTH families crammed into ONE line with irregular comma/space
// separators and mixed field widths, e.g.:
//   +CGCONTRDP: 1,5,"apn","192.0.2.229","32.1.13.184...",
//     "254.128.0.0...1","192.0.2.53" "32.1.72.96.72.96...136.136","192.0.2.54" "32.1.72.96.72.96...136.68"
// parse_cgcontrdp + the tokenizer moved to ncm_vendors.uc (shared with the
// per-vendor ip_config hooks); re-exported here for the existing consumers.
export const parse_cgcontrdp = ncm_vendors.parse_cgcontrdp;

// --- AT status parsers -------------------------------------------------------

// +CPIN: READY | SIM PIN | SIM PUK | ...
function parse_cpin(lines)
{
	for (let l in (lines ?? [])) {
		let m = match(l, /\+CPIN:\s*(.+)/);

		if (m)
			return trim(m[1]);
	}

	return null;
}

// Vendor service states (MeiG ^SRVST, manual 8.13 table 145). Numeric keys must
// be quoted in a ucode object literal and looked up via sprintf('%d', n).
const SERVICE_STATE = {
	'0': 'no service',
	'1': 'restricted service',
	'2': 'effective service',
};

// 3GPP TS 27.007 <stat>, shared by +CREG/+CGREG/+CEREG/+C5GREG:
//    0 not registered, not searching     1 registered, home
//    2 searching                         3 registration denied
//    4 unknown                           5 registered, roaming
//    6 registered, SMS only, home        7 registered, SMS only, roaming
//    8 emergency bearer services only    9 registered, CSFB not preferred, home
//   10 registered, CSFB not preferred, roaming
//   11 attached for access to RLOS (restricted local operator services)
//
// `registered` means USABLE FOR DATA, which is narrower than "attached":
//   - 9/10 ARE full data registrations — only CS fallback is deprioritised.
//     Counting them as unregistered (the old stat==1||stat==5 test) left the
//     modem polling forever on any network that signals them.
//   - 6/7 (SMS only), 8 (emergency) and 11 (RLOS) are real attachments that no
//     PDP context can live on, so they stay out of `registered` — but they are
//     reported as `restricted` so the wait can say WHY it is waiting. Observed
//     on a MeiG SLM770A: every registration cycle passes through stat 11,
//     in the same second as its ^SRVST: 1 (limited service), before settling
//     on 5. Until now the log said nothing at all for those seconds.
const REG_USABLE     = [ 1, 5, 9, 10 ];
const REG_ROAMING    = [ 5, 7, 10 ];
const REG_RESTRICTED = [ 6, 7, 8, 11 ];

// human-readable reason for a wait, for the log line only
const REG_WHY = {
	'0': 'not registered, not searching',
	'2': 'searching',
	'3': 'registration denied',
	'4': 'state unknown',
	'6': 'SMS only (home)',
	'7': 'SMS only (roaming)',
	'8': 'emergency bearer services only',
	'11': 'restricted local operator services only',
};

// Handles both the query echo (<n>,<stat>) and the URC (<stat>).
export function parse_creg(lines)
{
	for (let l in (lines ?? [])) {
		// query form "<n>,<stat>" first, then the URC form "<stat>". Group 1 is
		// the optional CE/C5G marker (ucode uses POSIX ERE — no non-capturing
		// groups), so the stat is always group 2.
		let m = match(l, /\+C(E|5G)?REG:\s*[0-9]+,([0-9]+)/) ?? match(l, /\+C(E|5G)?REG:\s*([0-9]+)/);

		if (!m)
			continue;

		let stat = +m[2];

		return {
			stat: stat,
			registered: index(REG_USABLE, stat) >= 0,
			roaming: index(REG_ROAMING, stat) >= 0,
			restricted: index(REG_RESTRICTED, stat) >= 0,
			why: REG_WHY[sprintf('%d', stat)],
		};
	}

	return null;
};



function vendor_telemetry(self)
{
	return self.vendor?.telemetry ?? telemetry_ncm.GENERIC;
}

// --- vendor-serial driver bind (usb-serial new_id) ---------------------------
//
// Some modem compositions carry their AT/DIAG serial interfaces under a USB PID
// the in-kernel `option` driver does not know (its id table only covers the mode
// the vendor ships), so no ttyUSB nodes exist and open_at finds no AT port. For
// known devices, register the id at runtime: writing "vid pid" to the driver's
// new_id probes the already-present device synchronously, so the ttys appear.
//
//   'vid:pid' (lowercase hex) -> usb-serial driver name under
//   /sys/bus/usb-serial/drivers/<name>/new_id
const SERIAL_NEW_ID = {
	// MeiG SLM770A ECM composition — the kernel knows only RNDIS (2dee:4d57).
	// HW-verified on a Cudy LT300 v3.
	'2dee:4d58': 'option1',
	// NOTE: Fibocom FM350-GL (0e8d:7126/7127) is deliberately ABSENT — the
	// kernel option driver binds its serial interfaces itself (since 4.19.318,
	// ADB excepted). A blanket new_id write here would also claim the ADB
	// interface and crash-loop the card (forum-observed).
};

// The USB device of an anchor — a netdev name, or a /dev/cdc-wdmN node — as
// { base, id: 'vid:pid' } (lowercase hex), or null when sysfs has no ids there.
export function usb_id(fx, anchor)
{
	if (!anchor)
		return null;

	let base = (substr(anchor, 0, 5) == '/dev/')
		? sprintf('/sys/class/usbmisc/%s/device/..', substr(anchor, rindex(anchor, '/') + 1))
		: sprintf('/sys/class/net/%s/device/..', anchor);
	let vid = lc(trim(fx.read(sprintf('%s/idVendor', base)) ?? ''));
	let pid = lc(trim(fx.read(sprintf('%s/idProduct', base)) ?? ''));

	return (vid != '' && pid != '') ? { base: base, id: sprintf('%s:%s', vid, pid) } : null;
};

// bind the vendor serial driver for a known composition (netdev anchors the USB
// parent). Returns true when a new_id write was performed. No-op when the device
// is unknown, ttys already exist, or the driver module is not loaded.
export function ensure_serial_bind(fx, netdev)
{
	if (!netdev || substr(netdev, 0, 5) == '/dev/')
		return false;

	let u = usb_id(fx, netdev);
	let base = u?.base;
	let drv = SERIAL_NEW_ID[u?.id ?? ''];

	if (!drv)
		return false;

	// serial interfaces already bound? (same sibling glob open_at uses)
	if (length(fx.glob(sprintf('%s/*/tty*', base)) ?? []) > 0)
		return false;

	let node = sprintf('/sys/bus/usb-serial/drivers/%s/new_id', drv);

	if (!fx.exists(node))
		return false;

	return fx.write(node, sprintf('%s\n', replace(u.id, ':', ' '))) == true;
};

export function create(opts)
{
	let self = {
		id: opts.id,
		device: opts.device,
		protocol: 'ncm',
		config: opts.config ?? {},
		timing: { ...TIMING_DEFAULTS, ...(opts.timing ?? {}) },

		state: 'ABSENT',
		vendor: ncm_vendors.VENDORS.generic,
		info: {},
		// what the PREVIOUS object of this modem entry had identified, handed
		// back by the daemon across a re-enumeration. Used only when this modem
		// refuses to identify itself at all (step_identify).
		known_ident: opts.known_ident ?? null,
		reg: {},
		reg_detail: null,
		signal: {},
		cells: null,
		dsd_status: null,
		locks: null,
		location: null,
		at: null,
		at_tty: null,
		datapath: null,
		counters: null,
		contexts: [],
	};

	let deps = opts.deps ?? {};
	let log = deps.log ?? ((level, msg) => warn(sprintf('%s: modem %s: %s\n', level, self.id, msg)));
	self.log_fn = log;

	let rec = modem_common.make_recovery(self, opts, log, 'ncm');

	// see the on_answer note at open_at below: a contradicted pin makes the AT
	// port's answer worthless as protocol evidence, so nothing will ever arm the
	// hardware ladder here. Say so once rather than leaving it a silent property.
	if (opts.pinned_over) {
		log('warn', sprintf('`option protocol ncm` overrides the driver, which says %s — hardware recovery stays disarmed for this modem, because an AT port answers on %s modems too and would prove nothing',
			opts.pinned_over, opts.pinned_over));

		// ...and REVOKE any permission already on file. Refusing to arm again
		// is not enough: the persisted state can already say proto_ok, from an
		// earlier run of this same id and protocol name, and note_protocol only
		// withdraws when the NAME changes — which it has not. Without this the
		// warning above is simply false, and the very next failed attempt walks
		// straight into the CFUN cycle, the reset and the power-cycle.
		rec.revoke_arming('the pinned protocol contradicts the driver, so nothing an AT port says can prove it');
	}

	let at_opts = opts.at ?? {};
	let retry_timer = null, reg_timer = null, reg_poll_timer = null, settle_timer = null;
	let reenum_timer = null;   // slot-switch re-enumeration watchdog (step_simslot)
	let ident_retry_timer = null;   // delayed CGMI/CGMM retry (step_identify)
	let ready_timer = null;         // ATI poll before the identity (step_identify)
	let ready_deadline_timer = null; // ...and its wall-clock limit
	let poll_inflight = false;   // one register-poll chain at a time (URC fast-path coalescing)
	let no_c5greg = false;       // modem answered ERROR to AT+C5GREG? — stop asking
	// forward-declared: the URC handler below refreshes telemetry on a RAT
	// change, and a ucode closure captures only variables ALREADY declared when
	// it is created — a plain `let` further down reads as undeclared here
	let refresh_signal, refresh_cells, refresh_reg_detail, emit_telemetry;
	let read_operator;
	let last_reg_stat = null;    // last logged registration <stat> (log on change only)
	let poll;   // the register poll (forward-declared; the URC fast path re-runs it)

	// Backend operation `set_opmode`, the AT spelling. The radio off (what
	// `option lowpower` wants) is CFUN 4 — like QMI's LOW_POWER, the radio
	// only: CFUN 0 powers the SIM down too on most modems, and a card that
	// is lent through AT+CSIM then answers +CME ERROR: 13 (HW-seen on a
	// MeiG SLM770A, 2026-09-27). A modem without CFUN 4 gets 0. CFUN 1 is
	// on, CFUN 1,1 the reset; `offline` is 0: AT has no separate offline state.
	self.set_opmode = function(mode, cb) {
		cb = cb ?? (() => null);

		if (!self.at)
			return cb({ error: 'unsupported', detail: 'no at channel' });

		const AT_MODE = {
			online: 'AT+CFUN=1', low_power: 'AT+CFUN=4',
			offline: 'AT+CFUN=0', reset: 'AT+CFUN=1,1',
		};

		let cmd = AT_MODE[mode];

		if (!cmd)
			return cb({ error: 'unsupported', mode: mode });

		let was_parked = self.lowpower_parked;
		// 0 only when the modem REFUSES 4 (ERROR, CME 3/4: not allowed /
		// not supported) — never on a timeout or a busy SIM, where 4 may well
		// have been applied and 0 would take the SIM down after all
		let refused = (e) => e?.error == 'ERROR' ||
			(e?.error == 'cme' && (+e.code == 3 || +e.code == 4 ||
			                       match(`${e.code}`, /not (allowed|supported)/i)));
		let send = (c, done) => self.at.send(c, (e) =>
			(c == 'AT+CFUN=4' && refused(e)) ? self.at.send('AT+CFUN=0', done, { timeout: 15000 }) : done(e),
			{ timeout: 15000 });

		send(cmd, (e) => {
			if (!e)
				self.lowpower_parked = (mode == 'low_power');

			// woken from a park: the next registration is reported as one
			// (modem.uc set_opmode has the reason)
			if (!e && was_parked && mode == 'online')
				self._wake_pending = true;

			cb(e ?? null);
		});
	};

	// shared radio cycle: CFUN 0 -> settle -> CFUN 1 -> settle -> then()
	// (the recovery ladder's opmode_cycle and step_attach's re-attach both
	// use exactly this dance)
	// A parked radio (`option lowpower`, a lent card) stays off: see
	// modem.uc online_unless_parked.
	let cfun_cycle = (then) => {
		self.at.send('AT+CFUN=0', () => {
			settle_timer = timer_once(self.timing.settle, () => {
				if (self.lowpower_parked) {
					settle_timer = timer_once(0, then);
					return;
				}

				self.at.send('AT+CFUN=1', () => {
					settle_timer = timer_once(self.timing.settle, then);
				}, { timeout: 15000 });
			});
		}, { timeout: 15000 });
	};
	let at_drain_timer = null, telemetry_timer = null;
	let telem_watch;   // modem_common.watch_driver (adaptive fast telemetry loop)

	// protocol-neutral scaffolding (set_state / attach_context /
	// note_connect_success / trip_zero_rx on self; emit + notify_contexts here)
	let scaffold = modem_common.scaffolding(self, { deps: deps, log: log, rec: rec });

	// unsolicited result codes: the engine surfaces idle +CODE lines here
	// (field-verified on the mode-40 AT port: +CREG/+CEREG URCs arrive).
	// Registration URCs act as a fast path — an immediate re-poll instead of
	// waiting out the poll timer (polling stays the fallback; the URCs are
	// best-effort, the parse decision remains the poll's).
	// the shared handler (NITZ, +CGEV PDN) is installed by scaffolding above;
	// NCM adds the registration fast-path on top instead of re-implementing it
	let urc_shared = self.at_on_urc;

	self.at_on_urc = (line, ch) => {
		// (the line itself is logged once, with its channel, by open_at)

		// vendor service / RAT indications. Same contract as the registration
		// URCs: a hint that shortens a wait or refreshes stale telemetry, never
		// a state decision of its own — the poll stays the authority.
		let vev = self.vendor?.service_urc?.(line);

		// Recorded, not acted on: the registration URCs (+CEREG/+CREG) arrive in
		// the SAME burst as ^SRVST and already drive the registration poll, so
		// re-polling here would only be swallowed by poll_inflight. What this
		// adds is the information itself — "registered but carrying nothing" was
		// previously indistinguishable from a healthy modem.
		if (vev?.kind == 'service' && self.service_state != vev.service) {
			self.service_state = vev.service;
			log('info', sprintf('service state: %s',
				SERVICE_STATE[sprintf('%d', vev.service)] ?? sprintf('unknown (%d)', vev.service)));
		}
		else if (vev?.kind == 'mode' && self.rat_mode != vev.cell_service) {
			self.rat_mode = vev.cell_service;

			// This one is NOT redundant: signal and cells come only from the
			// stats poll, so without acting on the push the old radio is shown
			// for up to a full interval (60 s) after a RAT change.
			if (self.state == 'READY' && refresh_signal)
				refresh_signal(() => {
					if (self.state == 'READY')
						refresh_cells(() => emit_telemetry());
				});
		}
		else if (vev?.kind == 'signal' && self.state == 'READY' && refresh_signal)
			// ^HCSQ/^RSSI push: the poll re-reads the signal (its parsers are
			// the authority — the URC only shortens the wait), then re-emits;
			// the cells did not change, so no cell refresh here
			refresh_signal(() => {
				if (self.state == 'READY')
					emit_telemetry();
			});

		// the vendor's own bearer notification goes to the contexts, which
		// decide what to do with it (they own the session state, not the modem)
		let sev = self.vendor?.session_urc?.(line);

		if (sev)
			scaffold.notify_contexts('session_urc', sev);

		// a registration-class URC short-circuits the REGISTERING poll interval
		if (self.state == 'REGISTERING' && poll && !self._esim_op &&
		    match(line, /^\+?(CEREG|C5GREG|CREG|CGREG|CTZV|EONSNWNAME)[:[:space:]]/))
			poll();

		urc_shared(line, ch);
	};

	// `option sim_slot` needs a slot transport — on the AT-only backend that
	// is the vendor AT slots recipe (Fibocom AT+GTDUALSIM), resolved once the
	// manufacturer is known (the gate below at identify time). Without a
	// recipe the configured slot cannot be selected — the warning is raised
	// there, not here (the vendor is not known yet at create time).
	let emit = scaffold.emit;
	let notify_contexts = scaffold.notify_contexts;
	let sim_block = scaffold.sim_block;
	let enter_ready = scaffold.enter_ready;

	// backend-neutral NAS accessor (daemon settings / network-selection paths):
	// NCM has no QMI at all → null, so the daemon falls back to AT (AT+COPS).
	self.with_nas = function(cb) {
		cb(null);
	};

	// Radio SETTINGS through the vendor's own command, for the AT families
	// that have one (Fibocom +GTACT). Deliberately thin: the codec in
	// ncm_vendors owns the command, its parser's rules and the read-back
	// verify. An NCM modem has no NAS to fall back to, so a vendor without
	// such a command answers `unsupported_on_backend` — what the settings
	// editor already showed for every NCM modem.
	self.settings_get = function(cb) {
		if (!self.vendor?.settings_get)
			return cb({ error: 'unsupported_on_backend' });

		self.vendor.settings_get(self, cb);
	};

	self.settings_set = function(settings, cb) {
		if (!self.vendor?.settings_set)
			return cb({ error: 'unsupported_on_backend' });

		self.vendor.settings_set(self, settings, cb);
	};

	// Whether this modem applies `band_lte` / `band_nr` / `band_umts` at all —
	// the daemon warns about a configured list that nothing would apply.
	// null while the modem has not said what it is: after a slot switch the
	// FM350 refuses CGMM for a while (ddimension/wwand#32), and a modem that
	// is `generic` only for that moment must not be reported as one without
	// a band command (ddimension/wwand#45).
	self.bands_applicable = () => ((self.info?.model ?? '') == '') ? null
		: !!self.vendor?.settings_capable?.(self);

	// Apply the configured band lists (config wwand_modem). An unset list
	// leaves that RAT alone, so nothing configured is no write at all.
	// cb(err, res) always; errors are logged here, never fatal to bring-up.
	//
	// SERIALISED: the bring-up and a reload's live apply can both ask, and
	// two concurrent runs would each read the old mask (the AT queue is FIFO)
	// and each write it — two re-registrations for one edit. A request that
	// arrives during a run makes the run go once more, with the config as it
	// is then. The run belongs to the AT engine it started on: a teardown
	// drops that engine's callbacks, and a run left marked busy would hold
	// the next bring-up's band step forever.
	let apply_once;

	self.apply_config_bands = function(cb) {
		cb = cb ?? (() => null);

		let run = self._bands_run;

		if (run && self.at && run.at === self.at) {
			push(run.waiters, cb);
			run.again = true;
			return;
		}

		run = self._bands_run = { at: self.at, waiters: [ cb ], again: false };

		let go;

		go = () => {
			run.again = false;

			apply_once((err, res) => {
				if (run.again && self.at === run.at)
					return go();

				if (self._bands_run === run)
					self._bands_run = null;

				for (let w in run.waiters)
					w(err, res);
			});
		};

		go();
	};

	apply_once = function(cb) {
		let c = self.config ?? {};
		let want = {};

		if (length(c.band_lte ?? []))
			want.lte_bands = c.band_lte;
		if (length(c.band_nr ?? [])) {
			want.nr5g_sa_bands = c.band_nr;
			want.nr5g_nsa_bands = c.band_nr;
		}
		if (length(c.band_umts ?? []))
			want.umts_bands = c.band_umts;

		self.band_apply_error = null;

		if (!length(keys(want)))
			return cb(null, { applied: [], unchanged: true });

		let applicable = self.bands_applicable();

		// not identified (yet): neither apply nor claim the modem has no band
		// command — the next bring-up with a model answers it (#45)
		if (applicable == null) {
			log('info', 'configured band lists left for the next bring-up: the modem has not said what it is');
			return cb(null, { applied: [] });
		}

		if (!applicable) {
			log('warn', sprintf('configured band lists not applied: no band command wwand drives on %s',
				self.info?.model ?? 'this modem'));
			return cb({ error: 'unsupported_on_backend' });
		}

		// no AT engine (between two bring-ups): not a failure — the next
		// bring-up applies the lists
		if (!self.at)
			return cb({ error: 'modem_not_ready' });

		self.settings_set(want, (err, res) => {
			// kept for status (daemon band_warnings): a refused tuple or
			// an unsupported band is otherwise only in the log
			self.band_apply_error = err;

			if (err)
				log('warn', sprintf('configured band lists not applied (%J)', err));
			else if (!res?.unchanged)
				log('notice', sprintf('configured band lists applied (%s)', join(', ', res.applied ?? [])));

			cb(err, res);
		});
	};

	// attach PDP context config: the first attached context (interface-bound
	// preferred) drives the modem's autonomous LTE attach, so its APN/auth is
	// what CGDCONT/QICSGP programs at bring-up. Contexts re-apply idempotently at
	// dial time (context_ncm.up).
	//
	// THE EFFECTIVE config, not the raw one: a `config wwand_sim` may override
	// apn/auth/credentials and the IP family for the card that is actually in
	// the slot, and this used to hand the interface's values straight to
	// CGDCONT — so a card whose subscription attaches on IPv4 only was attached
	// as dual stack, and failed before the data session's own (correct)
	// resolution could matter (ddimension/wwand#35).
	let attach_cfg = () => {
		// overlay the active card onto a base config. `base` is a context's
		// config when there is one and the modem's own when there is not —
		// which is the ordinary case here, because the autonomous attach is
		// programmed during init, BEFORE any interface has bound a context.
		// The card is known by then (the SIM step runs first), so it is the
		// only specific thing there is to go on.
		let eff = (base) => {
			let e = { ...(base ?? {}) };

			for (let f in context_common.SIM_OVERRIDABLE) {
				let v = self.active_sim?.[f];

				if (v != null && v != '')
					e[f] = v;
			}

			return e;
		};

		// the interface that owns attach context 1 (modem_common
		// attach_owner), not merely the first one bound
		let owner = modem_common.attach_owner(self.contexts);

		return eff(owner?.config ?? self.config);
	};

	// --- recovery / failure ------------------------------------------------

	let fail = modem_common.make_fail(self, {
		log: log, timing: self.timing, emit: emit,
		set_retry_timer: (t) => retry_timer = t,
		rec: rec,
	});

	// soft recovery rungs (parity with QMI's DMS-based implementations):
	// opmode_cycle = CFUN 0 -> settle -> 1; modem_reset = self.reset (CFUN=1,1)
	modem_common.note_connect_failure_light(self, rec, {
		opmode_cycle: (done) => {
			if (!self.at)
				return done();

			log('warn', 'recovery: cycling operating mode (CFUN 0/1)');
			cfun_cycle(done);
		},
		modem_reset: (done) => {
			if (!self.at)
				return done();

			log('warn', 'recovery: resetting modem');
			self.reset((err) => done());
		},
	});


	// --- step chain --------------------------------------------------------

	let step_identify, step_resolve_dial, step_datapath, step_simslot, step_sim, step_attach, step_register, step_register_go, on_registered;

	// AT side channel: for NCM this IS the control channel (a missing port fails
	// the whole modem — there is no other transport). open_at discovers the tty,
	// opens it and runs model-init + configured at_init + cell locks.
	self.start = function() {
		if (self.at || self.state != 'ABSENT')
			return;

		self.set_state('INIT_TRANSPORT');

		// runtime driver bind for known compositions (SERIAL_NEW_ID) before AT
		// port discovery
		let bind_fx = at_opts.fx ?? netlink.default_fx((l, m) => log(l, m));

		// USB anchor for the serial bind + AT-port discovery: `device` (holds a
		// netdev name on migrated configs), else the datapath netdev — discovery
		// builds NCM modems with device = null (there is no control node), and
		// without an anchor a cold boot where the ttys appear only AFTER the
		// first resolve (runtime new_id bind, late kmodloader) can never find
		// them on retry: cfg.tty was pinned as null and find_tty bails on
		// device == null. HW-hit on the Cudy LT300/SLM770A — 7 no_at_port
		// attempts in a row while ttyUSB0-3 existed the whole time.
		let anchor = self.device ?? opts.datapath?.netdev;

		// for identify: the one identity a modem cannot withhold (see there)
		self._usb_id = usb_id(bind_fx, anchor)?.id;

		if (ensure_serial_bind(bind_fx, anchor))
			log('notice', sprintf('registered vendor serial driver id for %s (usb-serial new_id)', anchor));

		modem_common.open_at(self, {
			at_opts: at_opts,
			log: log,
			// AT is this backend's control protocol, so a port that answers —
			// OK or ERROR, the engine does not care which — is exactly the
			// "the modem answered us" the hardware-recovery gate waits for.
			// QMI and MBIM arm from their own clients; without this NCM never
			// armed at all and a genuinely wedged NCM modem could no longer
			// reach the opmode cycle, the reset or the board power-cycle.
			//
			// UNLESS the driver said this is a QMI or MBIM modem and `option
			// protocol ncm` overrode it. Those modems expose a working AT port
			// too, so its answer is consistent with the pin being WRONG and
			// cannot arm anything — the exact mirror of the misdetection this
			// gate exists to prevent, just reached from the other side. Such a
			// modem stays unarmed until the pin is corrected; nothing physical
			// happens to it, which is the safe direction.
			on_answer: opts.pinned_over ? null : (() => rec.note_answer()),
			drain_interval: self.timing.at_drain,
			set_drain_timer: (t) => { at_drain_timer = t; },
			base_override: (self.device == null && anchor != null)
				? sprintf('/sys/class/net/%s/device/..', anchor) : null,
			next: () => {
				if (!self.at)
					return fail('open_at', { error: 'no_at_port', device: self.device ?? anchor });

				step_identify();
			},
		});
	};

	// identify the modem: manufacturer selects the vendor recipe; the rest is
	// best-effort (a modem that answers CGMI but not CGSN still proceeds).
	step_identify = () => {
		self.set_state('INIT_SERVICES');

		// set when the vendor recipe came from self.known_ident rather than
		// from this modem's own answer; the IMEI read cross-checks it below.
		let carried_ident = false;
		// which fields the carry-over filled: an IMEI mismatch drops exactly
		// those, never a field the modem answered itself
		let carried_fields = [];

		// The AT layer now routes interleaved URCs to on_urc, so a line
		// arriving here is the command's own answer. It can still be MISSING:
		// the T700 answers AT+CGMI with nothing at all while a PDN teardown is
		// in flight (field-seen: the reply carried only a +CGEV and an OK).
		// An empty answer used to yield null -> vendor_for(null) -> generic,
		// silently losing ip_config/dials/telemetry for the whole session.
		// One retry covers the transient.
		let ask;

		// the AT engine this init run belongs to. close_at() nulls self.at and a
		// restart installs a new one, so it doubles as the identity token that
		// tells a pending retry whether its run is still the current one.
		let ident_at = self.at;

		ask = (cmd, done, o, retried) => self.at.send(cmd, (err, res) => {
			let val = null;

			for (let line in (res?.lines ?? [])) {
				let bare = trim(line);

				// skip AT+... response prefixes ("+CGMI: ...") -> take the value
				let m = match(bare, /^\+[A-Z]+:\s*(.*)/);

				val = m ? trim(m[1]) : bare;

				if (val != '')
					break;
			}

			// AN ERROR IS A TRANSIENT TOO, and the more damaging one. Right after
			// AT+CFUN=1,1 the port answers AT but not yet CGMI/CGMM, so both come
			// back ERROR and the recipe latches to `generic` FOR THE SESSION —
			// losing ip_config, dials, telemetry and slots on a modem that was
			// identified correctly minutes earlier. Field-traced on an FM350-GL
			// after a slot switch: with no vendor ip_config, AT+CGPADDR was never
			// asked and the interface came up with no IPv4 address at all
			// (ddimension/wwand#32).
			//
			// A modem that truly has no CGMI answers ERROR twice and costs one
			// round trip; one that was merely still booting gets identified.
			// This applies to the recipe-selecting commands ONLY (IDENT_CMDS):
			// from a best-effort probe an ERROR is an answer, not a transient,
			// and waiting on each of those would add seconds to every bring-up.
			let ident = (index(IDENT_CMDS, cmd) >= 0);

			if ((err ? ident : (val == null || val == '')) && !retried) {
				// AFTER A DELAY when the modem ERRORED, immediately when it merely
				// answered nothing. The two transients are different: an empty reply
				// is a line that went to the wrong reader and is there the next time
				// you ask, while an ERROR right after AT+CFUN=1,1 means the port is
				// up and the modem is not — asking again in the same breath gets the
				// same ERROR. Retrying without waiting is what an earlier version of
				// this fix did, and it changed nothing.
				log('debug', err
					? sprintf('%s: error, retrying in %d ms', cmd, self.timing.ident_retry)
					: sprintf('%s: empty reply, retrying once', cmd));

				if (!err)
					return ask(cmd, done, o, true);

				// A WAIT MUST NOT OUTLIVE ITS MODEM. teardown() runs on exactly
				// the path this fix is about — a slot switch tears the modem
				// down and the device re-enumerates — so an untracked timer
				// would fire into a closed engine and dereference a null
				// self.at. Tracked here, cancelled in teardown, and dropped if
				// the run it belongs to has been superseded meanwhile.
				ident_retry_timer = timer_once(self.timing.ident_retry, () => {
					ident_retry_timer = null;

					if (self.at && self.at == ident_at)
						ask(cmd, done, o, true);
				});
				return;
			}

			done(err ? null : val);
		}, o);

		// READY GATE. Right after power-up, a re-enumeration or a slot switch
		// the AT port can be open while the modem behind it is not: the
		// FM350-GL then refuses CGMI/CGMM (ddimension/wwand#32, #45) and the
		// identity read decided `generic` for the whole session. Ask ATI until
		// it answers with content, at most ready_timeout, and only then read
		// the identity. A modem that stays silent is identified anyway — the
		// carry-over and USB-id fallbacks below are for exactly that.
		// A DEADLINE, not a count of attempts: a silent ATI waits out its
		// send timeout before the next poll, and counting attempts turned
		// "at most 30 s" into about 90.
		let wait_ready = (go) => {
			let attempts = 0, finished = false;
			let poll;

			let finish = (ready) => {
				if (finished)
					return;

				finished = true;

				for (let t in [ ready_timer, ready_deadline_timer ])
					if (t)
						t.cancel();

				ready_timer = ready_deadline_timer = null;

				if (!self.at || self.at != ident_at)
					return;   // torn down while waiting

				if (!ready)
					log('notice', sprintf('AT port gave no ATI answer for %d s — identifying anyway',
						int(self.timing.ready_timeout / 1000)));
				else if (attempts > 1)
					log('info', sprintf('AT port ready after %d ATI attempt(s)', attempts));

				go();
			};

			poll = () => {
				if (finished || !self.at || self.at != ident_at)
					return;

				attempts++;

				self.at.send('ATI', (err, res) => {
					if (finished || !self.at || self.at != ident_at)
						return;

					if (!err && length(filter(res?.lines ?? [], (l) => trim(l) != '')) > 0)
						return finish(true);

					ready_timer = timer_once(self.timing.ready_poll, () => {
						ready_timer = null;
						poll();
					});
				}, { timeout: 2000 });
			};

			ready_deadline_timer = timer_once(self.timing.ready_timeout, () => {
				ready_deadline_timer = null;
				finish(false);
			});

			poll();
		};

		wait_ready(() => ask('AT+CGMI', (manuf) => {
			self.info.manufacturer = manuf;

			ask('AT+CGMM', (model) => {
				self.info.model = model;

				// A MODEM CAN WITHHOLD BOTH STRINGS. The FM350-GL does, for a
				// few seconds after a slot switch re-enumerates it: AT+CGMI,
				// CGMM and CGMR answer ERROR while the very same port answers
				// AT+CGSN, CIMI, CRSM, CPIN? and CGDCONT correctly IN THE SAME
				// SECOND (ddimension/wwand#32, reporter log 2026-09-19,
				// 12:02:27-29 and 12:15:33-35). It is not a modem that is still
				// booting, so waiting cannot fix it — the one-second ident retry
				// above fires, gets the same ERROR, and gives up.
				//
				// The consequence was out of all proportion to the cause. The
				// modem object is REBUILT on re-enumeration (the daemon detaches
				// it and calls create() again, so `info` starts empty), and one
				// refused read then decided `generic` for the whole life of that
				// object: no vendor ip_config, and the interface came up with
				// IPv6 DNS and NO IPv4 ADDRESS AT ALL. The same physical modem
				// had been identified as fibocom minutes earlier.
				//
				// So carry the last identity over. What makes this safe is that
				// the entry is bound to THIS device (serial/IMEI/path), and that
				// a healthy modem answers — the carry-over is reachable only
				// when the modem in front of us refuses too, and any real answer
				// always wins over it. The IMEI read further down cross-checks
				// it and warns if the hardware turns out to be different.
				// A MODEL THAT IS THE MANUFACTURER IS NO MODEL. Right after a
				// slot switch the FM350-GL answered AT+CGMM with "Fibocom
				// Wireless Inc." (ddimension/wwand#45, reporter log 2026-09-30
				// 01:10:23); taken as the model it matched no recipe with a
				// band command. It counts as not answered, and is filled below.
				if ((model ?? '') != '' && model == manuf) {
					log('info', sprintf('AT+CGMM answered the manufacturer (%s) — not a model', model));
					model = '';
					self.info.model = model;
				}

				// Fill what is MISSING, one field at a time — a real answer is
				// never replaced. The FM350 refuses CGMI and CGMM separately:
				// one bring-up had the model and no manufacturer (#45 log
				// 01:05:16, `cgmi -`), and a carry-over that insisted on a
				// remembered manufacturer then never happened.
				let fill = (src) => {
					let took = [];

					if ((manuf ?? '') == '' && (src?.manufacturer ?? '') != '') {
						manuf = src.manufacturer;
						push(took, 'manufacturer');
					}

					if ((model ?? '') == '' && (src?.model ?? '') != '') {
						model = src.model;
						push(took, 'model');
					}

					self.info.manufacturer = manuf;
					self.info.model = model;
					return took;
				};

				// first from the last bring-up of THIS modem (bound to its
				// serial/IMEI/path; the IMEI read further down cross-checks it)
				let took = fill(self.known_ident);

				if (length(took)) {
					carried_fields = [ ...took ];
					carried_ident = true;
					// borrowed, not read from this modem. detach_modem must not
					// write it back as what THIS hardware said, or one carried
					// guess becomes the remembered identity of the next object.
					self.info.ident_carried = true;

					log('notice', sprintf('identity refused (%s) — carried over from the last bring-up of this modem: %s %s',
						join(', ', took), manuf ?? '?', model ?? '?'));
				}

				// then from the USB id — the hardware's, not an AT answer — for
				// the first bring-up after boot, when there is nothing to carry
				// (#45: `vendor recipe: generic` on a boot with a new card, so
				// no slot recipe and no band command until the modem was
				// re-added). Only ids ncm_vendors.USB_IDENTITY names.
				took = fill(ncm_vendors.USB_IDENTITY[self._usb_id ?? '']);

				if (length(took)) {
					self.info.ident_from_usb = true;

					log('notice', sprintf('identity refused (%s) — taken from the USB id %s: %s %s',
						join(', ', took), self._usb_id, manuf ?? '?', model ?? '?'));
				}

				// resolve the recipe from manufacturer AND model: the model is
				// the answer a modem does not withhold, and it keeps a missing
				// CGMI from silently degrading everything (ip_config, dials,
				// telemetry, slots, eSIM) to `generic` for the whole session.
				self.vendor = vendor_for(manuf, model);

				let vname = ncm_vendors.vendor_name(self.vendor);

				// the vendor's own URC prefixes can only be merged now: which
				// codes a modem pushes unsolicited is a property of the
				// manufacturer, and the AT port was opened before we knew it
				if (length(self.vendor.urcs ?? [])) {
					self.at?.add_urc_prefixes(self.vendor.urcs);
					self.at_telemetry?.add_urc_prefixes?.(self.vendor.urcs);
					log('debug', sprintf('vendor URC prefixes: %s', join(' ', self.vendor.urcs)));
				}

				// seed the service state: ^SRVST is pushed on CHANGE only, so a
				// modem that is already in (or already out of) service when the
				// daemon starts would otherwise report nothing at all until the
				// network next moves. Best-effort — an error just leaves it null.
				if (self.vendor.service_query && self.at)
					self.at.send(self.vendor.service_query, (serr, sres) => {
						let sv = serr ? null : self.vendor.parse_service?.(sres?.lines);

						if (sv == null)
							return;

						self.service_state = sv;
						log('info', sprintf('service state: %s',
							SERVICE_STATE[sprintf('%d', sv)] ?? sprintf('unknown (%d)', sv)));
					});

				// the recipe in use was never logged — a degraded modem looked
				// exactly like a healthy one apart from missing vendor commands
				if (vname == 'generic' && (manuf ?? '') == '')
					log('warn', sprintf('vendor recipe: generic — no manufacturer and model %s matches none; vendor IP config/dial/telemetry are NOT available',
						model ?? '?'));
				else
					log('info', sprintf('vendor recipe: %s (cgmi %s, cgmm %s)',
						vname, manuf ?? '-', model ?? '-'));

				// `option sim_slot` gate: with a vendor AT slots recipe the
				// configured slot is asserted at init (step_simslot, QMI parity);
				// without one it cannot be selected — surface a warning instead
				// of silently running the active slot
				if (+(self.config?.sim_slot ?? 0) && !self.vendor.slots) {
					self.config_warnings = self.config_warnings ?? [];
					push(self.config_warnings, {
						check: 'sim_slot', severity: 'warn',
						message: 'option sim_slot needs a vendor slot recipe on the NCM/AT backend — this modem has none (active slot left unchanged)',
						expected: sprintf('slot %d', +self.config.sim_slot), actual: null,
					});
				}

				ask('AT+CGMR', (rev) => {
					self.info.revision = rev;

					ask('AT+CGSN', (imei) => {
						self.info.imei = imei;
						self.info.device_id = imei;

						// the cross-check the carry-over above promised: the
						// IMEI is the one identity this firmware does not
						// withhold in that window. A mismatch means the recipe
						// was borrowed from DIFFERENT HARDWARE, and warning
						// about it is not enough — running on another vendor's
						// ip_config, dial, slot and URC recipe is worse than
						// running on none. Put it back where it would have been
						// without the carry-over: what the modem answered
						// itself, the USB id for the rest, else generic.
						if (carried_ident && (imei ?? '') != '' &&
						    (self.known_ident?.imei ?? '') != '' &&
						    imei != self.known_ident.imei) {
							log('warn', sprintf('carried-over identity belongs to imei %s but this modem reports %s — dropping what was carried (%s)',
								self.known_ident.imei, imei, join(', ', carried_fields)));

							// only the carried fields: an answer the modem gave
							// itself stays, and the USB id — the hardware's own —
							// may still fill what was dropped
							for (let f in carried_fields) {
								if (f == 'manufacturer')
									manuf = null;
								else if (f == 'model')
									model = null;
							}

							carried_ident = false;
							carried_fields = [];
							self.info.manufacturer = manuf;
							self.info.model = model;
							self.info.ident_carried = null;

							if (length(fill(ncm_vendors.USB_IDENTITY[self._usb_id ?? ''])))
								self.info.ident_from_usb = true;

							self.vendor = vendor_for(manuf, model);
							// the vendor's service query may already have
							// answered under the borrowed recipe; that reading
							// describes a modem we are no longer claiming to be.
							self.service_state = null;
							// WHAT CANNOT BE UNDONE: the borrowed recipe's URC
							// prefixes were merged into the AT engine above, and
							// add_urc_prefixes only adds. They are left in place
							// deliberately — a prefix that matches nothing this
							// modem emits is inert, and removing prefixes mid
							// session would need an engine API that exists for
							// no other reason. Noted rather than hidden (review,
							// 2026-09-19); the clean cure is to not apply a
							// recipe before the IMEI is known, which costs the
							// identify chain a restructure this edge case does
							// not justify.
						}

						ask('AT+CIMI', (imsi) => {
							self.info.imsi = imsi;

							// ICCID read: the 3GPP-generic AT+CRSM READ BINARY on
							// EF-ICCID (0x2FE2) first — every 27.007 modem answers,
							// either the standard "+CRSM: 144,0,\"<raw hex>\""
							// (nibble-swapped EF bytes) or a vendor translation
							// (the E3372H firmware answers "^ICCID: <ascii>" for
							// exactly this read — HW-verified 2026-08-31). Then the
							// vendor-varying chain: Quectel QCCID, Huawei CICCID/
							// ^ICCID, 3GPP-ish CCID, MeiG (ASR) only ICCID.
							let iccid_cmds = [ 'AT+QCCID', 'AT+CICCID', 'AT^ICCID', 'AT+CCID', 'AT+ICCID' ];
							let iccid_from = (val) => {
								if (!val)
									return null;

								let h = match(val, /"([0-9A-Fa-f]{16,24})"/);

								if (h)
									return hexmod.bytes_to_iccid(hexmod.hex_to_arr(h[1]));

								let d = match(val, /([0-9]{18,20})/);

								return d ? d[1] : null;
							};
							let finish_iccid;
							let try_iccid;

							try_iccid = (idx) => {
								if (idx >= length(iccid_cmds))
									return finish_iccid(null);

								ask(iccid_cmds[idx], (iccid) =>
									iccid_from(iccid) ? finish_iccid(iccid_from(iccid)) : try_iccid(idx + 1));
							};

							ask('AT+CRSM=176,12258,0,0,10', (val) => {
								let iccid = iccid_from(val);

								iccid ? finish_iccid(iccid) : try_iccid(0);
							});

							finish_iccid = (iccid) => {
								// strip the '+[Q]ICCID: ' echo some firmwares keep
								let m = iccid ? match(iccid, /([0-9]{18,20})/) : null;
								self.info.iccid = m ? m[1] : iccid;

								log('notice', sprintf('ncm modem %s (%s), imei %s, imsi %s, iccid %s',
									self.info.model ?? '?', self.info.manufacturer ?? '?',
									self.info.imei ?? '?', self.info.imsi ?? '?',
									self.info.iccid ?? '?'));

								// vendor FCC-lock probe (Fibocom T700 family):
								// 0 = unlocked, 1 = one-time unlock, 2 = locked at
								// every power-up. A locked modem stays silent (no
								// registration/URCs) — surface it instead of a hang.
								if (self.vendor?.fcc_probe) {
									// a locked modem stays silent — don't stall the
									// identity chain for the full default timeout
									ask(self.vendor.fcc_probe, (val) => {
										let m = val ? match(val, /([0-9]+)/) : null;

										self.fcc_lock = m ? +m[1] : null;

										if (self.fcc_lock != null && self.fcc_lock != 0)
											log('warn', sprintf('modem FCC lock active (mode %d) — registration may stay silent until unlocked', self.fcc_lock));
									}, { timeout: 2000 });
								}

								// eSIM status probes: each command runs best-effort
								// (the raw answers land in the at-debug log); the
								// last non-empty reply becomes self.esim_state
								if (self.vendor?.esims_probes) {
									let ep_idx = 0;
									let ep_next;

									ep_next = () => {
										if (ep_idx >= length(self.vendor.esims_probes)) {
											// the slot surface is known now — tell the
											// daemon (the eUICC-active case drives the
											// eSIM bring-up refresh; registration is not
											// a usable trigger on an empty eUICC)
											if (self.eslots)
												deps.on_event?.(self, 'esim_ready', { eslots: self.eslots });

											return;
										}

										let cmd = self.vendor.esims_probes[ep_idx++];

										ask(cmd, (val) => {
											if (val != null && val != '') {
												self.esim_state = val;

												if (cmd == 'AT+ESLOTSINFO?')
													self.eslots = ncm_vendors.parse_eslotsinfo([ '+ESLOTSINFO: ' + val ]);
											}

											ep_next();
										}, { timeout: 2000 });
									};

									ep_next();
								}

								// per-SIM override (config wwand_sim) — parity
								// with the QMI backend; consumed via conn_cfg
								self.active_sim = modem_common.match_sim_override(
									self.config?.sims, self.info.iccid, self.info.imsi);
								if (self.active_sim)
									log('notice', sprintf('SIM %s matched a configured wwand_sim (per-SIM pin/apn)',
										self.info.iccid ?? self.info.imsi));

								// stable-identity gate (see modem_common.check_identity)
								if (!modem_common.check_identity(self, { emit: emit, log: log }))
									return;

								// The configured band lists, AWAITED before the dial:
								// the write costs one re-registration, and paid here
								// it lands before registration is waited for instead
								// of on a bearer that was just brought up. Not NV on
								// +GTACT (ncm_vendors, rule 3), hence every bring-up;
								// a mask the modem already runs is not written.
								// the engine this run started on: a retry after
								// make_fail opens a NEW one on the same object, and
								// only this run may go on to the dial
								let run_at = self.at;

								self.apply_config_bands(() => {
									if (!self.at || self.at !== run_at)
										return;   // torn down while the band write ran

									step_resolve_dial();
								});
							};
						});
					});
				});
			});
		}));
	};

	// resolve the dial method ONCE per modem: try the vendor's ordered dials,
	// adopting the first whose support-probe (if any) answers OK (a probe-less
	// dial is adopted directly). The list always ends in CGACT, so self.dial is
	// always set. HW: RG650E answers ERROR to the QNETDEVCTL probe -> CGACT.
	step_resolve_dial = () => {
		let dials = self.vendor.dials ?? [ ncm_vendors.DIAL_CGACT ];
		let i = 0, tryNext;

		tryNext = () => {
			if (i >= length(dials)) {
				self.dial = ncm_vendors.DIAL_CGACT;
				log('notice', 'dial method: cgact (fallback)');
				return step_datapath();
			}

			let dm = dials[i++];

			if (!dm.probe) {
				self.dial = dm;
				log('notice', sprintf('dial method: %s', dm.name));
				return step_datapath();
			}

			self.at.send(dm.probe, (err) => {
				if (!err) {
					self.dial = dm;
					log('notice', sprintf('dial method: %s', dm.name));
					return step_datapath();
				}

				log('info', sprintf('dial method %s unsupported (%s), trying next', dm.name, dm.probe));
				tryNext();
			});
		};

		tryNext();
	};

	// Every hop of a slot exchange, guarded. An entry check is not enough: the
	// switch is a CHAIN — read the slots, optionally prepare, switch, reset —
	// and a teardown landing between two hops finds `self.at` null at the next
	// one. Same shape as context_ncm's at_send, same reason.
	let slot_send = (cmd, cb, o) => {
		if (!self.at)
			return cb({ error: 'modem_gone' });

		return self.at.send(cmd, cb, o);
	};

	// --- dual-SIM slots (sim.uc dispatches here for the AT backend) ----------
	// slot_status: the vendor recipe's dual-sim query (Fibocom GTDUALSIM).
	// Only the ACTIVE card's identity is readable — the inactive slot reports
	// 'present' with null identity until a switch re-reads it at bring-up.
	self.slot_status = (cb) => {
		let sl = self.vendor?.slots;

		if (!sl)
			return cb({ error: 'unsupported' }, null);

		// A TORN-DOWN MODEM HAS NO AT PORT. Both of these are reachable from
		// outside the init chain — from ubus, and from step_simslot's second
		// pass — and a slot switch is precisely the path that tears the modem
		// down and re-enumerates it, so `self.at` can be null by the time the
		// call lands. Reading `.send` off it throws inside a uloop callback,
		// which does not fail the call: it takes the daemon with it. Field-seen
		// at modem_ncm.uc:1290, and only with `sim_slot` configured — that is
		// what makes step_simslot walk the second pass at all
		// (ddimension/wwand#32).
		if (!self.at)
			return cb({ error: 'modem_gone' }, null);

		slot_send(sl.query, (err, res) => {
			let st = err ? null : sl.parse(res?.lines);

			if (!st)
				return cb(err ?? { error: 'no_slot_status' }, null);

			// ESLOTSINFO enrichment (field-verified): per-slot EID/CPIN/ICCID —
			// the eUICC slot reports CPIN EMPTY_EUICC when no profile is
			// provisioned; the GTDUALSIM read-back stays the active/service
			// source and the identity fallback
			let es1 = self.eslots?.[0] ?? null;
			let es2 = self.eslots?.[1] ?? null;

			// CARD PRESENCE COMES FROM THE SLOT READ, not from a constant.
			// ESLOTSINFO reports it per slot and the field was parsed and then
			// ignored, so an EMPTY slot was published as "present" — the one
			// thing this row exists to answer. Without the ESLOTSINFO read
			// (a vendor that has no such command) there is no per-slot evidence
			// either way, and the GTDUALSIM read-back that remains only names
			// the ACTIVE slot: 'present' stays the answer there, because that is
			// what the old behaviour asserted and nothing new contradicts it.
			let card = (es) => (es == null) ? 'present' : (es.present ? 'present' : 'absent');

			cb(null, [
				{ physical: 1, card: card(es1), active: st.sub == 1,
				  logical_slot: null,
				  iccid: es1?.iccid ?? ((st.sub == 1) ? (self.info?.iccid ?? null) : null),
				  is_euicc: es1?.kind == 'euicc', eid: es1?.eid ?? null, cpin: es1?.cpin ?? null,
				  service: (st.sub == 1) ? (st.service ?? null) : null },
				{ physical: 2, card: card(es2), active: st.sub == 2,
				  logical_slot: null,
				  iccid: es2?.iccid ?? ((st.sub == 2) ? (self.info?.iccid ?? null) : null),
				  is_euicc: es2?.kind == 'euicc', eid: es2?.eid ?? null, cpin: es2?.cpin ?? null,
				  service: (st.sub == 2) ? (st.service ?? null) : null },
			]);
		}, { timeout: 8000 });
	};

	// switch_slot: GTDUALSIM=<n-1> + a CFUN reset so the firmware re-reads the
	// other card deterministically (the current registration drops — the
	// daemon's reg poll follows it through deregistered/registered)
	self.switch_slot = (physical, cb) => {
		let sl = self.vendor?.slots;

		if (!sl)
			return cb({ error: 'unsupported' });

		// see slot_status above — same reachability, same hazard
		if (!self.at)
			return cb({ error: 'modem_gone' });

		slot_send(sl.query, (err, res) => {
			let st = err ? null : sl.parse(res?.lines);

			if (st && st.sub == +physical)
				return cb(null, { unchanged: true });

			// a failed status read must not trigger a blind switch + CFUN —
			// the slot state is unknown, so a reset could drop a working
			// registration for nothing
			if (!st)
				return cb(err ?? { error: 'no_slot_status' });

			// A vendor prerequisite for the switch, where the firmware has one.
			// ITS ERROR IS IGNORED on purpose: it exists to put the modem in a
			// state where the switch is accepted, and a modem that does not know
			// the command is already in that state — refusing to switch because a
			// preparatory command was unknown would break every modem that never
			// needed it. The switch itself still has to succeed.
			let do_switch = () => slot_send(sl.switch(physical), (e2) => {
				// a rejected switch command (unsupported form, modem error) must
				// not still fire the CFUN reset — that would drop a working
				// registration for a switch that never took. Same principle as
				// the status-read guard above: no blind reset on unknown state.
				if (e2)
					return cb(e2);

				// the CFUN error must not be swallowed: the new card is only
				// re-read after the reset — without it the switch never took
				slot_send('AT+CFUN=1,1', (f2) => cb(f2));
			}, { timeout: 8000 });

			if (!sl.switch_prepare)
				return do_switch();

			// an ordinary refusal of the prerequisite is IGNORED on purpose (see
			// above) — but a vanished transport is not a refusal, and pressing
			// on would walk into the null this helper exists to catch.
			slot_send(sl.switch_prepare,
				(perr) => (perr?.error == 'modem_gone') ? cb(perr) : do_switch(),
				{ timeout: 8000 });
		}, { timeout: 8000 });
	};

	// datapath: a plain cdc_ncm/cdc_ether/rndis_host netdev carries no mux and
	// needs no driver format change (unlike qmi_wwan raw-ip). Just bring the
	// parent link up; the IP comes from the connection (context_ncm). Skipped
	// in host tests (no fx -> the 'cdc_ncm' label fallback).
	step_datapath = () => {
		let dp = opts.datapath;
		let drv = 'cdc_ncm';

		if (dp?.netdev && dp.fx) {
			// the real netdev driver name (rndis_host / cdc_ether / cdc_ncm) —
			// readlink the driver symlink under the netdev's sysfs dir
			let lnk = dp.fx.readlink(sprintf('/sys/class/net/%s/device/driver', dp.netdev));

			if (lnk != null && length(lnk))
				drv = substr(lnk, rindex(lnk, '/') + 1);
		}

		self.datapath = { backend: drv, netdev: dp?.netdev ?? null, fx: dp?.fx };

		if (dp?.netdev && dp.fx) {
			// RNDIS is a point-to-point hop: disable ARP so the gateway-less
			// device route (netifd default) needs no neighbour resolution —
			// the modem receives everything sent to the netdev
			dp.fx.link_set(dp.netdev, { up: true, noarp: (drv == 'rndis_host') });
			log('notice', sprintf('datapath: %s netdev %s up%s', drv, dp.netdev,
				(drv == 'rndis_host') ? ' (noarp)' : ''));

			// accept IPv6 router advertisements on the host link: on
			// IPv6-only/464XLAT setups the modem (or the network behind its
			// internal CLAT) may serve the host v6 via RA/SLAAC. A router box
			// leaves accept_ra off (forwarding=1), and the daemon's
			// settings-gated _enable_ipv6 only clears disable_ipv6 when the
			// modem reports a static v6 — so both must be set here,
			// unconditionally. accept_ra=2 accepts even with forwarding on.
			for (let k in [ 'disable_ipv6', 'accept_ra' ]) {
				let path = sprintf('/proc/sys/net/ipv6/conf/%s/%s', dp.netdev, k);

				if (dp.fx.exists(path) &&
				    !dp.fx.write(path, k == 'accept_ra' ? '2' : '0'))
					log('warn', sprintf('datapath: writing %s failed', path));
			}
		}

		step_simslot();
	};

	// assert the configured physical SIM slot (option sim_slot, 0 = leave
	// as-is) via the vendor AT slots recipe — QMI parity (a switch
	// re-initializes the SIM stack, so it runs BEFORE the SIM step). Without
	// a recipe the identify-time warning already flagged the config.
	step_simslot = () => {
		let want = +(self.config?.sim_slot ?? 0);

		if (!want || !self.vendor?.slots)
			return step_sim();

		// ONE switch attempt per modem object: the switch ends in a CFUN reset
		// that re-runs this whole chain (via the hotplug restart, or the
		// watchdog below — both reuse this object). A firmware that accepts
		// the command without ever making the slot active would otherwise
		// reset in a loop. The second pass only reports where we ended up.
		if (self._slot_switch_tried) {
			self.slot_status((serr, slots) => {
				let act = filter(slots ?? [], (s) => s.active)[0]?.physical;

				if (act != want)
					log('warn', sprintf('sim_slot %d: still not active after the switch + reset (active slot %s) — continuing there',
						want, act ?? '?'));
				else
					log('info', sprintf('sim_slot %d active after the switch', want));

				step_sim();
			});
			return;
		}

		self._slot_switch_tried = true;

		sim.switch_slot(self, want, (err, res) => {
			if (res?.unchanged) {
				// nothing was sent and nothing reset — this does not count
				// as the one attempt
				self._slot_switch_tried = false;
				log('info', sprintf('sim_slot %d already active', want));
				return step_sim();
			}

			if (err) {
				log('warn', sprintf('sim_slot %d: slot switch failed (%J), continuing on the active slot', want, err));
				return step_sim();
			}

			// the switch fired the CFUN reset — the modem re-enumerates and
			// the daemon re-runs the bring-up on the configured slot (the
			// hotplug 'add' restarts every ABSENT modem that has no AT port).
			log('notice', sprintf('sim_slot %d: switched, modem re-enumerating', want));
			self.stop();

			// ...but only IF it re-enumerates: firmwares that keep the USB
			// device across the CFUN reset fire no hotplug at all, and this
			// object would sit ABSENT forever. Resume the bring-up in place
			// once the reset has had time to settle. start() is state-guarded
			// (self.at set / state != ABSENT), so a modem the hotplug already
			// restarted is left untouched — the timer is armed AFTER stop(),
			// whose teardown() would otherwise cancel it right away.
			reenum_timer = timer_once(self.timing.reenum, () => {
				reenum_timer = null;

				if (self.at || self.state != 'ABSENT')
					return;   // the hotplug path already restarted us

				log('notice', sprintf('sim_slot %d: no re-enumeration after the switch, resuming the bring-up in place', want));
				self.start();
			});
		});
	};

	step_sim = () => {
		self.set_state('SIM_UNLOCK');

		self.at.send('AT+CPIN?', (err, res) => {
			let st = parse_cpin(res?.lines);

			// +CME ERROR: 10 (SIM not inserted) / other hard SIM faults
			if (err && err.error == 'cme' && err.code == '10') {
				sim_block({ reason: 'sim_absent' });
				return;
			}

			if (st == 'READY')
				return step_attach();

			if (st == 'SIM PIN') {
				let pincode = sim.effective_pincode(self);
				let block = (reason, retries) => {
					sim_block({ reason: reason, retries: retries });
				};

				if (!pincode)
					return block('pin_required_no_pin');

				// PIN-safety: query the remaining attempts (Quectel AT+QPINC="SC":
				// +QPINC: "SC",<pin_remaining>,<puk_remaining>) and refuse to
				// auto-burn the last try. Best-effort — if the modem lacks QPINC,
				// retries stays null and pin_block_reason lets it proceed.
				return self.at.send('AT+QPINC="SC"', (qerr, qres) => {
					let retries = null;

					for (let l in (qres?.lines ?? [])) {
						// PLAIN GROUP, NOT (?:...). ucode's regexes are POSIX
						// ERE and reject a non-capturing group outright —
						// "Repetition not preceded by valid expression" on the
						// target (aarch64 musl/TRE), "Invalid preceding regular
						// expression" on the host build. The throw lands in this
						// AT callback, i.e. inside uloop, and kills the daemon;
						// procd respawns it into the identical crash. It only
						// fires when a PIN is set AND the modem answers QPINC
						// with a payload line, which is why it survived from
						// 495afc8 (2026-07-24) until a full review found it.
						// Hence capture 2 for the count.
						let m = match(l, /\+QPINC:\s*("[^"]*",\s*)?([0-9]+)/);
						if (m) { retries = +m[2]; break; }
					}

					let br = sim.pin_block_reason(retries, self.pin_force);

					if (br)
						return block(br, retries);

					self.at.send(sprintf('AT+CPIN="%s"', pincode), (verr) => {
						if (verr)
							return block('verify_failed');

						log('notice', 'sim: pin accepted');
						settle_timer = timer_once(self.timing.settle, step_attach);
					});
				});
			}

			if (st == 'SIM PUK' || st == 'SIM PUK2') {
				sim_block({ reason: 'puk_required' });
				return;
			}

			// unknown state or query error: proceed and let registration decide
			step_attach();
		});
	};

	// program the attach PDP context (CGDCONT + vendor auth) so the modem's
	// autonomous attach uses the right APN and IP family. Best-effort: a modem
	// that rejects a command still proceeds to registration.
	//
	// Parity with QMI ensure_attach_profile / MBIM step_attach_profile: when a
	// concrete configured APN actually CHANGES context 1, the modem must re-run
	// its EPS attach — it may have auto-attached at power-on (or CFUN=1 above) on
	// the stale/provisioned context 1, and rewriting CGDCONT alone does NOT
	// re-trigger the attach. So read CGDCONT? first, and on a real change cycle
	// the radio (CFUN=0 -> CFUN=1) after the writes to force the re-attach.
	step_attach = () => {
		self.set_state('CONFIGURING');

		let cfg = attach_cfg();
		// one-time vendor init (e.g. CFUN=1) + the attach context definition/auth
		let cmds = [ ...(self.vendor.modem_init ?? []), ...build_pdp_setup(self.vendor, 1, cfg) ];

		if (!length(cmds))
			return step_register();

		log('notice', sprintf('attach context 1: apn %J (%s), pdp %s',
			cfg.apn ?? '', (cfg.apn == null || cfg.apn == '') ? 'network default' : 'configured',
			cfg.pdp_type ?? 'ipv4v6'));

		// the configured APN, an unset one as empty (the network's default),
		// is what context 1 must carry — a '#N' pass-through only is left
		// alone (QMI parity: context.uc ensure_attach_profile, where a stale
		// APN from the modem's previous life flapped a card, 2026-10-04)
		let apn = cfg.apn;
		let configured = !(apn != null && substr(apn, 0, 1) == '#');
		// The engine this attach started on. A stop between two hops (a SIM
		// slot switch closes it, ddimension/wwand#34) leaves self.at null or a
		// NEW engine; going on would read `.send` off null inside a uloop
		// callback — the daemon dies — or drive an obsolete init on the new one.
		let attach_at = self.at;
		let gone = () => (self.at == null || self.at != attach_at);

		attach_at.send('AT+CGDCONT?', (rerr, rres) => {
			if (gone())
				return;

			// changed = an APN/PDP type that context 1 does not already carry
			// (pdp_setup_matches compares pdp-type + APN; a read error => assume
			// changed and re-attach, the safe side)
			let changed = configured &&
				!ncm_vendors.pdp_setup_matches(1, cfg, rres?.lines);

			attach_at.run_sequence(cmds, () => {
				if (gone())
					return;

				// the PD flag rides the same re-attach: context 1's bearer comes
				// up at attach, before any dial (QMI parity: ensure_attach_profile)
				let want_pd = configured
					? context_common.pd_want(cfg, cfg.pdp_type ?? 'ipv4v6') : null;
				let send = (c, cb) => gone()
					? cb({ error: 'modem_gone' })
					: attach_at.send(c, (e, r) => cb(e, r?.lines));

				ncm_vendors.sync_pd(self.vendor, send, 1, want_pd, log, (pd_changed) => {
					if (gone())
						return;

					if (!changed && !pd_changed)
						return step_register();

					log('notice', 'attach context changed, cycling radio to re-attach');
					cfun_cycle(step_register);
				});
			});
		}, { timeout: 8000 });
	};

	// registration: poll CEREG (LTE/5G) then CREG (fallback) until the modem is
	// registered home/roaming or the timeout elapses.
	step_register = () => {
		// before registering: debug-dump + restore the configured preferred list
		// (NCM has no NAS — a 'nas' list errors and is logged; a 'user' list goes
		// out over AT+CPOL). Best-effort, never blocks bring-up.
		sim.log_preradio(self, log, () => sim.restore_preferred_plmn(self, log, () => step_register_go()));
	};

	step_register_go = () => {
		self.set_state('REGISTERING');
		last_reg_stat = null;

		if (reg_timer) reg_timer.cancel();
		reg_timer = timer_once(self.timing.reg_timeout, () => {
			if (self.state == 'REGISTERING')
				fail('registration_timeout', { reg: self.reg, detail: self.reg_detail });
		});

		poll = () => {
			if (self.state != 'REGISTERING' || !self.at || poll_inflight)
				return;

			poll_inflight = true;

			self.at.send('AT+CEREG?', (err, res) => {
				// stale callback after a teardown/reload nulled self.at: must not
				// drive a dead modem to READY or send on a null engine
				if (self.state != 'REGISTERING' || !self.at) {
					poll_inflight = false;
					return;
				}

				let r = err ? null : parse_creg(res?.lines);

				let after = (rr) => {
					poll_inflight = false;

					if (rr?.registered)
						return on_registered(rr);

					// say WHY the wait continues, once per change of reason. A
					// registration wait used to be completely silent at notice
					// level: "not registered" for minutes, with the denial or
					// the restricted attach only visible under debug.
					if (rr?.stat != null && rr.stat != last_reg_stat) {
						last_reg_stat = rr.stat;
						log('notice', sprintf('waiting for registration: %s (stat %d)',
							rr.why ?? (rr.restricted ? 'attached, but not usable for data' : 'not registered'),
							rr.stat));
					}

					if (self.state == 'REGISTERING') {
						// the URC fast path can re-enter poll() while a timer is
						// still pending — cancel first, or both fire
						if (reg_poll_timer)
							reg_poll_timer.cancel();

						reg_poll_timer = timer_once(self.timing.reg_poll, poll);
					}
				};

				if (r?.registered)
					return after(r);

				// legacy CREG, the last rung of the chain
				let then_creg = (rr5) => {
					if (rr5?.registered)
						return after(rr5);

					self.at.send('AT+CREG?', (e2, r2) =>
						after((!e2 && parse_creg(r2?.lines)?.registered) ? parse_creg(r2.lines) : r));
				};

				// 5G-SA: EPS registration (CEREG) can read not-registered while the
				// device is attached via 5GS only — try C5GREG, then legacy CREG.
				//
				// A modem without 5G refuses the command for good (SLM770A, LTE
				// Cat4: plain ERROR). Latch it off on the first refusal: otherwise
				// every 2 s registration poll pays a round-trip for it AND logs a
				// warning, which on a small box is the bulk of the log while the
				// modem is searching — exactly when the log is worth reading.
				if (no_c5greg)
					return then_creg(null);

				self.at.send('AT+C5GREG?', (e5, r5) => {
					if (self.state != 'REGISTERING' || !self.at) {
						poll_inflight = false;
						return;
					}

					if (e5) {
						no_c5greg = true;
						log('info', 'AT+C5GREG? refused — no 5GS registration polling on this modem');
					}

					let r5p = e5 ? null : parse_creg(r5?.lines);

					then_creg((r5p?.registered) ? r5p : null);
				});
			});
		};

		poll();
	};

	// forward-declared above: referenced by step_register's poll closure
	// vendor command first (fast, carries the name), else the 3GPP read. COPS
	// gets a long timeout on purpose: on the SLM770A it takes over 8 seconds and
	// times out at the default, which is exactly why the vendor path is tried
	// first rather than as a fallback.
	read_operator = () => {
		if (!self.at)
			return;

		// a name-only answer (COPS format 0) carries no mcc/mnc and is still
		// worth having — the status page shows the name, which is what a human
		// reads anyway
		let store = (p) => {
			if (p?.mcc || length(p?.description ?? ''))
				self.reg.plmn = p;
		};

		if (self.vendor?.operator_query) {
			self.at.send(self.vendor.operator_query, (err, res) => {
				if (!err && self.reg)
					store(self.vendor.parse_operator?.(res?.lines));
			});

			return;
		}

		self.at.send('AT+COPS?', (err, res) => {
			if (err || !self.reg)
				return;

			let c = atcmd_parse.parse_cops_read(res?.lines);

			if (!c)
				return;

			// Both answer shapes are useful and BOTH occur in the field: the
			// 3GPP default format is 0 (long alphanumeric), so a modem left at
			// the default reports a NAME and no mcc/mnc — accepting only the
			// numeric form would silently report nothing at all on it (the
			// Fibocom FM350 documents no vendor operator command, so this
			// generic path is the only one it has).
			if (c.plmn != null && match(c.plmn, /^[0-9]{5,6}$/))
				return store({ mcc: +substr(c.plmn, 0, 3), mnc: +substr(c.plmn, 3),
				               mnc_digits: length(c.plmn) - 3, description: null });

			if (!length(c.oper ?? ''))
				return;

			// A NAME and no numbers: the modem is at the 3GPP default read
			// format (0, long alphanumeric) and will stay there, so mcc/mnc
			// would never appear — reported on a Huawei whose status showed
			// `"mcc": null, "mnc": null, "description": "Orange"`
			// (ddimension/luci-app-wwand#4). Ask once for the numeric form and
			// merge it in, then put the format back the way it was: this is a
			// modem-wide setting, and leaving it changed would surprise anyone
			// else reading COPS by hand.
			store({ mcc: null, mnc: null, description: c.oper });

			self.at.send('AT+COPS=3,2', () => {
				self.at.send('AT+COPS?', (nerr, nres) => {
					let n = nerr ? null : atcmd_parse.parse_cops_read(nres?.lines);

					if (n?.plmn != null && match(n.plmn, /^[0-9]{5,6}$/) && self.reg)
						store({ mcc: +substr(n.plmn, 0, 3), mnc: +substr(n.plmn, 3),
						        mnc_digits: length(n.plmn) - 3, description: c.oper });

					self.at.send('AT+COPS=3,0', () => null, { timeout: 10000 });
				}, { timeout: 20000 });
			}, { timeout: 10000 });
		}, { timeout: 20000 });
	};

	on_registered = (r) => {
		if (reg_timer) { reg_timer.cancel(); reg_timer = null; }
		if (reg_poll_timer) { reg_poll_timer.cancel(); reg_poll_timer = null; }

		self.reg = { registration: 1, roaming: r.roaming };
		self.reg_detail = null;   // registered: clear any stale reject info
		self.counters.attempts = 0;

		// who we are registered WITH. The QMI backend gets this from the serving
		// system indication (current_plmn); on the AT path nobody ever asked, so
		// every NCM modem reported an empty operator — and LuCI's status page,
		// which reads reg.plmn, showed a dash where the network name belongs.
		// Best-effort and asynchronous: a failure just leaves it unset.
		read_operator();

		log('notice', sprintf('registered (%s)', r.roaming ? 'roaming' : 'home'));
		enter_ready();

		// the 'registered' emit can run a SYNCHRONOUS config reload that tears
		// this very instance down (autosetup phase 2 writes uci and reloads;
		// close_at nulls the AT engines) — don't start telemetry on the corpse
		if (self.state != 'READY')
			return;

		let t = vendor_telemetry(self);

		// one-time warning for best-effort (unverified) telemetry recipes
		if (t.unverified && !self._tel_warned) {
			self._tel_warned = true;
			log('warn', sprintf('telemetry recipe for %s is best-effort/unverified (needs HW check)',
				self.info.manufacturer ?? '?'));
		}

		// cell-lock read-back once on entering READY (Quectel only today)
		if (t.locks)
			t.locks(self, () => null);

		self._start_telemetry();
	};

	// --- telemetry ---------------------------------------------------------
	//
	// self.signal / self.cells / self.dsd_status are populated in shapes the
	// LuCI status page understands (as the QMI/MBIM AT-fallback paths do): CSQ
	// gives an RSSI floor, AT+QENG="servingcell" the serving cell (rsrp/rsrq/
	// sinr + NR carrier), AT+QCAINFO the LTE aggregation set.

	// telemetry reads route through the vendor telemetry block, falling back to
	// the 3GPP-generic block. Each step is best-effort — an erroring command is
	// swallowed and the last-known value kept.

	refresh_signal = (cb) => {
		cb = cb ?? (() => null);

		if (!self.at)
			return cb();

		vendor_telemetry(self).signal(self, cb);
	};

	refresh_cells = (cb) => {
		cb = cb ?? (() => null);

		if (!self.at)
			return cb();

		let t = vendor_telemetry(self);

		t.cells(self, () => {
			if (!self.at)
				return cb();

			t.ca(self, cb);
		});
	};

	refresh_reg_detail = (cb) => {
		cb = cb ?? (() => null);

		if (!self.at)
			return cb();

		vendor_telemetry(self).reg_detail(self, cb);
	};

	emit_telemetry = () => emit('telemetry', { signal: self.signal, cells: self.cells, reg: self.reg });

	let log_telemetry = () => {
		log('debug', sprintf('telemetry: %s', modem_common.format_telemetry(self)));
	};

	// fast "watch" loop while a consumer polls modem_signal/modem_cells — the
	// adaptive cadence lives in modem_common.watch_driver (shared with QMI/MBIM);
	// this is just the NCM refresh body. done() is called once per cycle.
	let refresh_fast = (done) => {
		refresh_signal(() => {
			if (!self.at)
				return done();

			refresh_cells(() => {
				emit_telemetry();
				done();
			});
		});
	};

	telem_watch = modem_common.watch_driver({
		alive:   () => self.at != null,
		ready:   () => self.state == 'READY',
		refresh: refresh_fast,
	});

	self.watch = () => telem_watch.watch();

	// slow telemetry loop + registration-loss detection (no unsolicited AT
	// notifications are relied upon; a CEREG poll doubles as the liveness check)
	self._start_telemetry = function() {
		if (telemetry_timer)
			return;

		let interval = +(self.config.stats_interval ?? 60) * 1000;

		if (interval <= 0)
			return;

		let tick;

		tick = () => {
			// THE HANDLE IS STALE THE MOMENT WE ARE HERE — this timer has
			// fired. Clearing it at the top rather than at each exit is what
			// makes the early returns below safe: they used to leave the spent
			// handle in place, and `_start_telemetry` refuses to start while it
			// is set. One registration loss therefore froze telemetry for the
			// life of the modem object — and this tick IS the registration
			// liveness check, so a second loss was never detected either.
			// Found by a full review, 2026-09-19.
			telemetry_timer = null;

			if (!self.at || self.state != 'READY')
				return;

			// registration liveness: a lost registration suspends contexts and
			// re-enters the registration wait (parity with modem_mbim)
			self.at.send('AT+CEREG?', (err, res) => {
				let r = err ? null : parse_creg(res?.lines);

				if (r && !r.registered) {
					// PARKED (option lowpower): we switched the radio off
					// ourselves, so losing registration is the consequence, not a
					// fault — re-registering here would fight the parking and walk
					// the recovery ladder. Same reasoning as modem.uc.
					if (self.lowpower_parked || self.detached) {
						// once per loss — this poll repeats (modem.uc says why)
						if (self._reg_released)
							return;

						self._reg_released = true;
						log('info', self.detached ? 'registration released (detached by the operator)'
						                          : 'registration released (radio parked)');
						emit('deregistered', self.reg);
						self.reg = { registration: 0 };
						notify_contexts('suspend', self.reg);
						return;
					}

					log('warn', 'registration lost');
					emit('deregistered', self.reg);
					self.reg = { registration: 0 };
					notify_contexts('suspend', self.reg);
					step_register();
					return;
				}

				if (r?.registered)
					self._reg_released = false;

				if (r?.registered && self._wake_pending) {
					self._wake_pending = false;
					log('notice', 'registered again after the radio was parked');
					emit('registered', r);
				}

				refresh_signal(() => refresh_cells(() => refresh_reg_detail(() =>
					modem_common.collect_temperature(self, () =>
					    modem_common.probe_iot_rat(self, () => {
						if (!self.at)
							return;

						log_telemetry();
						emit_telemetry();
						telemetry_timer = timer_once(interval, tick);
					})))));
			});
		};

		telemetry_timer = timer_once(min(interval, 5000), tick);
	};

	// --- lifecycle ---------------------------------------------------------
	// (switch_protocol / protocol_switch_supported come from scaffolding)

	// the card behind the modem changed in place (eSIM switch applied via the
	// CFUN=0/1 cycle): re-read IMSI/ICCID over AT and re-resolve the per-SIM
	// override — the old card's wwand_sim must not stick. The next (re)dial
	// picks the override up via conn_cfg; CGDCONT is (re)written at dial time
	// anyway, so there is no attach-profile step here. cb optional.
	self.reapply_sim = function(cb) {
		if (!self.at)
			return cb ? cb(null) : null;

		let q = (cmd, done) => self.at.send(cmd, (err, res) => {
			if (err)
				return done(null);

			for (let l in (res?.lines ?? [])) {
				l = trim(l);
				if (length(l) && l != 'OK')
					return done(l);
			}

			done(null);
		}, { timeout: 8000 });

		q('AT+CIMI', (imsi) => {
			let mi = imsi ? match(imsi, /([0-9]{6,15})/) : null;

			if (mi)
				self.info.imsi = mi[1];

			let finish = (iccid) => {
				if (iccid)
					self.info.iccid = iccid;

				scaffold.resolve_active_sim(self.info.iccid, self.info.imsi);

				if (cb)
					cb(null);
			};

			// same ICCID chain as the init step: 3GPP CRSM first, then the
			// vendor-varying fallbacks (Quectel QCCID, Huawei CICCID/^ICCID,
			// 3GPP-ish CCID, MeiG ICCID)
			let iccid_from = (r) => {
				if (!r)
					return null;

				let h = match(r, /"([0-9A-Fa-f]{16,24})"/);

				// hex_to_arr, NOT hex('0x'…). The latter parses the whole EF as
				// one integer and SATURATES: a 20-digit payload becomes
				// INT64_MAX, bytes_to_iccid then iterates a scalar zero times
				// and hands back "" (measured 2026-09-19 on the real
				// 982611121820291243F4 — "" against the correct
				// 8962112181029221344). So reapply_sim's CRSM path never
				// produced an ICCID at all, and after an eSIM switch on a
				// generic-recipe modem the OLD card's iccid and its wwand_sim
				// override survived — the exact wrong state this function exists
				// to prevent. :1095 and sim.uc:2197 have had it right all along.
				// Found by a full review, 2026-09-19.
				if (h)
					return hexmod.bytes_to_iccid(hexmod.hex_to_arr(h[1]));

				let d = match(r, /([0-9]{18,20})/);

				return d ? d[1] : null;
			};
			let cmds = [ 'AT+QCCID', 'AT+CICCID', 'AT^ICCID', 'AT+CCID', 'AT+ICCID' ];
			let tryi;

			tryi = (i) => {
				if (i >= length(cmds))
					return finish(null);

				q(cmds[i], (r) => {
					let m = iccid_from(r);
					m ? finish(m) : tryi(i + 1);
				});
			};

			q('AT+CRSM=176,12258,0,0,10', (r) => {
				let m = iccid_from(r);
				m ? finish(m) : tryi(0);
			});
		});
	};

	// admin-triggered soft modem reset (ubus modem_reset — the apply step for
	// `deferred` selection/band settings): AT+CFUN=1,1 full reboot. The modem
	// re-enumerates; hotplug/discovery rebuild it and the daemon kicks every auto
	// interface back up once it re-registers. HW-proven on this backend.
	self.reset = function(cb) {
		if (!self.at)
			return cb({ error: 'unsupported_on_backend' });

		log('warn', 'admin modem reset (AT+CFUN=1,1)');
		self.at.send('AT+CFUN=1,1', () => {
			notify_contexts('lost');
			cb(null, { resetting: true });
		}, { timeout: 8000 });
	};

	self.teardown = function() {
		// see modem.uc: make_fail refuses to arm a retry while this is raised,
		// because a failure reported from INSIDE a teardown would arm it after
		// the cancel pass below and restart a modem that is being stopped. NCM
		// reaches that re-arm through close_at() further down, which can pay
		// cfun_cycle's callbacks synchronously and let them arm a timer
		// (:358/:365). Review follow-up, 2026-09-19.
		self._teardown_depth = (self._teardown_depth ?? 0) + 1;

		for (let t in [ retry_timer, reg_timer, reg_poll_timer, settle_timer, at_drain_timer,
		                telemetry_timer, reenum_timer, ident_retry_timer,
		                ready_timer, ready_deadline_timer ])
			if (t)
				t.cancel();

		retry_timer = reg_timer = reg_poll_timer = settle_timer = at_drain_timer = null;
		telemetry_timer = reenum_timer = ident_retry_timer = null;
		ready_timer = ready_deadline_timer = null;
		telem_watch.stop();

		modem_common.close_at(self);

		self._teardown_depth--;
	};

	// stop() installed by modem_common.scaffolding

	return self;
};
