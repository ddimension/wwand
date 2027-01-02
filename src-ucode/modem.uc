// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — per-modem QMI state machine.
//
// States: ABSENT -> INIT_TRANSPORT -> INIT_SERVICES -> INIT_DATAPATH ->
//   SET_OPMODE -> SIM_UNLOCK -> CONFIGURE_NET -> REGISTERING -> READY.
//   SIM_BLOCKED terminal until config reload; any failure -> backoff retry;
//   device removal -> ABSENT.
//
// opts = { id, device, config, deps: { transport_open, log, on_event },
//          timing } — transport_open is test injection; see TIMING_DEFAULTS.

'use strict';

import * as uloop from 'uloop';
import { once as timer_once } from 'wwand.timer';
import * as fs from 'fs';
import * as transport_mod from 'wwand.transport';
import * as qmi_over_qrtr from 'wwand.qmi_over_qrtr';
import * as client_mod from 'wwand.client';
import * as sim from 'wwand.sim';
import * as netlink from 'wwand.netlink';
import * as qmi_backend from 'wwand.qmi_backend';
import * as modem_common from 'wwand.modem_common';
import * as regdetail from 'wwand.regdetail';
import * as telemetry_qmi from 'wwand.telemetry_qmi';
import * as config_check from 'wwand.config_check';
import * as modem_init_qmi from 'wwand.modem_init_qmi';
import * as ctlmod from 'wwand.codec.schema.ctl';
import * as dmsmod from 'wwand.codec.schema.dms';
import * as nasmod from 'wwand.codec.schema.nas';
import * as wdsmod from 'wwand.codec.schema.wds';
import * as uimmod from 'wwand.codec.schema.uim';
import * as tmdmod from 'wwand.codec.schema.tmd';
import * as catmod from 'wwand.codec.schema.cat';
import * as pdcmod from 'wwand.codec.schema.pdc';
import * as carrier from 'wwand.carrier_config';
// wms.uc is lazy-loaded (require of a *_lazy shim) only when SMS is actually
// used, keeping that schema off the heap on the common path. GNSS over QMI LOC
// is not here at all: it lives in the optional wwand-gps package, which asks
// for its client through extra_client like any plugin.

const TIMING_DEFAULTS = {
	...modem_common.TIMING_BASE,   // settle/reg_timeout/backoff_min/backoff_max
	sync_retry: 1000,      // delay between CTL sync attempts
	sim_settle: 5000,      // settle after PIN verify without indication (old: sleep 5)
	ps_settle: 3000,       // let ATTACH_DETACH's detach complete before attaching again
	attach_busy: 5000,     // retry an attach-profile write the firmware refused
	                       // while it loads the new card's carrier config
	card_poll: 1000,       // card-status re-poll while initializing
	version_info: 10000,   // CTL GET_VERSION_INFO; unanswered -> service table unknown
	init_reset: 30000,     // wait for a deferred init reset to take the modem off
	                       // the bus; it acked but stayed -> the reset did not take
};


// parse_modes lives in qmi_backend.uc; re-exported for daemon/tests.
export const parse_modes = qmi_backend.parse_modes;

// unpack GSM 7-bit packed septets (LSB-first) into bytes. Latin operator names
// map 1:1 to ASCII in the default alphabet, so we emit them directly.
function gsm7_unpack(bytes)
{
	let out = '', acc = 0, bits = 0;

	for (let i = 0; i < length(bytes); i++) {
		acc |= (ord(bytes, i) << bits);
		bits += 8;

		while (bits >= 7) {
			out += chr(acc & 0x7f);
			acc >>= 7;
			bits -= 7;
		}
	}

	return out;
}

// the NAS current-PLMN description is a raw name string with no coding-scheme
// byte: RG50x/RG65x send plain ASCII, older Quectel (EG06) GSM-7-bit pack it.
// Heuristic: a plain-ASCII name is all printable; anything with a high byte
// (>=0x80) OR a control byte (<0x20) is treated as GSM-7-bit packed and
// unpacked, keeping the result only if it decodes to clean printable ASCII.
// (A packed short name can be all-low-byte — e.g. "PLAY" packs to 50 66 30 0b,
// which as raw ASCII reads "Pf0\x0b" — so the trigger must include control
// bytes, not just high bytes; issue #2.)
function decode_operator_name(s)
{
	if (s == null || s == '')
		return s;

	// drop trailing pad some modems append (NUL, CR/LF, spaces) before deciding,
	// so a clean ASCII name with a trailing NUL is not mistaken for packed data
	while (length(s) && (ord(s, length(s) - 1) == 0 || ord(s, length(s) - 1) == 0x0d ||
	                     ord(s, length(s) - 1) == 0x0a || ord(s, length(s) - 1) == 0x20))
		s = substr(s, 0, length(s) - 1);

	if (s == '')
		return s;

	let packed = false;

	for (let i = 0; i < length(s); i++) {
		let c = ord(s, i);
		if (c >= 0x80 || c < 0x20) { packed = true; break; }
	}

	if (!packed)
		return trim(s);

	let u = gsm7_unpack(s);

	while (length(u) && (ord(u, length(u) - 1) == 0 || ord(u, length(u) - 1) == 0x0d))
		u = substr(u, 0, length(u) - 1);

	for (let i = 0; i < length(u); i++)
		if (ord(u, i) < 0x20 || ord(u, i) > 0x7e)
			return s;   // not clean -> keep the original (trimmed) raw string

	return u;
}

// dsd_from_serving / dsd_from_radio moved to modem_common (shared with MBIM).

export function create(opts)
{
	let self = {
		// `option nr5g_mode` goes through step_confnet_apply, not the AT init list
		_nr5g_deferred: true,
		id: opts.id,
		device: opts.device,
		config: opts.config ?? {},
		timing: { ...TIMING_DEFAULTS, ...(opts.timing ?? {}) },
		protocol: 'qmi',   // MBIM/NCM parity (status/datapath read it)

		state: 'ABSENT',
		hub: null,
		ctl: null,
		dms: null,
		nas: null,
		uim: null,
		wda: null,
		wds_cfg: null,     // config-scope wds client (profiles)
		datapath: null,    // { backend, urb_size, mux_devs, ep_id } after INIT_DATAPATH
		at: null,          // AT engine, best-effort
		at_tty: null,
		cells: null,       // last cell location info (telemetry collector)
		active_sim: null,  // matched per-SIM override (config wwand_sim) for the
		                   // inserted card: overrides pincode + apn/auth/pdp
		pin1: null,        // SIM PIN-lock state { state, retries, enabled }
		// what the card last told us about ITSELF, from the UIM indications
		// armed in _install_uim_refresh. Both are diagnostics, not state the
		// machine acts on: a busy card explains failing reads, and sim_note
		// carries the last named card-side event (session closed and why, an
		// internal recovery, an activation that failed).
		sim_busy: false,
		sim_note: null,
		// we asked for low power (option lowpower) and the radio is off. The
		// deregistration that follows is expected, and an ifup wakes it.
		lowpower_parked: false,
		_opmode_pending: [],   // our own operating-mode writes still to be reported (opmode_ours)
		active_slot: null,  // which physical slot holds the card in use (slot status)
		cat: null,          // toolkit client, alive only while cat_mode is applied
		pdc: null,          // carrier-config client, when the modem has PDC
		tmd: null,          // thermal-mitigation client, when the modem has TMD
		thermal: null,      // { devices: [{id,label,max,level}], mitigated, level }
		// Lifecycle generation. Bumped by teardown, so any callback still in
		// flight can tell it belongs to a previous incarnation of this modem and
		// stop, rather than writing into state that was rebuilt underneath it or
		// issuing requests on a destroyed client. The retry path REUSES this
		// object, which is what makes the distinction necessary.
		_gen: 0,

		services: {},      // service id (string) -> { major, minor }
		// true when GET_VERSION_INFO went unanswered: the table is then NOT
		// KNOWN rather than empty, and has_service() lets each optional
		// service be tried, the allocation deciding (modem_init_qmi
		// step_services)
		services_unknown: false,
		_services_absent: {},   // service id (string) -> true, refused while unknown
		info: {},          // model, revision, imei, ...
		reg: {},           // registration snapshot
		reg_detail: null,  // why (not) registered: reject cause, limited service
		config_warnings: null,  // runtime "modem doesn't match config/spec" checks
		signal: {},        // last signal info

		counters: null,    // shared with the recovery instance below
		contexts: [],
	};

	let deps = opts.deps ?? {};
	let transport_open = deps.transport_open ?? transport_mod.open;
	let log = deps.log ?? ((level, msg) => warn(sprintf('%s: modem %s: %s\n', level, self.id, msg)));

	let rec = modem_common.make_recovery(self, opts, log, 'qmi');

	// shared one-shot timer holder; teardown cancels whatever is pending.
	let tm = { retry: null, reg: null, settle: null, at_drain: null, probe: null, init_reset: null };

	// A SETTLE TIMER MUST NOT OUTLIVE ITS INCARNATION, and parking it in `tm` is
	// not enough on its own. Teardown walks `values(tm)` ONCE and then destroys the
	// clients, which delivers a synchronous `cancelled` to everything in flight —
	// so an outer set_opmode callback that ignores its error re-arms tm.settle
	// AFTER the cancel pass. The new timer fires with self.dms already null
	// (modem.uc:2093) and set_opmode dereferences it unguarded (qmi_backend.uc:68),
	// which in ucode is a throw inside a uloop callback: the daemon dies and procd
	// respawns it. The MBIM twin carries the same guard (modem_mbim.uc:765, step_sim), and
	// every QMI site that re-arms tm.settle needs it too.
	//
	// `gen` is captured where the OPERATION begins, not read here — by the time a
	// callback arrives the generation has already moved.
	// EACH WAIT OWNS ITS OWN TIMER AND ITS OWN DEBT. `tm.settle` is a shared
	// one-shot slot, also written by the init chain (modem_init_qmi.uc:620,
	// :696, :994), so parking radio-bounce waits there let a second one
	// overwrite the first: teardown then cancelled only the newest, the older
	// timer survived unreachable, and whichever fired first cleared the other's
	// debt. Two reattach calls reach that directly — nothing serialises them.
	let settles = [];

	// pay every outstanding continuation. Teardown cancels the timers, so their
	// bodies never run, and whoever asked (a ubus reattach, the daemon's
	// note_connect_failure caller) would otherwise wait for an answer that can
	// no longer come.
	let settle_retire = () => {
		let pend = settles;

		settles = [];

		// EACH continuation on its own. These are callers' callbacks, and a
		// single try around the walk let the first one that threw strand every
		// continuation behind it — the waiter's timer already cancelled, its
		// caller never answered. One hostile caller must not take the others
		// down with it.
		for (let r in pend) {
			r.timer.cancel();

			try {
				r.gone();
			} catch (e) {
				log('err', sprintf('teardown: a settle continuation threw: %s', e));
			}
		}
	};

	let settle_after = (gen, fn, gone, delay) => {
		gone = gone ?? (() => null);

		if (self._gen != gen || !self.dms)
			return gone();

		let rec = {};

		rec.gone = gone;
		rec.timer = timer_once(delay ?? self.timing.settle, () => {
			settles = filter(settles, (x) => x != rec);

			if (self._gen != gen || !self.dms)
				return gone();

			fn();
		});

		push(settles, rec);
	};

	// EVERY operating-mode write of wwand's own goes through here: the DMS
	// report that follows is then logged as ours (_opmode_note), not as a
	// change somebody else made — which sends whoever reads the log looking
	// for a tool that is not there. A write that fails produces no report.
	// Pending writes are a QUEUE, in the order they were sent: a sequence
	// (offline, then reset) has two in flight, and one slot let the second
	// overwrite the first, whose report then counted as external.
	let opmode_ours = (mode, cb) => {
		let e = { mode: mode, at: time() };

		push(self._opmode_pending, e);
		qmi_backend.set_opmode(self.dms, mode, (err) => {
			if (err)
				self._opmode_pending = filter(self._opmode_pending, (x) => x !== e);
			cb?.(err);
		});
	};
	self._opmode_set = opmode_ours;   // for the init chain (modem_init_qmi.uc)

	// The end of a radio cycle (recovery, reattach, an attach-profile
	// change): back online — unless the radio is parked (`option lowpower`,
	// or a plugin lent the modem's card). A cycle that ends online un-parks
	// it behind the park's back, and lowpower_parked then claims a state the
	// radio is no longer in.
	let online_unless_parked = (cb) => self.lowpower_parked
		? cb(null)
		: opmode_ours('online', cb);

	// protocol-neutral scaffolding (sets set_state/attach_context/… on self)
	let scaffold = modem_common.scaffolding(self, { deps: deps, log: log, rec: rec });
	let emit = scaffold.emit;
	let notify_contexts = scaffold.notify_contexts;
	let enter_ready = scaffold.enter_ready;

	// hooks shared by all clients: feed the recovery error counter.
	let client_hooks = {
		on_error: (client, kind, msg) => {
			let act = rec.on_proto_error();
			// a SYNC-wedged modem never reaches the attempt ladder, so escalate
			// the proto-error path itself: a hardware reset first, reboot only if
			// that fails to clear the wedge (see recovery.on_proto_error).
			if (act == 'usb_repower')
				rec.usb_repower();
			else if (act == 'reboot')
				rec.reboot('qmi error limit reached');

			log('debug', sprintf('qmi error (%s) svc %d %s, counter %d',
				kind, client.service, msg ?? '?', self.counters.proto_errors));
		},
		on_success: (client) => {
			rec.on_proto_success();
		},
		// Weaker than on_success and asked a different question: did the modem
		// answer QMI at all? A service error answers it just as well as a
		// result-0 response, and arming the hardware ladder on success alone
		// would strand a modem that talks to us but refuses what we ask.
		on_answer: (client) => rec.note_answer(),
	};

	// The CIDs this modem object holds on the modem, per service — what its
	// client table carries for us. Old stacks keep very few slots, and a CID
	// that is never released stays until the stack resets; the table is the
	// evidence when ALLOCATE_CID starts failing (status `qmi_clients`).
	self.qmi_clients = {};

	let cid_held = (service, cid, on) => {
		let k = sprintf('%d', service);
		let list = filter(self.qmi_clients[k] ?? [], (c) => c != cid);

		if (on)
			push(list, cid);

		if (length(list))
			self.qmi_clients[k] = list;
		else
			delete self.qmi_clients[k];
	};

	let held_summary = () => join(' ', map(sort(keys(self.qmi_clients)), (k) =>
		sprintf('%s:[%s]', k, join(',', self.qmi_clients[k]))));

	// Does the modem offer this service? From the version table when the modem
	// answered it. When it did not, every service counts as offered until its
	// allocation is refused: an EMPTY table would switch off WDA (and with it
	// QMAP and the mux), UIM, DSD, TMD, PDC, CAT and UIM Remote without the
	// modem ever being asked, which is far worse than one refused
	// ALLOCATE_CID per missing service.
	self.has_service = function(id) {
		let k = sprintf('%d', id);

		return self.services_unknown ? !self._services_absent[k] : !!self.services[k];
	};

	self.alloc = function(schema, cb) {
		// With no version table an optional service is found missing by
		// asking, so its refusal is an answer, not a fault: it must not feed
		// the recovery counter, or a modem lacking a few services climbs the
		// ladder for it. DMS/NAS/WDS stay counted — they are the bring-up gate.
		let probing = self.services_unknown &&
			schema.service != dmsmod.default.service &&
			schema.service != nasmod.default.service &&
			schema.service != wdsmod.default.service;

		self.ctl.request('ALLOCATE_CID', { service: schema.service }, (err, data) => {
			if (err || !data?.allocation) {
				// ...and only INVALID_SERVICE_TYPE says the service is absent
				// (QMI_PROTOCOL_ERROR_INVALID_SERVICE_TYPE = 31, qmi-errors.h:258,
				// libqmi 1.38.0). Every other answer — a full client table (5),
				// INTERNAL, NO_MEMORY, DEVICE_NOT_READY — and a timeout or cancel
				// describe this attempt, not the modem, and must not turn into a
				// decision that holds for the whole session.
				if (probing && err?.error == 'qmi' && err.code == 31)
					self._services_absent[sprintf('%d', schema.service)] = true;

				log((err?.code == 5) ? 'warn' : 'debug', sprintf('allocating a client of service %d failed: %J — held: %s',
					schema.service, err ?? 'no allocation tlv', held_summary() || 'none'));

				// ClientIdsExhausted (CTL error 5): the modem's client table
				// is full. Old stacks keep a tiny table (~5 slots) and a failed
				// attempt can leak a slot, so plain retries only burn attempts
				// — reset the modem stack instead: AT+CFUN=1,1 re-initializes
				// the protocol stack and the table (HW-verified on the Huawei
				// E182E, 2026-08-31: the modem re-enumerates and comes back
				// with a fresh table). Fire-and-forget; the retry runs anyway.
				if (err?.code == 5)
					self._reset_stack_at();

				return cb(err ?? { error: 'proto', detail: 'no allocation tlv' }, null);
			}

			cid_held(schema.service, data.allocation.cid, true);
			log('debug', sprintf('allocated cid %d for service %d — held: %s',
				data.allocation.cid, schema.service, held_summary()));
			cb(null, client_mod.create(self.hub, schema, data.allocation.cid, client_hooks));
		}, probing ? { no_recovery: true } : null);
	};

	self.release = function(client, cb) {
		if (!client)
			return cb ? cb(null) : null;

		client.destroy();

		if (!self.hub || self.hub.closed)
			return cb ? cb(null) : null;

		self.ctl.request('RELEASE_CID',
			{ release: { service: client.service, cid: client.cid } },
			(err) => {
				// a refused or unanswered release leaves the CID in the
				// modem's table — exactly what fills it up on a small stack
				if (!err)
					cid_held(client.service, client.cid, false);

				// ...but `cancelled` is not the modem refusing: our own hub
				// closed under the request during teardown. On QMUX the next
				// init starts with a CTL SYNC, which resets the modem's client
				// table where the stack implements it (best-effort: modem_init_qmi
				// step_sync); over QRTR a client IS a socket, which the hub's
				// close shuts (qmi_over_qrtr self.close). A warning cannot make
				// the cancelled release happen, and it added one line per CID
				// to every failed attempt.
				let quiet = !err || err.error == 'cancelled';

				log(quiet ? 'debug' : 'warn', sprintf('release of cid %d (service %d): %s — held: %s',
					client.cid, client.service, err ? sprintf('%J', err) : 'ok', held_summary() || 'none'));

				if (cb)
					cb(err);
			}, { timeout: 3000 });
	};

	// A client of a service the core does not know, for a plugin (daemon dep
	// `qmi_client`). cb(err, client). A plugin may set `client.before_release`
	// (a function): it runs right before the client's RELEASE_CID, on teardown
	// and on extra_release alike — the place to end a session the client
	// opened. The MODEM owns it: teardown releases it
	// with its own clients, because a CID left allocated on the modem stays in
	// its client table until the stack resets, and a plugin cannot see the
	// teardown coming. After that `client.destroyed` is true and the plugin
	// allocates again on the next modem. A service the modem did not list in
	// GET_VERSION_INFO is refused before asking, so a plugin can say WHY
	// (UIM Remote is compiled in but switched off on most Quectel firmware).
	self.extra_clients = [];

	self.extra_client = function(schema, cb) {
		if (!self.ctl || !self.hub || self.hub.closed)
			return cb({ error: 'not_ready' }, null);

		if (!self.has_service(schema.service))
			return cb({ error: 'service_unavailable' }, null);

		let gen = self._gen;

		self.alloc(schema, (err, c) => {
			if (err)
				return cb(err, null);

			// torn down while the allocation was in flight: the CID belongs to
			// a stack that is gone, and handing it out would give the plugin a
			// client nothing releases
			if (self._gen != gen) {
				// released, not only destroyed: the transport may still be
				// up, and a CID left on the modem stays in its table
				self.release(c);
				return cb({ error: 'cancelled' }, null);
			}

			push(self.extra_clients, c);
			cb(null, c);
		});
	};

	// a plugin giving its client back before teardown
	// Only a client this modem still owns is released on the wire: teardown
	// may have released it already, and after a restart `ref` names a NEW
	// modem, whose CIDs are numbered afresh — releasing the old client's
	// number there would take away an unrelated client of its own.
	self.extra_release = function(client, cb) {
		// ownership and removal in one pass, by identity
		let owned = false;

		self.extra_clients = filter(self.extra_clients, (c) => {
			if (c === client) {
				owned = true;
				return false;
			}

			return true;
		});

		if (!owned) {
			client?.destroy();
			return cb ? cb(null) : null;
		}

		if (self.hub && !self.hub.closed)
			modem_common.before_release([ client ], log);

		self.release(client, cb);
	};

	// backend-neutral NAS accessor. cb(nas|null).
	self.with_nas = function(cb) {
		cb(self.nas ?? null);
	};

	// the bands the modem supports (DMS Get Band Capabilities, dms.uc);
	// cb(err, raw response). netsel_ops turns it into band lists.
	self.band_caps = function(cb) {
		if (!self.dms)
			return cb({ error: 'unsupported_on_backend' });

		self.dms.request('GET_BAND_CAPABILITIES', {}, cb, { no_recovery: true });
	};

	// backend-neutral WMS (SMS) accessor. cb(wms|null).
	self.with_wms = function(cb) {
		cb(self.wms ?? null);
	};

	// lazily allocate the WMS (SMS) client on first use — the wms schema is
	// require()d (via the *_lazy shim) so it stays off the heap until SMS is
	// used. `_wms_tried` gates the one-shot (self.wms null = unavailable or client).
	self._ensure_wms = function(cb) {
		if (self._wms_tried)
			return cb();

		self._wms_tried = true;

		let wmsmod = require('wwand.codec.schema.wms_lazy').s;

		if (!self.has_service(wmsmod.default.service)) {
			self.wms = null;
			return cb();
		}

		self.alloc(wmsmod.default, (ew, wms) => {
			if (ew)
				log('warn', 'wms allocation failed, SMS unavailable');
			self.wms = ew ? null : wms;
			cb();
		});
	};

	// the Voice client, for USSD only (ussd.uc): allocated at the first
	// registration (ussd.arm — a network-initiated USSD needs its indications
	// registered before it comes) and only where the modem lists the service;
	// the schema is require()d here, so one without it never loads it.
	// `_voice_tried` gates the one-shot like `_wms_tried`.
	// cb(voice, err): err set when the modem LISTS Voice and the allocation
	// failed — not the same as "no Voice": ussd.uc must not fall back to
	// another transport then. Not latched on that failure (the next call tries
	// again); callers arriving during an allocation wait for the same one.
	self._ensure_voice = function(cb) {
		if (self._voice_tried)
			return cb(self.voice ?? null);

		if (self._voice_waiting)
			return push(self._voice_waiting.cbs, cb);

		let vmod = require('wwand.codec.schema.voice_lazy').s;

		if (!self.has_service(vmod.default.service)) {
			self._voice_tried = true;
			self.voice = null;
			return cb(null);
		}

		// this allocation's own waiters: a teardown answers and empties them,
		// and a newer allocation's list is never this one's to answer
		let mine = self._voice_waiting = { cbs: [ cb ] };
		let gen = self._gen;

		self.alloc(vmod.default, (ev, voice) => {
			let waiting = mine.cbs;

			mine.cbs = [];

			if (self._voice_waiting === mine)
				self._voice_waiting = null;

			if (ev || gen != self._gen) {
				log('warn', 'voice allocation failed, USSD unavailable for now');
				voice?.destroy?.();
				for (let w in waiting)
					w(null, { error: 'voice_unavailable' });
				return;
			}

			self._voice_tried = true;
			self.voice = voice;

			for (let w in waiting)
				w(voice);
		});
	};

	// --- step chain --------------------------------------------------------

	let dp = opts.datapath ?? {};
	let at_opts = opts.at ?? {};

	// one-shot modem stack reset over the AT port (ClientIdsExhausted). Runs
	// at alloc time, before the init chain's own open_at — so the reset goes
	// through modem_common.reset_stack_at, which opens a RAW transport and
	// writes AT+CFUN=1,1 without any of the daemon's AT engines (they may not
	// be opened yet, and the failure path tears the modem object down right
	// after — the reset must already be on the wire by then).
	self._reset_stack_at = function() {
		if (self._reset_stack_sent)
			return;

		self._reset_stack_sent = true;
		modem_common.reset_stack_at(self, at_opts, log);
	};


	let fail = modem_common.make_fail(self, {
		log: log, timing: self.timing, emit: emit,
		set_retry_timer: (t) => tm.retry = t,
		rec: rec,
	});

	// QMI bring-up chain (modem_init_qmi.uc); chain.begin() is the start() entry.
	let chain = modem_init_qmi.install(self, {
		log: log, emit: emit, notify_contexts: notify_contexts,
		sim_block: scaffold.sim_block,
		fail: fail, dp: dp, at_opts: at_opts, tm: tm, rec: rec,
	});

	// AN ACKNOWLEDGED RESET IS NOT A RESET. Both resets below go offline
	// first, because QMI DMS resets only from offline — and a modem that
	// acknowledges the reset and does not perform it is left there: the
	// EG25-G (EG25GGBR07A08M2G) did exactly that and then refused every mode
	// but reset (HW-observed, RPi4, 2026-11-07). Nothing else notices: the
	// object stays READY over a radio that is off, and the contexts fail into
	// the ladder, whose opmode cycle the modem refuses as well. Still on the
	// bus and offline once the reboot should be done: the bring-up starts
	// again, and its online step knows the way out of offline (or says it is
	// stuck — modem_init_qmi.uc reset_out_of_offline).
	let watch_reset = (why) => {
		let gen = self._gen;

		tm.reset_watch?.cancel();
		tm.reset_watch = timer_once(self.timing.init_reset ?? 30000, () => {
			tm.reset_watch = null;

			if (self._gen != gen || !self.dms)
				return;

			self.dms.request('GET_OPERATING_MODE', {}, (err, d) => {
				if (self._gen != gen || err || d?.mode != dmsmod.OPMODE_OFFLINE)
					return;

				log('err', sprintf('%s: acknowledged, but the modem is still on the bus and offline — restarting the bring-up', why));
				notify_contexts('lost');
				self.teardown();
				let wait = self.timing.backoff_min ?? 1000;

				self.set_state('ABSENT', { retry_in: wait });
				tm.retry = timer_once(wait, () => self.start());
			}, { no_recovery: true });
		});
	};

	// record a failed connection cycle and run the resulting ladder action; also
	// called by the daemon on context-activation failure. QMI-side rungs run
	// against the live clients, so this happens before teardown.
	self.note_connect_failure = function(done) {
		done = done ?? ((action) => null);

		let action = rec.on_attempt();

		switch (action) {
		case 'reboot':
			rec.reboot('connection attempt limit reached');
			return done(action);

		case 'usb_repower':
			rec.usb_repower();
			return done(action);

		case 'opmode_cycle':
			if (!self.dms)
				return done(action);

			let cyc_gen = self._gen;

			log('warn', 'recovery: cycling operating mode');
			// the sessions end first (modem_common with_sessions_released)
			self.with_sessions_released('reattach', (cycled) => opmode_ours('low_power', () => {
				// done() IS answered on the cancelled path. It is not only
				// make_fail's internal continuation: the daemon passes a real
				// caller's callback through note_connect_failure
				// (daemon.uc:4615), and dropping it strands a ubus request.
				// Restarting a torn-down modem is prevented where it belongs
				// instead — make_fail now refuses a `cancelled` outright
				// (modem_common.uc).
				settle_after(cyc_gen, () => {
					online_unless_parked(() => {
						settle_after(cyc_gen, () => cycled(), () => cycled());
					});
				}, () => cycled());
			}), () => done(action));
			return;

		case 'modem_reset': {
			// a control channel that does not answer cannot reset the modem
			// (modem_common.at_reset): a missing DMS client — the bring-up
			// failed before allocating it — or a request that timed out
			let via_at = (why) => modem_common.at_reset(self, at_opts, log, why, () => done(action));
			let hung = (e) => (e?.error == 'timeout');

			if (!self.dms)
				return via_at('no QMI DMS client to reset with');

			log('warn', 'recovery: resetting modem');
			opmode_ours('offline', (e1) => {
				if (hung(e1))
					return via_at('QMI does not answer');

				opmode_ours('reset', (e2) => {
					if (hung(e2))
						return via_at('QMI does not answer');

					if (!e2)
						watch_reset('recovery modem reset');

					done(action);
				});
			});
			return;
		}

		default:
			return done(action);
		}
	};


	// admin-triggered soft modem reset (ubus modem_reset — the apply step for
	// `deferred` selection/band settings): DMS offline -> reset. The modem
	// re-enumerates; discovery rebuilds it and re-kicks the auto interfaces.
	self.reset = function(cb) {
		// QMI cannot reset a modem whose QMI side hangs: AT (at_reset)
		let via_at = (why) => modem_common.at_reset(self, at_opts, log, why, (sent) => {
			if (!sent)
				return cb({ error: 'unsupported_on_backend' });

			notify_contexts('lost');
			cb(null, { resetting: true, via: 'at' });
		});

		if (!self.dms)
			return via_at('no QMI DMS client to reset with');

		log('warn', 'admin modem reset (DMS offline -> reset)');
		opmode_ours('offline', (e1) => {
			if (e1?.error == 'timeout')
				return via_at('QMI does not answer');

			opmode_ours('reset', (err) => {
				if (err?.error == 'timeout')
					return via_at('QMI does not answer');

				// A REFUSED RESET IS NOT A RESET. Dropping the error here would
				// report `resetting: true` either way, and LuCI and the ubus
				// caller would wait for a modem that is not going anywhere.
				// That includes NO_EFFECT ("that changed nothing"), which
				// set_opmode deliberately does NOT fold into success for
				// 'reset' (qmi_backend.uc:69) so that it arrives here.
				if (err)
					return cb({ error: 'qmi', detail: err });

				watch_reset('admin modem reset');
				notify_contexts('lost');
				cb(null, { resetting: true });
			});
		});
	};

	// admin-triggered network re-attach (ubus modem_reattach): a QMI RF bounce
	// (DMS low_power -> online) makes the modem deregister and re-register, so
	// automatic selection re-scans a network it's camped on. Unlike self.reset it
	// does NOT reboot the modem, and unlike a PDP teardown it does not touch the
	// context config — the daemon re-activates the same context on re-registration
	// (data blips during the brief RF-off window). QMI has no pure COPS-2 detach,
	// so this opmode bounce is the native equivalent.
	self.reattach = function(cb) {
		cb = cb ?? (() => null);

		if (!self.dms)
			return cb({ error: 'unsupported_on_backend' });

		let gen = self._gen;
		let cancelled = () => cb({ error: 'cancelled' });

		log('notice', 'network reattach (DMS low_power -> online)');
		opmode_ours('low_power', () => {
			settle_after(gen, () => {
				online_unless_parked((err) => {
					cb(err ? { error: 'qmi', detail: err } : null,
						{ ok: true, action: 'reattach', via: 'qmi' });
				});
			}, cancelled);
		});
	};

	// PS-domain attach (on) or detach, radio on (nas.uc ATTACH_DETACH). The
	// raw network action only: stopping the sessions first and keeping the
	// modem from undoing a detach on its own is netsel_ops (modem_detach /
	// modem_attach). NO_EFFECT (26) is the
	// modem already being in the asked state — a success, not a fault.
	// Bounded at 60 s: the answer comes once the network procedure is done.
	self.ps_attach = function(on, cb) {
		if (!self.nas)
			return cb({ error: 'unsupported_on_backend' });

		self.nas.request('ATTACH_DETACH', { action: on ? nasmod.PS_ATTACH : nasmod.PS_DETACH }, (err) => {
			if (err && !(err.error == 'qmi' && err.code == 26))
				return cb({ error: 'qmi', detail: err });

			cb(null, { ok: true, via: 'qmi', unchanged: !!err });
		}, { no_recovery: true, timeout: 60000 });
	};

	// switch_protocol / protocol_switch_supported come from
	// modem_common.scaffolding (shared across all three backends)



	self._read_info = function(next) {
		qmi_backend.read_info(self.dms, (info) => {
			for (let k, v in info)
				self.info[k] = v;

			// …/device is the USB *interface* dir (1-1:1.3); one level up is
			// the USB device (1-1) carrying the descriptor strings (two would
			// be the hub — "xHCI Host Controller")
			let base = '/sys/class/usbmisc/' + substr(self.device, 5) + '/device/..';
			let sf = (f) => trim(fs.readfile(base + '/' + f) ?? '');

			let vid = sf('idVendor'), pid = sf('idProduct'), prod = sf('product');

			if (length(vid))
				self.info.usb = sprintf('%s:%s%s', vid, pid,
					length(prod) ? ' ' + prod : '');

			// some firmwares return junk from DMS GET_MODEL (old Huawei
			// sticks literally answer "0") — fall back to the USB device
			// descriptor strings so status/LuCI show a usable name; once the
			// AT channel opens, ATI (which such sticks answer properly)
			// upgrades this further (step_at -> _ati_info).
			let bogus = (s) => (s == null || trim(s) == '' || trim(s) == '0');

			if (bogus(self.info.model)) {
				self._model_generic = true;

				if (length(prod))
					self.info.model = prod;

				if (bogus(self.info.manufacturer)) {
					let manu = sf('manufacturer');

					if (length(manu))
						self.info.manufacturer = manu;
				}
			}

			let c = info.capabilities;

			if (c)
				log('info', sprintf('capabilities: max tx %d rx %d kbps, radio ifs [%s]',
					c.max_tx_rate, c.max_rx_rate, join(' ', c.radio_ifs ?? [])));

			log('notice', sprintf('%s %s, revision %s, imei %s',
				self.info.manufacturer ?? '?', self.info.model,
				self.info.revision, self.info.imei));

			// stable-identity gate: halt before SIM/context if the pinned IMEI
			// does not match this physical modem.
			if (!modem_common.check_identity(self, { emit: emit, log: log }))
				return;

			next();
		});
	};








	// shared wwand_sim matcher (modem_common — parity across all backends)
	let match_sim_override = (iccid, imsi) =>
		modem_common.match_sim_override(self.config?.sims, iccid, imsi);






	// live-config validation (config_check.uc); kept as a method for the init
	// chain + ubus revalidation.
	self.validate_config = function(cb) {
		config_check.validate(self, log, cb);
	};



	// the card changed in place (eSIM profile switch via SIM hot-reset, or a UIM
	// REFRESH): re-read identity, RE-RESOLVE the per-SIM override (the old card's
	// wwand_sim must not stick) and re-program the LTE attach profile — without
	// tearing the modem down. cb(changed) optional.
	// ALWAYS FRESH (sim.read_identity opts.fresh): every caller is a card
	// event — a remote SIM, a slot switch, a refresh, a card the modem
	// recovered internally — and DMS answers GET_IMSI from its cache, the
	// previous card's IMSI, which then matched THAT card's wwand_sim (PIN,
	// APN) — HW-seen on an RG650E lent an E392's card, 2026-09-27.
	self.reapply_sim = function(cb, opts) {
		sim.read_identity(self, (id) => {
			let changed = (id.iccid != self.info.iccid || id.imsi != self.info.imsi);

			self.info.imsi = id.imsi ?? self.info.imsi;
			self.info.iccid = id.iccid ?? self.info.iccid;
			self.info.msisdn = id.msisdn ?? self.info.msisdn;

			scaffold.resolve_active_sim(id.iccid, id.imsi);

			let ctx = modem_common.attach_owner(self.contexts);

			if (!ctx?.ensure_attach_profile || !self.dms)
				return cb ? cb(changed) : null;

			let sim_gen = self._gen;
			let finish = () => cb ? cb(changed) : null;
			let program;

			// RIGHT AFTER A CARD CHANGE the firmware is still loading that
			// card's carrier config, which rewrites profile 1 itself, and
			// it answers the profile read and write with EXTENDED_INTERNAL (81, libqmi
			// 1.38 qmi-errors.h) until it is done: the RG502Q refused for
			// about 15 s after a remote SIM came up, then took the same write
			// (NR7101, 2026-12-06). Giving up there left the attach on the
			// carrier config's APN ("service option not subscribed") until
			// some later reapply happened to come. Bounded: a firmware that
			// keeps answering 81 is not busy, it refuses.
			program = (tries) => ctx.ensure_attach_profile(self.attach_index ?? 1, (ch, perr) => {
				if (!ch && perr?.error == 'qmi' && perr.code == 81 && tries < 4) {
					log('notice', sprintf('attach profile busy after the card change (QMI 81), retry %d in %d ms',
						tries + 1, self.timing.attach_busy));
					return settle_after(sim_gen, () => program(tries + 1), finish, self.timing.attach_busy);
				}

				if (!ch)
					return finish();

				// The attach profile reaches the network only on a new attach.
				// Re-run it with NAS ATTACH_DETACH (radio on), not a DMS
				// low_power cycle: RF off re-runs PLMN selection and can land
				// on another network (bench: 242/02 -> 242/01, 25 s). The
				// cycle stays as the fallback for a modem that refuses it.
				//
				// Skipped only where a later attach reads the profile anyway:
				// an operator detach (its attach) and a low-power park (its
				// wake). Everywhere else the change must reach the network.
				// REGISTERING needs it as much as READY: the autonomous attach
				// already started with the old profile. Under a plugin hold or
				// an overlapping reattach the session release is not ours to
				// run, so those keep the plain radio cycle without it, as
				// every change did before.
				if (self.detached || self.lowpower_parked)
					return finish();

				let gone = () => self._gen != sim_gen || !self.dms;

				let cycle = (done) => {
					if (gone())
						return done({ error: 'cancelled' });

					log('notice', 'attach profile changed after sim reapply, cycling radio to re-attach');
					opmode_ours('low_power', () => {
						settle_after(sim_gen,
							() => online_unless_parked(() => done(null, { via: 'opmode' })),
							() => done({ error: 'cancelled' }));
					});
				};

				if ((self.state != 'READY' && self.state != 'REGISTERING') ||
				    self._plugin_held || self._reattaching)
					return cycle(() => finish());

				self.with_sessions_released('reattach', (done) => {
					if (type(self.ps_attach) != 'function')
						return cycle(done);

					self.ps_attach(false, (err, res) => {
						if (gone())
							return done({ error: 'cancelled' });

						if (err) {
							log('warn', sprintf('attach profile re-attach: PS detach failed (%J), falling back to the radio cycle', err));
							return cycle(done);
						}

						// An already-detached modem has no transition to wait
						// for; attach immediately. After an effective detach,
						// give the modem time to finish it: a second
						// ATTACH_DETACH sent into the transition is answered
						// NO_EFFECT and leaves the modem PS-detached (observed
						// on the RG502Q, 2026-11-05).
						let effective = !res?.unchanged;

						log('info', sprintf('attach profile re-attach: PS detach done%s',
							effective ? '' : ' (NO_EFFECT: already detached)'));

						let attach = () => {
							if (gone())
								return done({ error: 'cancelled' });

							self.ps_attach(true, (err2, res2) => {
								if (gone())
									return done({ error: 'cancelled' });

								if (err2) {
									log('warn', sprintf('attach profile re-attach: PS attach failed (%J), falling back to the radio cycle', err2));
									return cycle(done);
								}

								// NO_EFFECT still means no new attach. The
								// modem may have re-attached by itself after
								// the detach, but it may equally still be in
								// the transition; do not risk a stale attach
								// when the old code's radio cycle is reliable.
								if (res2?.unchanged) {
									log('warn', 'attach profile re-attach: PS attach reported NO_EFFECT, falling back to the radio cycle');
									return cycle(done);
								}

								log('notice', 'attach profile changed after sim reapply, re-attached (PS attach/detach, radio on)');
								done(null, { via: 'qmi' });
							});
						};

						if (!effective)
							return attach();

						settle_after(sim_gen, attach,
							() => done({ error: 'cancelled' }), self.timing.ps_settle);
					});
				}, (err) => {
					if (err)
						log('warn', sprintf('attach profile re-attach failed: %J', err));

					finish();
				});
			});

			program(0);
		}, { ...(opts ?? {}), fresh: true });
	};

	// register for SIM/eUICC refresh notifications so a network-/LPA-initiated
	// refresh (eSIM profile switch, SIM OTA update) makes wwand re-read identity.
	// On some modems (e.g. RG650E) UIM logical-channel ops are unsupported and the
	// register is refused — best-effort, no_recovery.
	self._install_uim_refresh = function() {
		if (!self.uim || self._uim_refresh_armed)
			return;
		self._uim_refresh_armed = true;

		// REFRESH: the card announcing it rewrote or re-initialised itself.
		// The apply for one that never ends is shared with the MBIM backend
		// (sim.refresh_fallback), which arms it from its native ready-state.
		self._refresh_disarm = sim.install_refresh(self, self.uim, {
			log: log, reapply: () => self.reapply_sim(),
			end_ms: self.timing.refresh_end, apply_ms: self.timing.refresh_apply,
		});

		// Diagnostics. Each of these was previously invisible: the card would
		// simply stop answering, and the ladder would count protocol errors at a
		// modem that was telling us exactly what was wrong.
		// The card-side note belongs to the card in use (status shows it,
		// daemon.uc). A slot switch makes the LEAVING card report its exit —
		// "session closed: card removed" — after simops card_changed cleared
		// the note, and that line then stood for the new card through the
		// switch and a switch back (ddimension/wwand#39). So an indication
		// naming another slot than the active one is logged, not noted; and
		// the note carries the ICCID known when it was set, for the cases
		// where no slot is known to compare with.
		let note = (text, slot) => {
			if (slot != null && self.active_slot != null && +slot != +self.active_slot)
				return;
			self.sim_note = text;
			self.sim_note_for = self.info?.iccid ?? null;
		};

		self.uim.on('SESSION_CLOSED_IND', (data) => {
			let cause = data?.cause;
			let name = uimmod.SESSION_CLOSE_CAUSES[sprintf('%d', cause ?? 0)]
				?? sprintf('unknown (%d)', cause ?? -1);
			let file = (data?.file_id != null)
				? sprintf(' (file %04X)', data.file_id) : '';

			// Cause 1, "client request", is a close a QMI client asked for —
			// in practice our own: the AKA path opens and closes a UIM
			// logical channel per authentication, and the MF289F answers each
			// close with this indication (HW-observed on the MF289F
			// BD_VDFILMF289F1V1.0.0B03, 2026-12-30, evidence:
			// ddimension/wwand-ims#4). It says nothing about the card, so it
			// is not a warning and must not take sim_note, which `status`
			// shows as the card's last word about itself.
			if (+(cause ?? 0) == 1) {
				log('info', sprintf('uim session closed: %s%s', name, file));
			} else {
				log('warn', sprintf('uim session closed: %s%s', name, file));
				note(sprintf('session closed: %s', name), data?.slot);
			}
			emit('sim_session_closed', { cause: cause, cause_text: name,
			                             file_id: data?.file_id ?? null });
		});

		self.uim.on('SIM_BUSY_STATUS_IND', (data) => {
			// One byte per slot; report the one we are actually using.
			// `active_slot` comes from the slot status, which is the only thing
			// that knows — the configured `sim_slot` is often unset and is never
			// updated by a runtime slot switch, so indexing with it reported
			// another slot's card, or none.
			//
			// And when NOTHING knows yet, do not guess. A single-entry
			// indication is unambiguous whatever the slot is called; a
			// multi-entry one without a known active slot is dropped, because
			// naming slot 1 there is a coin toss that reaches the status page
			// as a fact.
			let list = data?.busy ?? [];
			let slot = +(self.active_slot ?? self.config?.sim_slot ?? 0) || 0;

			if (!slot && length(list) != 1)
				return;

			// (a slot we cannot attribute is dropped, not guessed — see above)

			let busy = (length(list) == 1 && !slot) ? list[0] : list[slot - 1];

			if (busy == null || !!self.sim_busy == !!busy)
				return;

			self.sim_busy = !!busy;
			log(busy ? 'warn' : 'info',
				sprintf('sim card %s', busy ? 'busy (reads will fail until it clears)' : 'no longer busy'));
			emit('sim_busy', { busy: !!busy });
		});

		self.uim.on('RECOVERY_IND', (data) => {
			// the card recovered internally: sessions, logical channels and
			// anything read from it are stale. Re-read rather than trust.
			log('warn', sprintf('sim card recovered internally (slot %d) — re-reading identity',
				data?.slot ?? -1));
			note('card recovered', data?.slot);
			emit('sim_recovery', { slot: data?.slot ?? null });
			self.reapply_sim();
		});

		self.uim.on('CARD_ACTIVATION_STATUS_IND', (data) => {
			let st = data?.status;
			let name = uimmod.CARD_ACTIVATION_STATES[sprintf('%d', st ?? 0)]
				?? sprintf('unknown (%d)', st ?? -1);

			// the window where a card is present but not yet usable, which
			// otherwise reads as a broken SIM
			log(st == uimmod.CARD_ACTIVATION_END_FAILURE ? 'warn' : 'info',
				sprintf('card activation %s (slot %d)', name, data?.slot ?? -1));
			note((st == uimmod.CARD_ACTIVATION_END_SUCCESS)
				? null : sprintf('card activation %s', name), data?.slot);
			emit('sim_activation', { slot: data?.slot ?? null,
			                         status: st, status_text: name });
		});

		// Long-APDU reassembly: installed here, with the other UIM handlers, so
		// a response chunk cannot arrive before something is listening for it.
		sim.install_apdu_reassembly(self);

		// Arm the mask. Best-effort as a whole: a modem that refuses the extra
		// bits gets one more try with card-status alone, because losing the
		// PIN-readiness indication to gain diagnostics would be a bad trade.
		//
		// The retry needs a guard, and it is the same lesson as the CAT release:
		// a teardown while this request is pending destroys the client, which
		// reports `cancelled` to this callback SYNCHRONOUSLY. Read as a refusal,
		// that fired the fallback down a client mid-destruction — a send that
		// escapes teardown, and a timer that outlives the pending table it was
		// supposed to be cancelled with. `cancelled` is teardown, not "no".
		let gen = self._gen;
		let uim = self.uim;

		uim.request('REGISTER_EVENTS', { mask: uimmod.EVENTS_WANTED }, (e) => {
			if (!e)
				return;

			// not a refusal: the modem never got a chance to answer
			if (e.error == 'cancelled' || self._gen != gen || self.uim != uim)
				return;

			log('debug', 'uim event registration refused for the full mask, falling back to card status');
			uim.request('REGISTER_EVENTS', { mask: uimmod.EVENT_CARD_STATUS },
				(e2) => null, { no_recovery: true });
		}, { no_recovery: true });
	};

	// DMS event report: observe + log an EXTERNAL operating-mode / PIN change
	// (airplane toggled via AT / another tool / a hardware switch) wwand did not
	// initiate. The state machine still reacts via its own serving-system path.
	// The log line for an operating-mode report, or null for the baseline.
	// A change set_opmode asked for within the last 30 s is ours (a park, a
	// wake); only anything else is external — calling our own wake external
	// sends whoever reads the log looking for a tool that is not there.
	// QmiDmsOperatingMode (qmi-enums-dms.h:201-205, libqmi 1.38.0): online
	// 0, low_power 1, offline 3, reset 4
	const OPMODE_CODE = { online: 0, low_power: 1, offline: 3, reset: 4 };

	self._opmode_note = function(code) {
		let prev = self._dms_opmode;
		let name = dmsmod.OPMODE_NAMES[sprintf('%d', code)] ?? sprintf('mode %d', code);
		let now = time();

		self._dms_opmode = code;

		// older than 30 s: whatever happened to it, not this report
		self._opmode_pending = filter(self._opmode_pending, (e) => now - e.at <= 30);

		if (prev == null)
			return null;

		// The modem applies writes in the order sent: a report of a pending
		// mode settles that one and every one before it (a state it skipped
		// without reporting). A report of none of them is somebody else's,
		// and settles all — a later report of an asked mode is not ours then.
		let q = self._opmode_pending, hit = -1;

		for (let i = 0; i < length(q) && hit < 0; i++)
			if (OPMODE_CODE[q[i].mode] == code)
				hit = i;

		self._opmode_pending = (hit >= 0) ? slice(q, hit + 1) : [];

		if (hit >= 0)
			return [ 'info', sprintf('operating mode now %s (as set by wwand)', name) ];

		return [ 'notice', sprintf('operating mode changed externally: %s', name) ];
	};

	self._install_dms_handlers = function() {
		self.dms.on('EVENT_REPORT_IND', (data) => {
			if (data?.operating_mode != null && data.operating_mode != self._dms_opmode) {
				let n = self._opmode_note(data.operating_mode);

				if (n)
					log(n[0], n[1]);
			}
			if (data?.pin1_status?.current_status != null)
				self._dms_pin1 = data.pin1_status;
		});

		self.dms.request('SET_EVENT_REPORT',
			{ operating_mode: 1, pin_state: 1, uim_state: 1 }, (e) => {
				if (e)
					log('debug', 'dms set-event-report failed (external opmode watch unavailable)');
			}, { no_recovery: true });
	};

	// Carrier configuration (MBN) over PDC. Read-only at init: bring the client
	// up and subscribe, so `modem_carrier_config` can answer without a round of
	// setup on every call. Nothing is selected here — switching is an explicit
	// operator action, because it only takes effect after a modem reset.
	//
	// This is the protocol-native form of the Quectel-only `AT+QMBNCFG` quirk,
	// which stays where it is: that one asks the modem to AUTO-select on every
	// boot, which is a different thing from reporting what it chose, and it is
	// the only lever on firmware without PDC.
	self._install_pdc = function(cb) {
		cb = cb ?? (() => null);

		if (!self.has_service(pdcmod.default.service))
			return cb();

		let gen = self._gen;

		self.alloc(pdcmod.default, (err, pdc) => {
			if (err || !pdc)
				return cb();

			if (self._gen != gen)
				return self.release(pdc);

			self.pdc = pdc;
			carrier.install(self);

			// without this the modem accepts every PDC request and indicates
			// nothing, which reads exactly like a modem that has no PDC
			pdc.request('REGISTER', { enable: 1 }, (rerr) => {
				if (rerr)
					log('debug', 'pdc registration refused — carrier config unavailable');

				cb();
			}, { no_recovery: true });
		});
	};

	// SIM toolkit routing. Only ever runs when `option cat_mode` says so — the
	// default is to leave the modem exactly as the vendor configured it, because
	// changing toolkit behaviour unasked can break a working deployment in ways
	// that show up on one operator's network and nowhere else.
	//
	// What it is FOR: a headless CPE has no UI. In a phone-shaped mode the modem
	// advertises a terminal profile promising to render SETUP MENU and DISPLAY
	// TEXT, an operator OTA campaign takes it at its word, and the card then
	// waits on a response nothing here will ever send. `cat_mode 'disabled'`
	// stops routing toolkit to a control point at all.
	self._apply_cat_mode = function(cb) {
		cb = cb ?? (() => null);

		let want = catmod.MODES[self.config?.cat_mode ?? ''];

		if (want == null || !self.has_service(catmod.default.service))
			return cb();

		// This one IS on the critical path — it is one or two requests, and the
		// toolkit configuration should be settled before the card is used. That
		// makes teardown safety the whole problem: a teardown mid-request
		// destroys the client, the callback fires with `cancelled`, and without
		// a guard it would release a CID through a destroyed CTL and then
		// resume init on a modem that no longer exists.
		//
		// `self.cat` exists so teardown destroys the client with the others;
		// `gen` is what stops the continuation.
		let gen = self._gen;

		// every exit from here goes through this: it continues init exactly
		// once, and never after a teardown
		let finish = (client) => {
			if (self._gen != gen) {
				// teardown already destroyed it and CTL with it; releasing the
				// CID is not possible and not ours to do any more
				self.cat = null;
				return;
			}

			self.cat = null;

			// The generation has to be re-checked INSIDE the release callback,
			// not only before starting it. RELEASE_CID is asynchronous, and a
			// teardown that begins while it is in flight destroys CTL first —
			// which reports `cancelled` to this very callback, synchronously.
			// Continuing there resumed the old init chain into _read_info()
			// while teardown was still tearing down, and could schedule work
			// after teardown's timer-cancellation pass, overlapping the retry.
			// Checking once at the top of finish() is not enough: the
			// continuation escapes behind it.
			if (client)
				return self.release(client, () => {
					if (self._gen == gen)
						cb();
				});

			cb();
		};

		self.alloc(catmod.default, (err, cat) => {
			if (err || !cat)
				return finish(null);

			if (self._gen != gen) {
				self.release(cat);
				return;
			}

			self.cat = cat;

			// read before write: the tree's rule everywhere else, and here it
			// also avoids re-announcing a terminal profile to a card mid-session
			cat.request('GET_CONFIGURATION', {}, (ge, gd) => {
				if (self._gen != gen)
					return finish(null);

				let have = ge ? null : gd?.mode;

				// release(), not destroy(): destroy() drops our local client and
				// leaves the CID allocated ON THE MODEM. This runs once per
				// init, and an init can repeat — a modem has a finite CID pool.
				if (have == want) {
					log('debug', sprintf('sim toolkit already %s', catmod.mode_name(want)));
					return finish(cat);
				}

				cat.request('SET_CONFIGURATION', { mode: want }, (se) => {
					if (self._gen != gen)
						return finish(null);

					if (se)
						log('warn', sprintf('sim toolkit: cannot set %s (%s)',
							catmod.mode_name(want), se.error ?? '?'));
					else
						log('notice', sprintf('sim toolkit routing: %s -> %s',
							have != null ? catmod.mode_name(have) : 'unknown',
							catmod.mode_name(want)));

					finish(cat);
				}, { no_recovery: true });
			}, { no_recovery: true });
		});
	};

	// TMD — the modem's own thermal mitigation. Answers a question nothing else
	// here can: throughput that collapsed while the signal bars stayed put is
	// usually the modem cutting its own transmit power, and until now that was
	// indistinguishable from a bad cell. Read-only by design (see the schema:
	// SET_MITIGATION_LEVEL is deliberately not modelled — the modem's thermal
	// management is the authority, and a host that overrides it can cook the
	// hardware). Entirely best-effort: cb() runs whatever happens.
	// pdn_throttle(cb): the APNs the modem holds back after network rejections
	// (qmi_backend.get_pdn_throttle), for the daemon when a dial comes back
	// throttled; null without a config WDS client or on error
	self.pdn_throttle = function(cb) {
		if (!self.wds_cfg)
			return cb(null);

		qmi_backend.get_pdn_throttle(self.wds_cfg, cb);
	};

	// profiles_read(cb): qmi_backend.read_profiles on the config WDS client;
	// cb({ error: 'not_ready' }) before the client exists
	self.profiles_read = function(cb) {
		if (!self.wds_cfg)
			return cb({ error: 'not_ready' });

		qmi_backend.read_profiles(self.wds_cfg, cb);
	};

	// sweep_own_profiles(keep): remove the profiles wwand created for an
	// interface on mux 2+ (`wwand:<name>`) that no longer dials one, and
	// duplicates of a mark (qmi_backend.sweep_own_profiles). `keep` holds the
	// interfaces that do, on any modem (daemon.uc builds it). Once per init
	// (`_gen`): the table does not change between registrations.
	self.sweep_own_profiles = function(keep) {
		if (!self.wds_cfg || self._swept_gen === self._gen)
			return;

		self._swept_gen = self._gen;
		qmi_backend.sweep_own_profiles(self.wds_cfg, keep, log, () => null);
	};

	self._install_thermal = function(cb) {
		cb = cb ?? (() => null);

		if (!self.has_service(tmdmod.default.service))
			return cb();

		// NOT on the critical path. A modem has ~30 mitigation devices (28 on
		// the RG650E) and the walk below is one request pair each; at the
		// default 10 s timeout a modem that goes quiet part-way would hold
		// bring-up for over nine minutes. Nothing about the connection depends
		// on knowing the thermal state, so init continues immediately and the
		// walk fills `self.thermal` in the background.
		cb();

		// Generation guard: teardown bumps `_gen`, so a callback that arrives
		// after a teardown — or after a retry has rebuilt this modem — finds a
		// stale generation and stops instead of dereferencing a nulled
		// `self.thermal` or issuing requests on a dead client.
		let gen = self._gen;
		let alive = () => (self._gen == gen && self.tmd != null && self.thermal != null);

		self.alloc(tmdmod.default, (err, tmd) => {
			if (err || !tmd)
				return;

			if (self._gen != gen)
				return self.release(tmd);   // torn down while allocating

			self.tmd = tmd;

			tmd.on('MITIGATION_LEVEL_REPORT_IND', (data) => {
				let id = data?.device?.dev_id;
				let lvl = data?.level;

				if (id == null || lvl == null || !alive())
					return;

				for (let d in (self.thermal?.devices ?? []))
					if (d.id == id) {
						if (d.level == lvl)
							return;   // re-report of a level we already hold

						d.level = lvl;
					}

				let was = self.thermal?.mitigated;

				self._refresh_thermal();

				// Per-device changes go to debug. A modem has ~30 mitigation
				// devices (28 on the RG650E), several of them 0..255 fine-grained
				// backoff counters, and logging every step of those at notice
				// would drown the log the moment the box gets warm.
				log('debug', sprintf('thermal: %s level %d', id, lvl));

				// What is worth saying out loud is the TRANSITION: this modem
				// started, or stopped, holding itself back at all.
				// only an RF-class transition is worth a line; an environmental
				// device crossing zero is not news
				if (!!was != !!self.thermal.mitigated && tmdmod.is_rf_device(id))
					log(self.thermal.mitigated ? 'warn' : 'notice',
						self.thermal.mitigated
							? sprintf('thermal mitigation active: %s at level %d — the modem is throttling itself',
								tmdmod.device_label(id), lvl)
							: 'thermal mitigation cleared');
			});

			tmd.request('GET_MITIGATION_DEVICE_LIST', {}, (le, ld) => {
				// Teardown destroys this client, which reports `cancelled` to
				// this callback SYNCHRONOUSLY — and by then CTL is gone too, so
				// a release() from here could never complete. Check first.
				if (self._gen != gen || self.tmd == null)
					return;

				let list = le ? [] : (ld?.devices ?? []);

				if (!length(list)) {
					// the service exists but names no devices — nothing to
					// watch. Release rather than drop: the CID is allocated on
					// the modem until we hand it back.
					//
					// And do NOT call cb(): init was already continued at the
					// top of this function. Calling it here advanced the state
					// machine a SECOND time, on an empty list or a list timeout
					// alike — the hazard of moving work off the critical path
					// while leaving its continuation behind.
					let dead = self.tmd;
					self.tmd = null;
					return self.release(dead);
				}

				self.thermal = {
					devices: map(list, (d) => ({
						id: d.dev_id, label: tmdmod.device_label(d.dev_id),
						max: d.max_level, level: null,
					})),
					mitigated: false,
				};

				log('info', sprintf('thermal mitigation devices: %s',
					join(', ', map(self.thermal.devices,
						(d) => sprintf('%s (0..%d)', d.id, d.max)))));

				// initial level per device, then subscribe. Sequential rather
				// than parallel: these are cheap and a modem that dislikes one
				// of them should not lose the rest.
				//
				// Bounded as a whole, not just per request: a modem that stops
				// answering half-way would otherwise spend one timeout per
				// remaining device. The first timeout ends the walk — whatever
				// was already read stays, and the subscriptions already placed
				// keep working.
				let i = 0, step;

				step = () => {
					if (!alive())
						return;   // torn down mid-walk

					if (i >= length(self.thermal.devices))
						return self._refresh_thermal();

					let d = self.thermal.devices[i++];

					tmd.request('GET_MITIGATION_LEVEL',
						{ device: { dev_id: d.id } }, (ge, gd) => {
							if (!alive())
								return;

							if (ge?.error == 'timeout') {
								log('debug', 'thermal: modem stopped answering, ending the device walk');
								return self._refresh_thermal();
							}

							if (!ge && gd?.current != null)
								d.level = gd.current;

							tmd.request('REGISTER_NOTIFICATION',
								{ device: { dev_id: d.id } },
								(re) => step(), { no_recovery: true });
						}, { no_recovery: true });
				};

				step();
			}, { no_recovery: true });
		});
	};

	// roll the per-device levels up into the one fact the rest of the system
	// cares about: is this modem currently holding itself back at all?
	self._refresh_thermal = function() {
		if (!self.thermal || !length(self.thermal.devices ?? []))
			return;

		let worst = 0;

		// Only RF-class devices set the headline. An environmental one — the
		// modem noting that it is cold, or a battery/charge limit — uses the
		// same interface but costs no throughput, and HW-observed on the NR7101
		// `cpr_cold` sits at level 1 permanently on a healthy modem.
		for (let d in self.thermal.devices)
			if ((d.level ?? 0) > worst && tmdmod.is_rf_device(d.id))
				worst = d.level;

		self.thermal.mitigated = worst > 0;
		self.thermal.level = worst;

		// What status() reports: the roll-up plus ONLY the devices actually
		// holding back. The full list is init-log material — a status page that
		// polls does not want thirty rows of "level 0" on every request, and the
		// interesting case is always the short list.
		// ...but `active` lists EVERYTHING holding back, each saying which class
		// it is in. The environmental ones are still worth seeing — "this modem
		// is cold" explains a slow start on a winter rooftop — they just must
		// not raise an alarm.
		self.thermal.active = map(
			filter(self.thermal.devices, (d) => (d.level ?? 0) > 0),
			(d) => ({ ...d, rf: tmdmod.is_rf_device(d.id) }));
	};

	self._install_nas_handlers = function() {
		self.nas.on('SERVING_SYSTEM_IND', (data) => self._update_serving(data));
		self.nas.on('SIGNAL_INFO_IND', (data) => {
			// same TLV layout as GET_SIGNAL_INFO (schema/nas.uc:764-767), so it
			// carries the same raw WCDMA Ec/Io and needs the same conversion —
			// an indication landing between refreshes would otherwise flip the
			// unit back under a consumer that just read the polled value
			// same precedence as the poll path: a latched rssi/rsrq in the
			// indication is no fresher than one in the response. The stash is
			// age-capped, dropped on any serving-system indication and on
			// teardown, so an indication arriving after the cell changed or
			// after the modem stopped measuring gets the plain TLV back.
			self.signal = modem_common.overlay_serving_signal(
				modem_common.normalise_qmi_signal(data), self._serving_meas);
		});
		// Network Time / NITZ (operator-pushed UTC clock): store for status and
		// hand epoch+tz to the daemon's clock policy (modem_common.nitz_apply).
		// tz offset is signed 15-min units.
		self.nas.on('NETWORK_TIME_IND', (data) => {
			let epoch = modem_common.nitz_epoch(data?.universal_time);
			if (epoch == null)
				return;
			let tz_min = (data.timezone_offset != null) ? data.timezone_offset * 15 : null;
			self.network_time = { epoch: epoch, tz_offset_min: tz_min, dst: data.dst_adjustment };
			log('info', sprintf('network time (NITZ): %d utc, tz %s',
				epoch, tz_min != null ? sprintf('%+d min', tz_min) : '?'));
			modem_common.nitz_apply(self, deps, epoch, tz_min);
		});
		// NAS event report — live RF band changes (band-steer / CA reshuffle)
		// pushed instead of waiting for the next cell poll. Stored on self.rf_bands.
		self.nas.on('EVENT_REPORT_IND', (data) => {
			if (data?.rf_band_info == null)
				return;
			let bands = map(data.rf_band_info, (b) => b.band);
			let key = join(',', bands);
			if (key != self._rf_band_key) {
				self._rf_band_key = key;
				// decode the QmiNasActiveBand values ("LTE B20" instead of 145)
				let names = join(', ', map(bands, nasmod.active_band_name));
				// debug, like the data-system change (telemetry_qmi.uc): a modem
				// reselecting between its carriers reports one every minute or
				// so, which is the radio working, and nothing to act on — the
				// current band is in status and the telemetry line anyway
				// (ddimension/wwand#68)
				log('debug', sprintf('rf band change: %s', length(names) ? names : 'none'));
			}
			self.rf_bands = map(data.rf_band_info, (b) =>
				({ ...b, name: nasmod.active_band_name(b.band) }));
		});
		self.nas.on('NETWORK_REJECT_IND', (data) => self._on_network_reject(data));

		// one function per name: a closure made in a loop body would see the
		// loop variable's LAST value in every handler
		let on_ca = (name) => self.nas.on(name, (data) => self._ca_changed(name, data));

		map([ 'LTE_CPHY_CA_IND', 'LTE_CPHY_CA_AGG_DL_BW_IND', 'LTE_CPHY_CA_AGGREGATED_IND',
		      'NR5G_CA_SIG_INFO_IND', 'NR5G_SERVING_CELL_FREQ_INFO_IND',
		      'NR5G_RRC_BWP_INFO_IND' ], on_ca);
	};

	// A registration the network refused, as it happens. The cause goes to
	// reg_detail at once while the modem is not registered — the system info
	// read leaves it empty on many modems, and AT+CEER is not asked before
	// the registration probe — and stays in last_reject for that probe
	// (regdetail.uc). A modem retries a refused attach several times and
	// reports each one: the first is a notice, the repeats are debug.
	self._on_network_reject = function(data) {
		let r = qmi_backend.network_reject(data);

		if (!r)
			return;

		let line = qmi_backend.reject_line(r);
		let n = (self.last_reject?.line == line) ? self.last_reject.count + 1 : 1;

		self.last_reject = { ...r, line: line, count: n, at: time() };
		log(n == 1 ? 'notice' : 'debug', sprintf('network reject: %s%s', line,
			n > 1 ? sprintf(' (%d times)', n) : ''));

		// a reject of one domain on a modem that is registered (the CS half
		// of a combined attach) is logged, and is not why it is "not
		// registered"
		if (self.reg?.registration == nasmod.REG_REGISTERED)
			return;

		let d = qmi_backend.with_reject(self.reg_detail, r);

		d.reject_text = nasmod.REJECT_CAUSE[sprintf('%d', r.reject_cause)] ??
			sprintf('reject cause %d', r.reject_cause);
		delete d.stale;
		self.reg_detail = d;
	};

	// A carrier-aggregation indication is a TRIGGER, not a source: the carrier
	// list is read again through the ladder the telemetry tick uses
	// (_fetch_ca_info), so the status page follows an SCell coming or going
	// within a second instead of at the next slow tick. The settle time folds
	// the burst a reconfiguration sends (one indication per SCell) into one
	// read.
	self._ca_changed = function(name, data) {
		log('debug', sprintf('carrier aggregation changed (%s%s)', name,
			data?.aggregated_dl_bw != null
				? sprintf(', aggregated DL bandwidth %d', data.aggregated_dl_bw) : ''));

		if (self.state != 'READY' || !self.cells || tm.ca_ind)
			return;

		tm.ca_ind = timer_once(1000, () => {
			tm.ca_ind = null;

			if (self.state == 'READY' && self.nas && self.cells)
				self._fetch_ca_info(() => null);
		});
	};

	// The indications beyond the three the bring-up needs, each in a request
	// of its own and best effort: a firmware answers MissingArgument when it
	// knows none of the TLVs in a request (schema/nas.uc REGISTER_INDICATIONS),
	// and that must cost neither the others nor the registration.
	self._arm_nas_indications = function() {
		if (!self.nas || self._nas_ind_armed)
			return;

		self._nas_ind_armed = true;

		let arm = (what, args) => self.nas.request('REGISTER_INDICATIONS', args, (e) => {
			if (e && e.error != 'cancelled')
				log('debug', sprintf('%s indications not available: %J', what, e));
		}, { no_recovery: true });

		arm('network reject', { network_reject: { enable: 1, suppress_system_info: 0 } });
		arm('LTE carrier aggregation', { lte_cphy_ca: 1 });
		arm('LTE aggregated carrier', { lte_cphy_ca_aggregated: 1 });
		arm('NR carrier aggregation', { nr5g_ca_sig_info: 1 });
		arm('NR cell frequency', { nr5g_cell_freq_info: 1 });
		arm('NR bandwidth part', { nr5g_bwp_info: 1 });
	};

	// The modem-wide WDS indications, on the configuration client. Only the
	// attach parameters have been seen on the wire (schema/wds.uc); the other
	// three are logged and shown, and nothing acts on them.
	self._install_wds_handlers = function() {
		let wds = self.wds_cfg;

		let set_attach = (a) => {
			let was = self.attach_info;

			// the failure belongs to the attempt it ended: kept across the
			// "detached" that follows it, dropped by the next attach
			if (a.state_text != 'attached' && was?.failure)
				a.failure = was.failure;

			self.attach_info = a;

			if (a.state_text == was?.state_text && a.apn == was?.apn && a.pdp_type == was?.pdp_type)
				return;

			log('info', a.state_text == 'attached'
				? sprintf('LTE attach: APN %s, %s', a.apn ?? '(none)', a.pdp_type ?? '?')
				: 'LTE detached');
		};

		wds.on('LTE_ATTACH_PARAMS_IND', (data) => {
			self._attach_pushed = true;
			set_attach(qmi_backend.lte_attach(data));
		});

		wds.on('LTE_ATTACH_FAILURE_INFO_IND', (data) => {
			let f = qmi_backend.attach_failure(data);

			if (!f)
				return;

			log('notice', sprintf('LTE attach failed: %s%s', f.text ?? sprintf('type %d cause %d', f.type, f.code),
				f.plmn ? sprintf(' (%s)', f.plmn) : ''));
			self.attach_info = { ...(self.attach_info ?? { source: 'qmi' }), failure: { ...f, at: time() } };
		});

		wds.on('RAB_REJECT_IND', (data) => {
			log('notice', sprintf('service request refused: %s',
				qmi_backend.rab_reject_text(data?.cause)));
		});

		wds.on('IPV6_PREFIX_UPDATE_IND', (data) => {
			if (!data?.prefix)
				return;

			log('info', sprintf('IPv6 prefix update: %s/%d %s %s', data.prefix.addr, data.prefix.plen,
				data.type == 2 ? 'multihoming' : 'candidate',
				[ '?', 'added', 'promoted', 'removed' ][data.status] ?? '?'));
		});

		self._read_lte_attach = () => wds.request('GET_LTE_ATTACH_PARAMS', {}, (e, d) => {
			// An indication THIS incarnation received is the newer word.
			// What attach_info holds is no measure of that: it outlives a
			// teardown, and a modem that came back attached to another APN
			// sends no indication to say so.
			if (!e && !self._attach_pushed)
				set_attach(qmi_backend.lte_attach(d));
		}, { no_recovery: true });
	};

	// Best effort and unverifiable by its answer: a firmware returns success
	// for a registration TLV it does not know (schema/wds.uc
	// INDICATION_REGISTER). The read that follows fills attach_info for an
	// attach that happened before anyone listened.
	self._arm_wds_indications = function() {
		if (!self.wds_cfg || self._wds_ind_armed)
			return;

		self._wds_ind_armed = true;
		self.wds_cfg.request('INDICATION_REGISTER', {
			lte_attach_params: 1, rab_reject: 1, lte_attach_failure: 1, ipv6_prefix_update: 1,
		}, (e) => {
			if (e && e.error != 'cancelled')
				log('debug', sprintf('wds indication register failed: %J', e));
		}, { no_recovery: true });
	};

	// enable the NAS event report (RF band + reject reason). Separate from
	// REGISTER_INDICATIONS; best-effort — some modems reject it.
	self._arm_nas_event_report = function() {
		if (!self.nas || self._nas_evt_armed)
			return;
		self._nas_evt_armed = true;
		self.nas.request('SET_EVENT_REPORT', { rf_band_info: 1, reject_reason: 1 }, (e) => {
			if (e)
				log('debug', 'nas set-event-report failed (rf-band push unavailable)');
		}, { no_recovery: true });
	};

	// registration-detail collector (regdetail.uc); kept as a method for
	// daemon/status callers.
	// Backend operation `set_opmode` (docs/backend-interface.md): online /
	// low_power / offline / reset. Documented as part of the contract and never
	// actually exposed as a modem method — the recovery ladder reached past it
	// straight to qmi_backend. `option lowpower` is the first caller that has to
	// be protocol-neutral, so here it is.
	self.set_opmode = function(mode, cb) {
		cb = cb ?? (() => null);

		if (!self.dms)
			return cb({ error: 'unsupported', detail: 'no dms client' });

		let was_parked = self.lowpower_parked;

		opmode_ours(mode, (err) => {
			// remember that WE parked it: the registration that follows is a
			// consequence, and the supervisor above must not treat it as a fault
			if (!err)
				self.lowpower_parked = (mode == 'low_power');

			// Woken from a park, the modem registers again while it stays
			// READY — no REGISTERING -> READY step, so no `registered` event,
			// and the daemon never re-arms the interfaces it gave up while the
			// radio was off. The next registration reports it (_update_serving).
			if (!err && was_parked && mode == 'online')
				self._wake_pending = true;

			// The first set-online of a radio held at init: the init skipped
			// its FCC check with the radio (modem_init_qmi.uc step_opmode), and
			// an RF-locked laptop SKU accepts set-online and stays in low
			// power until it is authenticated — woken without it, it never
			// registers. Answered once the check is done.
			if (!err && mode == 'online' && self._fcc_due && self.dms) {
				self._fcc_due = false;
				return chain.fcc_verify(() => cb(null));
			}

			cb(err ?? null);
		});
	};

	self.collect_regdetail = function(cb) {
		regdetail.collect(self, log, cb);
	};

	self._update_serving = function(data) {
		let ss = data.serving_system;

		if (!ss)
			return;

		// A cell measurement is about the cell it was measured on, and THIS
		// indication is the event that says something about the serving cell
		// changed — deregistration, but also a plain reselection that never
		// leaves the registered state. Neither carries a PCI we could compare,
		// so the stash the signal overlay reads is dropped unconditionally and
		// the next cell poll re-takes it (immediately on the fast loop). The
		// only thing given up is overlaying a signal indication that arrives in
		// between, which is the conservative direction.
		self._serving_meas = null;

		if (data.current_plmn?.description != null)
			data.current_plmn.description = decode_operator_name(data.current_plmn.description);

		// an incremental SERVING_SYSTEM_IND (e.g. on cell reselection) may omit the
		// OPTIONAL Current-PLMN / roaming TLVs — carry the last-known values forward
		// instead of wiping them, so operator name + roaming don't blink out.
		let prev = self.reg ?? {};

		// carry the MNC's WIDTH with the PLMN. It arrives as a bare integer, so
		// 310/030 and 310/30 — different operators — are the same number here,
		// and the operator line rendered whichever a fixed %02d produced. The
		// modem says which in its own TLV (libqmi 1.38: (Get) Serving System,
		// 0x27 in the response and 0x29 in the indication).
		let plmn = data.current_plmn ?? prev.plmn;
		let pcs = data.mnc_pcs_digit;

		if (plmn && pcs && pcs.mcc == plmn.mcc && pcs.mnc == plmn.mnc)
			plmn = { ...plmn, mnc_digits: pcs.includes_pcs_digit ? 3 : 2 };
		else if (plmn && prev.plmn?.mnc_digits != null &&
		         prev.plmn.mcc == plmn.mcc && prev.plmn.mnc == plmn.mnc)
			// THE TLV IS OPTIONAL, AND AN UPDATE THAT OMITS IT IS NOT A
			// RETRACTION. Serving-system indications repeat the same PLMN
			// constantly; taking the new object wholesale dropped a width the
			// GET had already established, and the operator line flipped back
			// to 310/30 on the next indication. Same PLMN, no new claim: keep
			// what we knew.
			plmn = { ...plmn, mnc_digits: prev.plmn.mnc_digits };

		self.reg = {
			registration: ss.registration,
			radio_ifs: ss.radio_ifs,
			roaming: (data.roaming != null) ? (data.roaming == 0) : prev.roaming,
			plmn: plmn,
		};

		emit('serving_system', self.reg);

		// serving-system update while connected: the network may have re-issued IP
		// config (prefix/DNS/MTU). Nudge contexts to re-check in place (they diff +
		// rate-limit; no-op if unchanged).
		if (ss.registration == nasmod.REG_REGISTERED && self.state == 'READY')
			notify_contexts('serving_change');

		if (ss.registration == nasmod.REG_REGISTERED && self.state == 'READY' && self._wake_pending) {
			self._wake_pending = false;
			log('notice', 'registered again after the radio was parked');
			emit('registered', self.reg);
		}

		if (ss.registration == nasmod.REG_REGISTERED) {
			self._reg_released = false;
			self.last_reject = null;

			if (self.state == 'REGISTERING') {
				if (tm.reg) {
					tm.reg.cancel();
					tm.reg = null;
				}

				self.counters.attempts = 0;
				self.reg_detail = null;   // registered: clear any stale reject info
				self._read_lte_attach?.();
				// woken from a park at init (a plugin's hold): this READY
				// entry emits `registered` itself — the parked-while-READY
				// re-emit below must not add a second one later
				self._wake_pending = false;
				log('notice', sprintf('registered: plmn %J, roaming %J, radio [%s]',
					self.reg.plmn ? sprintf('%d/%02d (%s)', self.reg.plmn.mcc, self.reg.plmn.mnc,
						trim(self.reg.plmn.description ?? '')) : null,
					self.reg.roaming, join(' ', self.reg.radio_ifs ?? [])));
				enter_ready(() => {
					self._start_telemetry();
				});
			}
		}
		else if (self.state == 'READY') {
			// PARKED: we asked for low power ourselves, so losing registration
			// is the expected consequence, not a fault. Re-entering the
			// registration chain here would fight the parking, fail, and walk
			// the recovery ladder into an op-mode cycle and a power-cycle — for
			// a modem doing exactly what it was told.
			if (self.lowpower_parked || self.detached) {
				// ONCE per loss: a modem that is detached but keeps camping
				// reports its serving system every few seconds, and each
				// report re-logged this and re-suspended the contexts
				// (HW-observed on the RG650E, 2026-10-10)
				if (self._reg_released)
					return;

				self._reg_released = true;
				log('info', self.detached ? 'registration released (detached by the operator)'
				                          : 'registration released (radio parked)');
				emit('deregistered', self.reg);
				notify_contexts('suspend', self.reg);
				return;
			}

			log('warn', sprintf('registration lost (%d)', ss.registration));
			emit('deregistered', self.reg);
			notify_contexts('suspend', self.reg);
			chain.register();
		}
	};

	// telemetry subsystem (fast watch loop, CA, data-mode, slow log tick) —
	// telemetry_qmi.uc attaches watch/_start_telemetry/… methods
	let telem = telemetry_qmi.install(self, { log: log, emit: emit });

	// --- lifecycle ---------------------------------------------------------

	self.start = function() {
		if (self.hub)
			return;

		// A QRTR modem (a Qualcomm SDX on PCIe/MHI: its QMI lives on the QRTR bus
		// via qcom_mhi_qrtr, there is no cdc-wdm QMUX device) uses the QMI-over-QRTR
		// hub instead of a cdc-wdm transport. The whole QMI stack above the hub is
		// identical either way; only the wire underneath differs. Selected by the
		// sentinel control device "qrtr" (the data netdev is the interface's own
		// `device`, e.g. the mhi_net IP_HW0 link, exactly as for a cdc-wdm modem).
		if (self.device == 'qrtr') {
			self.hub = qmi_over_qrtr.create({
				log: log,
				node: self.config?.qrtr_node,
				on_gone: () => self._device_gone(),
			});
		}
		else {
			self.hub = transport_open(self.device, {
				on_gone: () => self._device_gone(),
				on_unhandled: (hub, dec) => {
					if (dec.msg_id != null)
						log('debug', sprintf('unhandled message svc %d cid %d msg 0x%04x %s',
							dec.service, dec.cid, dec.msg_id, dec.kind));
				},
			});
		}

		if (!self.hub)
			return fail('open', { error: 'open', device: self.device });

		self.ctl = client_mod.create(self.hub, ctlmod.default, 0, client_hooks);

		let begin = chain.begin;

		// old 'delay' option: wait before touching the modem. Its own slot:
		// tm.settle belongs to the init chain's settle waits (see "each wait
		// owns its own timer" above), and the teardown cancel pass covers
		// every slot in `tm`, this one included.
		if (+(self.config.delay ?? 0) > 0)
			tm.delay = timer_once(+self.config.delay * 1000, begin);
		else
			begin();
	};

	self.teardown = function() {
		// A DEPTH COUNTER, not a flag. settle_retire() below pays continuations
		// synchronously, and one of them is the recovery ladder's done() — which
		// on the make_fail path calls teardown() AGAIN and then arms
		// `uloop.timer(backoff, () => self.start())`. Armed from inside an outer
		// teardown that has already walked its cancel pass, that retry survives
		// and restarts a modem the operator just stopped. A boolean would be
		// cleared by the nested call; the depth is what tells "make_fail tore
		// down on its own" apart from "make_fail ran INSIDE a teardown".
		// make_fail reads it before arming (modem_common.uc).
		self._teardown_depth = (self._teardown_depth ?? 0) + 1;

		// the modem object outlives a teardown/reopen, so a serving-cell
		// measurement from the session just ended must not reach a signal
		// indication on the new client
		self._serving_meas = null;

		// EVERYTHING BELOW IS GUARDED, because the decrement at the end is the
		// only thing that re-enables retries and ucode has no `finally`. The
		// per-callback guards further down keep one caller's throw from
		// stranding the next; they do NOT balance this counter, because the
		// work between them can throw too — a waiter table holding a scalar
		// (so `w.timer?.cancel()` reads a property off it), a cancel() that
		// throws, hub.close() on a half-open transport. Any of those used to
		// unwind past the decrement and leave the guard raised for the life of
		// the object, which disables every future retry — a far worse failure
		// than the one that caused it.
		try {

		for (let t in values(tm))
			if (t)
				t.cancel();

		tm.retry = tm.reg = tm.settle = tm.delay = tm.at_drain = tm.probe = tm.init_reset = tm.reset_watch = tm.ca_ind = null;

		// a settle wait cancelled just above never runs its body, so the
		// continuation it owed is paid here instead — otherwise a ubus reattach
		// waits for an answer that can no longer come (see settle_after).
		//
		// GUARDED, because this is the one place teardown runs code it does not
		// own: a continuation is a caller's callback. If one throws, the
		// decrement below would never run and _teardown_depth would stay raised
		// for the life of the object — which disables every future retry, a
		// worse failure than the one this pays off. The guard sits INSIDE the walk (settle_retire), so a
		// thrower does not strand the continuations queued behind it either.
		settle_retire();

		telem.stop();

		// Anything still in flight belongs to the incarnation we are ending.
		// Bump FIRST, so a callback that fires during the teardown below already
		// sees a stale generation.
		//
		// This sat one line BELOW close_at() while saying the same thing, which
		// was only true of the client destroys. atcmd.close() happens to drop
		// pending callbacks silently (atcmd.uc:1195-1202 — it clears `current`
		// and the queue without calling anything), so nothing exploited the gap;
		// but that is a property of the AT engine, not a guarantee this function
		// should lean on.
		self._gen++;

		modem_common.close_at(self);

		// RELEASE the service clients on the modem (CTL RELEASE_CID) while the
		// transport is still up, rather than only dropping them here. A
		// destroyed-but-not-released client stays in the MODEM's client table
		// until its stack resets, and on a stack with a tiny table (the E182E
		// class) a few failed attempts exhaust it. self.release() destroys the
		// client locally as well, so this replaces the bare destroy rather than
		// adding to it. Fire-and-forget: the release frame is written
		// synchronously, and destroying ctl just below cancels the answers we do
		// not need. ctl goes LAST, and is only destroyed — it is the implicit
		// client (cid 0) and it is what carries RELEASE_CID for all the others.
		// A PLUGIN'S CLIENT MAY OWE THE MODEM A GOODBYE before its CID goes:
		// `before_release` (the extra_client contract) is written first, so it
		// reaches the modem ahead of the RELEASE_CID below. RELEASE_CID only
		// drops the client — a session the client opened (a QMI LOC position
		// session reports every second) outlives it, and on an EG25-G the QMI
		// side stopped answering three times in one afternoon right after such
		// teardowns (EG25GGBR07A08M2G, 2026-10-01: CTL SYNC and
		// GET_VERSION_INFO time out, AT answers).
		if (self.hub && !self.hub.closed)
			modem_common.before_release(self.extra_clients ?? [], log);

		for (let c in [ self.dms, self.nas, self.uim, self.wda, self.wds_cfg,
		               self.dsd, self.tmd, self.cat, self.wms, self.pdc, self.voice,
		               ...(self.extra_clients ?? []) ]) {
			if (!c)
				continue;

			if (self.hub && !self.hub.closed)
				self.release(c, (e) => { if (e) log('debug', 'release failed'); });
			else
				c.destroy();
		}

		self.ctl?.destroy();

		self.ctl = self.dms = self.nas = self.uim = self.wda = self.wds_cfg = null;

		// The releases above are still in flight and destroying CTL cancels
		// their answers, so their cid_held(…, false) never runs. The CIDs die
		// with this QMI session anyway; kept, a rebuilt modem would report
		// them beside its new ones.
		self.qmi_clients = {};

		self.dsd = self.tmd = self.cat = self.wms = self.pdc = self.voice = null;
		self.extra_clients = [];

		// fail any PDC operation still waiting on an indication that will now
		// never come, and clear the table so a rebuild can install again
		for (let key, w in (self._pdc_waits ?? {})) {
			w.timer?.cancel();

			try {
				w.cb({ error: 'cancelled', detail: 'modem torn down' }, null);
			} catch (e) {
				log('err', sprintf('teardown: a pdc waiter threw: %s', e));
			}
		}

		self._pdc_waits = null;
		// the readings belong to the client that is going away; keeping them
		// would show a stale mitigation level for a modem we no longer talk to
		self.thermal = null;

		// The UIM handlers are installed ON THE CLIENT, so a new client needs
		// them installed again. This flag is what says "already done", and
		// leaving it set meant a modem that tore down and retried came back with
		// NONE of the card diagnostics, the refresh handling or the long-APDU
		// reassembly attached — silently, because everything still worked except
		// the things that only fire when something goes wrong.
		self._uim_refresh_armed = false;
		self._refresh_disarm?.();
		self._refresh_disarm = null;

		// card-side diagnostics belong to the card we were talking to. A
		// transient busy left set would otherwise survive the reconnect and
		// keep claiming the reads are failing long after they stopped.
		self.sim_busy = false;
		self.sim_note = null;
		self.sim_note_for = null;
		self.active_slot = null;

		// The same class of bug, and older than the UIM work: both of these
		// guard an install ON A CLIENT that teardown destroys. Leaving them set
		// meant a modem that tore down and retried never re-sent the NAS event
		// report (so RF-band and reject-reason pushes stopped for good) and
		// never re-registered the DSD indication (so the data-system mode fell
		// back to polling) — for the whole remaining life of the daemon, with
		// nothing in the log to say so.
		self._nas_evt_armed = false;
		self._nas_ind_armed = false;
		self._wds_ind_armed = false;
		self._attach_pushed = false;
		self._ca_busy = self._ca_again = false;
		self._dsd_ind_armed = false;
		self.last_reject = null;
		// ...and WMS, which is worse than the other two: it is allocated lazily
		// on the first SMS op and cached. Left set, a retry handed every later
		// SMS the OLD client — bound to a hub that is closed — and never
		// allocated a replacement, so SMS stayed broken with no way back.
		self._wms_tried = false;
		self._voice_tried = false;

		// callers waiting on a Voice allocation this teardown cuts off: told,
		// not left hanging — the allocation's own answer is dropped (_gen)
		let vw = self._voice_waiting;
		let vwait = vw?.cbs ?? [];

		self._voice_waiting = null;

		if (vw)
			vw.cbs = [];

		for (let w in vwait)
			w(null, { error: 'reinitialised' });

		// Fail any long-APDU reassembly still waiting instead of leaving its
		// caller on a 30 s timer for a client that no longer exists. Clearing
		// the map is also what lets install_apdu_reassembly() run again.
		for (let key, w in (self._apdu_long ?? {})) {
			w.timer?.cancel();

			try {
				w.cb({ error: 'cancelled', detail: 'modem torn down' }, null);
			} catch (e) {
				log('err', sprintf('teardown: an apdu waiter threw: %s', e));
			}
		}

		self._apdu_long = null;

		if (self.hub) {
			self.hub.close();
			self.hub = null;
		}

		} catch (e) {
			log('err', sprintf('teardown: %s', e));
		}

		// LAST, and deliberately so. Everything above this line still runs
		// callers' callbacks — the settle continuations, the PDC waiters, the
		// long-APDU reassembly — and each of those can reach the shared failure
		// ladder. The decrement used to sit up beside the client teardown, so
		// those callbacks saw depth 0 and make_fail was free to arm a retry, or
		// re-enter teardown, while this one was still walking its waiter tables.
		// It has to be raised for the whole of the teardown it guards, and it
		// has to come back down before the function returns — a depth left
		// raised disables every future retry for the life of the object.
		self._teardown_depth--;
	};

	// stop() + _device_gone() installed by modem_common.scaffolding

	return self;
};
