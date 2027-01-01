// wwand tests — MBIM modem rich-telemetry integration (Phase C).
//
// Drives modem_mbim to READY over the MBIM mock hub, then asserts the rich
// telemetry the daemon surfaces — self.signal / self.cells / self.dsd_status /
// self.reg_detail — is populated in the SAME QMI-shaped structures modem.uc
// produces, sourced via the NATIVE MBIM backend (mbim_backend.uc). The mock
// answers the native CIDs (SIGNAL_STATE_V2 in Basic Connect, BASE_STATIONS_INFO
// in the MS Basic Connect Extensions service, both via __raw as in
// test_mbim_backend); the QMI-passthrough candidate loses cleanly because the
// mock knows no passthrough service, so 'mbim' wins every capability that has a
// native source. self.signal + self.cells come from the fast watch() loop,
// self.dsd_status + self.reg_detail from the slow telemetry tick.

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as uloop from 'uloop';
import * as fs from 'fs';
import * as struct from 'struct';
import * as mbim_mockhub from './lib/mbim_mockhub.uc';
import * as fakefx from './lib/fakefx.uc';
import * as modem_mbim from 'wwand/modem_mbim.uc';
import * as qmi_mockhub from './lib/mockhub.uc';
import * as client_mod from 'wwand/client.uc';
import * as ctlmod from 'wwand/codec/schema/ctl.uc';
import * as nasmod from 'wwand/codec/schema/nas.uc';
import * as dsdmod from 'wwand/codec/schema/dsd.uc';
import * as uimmod from 'wwand/codec/schema/uim.uc';
import * as wmsmod from 'wwand/codec/schema/wms.uc';
import * as bc from 'wwand/codec/mbim_schema/basic_connect.uc';
import * as ext from 'wwand/codec/mbim_schema/ms_basic_connect_ext.uc';
import * as quectel from 'wwand/codec/mbim_schema/quectel.uc';
import * as fibocom from 'wwand/codec/mbim_schema/fibocom.uc';
import * as voice from 'wwand/codec/mbim_schema/ms_voice_ext.uc';
import * as mbimcodec from 'wwand/codec/mbim.uc';

uloop.init();

function p32(v) { return chr(v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff); }

function u16le(s) {
	let o = '';
	for (let i = 0; i < length(s); i++)
		o += chr(ord(s, i) & 0xff, 0);
	return o;
}
function pad4(s) {
	let n = length(s);
	while (n % 4) { s += "\x00"; n++; }
	return s;
}

// --- native InformationBuffer builders (mirror test_mbim_backend) ------------

// MBIMEx v2 Signal State: 5 u32 fixed + RsrpSnr ms-struct-array (offset,size)
function build_signal(rssi, entries) {
	let count = length(entries);
	let arr_off = 28;
	let fixed = p32(rssi) + p32(0) + p32(5000) + p32(0) + p32(0) +
		p32(arr_off) + p32(4 + count * 20);
	let data = p32(count);
	for (let e in entries)
		data += p32(e.rsrp) + p32(e.snr) + p32(0) + p32(0) + p32(e.system_type);
	return fixed + data;
}

function cell_struct(provider, scalars) {
	let fixed_len = 8 + length(scalars) * 4;
	let pstr = provider ? u16le(provider) : '';
	let poff = length(pstr) ? fixed_len : 0;
	let fixed = p32(poff) + p32(length(pstr));
	for (let s in scalars)
		fixed += p32(s);
	return pad4(fixed + pstr);
}

function nr_serving_struct(provider, nci, pci, nrarfcn, tac, rsrp, rsrq, sinr) {
	let fixed_len = 8 + 8 + 4 * 6 + 8;
	let pstr = u16le(provider);
	let fixed = p32(fixed_len) + p32(length(pstr)) +
		struct.pack('<Q', nci) +
		p32(pci) + p32(nrarfcn) + p32(tac) + p32(rsrp) + p32(rsrq) + p32(sinr) +
		struct.pack('<Q', 0);
	return pad4(fixed + pstr);
}

// Base Stations Info (v3): 96-byte fixed part + appended data regions
// THE v3 LAYOUT, because that is what this session negotiates: wwand asks for
// MBIMEx 3.0 at open (mbim_client.uc) and the mock agrees, so the device
// answers v3 — SystemSubType present, pointers four bytes along, NR arrays
// carried. A modem that REFUSES the handshake answers v1 and is covered in
// test_mbim_backend.
function build_base_stations() {
	let lte_serv = cell_struct('26201', [ 12345678, 1300, 42, 0x1234, -95, -10, 0 ]);
	let lte_neigh = cell_struct('', [ 0, 1300, 99, 0, -105, -14 ]);
	// coded indices, not dB: 66 -> -90 dBm, 32 -> -11 dB, 43 -> 20 dB (libmbim
	// 1.32.0, mbimcli-ms-basic-connect-extensions.c:1410-1412)
	let nr_serv = nr_serving_struct('26201', 0x0000000100000002, 7, 632448, 0x5678, 66, 32, 43);

	let base = 96;
	let lte_serv_off = base;
	let lte_neigh_off = lte_serv_off + length(lte_serv);
	let nr_serv_off = lte_neigh_off + 4 + length(lte_neigh);

	let ptrs = {};
	ptrs[32] = [ lte_serv_off, length(lte_serv) ];
	ptrs[64] = [ lte_neigh_off, 4 + length(lte_neigh) ];
	ptrs[80] = [ nr_serv_off, 4 + length(nr_serv) ];

	let fixed = '';
	for (let off = 0; off < base; off += 4) {
		if (off == 0)      fixed += p32(ext.DATA_CLASS_LTE | ext.DATA_CLASS_5G_SA);
		else if (off == 4) fixed += p32(0);
		else if (ptrs[off]) fixed += p32(ptrs[off][0]) + p32(ptrs[off][1]);
		else if (ptrs[off - 4]) continue;
		else fixed += p32(0);
	}

	let data = lte_serv + p32(1) + lte_neigh + p32(1) + nr_serv;
	return fixed + data;
}

// --- handlers ----------------------------------------------------------------

function handlers() {
	return {
		DEVICE_CAPS: {
			device_type: 1, cellular_class: 1, voice_class: 1, sim_class: 2,
			data_class: 0x3f, sms_caps: 0, control_caps: 0, max_sessions: 8,
			custom_data_class: '', device_id: '359072060000000',
			firmware_info: 'RG650EM4G', hardware_info: 'RG650E-EU',
		},
		SUBSCRIBER_READY_STATUS: {
			ready_state: bc.READY_STATE_INITIALIZED,
			subscriber_id: '262011234567890', sim_iccid: '89490200001022832490',
			ready_info: 0, telephone_numbers_count: 0,
		},
		// THE COMMON CASE for the two MBIMEx v3 diagnostics: a firmware that
		// serves v3 layouts and has not implemented these CIDs. Status 9 is
		// MBIM_STATUS_ERROR_NO_DEVICE_SUPPORT. They are queried with
		// `no_recovery`, so this must not count against the control channel —
		// asserted in its own scenario below.
		MODEM_CONFIGURATION: { __error: 9 },
		// the native operator scan (basic_connect cid 8) — a raw buffer,
		// because the response is a ref-struct-array the field codec cannot
		// build. Two providers, decoded by the schema's own decode().
		VISIBLE_PROVIDERS: { __raw: struct.pack('<I', 0) },
		WAKE_REASON: { __error: 9 },
		// the default modem boots with its radio already on, so init must not
		// write RADIO_STATE at all — the off case is its own scenario below
		RADIO_STATE: {
			hw_radio_state: bc.RADIO_STATE_ON, sw_radio_state: bc.RADIO_STATE_ON,
		},
		REGISTER_STATE: {
			nw_error: 0, register_state: bc.REGISTER_STATE_HOME, register_mode: 1,
			available_data_classes: ext.DATA_CLASS_LTE, current_cellular_class: 1,
			// a 2-digit MNC with a leading zero: 262/01, not 262/1
			provider_id: '26201', provider_name: 'Telekom.de',
			roaming_text: '', registration_flag: 0,
		},
		PACKET_SERVICE: {
			nw_error: 0, packet_service_state: bc.PACKET_SERVICE_STATE_ATTACHED,
			highest_available_data_class: ext.DATA_CLASS_LTE,
		},
		// native telemetry CIDs (SIGNAL_STATE_V2 shares CID 11 with v1 in bc;
		// BASE_STATIONS_INFO is CID 11 in the ext service — the mock routes by
		// (service, cid) so both coexist)
		SIGNAL_STATE_V2: { __raw: build_signal(20, [
			{ rsrp: 100, snr: 60, system_type: ext.DATA_CLASS_LTE },    // -57 dBm, 6.5 dB
			{ rsrp: 90,  snr: 80, system_type: ext.DATA_CLASS_5G_SA },  // -67 dBm, 16.5 dB
		]) },
		BASE_STATIONS_INFO: { __raw: build_base_stations() },
	};
}

// --- run ---------------------------------------------------------------------

let mock = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: handlers() });
let modem = null, finished = false, guard = null;

function finish() {
	if (finished)
		return;
	finished = true;
	if (guard) guard.cancel();
	modem.stop();
	uloop.timer(1, () => { uloop.end(); });
}

// captures sim_refresh emitted by the SUBSCRIBER_READY_STATUS handler
let ready_events = [];

// A modem whose SOFTWARE radio is off must be switched on during init, or it
// never registers — the case obsy reported on an EG18 (ddimension/wwand#3),
// where stopping wwand and running `umbim radio on` by hand was the only way
// to connect. The write must be conditional: the default modem in this suite
// boots with the radio on and is checked below to receive no RADIO_STATE set
// A FUNCTION ERROR on the MBIMEx version query is recoverable, and must be
// recovered from.
//
// `self.opened` in mbim_client is that CLIENT's belief, not the device's: a
// fresh client over a device a previous host session left in-session never
// sends CLOSE, and the function answers the version query with a function
// error. libmbim has a step for exactly that (an explicit CLOSE before OPEN
// when the device may still be in session, mbim-device.c:2051-2058, 1.32.0).
// Without it no version is agreed, the client falls back to the v1 layouts, and
// a modem serving v3 answers the v1 CONNECT with status 21 every single time —
// HW-reproduced on the GL-X3000/RM520N (2026-09-20), 30+ identical bring-up
// failures cleared only by restarting the daemon.
//
// A DECLINED handshake is a different thing and must NOT be retried: that is
// the modem answering, and asking again gets the same answer. Both halves are
// asserted.
function assert_version_function_error() {
	let mockv = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: handlers(),
	                                  mbimex_function_errors: 1 });
	let mv = null, mv_done = false;

	mv = modem_mbim.create({
		id: 'm_ver', device: '/dev/mock3',
		config: { apn: 'internet' },
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		datapath: { netdev: 'wwan0', fx: fakefx.create(), mux: 'auto' },
		deps: {
			transport_open: mockv.transport_open,
			log: () => null,
			on_event: (m, event) => {
				if (event != 'registered' || mv_done)
					return;

				mv_done = true;

				let vers = filter(mockv.calls, (c) => c.name == 'VERSION');

				eq(length(vers), 2, 'mbimex: a function error is retried exactly once');

				// AND THE CLOSE IS THE POINT. Reopening without closing leaves
				// the function in the session it is stuck in, so "two VERSION
				// queries and a good answer" is not enough to show the retry
				// does the thing that fixes it. The control frames, in order.
				eq(map(filter(mockv.calls, (c) => c.kind == 'control' || c.name == 'VERSION'),
					(c) => c.name),
					[ 'OPEN', 'VERSION', 'CLOSE', 'OPEN', 'VERSION' ],
					'mbimex: the retry CLOSES the channel before reopening it');

				eq(mockv.mbimex_agreed, 0x0300,
					'mbimex: ...and the second try agrees 3.0');
				eq(m.mbim?.mbimex_version, 0x0300,
					'mbimex: the client ends up on the v3 layouts, not v1');
				eq(m.state, 'READY', 'mbimex: init completes after the reopen');

				mv.stop();

				// AND A DECLINED HANDSHAKE IS NOT RETRIED. The device answered;
				// asking again would get the same answer, and the retry exists
				// for a function that could not answer at all.
				let mockd = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: handlers(),
				                                  mbimex_version: 0 });
				let md = null, md_done = false;

				md = modem_mbim.create({
					id: 'm_ver2', device: '/dev/mock4',
					config: { apn: 'internet' },
					timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
					at: { fx: { read: () => null, glob: () => [] } },
					datapath: { netdev: 'wwan0', fx: fakefx.create(), mux: 'auto' },
					deps: {
						transport_open: mockd.transport_open,
						log: () => null,
						on_event: (m2, ev2) => {
							if (ev2 != 'registered' || md_done)
								return;

							md_done = true;

							eq(length(filter(mockd.calls, (c) => c.name == 'VERSION')), 1,
								'mbimex: a declined handshake is asked once and accepted');
							eq(m2.mbim?.mbimex_version, 0,
								'mbimex: ...and the client reads the v1 layouts');

							md.stop();
						},
					},
				});

				md.start();
			},
		},
	});

	mv.start();
}

// A SERVICE THE MODEM DOES NOT LIST IS NOT ASKED. A Huawei ME906s lists
// neither MS Basic Connect Extensions nor the QMI passthrough, and IGNORES a
// command for either: the MBIMEx version query, the passthrough probe and the
// LTE attach configuration each sat until they timed out, ~50 s of every
// bring-up (LTE3301, 2026-11-17). mbim_client reads DEVICE_SERVICES after
// OPEN and refuses such a command at once; the raw ubus path still sends.
function assert_unlisted_services() {
	let mocku = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: handlers(),
		device_services: [ bc.SERVICE_UUID,
		                   '533fbeeb-14fe-4467-9f90-33a223e56c3f' ] });
	let mu = null, mu_done = false;

	mu = modem_mbim.create({
		id: 'm_svc', device: '/dev/mock5',
		config: { apn: 'internet' },
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		datapath: { netdev: 'wwan0', fx: fakefx.create(), mux: 'auto' },
		deps: {
			transport_open: mocku.transport_open,
			log: () => null,
			on_event: (m, event) => {
				if (event != 'registered' || mu_done)
					return;

				mu_done = true;

				eq(filter(mocku.calls, (c) => c.kind == 'control' || c.name in [ 'DEVICE_SERVICES', 'VERSION' ])[1]?.name,
					'DEVICE_SERVICES', 'services: DEVICE_SERVICES is asked right after OPEN');
				eq(length(filter(mocku.calls, (c) => c.name == 'VERSION')), 0,
					'services: no MBIMEx version query to a modem without the extensions');
				eq(length(filter(mocku.unknown_calls, (c) => c.uuid == 'd1a30bc2f97a6e43bf65c7e24fb0f0d3')), 0,
					'services: no QMI passthrough probe to a modem without it');
				eq([ m.mbim.offers(ext.SERVICE_UUID), m.mbim.offers('533FBEEB-14fe-4467-9f90-33a223e56c3f'),
				     m.mbim.offers('a289cc33-bcbb-8b4f-b6b0-133ec2aae6df') ], [ false, true, true ],
					'services: offers() answers from the list, case-blind');
				eq(m.state, 'READY', 'services: the bring-up completes without them');

				let before = length(filter(mocku.calls, (c) => c.name == 'LTE_ATTACH_CONFIG'));
				let sync = true, got = null;

				m.mbim.command(ext, 'LTE_ATTACH_CONFIG', 'query', {}, (e) => {
					got = { e: e, sync: sync };

					// and the raw ubus path still reaches the unlisted service
					m.mbim.command_raw(ext.SERVICE_UUID, 15, '', () => {
						eq(length(filter(mocku.calls, (c) => c.name == 'LTE_ATTACH_CONFIG')), before,
							'services: the refused command never reached the modem');
						eq([ got.e?.error, got.sync ], [ 'unsupported_service', false ],
							'services: refused with unsupported_service, on a later loop turn');
						ok(length(filter(mocku.calls, (c) => c.name == 'VERSION')) == 1,
							'services: any_service sends to an unlisted service anyway');
						mu.stop();
					}, { cmd_type: 0, any_service: true });
				});
				sync = false;
			},
		},
	});

	mu.start();
}

// WHAT THE MODEM IS TOLD TO TELL US (basic_connect cid 19), and the three
// indications that only earn their keep once it is.
//
// Without CID 19 a modem uses its own default event set. That set is not
// nothing — an RM520N-GL volunteers SIGNAL_STATE, REGISTER_STATE,
// PACKET_SERVICE, LTE_ATTACH_INFO and MODEM_CONFIGURATION at init (GL-X3000,
// 2026-09-20) — but it is the MODEM's choice, and a firmware with a thinner
// default leaves handlers listening to silence with nothing to say so.
//
// The list is DERIVED from the registered handlers, which is the property
// worth pinning: a hardcoded copy goes stale the first time an `on()` is added
// without it, and the failure is silence.
function assert_subscribe_list() {
	let mocks = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: handlers() });
	let ms = null, ms_done = false;

	ms = modem_mbim.create({
		id: 'm_sub', device: '/dev/mock5',
		config: { apn: 'internet' },
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		datapath: { netdev: 'wwan0', fx: fakefx.create(), mux: 'auto' },
		deps: {
			transport_open: mocks.transport_open,
			log: () => null,
			on_event: (m, event) => {
				if (event != 'registered' || ms_done)
					return;

				ms_done = true;

				let sub = mocks.subscribed;

				ok(sub != null, 'subscribe: the modem was told what to send');

				let by = {};
				for (let e in (sub ?? []))
					by[e.service] = e.cids;

				// exactly the CIDs this modem has handlers for, and no others
				eq(by[bc.service], [ 2, 3, 9, 10, 11, 12 ],
					'subscribe: the basic-connect cids wwand listens for, sorted');
				eq(by[ext.service], [ 4, 8, 16 ],
					'subscribe: LTE attach info, per-slot UICC state, carrier configuration');

				// ...INCLUDING the QMI-over-MBIM passthrough, which is where
				// deriving the list from the handlers pays for itself: nobody
				// writing a vendor service has to remember a second table, and
				// the QMI indications tunnelled over it keep arriving.
				eq(by['d1a30bc2-f97a-6e43-bf65-c7e24fb0f0d3'], [ 1 ],
					'subscribe: a vendor service is carried without a second list');

				// derived, not copied: the client is the one authority
				eq(length(m.mbim.subscribed_events()), length(sub),
					'subscribe: the list is built from the registered handlers');

				// THE RADIO KILL SWITCH. A hardware off is a switch somebody
				// moved, and wwand must say so rather than climb its recovery
				// ladder against a modem doing what it was told.
				m.mbim.handlers[sprintf('%s:%d', bc.service, 3)][0].cb(
					{ hw_radio_state: bc.RADIO_STATE_OFF, sw_radio_state: bc.RADIO_STATE_ON });
				eq(m.control_note, 'radio disabled by the hardware switch',
					'radio ind: a hardware off is reported as one');



				m.mbim.handlers[sprintf('%s:%d', bc.service, 3)][0].cb(
					{ hw_radio_state: bc.RADIO_STATE_ON, sw_radio_state: bc.RADIO_STATE_ON });
				eq(m.control_note, null, 'radio ind: ...and cleared when it comes back');

				// a note some OTHER part of the daemon set is not ours to clear
				m.control_note = 'wwand-mbim package not installed';
				m.mbim.handlers[sprintf('%s:%d', bc.service, 3)][0].cb(
					{ hw_radio_state: bc.RADIO_STATE_ON, sw_radio_state: bc.RADIO_STATE_ON });
				eq(m.control_note, 'wwand-mbim package not installed',
					'radio ind: a foreign control note is left alone');

				// the pair itself is what `status` publishes and LuCI paints
				eq(m.radio, { hw: bc.RADIO_STATE_ON, sw: bc.RADIO_STATE_ON },
					'radio ind: the state pair is recorded, not only the note');

				// AN INDICATION MISSING EITHER STATE SAYS NOTHING ABOUT EITHER
				// SWITCH. It must not overwrite the pair, and it must not be
				// read as "both on" — which is what a bare field comparison
				// does, since an absent field is not RADIO_STATE_OFF. Raised
				// by Codex review of the note_radio refactor, 2026-09-22.
				m.control_note = 'radio disabled by the hardware switch';
				m.mbim.handlers[sprintf('%s:%d', bc.service, 3)][0].cb(
					{ hw_radio_state: bc.RADIO_STATE_ON });
				eq(m.control_note, 'radio disabled by the hardware switch',
					'radio ind: a partial indication does not announce a switch-on');
				eq(m.radio, { hw: bc.RADIO_STATE_ON, sw: bc.RADIO_STATE_ON },
					'radio ind: ...nor replace the last usable reading');
				m.control_note = null;

				// PER-SLOT UICC STATE: polled until now, so a card pulled while
				// the modem runs was noticed only by the failures after it.
				m.mbim.handlers[sprintf('%s:%d', ext.service, 8)][0].cb(
					{ slot_index: 1, state: ext.UICC_SLOT_STATE_EMPTY });
				eq(m.slot_state?.['1'], ext.UICC_SLOT_STATE_EMPTY,
					'slot ind: the new state is recorded against its slot');

				// LTE ATTACH INFO, unasked. It arrives about once a minute on
				// this hardware whether anything changed or not, so the state is
				// kept every time and only a CHANGE is logged.
				m.mbim.handlers[sprintf('%s:%d', ext.service, 4)][0].cb(
					{ lte_attach_state: ext.LTE_ATTACH_STATE_ATTACHED,
					  ip_type: 3, access_string: 'internet', nw_error: 0 });
				eq(m.attach_info?.state, ext.LTE_ATTACH_STATE_ATTACHED,
					'attach ind: the state is taken from the indication');
				eq(m.attach_info?.apn, 'internet', 'attach ind: ...and the apn with it');

				m.mbim.handlers[sprintf('%s:%d', ext.service, 4)][0].cb(
					{ lte_attach_state: 0, ip_type: 3, access_string: '', nw_error: 27 });
				eq(m.attach_info?.nw_error, 27, 'attach ind: a cause is carried');
				ok(length(m.attach_info?.nw_error_text ?? '') > 0,
					'attach ind: ...and named, not left as a number');
				eq(m.attach_info?.apn, null, 'attach ind: an empty apn reads as none, not ""');

				// NATIVE NETWORK SELECTION: the provider id is mcc + mnc with
				// the requested WIDTH, and the width is the statement — 310/030
				// and 310/30 are different operators and the id carries no flag
				// to say which was meant. ucode's sprintf has no `%0*d`, which
				// is exactly how a 3-digit MNC gets silently truncated.
				m.native_register({ mcc: 310, mnc: 30, width: 3 }, () => null);
				m.native_register({ mcc: 262, mnc: 1, width: 2 }, () => null);
				m.native_register(null, () => null);

				let regs = filter(mocks.calls, (c) => c.name == 'REGISTER_STATE' && c.kind == 'set');

				eq(length(regs), 3, 'register: three sets reached the modem');
				eq(regs[0].args.provider_id, '310030',
					'register: a 3-digit mnc keeps its leading zero');
				eq(regs[0].args.register_action, bc.REGISTER_ACTION_MANUAL,
					'register: ...as a manual selection');
				eq(regs[1].args.provider_id, '26201',
					'register: a 2-digit mnc is padded to two');
				// a zero-size MBIM string reads back as absent, which is the
				// same statement: automatic names no provider
				eq(regs[2].args.provider_id, null,
					'register: automatic names no provider');
				eq(regs[2].args.register_action, bc.REGISTER_ACTION_AUTOMATIC,
					'register: ...and says automatic');

				// THE CARRIER CONFIGURATION RETRY: once per incarnation.
				//
				// The init query runs before the radio is up and a modem may
				// answer "not yet" (status 14 on the RM520N); by the time
				// registration completes it has had every chance. This mock
				// refuses it outright, so the count is what the code decided to
				// send — twice, and never again however often registration
				// comes and goes. Without the flag every re-registration asks.
				let cfg_n = () => length(filter(mocks.calls,
					(c) => c.name == 'MODEM_CONFIGURATION' && c.kind == 'query'));

				eq(cfg_n(), 2, 'carrier retry: asked at init and once more after registering');

				// a second attach cycle must not add a third. The register
				// handler only runs step_attach from REGISTERING, so the state
				// has to be put back — otherwise this drives nothing and the
				// assertion below is free.
				m.state = 'REGISTERING';
				m.mbim.handlers[sprintf('%s:%d', bc.service, 9)][0].cb({
					nw_error: 0, register_state: bc.REGISTER_STATE_HOME, register_mode: 1,
					available_data_classes: 0, current_cellular_class: 0,
					provider_id: '26201', provider_name: 'Testnet', roaming_text: '',
					registration_flags: 0,
				});
				eq(cfg_n(), 2, 'carrier retry: a later registration does not ask again');

				// NATIVE SCAN: full scan, not the cached list
				m.native_scan(() => null, 1000);

				let scans = filter(mocks.calls, (c) => c.name == 'VISIBLE_PROVIDERS');
				eq(length(scans), 1, 'scan: the native scan reached the modem');
				eq(scans[0].args.action, 0, 'scan: ...asking for a full scan, not the cache');

				ms.stop();

				// AND A MODEM THAT REFUSES CID 19 STILL COMES UP. The default
				// event set is what it had before; refusing the subscription is
				// never a reason to fail a bring-up.
				let hr = handlers();
				hr.DEVICE_SERVICE_SUBSCRIBE_LIST = { __error: 9 };

				let mockr = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: hr });
				let mr = null, mr_done = false;

				mr = modem_mbim.create({
					id: 'm_sub2', device: '/dev/mock6',
					config: { apn: 'internet' },
					timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
					at: { fx: { read: () => null, glob: () => [] } },
					datapath: { netdev: 'wwan0', fx: fakefx.create(), mux: 'auto' },
					deps: {
						transport_open: mockr.transport_open,
						log: () => null,
						on_event: (m2, ev2) => {
							if (ev2 != 'registered' || mr_done)
								return;

							mr_done = true;
							eq(m2.state, 'READY',
								'subscribe: a modem that refuses the list still reaches READY');

							// and the radio the init READ is kept, not only the
							// one an indication later reports — otherwise
							// `status` says nothing about the radio until
							// somebody flips a switch, and "not asked yet" and
							// "both on" look the same.
							eq(m2.radio, { hw: bc.RADIO_STATE_ON, sw: bc.RADIO_STATE_ON },
								'radio: the queried state is kept for status');
							mr.stop();
						},
					},
				});

				mr.start();
			},
		},
	});

	ms.start();
}

// THE FOXCONN FCC LOCK OVER MBIM. A T99W175 that boots with Foxconn ids
// (^CUSTOMER 6, 105b:e0ab) is FCC-locked: the switch to on leaves the software
// radio off, which ModemManager answers with its 105b unlock over the QMI
// passthrough (mrhaav, ddimension/wwand#75). The passthrough is stood in for:
// the lock lifts once the unlock was accepted, and the radio is switched on
// again. A modem of another vendor whose radio refuses gets no unlock.
function assert_foxconn_fcc() {
	let sw_off = (meta) => ({ hw_radio_state: bc.RADIO_STATE_ON, sw_radio_state: bc.RADIO_STATE_OFF });
	// the three answers ModemManager reads as an FCC lock
	// (mm-broadband-modem-mbim.c:2088-2129, 1.24.0): the set refused, the
	// software radio still off after it, the hardware radio off
	let refused = (meta) => (meta.kind == 'set') ? { __error: 2 } : sw_off(meta);
	let hw_off = (meta) => ({ hw_radio_state: bc.RADIO_STATE_OFF, sw_radio_state: bc.RADIO_STATE_OFF });
	let fw = { firmware_info: 'T99W175.F0.1.0.0.9.GC.004', hardware_info: 'QUALCOMM INCORPORATED' };

	let run = (caps, locked, k) => {
		let h = handlers();
		let unlocked = false, asked = [];

		h.DEVICE_CAPS = { ...h.DEVICE_CAPS, ...caps };
		h.RADIO_STATE = (args, meta) => (meta.kind == 'set' && unlocked)
			? { hw_radio_state: bc.RADIO_STATE_ON, sw_radio_state: bc.RADIO_STATE_ON }
			: locked(meta);

		let mk = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: h });
		let m = null, settled = false;
		let end = () => {
			if (settled)
				return;

			settled = true;
			k(m, mk, asked);
		};

		m = modem_mbim.create({
			id: 'm_fox', device: '/dev/mockfox',
			config: { apn: 'internet' },
			timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
			at: { fx: { read: () => null, glob: () => [] } },
			datapath: { netdev: 'wwan0', fx: fakefx.create(), mux: 'auto' },
			deps: {
				transport_open: mk.transport_open,
				log: () => null,
				on_event: (mm, event) => {
					if (event == 'registered')
						end();
				},
			},
		});

		m._pt_fcc_foxconn = (cfg, md5, cb) => {
			push(asked, cfg);
			unlocked = true;
			cb(null, 'foxconn2');
		};

		m.start();

		// a modem whose radio stays off never registers: give up after a while
		uloop.timer(400, end);
	};

	let unlocks = (what, locked, k) => run(fw, locked, (m, mk, asked) => {
		let sets = filter(mk.calls, (c) => c.name == 'RADIO_STATE' && c.kind == 'set');

		eq(length(asked), 1, sprintf('foxconn fcc (%s): the unlock runs once', what));
		eq(length(sets) >= 2, true, sprintf('foxconn fcc (%s): ...and the radio is switched on again after it', what));
		eq(m.state, 'READY', sprintf('foxconn fcc (%s): the modem registers once unlocked', what));
		eq(m.radio, { hw: bc.RADIO_STATE_ON, sw: bc.RADIO_STATE_ON },
			sprintf('foxconn fcc (%s): the radio reads on afterwards', what));
		m.stop();
		k();
	});

	unlocks('sw left off', sw_off, () =>
	unlocks('set refused', refused, () =>
	unlocks('hw off', hw_off, () =>
	run({}, sw_off, (m2, mk2, asked2) => {
		eq(length(asked2), 0, 'foxconn fcc: a modem of another vendor gets no Foxconn unlock');
		m2.stop();
		finish();
	}))));
}

// at all, so a future "just always write it" cannot pass both halves.
function assert_radio_off() {
	let h3 = handlers();

	// A REAL MODEM ANSWERS THE SET WITH THE STATE AFTER IT. The query reports
	// the software radio off; the set that switches it on answers with both
	// switches on — that response is the authoritative reading and wwand threw
	// it away, so `status` kept reporting the radio off on a modem that was
	// registered and carrying traffic (obsy, ddimension/wwand#38, 2026-09-22).
	// A constant handler cannot express this, which is why the old one could
	// not catch it.
	h3.RADIO_STATE = (args, meta) => (meta.kind == 'set')
		? { hw_radio_state: bc.RADIO_STATE_ON, sw_radio_state: bc.RADIO_STATE_ON }
		: { hw_radio_state: bc.RADIO_STATE_ON, sw_radio_state: bc.RADIO_STATE_OFF };

	let mock3 = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: h3 });
	let m3 = null, m3_done = false;

	m3 = modem_mbim.create({
		id: 'm_radio', device: '/dev/mock2',
		config: { apn: 'internet' },
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		datapath: { netdev: 'wwan0', fx: fakefx.create(), mux: 'auto' },
		deps: {
			transport_open: mock3.transport_open,
			log: () => null,
			on_event: (m, event) => {
				if (event != 'registered' || m3_done)
					return;

				m3_done = true;

				let sets = filter(mock3.calls,
					(c) => c.name == 'RADIO_STATE' && c.kind == 'set');

				eq(length(sets), 1, 'radio: an off software radio is switched on once');
				eq(sets[0]?.args?.radio_state, bc.RADIO_STATE_ON,
					'radio: ...and switched ON, not cycled off first');
				ok(length(filter(mock3.calls,
					(c) => c.name == 'RADIO_STATE' && c.kind == 'query')) > 0,
					'radio: the state is READ before it is written');

				// the modem still got all the way to registration afterwards
				eq(m3.state, 'READY', 'radio: init continues to READY after the switch');

				// ...and reports the radio it now HAS, not the one it had
				eq(m3.radio, { hw: bc.RADIO_STATE_ON, sw: bc.RADIO_STATE_ON },
					'radio: the set response updates the reported state');
				eq(m3.control_note, null,
					'radio: ...and leaves no "radio disabled" note behind');

				// and the default (radio already on) instance wrote nothing
				eq(length(filter(mock.calls,
					(c) => c.name == 'RADIO_STATE' && c.kind == 'set')), 0,
					'radio: a modem already on is left alone');

				m3.stop();
				assert_foxconn_fcc();
			},
		},
	});

	m3.start();
}

// PUK-locked SIM must terminal-block (SIM_BLOCKED reason puk_required), NOT
// loop PIN1-ENTER -> fail('pin_verify') -> recovery ladder (resets a SIM only
// a PUK can fix). Second modem instance: device-locked ready state + PIN query
// answering pin_type PUK1. (Defined before its caller — this ucode treats
// module-level function statements as non-hoisted under 'use strict'.)
// --- the SIM poll must not outlive the session --------------------------------
//
// A card that answers NOT_INITIALIZED puts step_sim into a poll loop. Teardown
// cancels sim_poll_timer and then destroys the client, which completes the
// in-flight query with `cancelled` — and the callback used to walk on regardless
// and re-arm the timer AFTER that cancel pass. When the new one fired,
// self.mbim was null and `self.mbim.command` threw; a throw inside a uloop
// callback ends the program (measured 2026-09-19), so the daemon dies and procd
// respawns it. Reachable on any unplug or config reload inside the cold-boot
// ready-state wait — the GL-X3000/RM520N case. Found by a full review,
// 2026-09-19.
function assert_sim_poll_teardown() {
	uloop.init();

	let h = handlers();

	h.SUBSCRIBER_READY_STATUS = {
		ready_state: bc.READY_STATE_NOT_INITIALIZED,
		subscriber_id: '', sim_iccid: '', ready_info: 0, telephone_numbers_count: 0,
	};

	let mockp = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: h });
	let mp = null, swapped = false, poll_cb = null, alive = false;

	mp = modem_mbim.create({
		id: 'm_simpoll', device: '/dev/mockp',
		config: { apn: 'internet' },
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5,
		          at_drain: 1, card_poll: 5 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		datapath: { netdev: 'wwan0', fx: fakefx.create(), mux: 'auto' },
		deps: {
			transport_open: mockp.transport_open,
			log: () => null,
			on_event: (m, event, data) => {
				if (event != 'state' || data?.state != 'SIM_UNLOCK' || swapped)
					return;

				swapped = true;

				// the poll wait is armed now. Swap in a client that CAPTURES
				// the query instead of answering it, so the teardown below
				// lands with a command genuinely in flight — which is the only
				// state in which the bug fires.
				mp.mbim = {
					command: (svc, name, kind, args, cb) => { poll_cb = cb; },
					destroy: () => null,
				};
			},
		},
	});

	mp.start();

	// past the poll deadline: the capturing client now holds the callback
	uloop.timer(30, () => {
		ok(poll_cb != null, 'sim-poll: a ready-state query is in flight');

		mp.stop();            // gen++, client dropped, timers cancelled

		// ...and only now does the query answer, as a cancellation
		if (poll_cb)
			poll_cb({ error: 'cancelled' });
	});

	// well past another poll interval: an unguarded re-arm fires here and
	// dereferences the null client, which ends the whole run
	uloop.timer(90, () => {
		alive = true;
		uloop.end();
	});

	uloop.run();

	ok(alive, 'sim-poll: a cancelled query does not re-arm a poll into a dead session');
	eq(mp.mbim, null, 'sim-poll: the client stayed gone');
}

function assert_puk_block() {
	let h2 = handlers();
	h2.SUBSCRIBER_READY_STATUS = {
		ready_state: bc.READY_STATE_DEVICE_LOCKED,
		subscriber_id: '', sim_iccid: '', ready_info: 0, telephone_numbers_count: 0,
	};
	h2.PIN = { pin_type: bc.PIN_TYPE_PUK1, pin_state: bc.PIN_STATE_LOCKED,
	           remaining_attempts: 0 };

	let mock2 = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: h2 });
	let m2 = null, m2_done = false;

	// the session datapath runs before the SIM steps, so this instance also
	// covers it: MBIM goes through the SHARED netlink.setup() (built-in `vlan`
	// backend) rather than a datapath function of its own.
	let dpfx = fakefx.create();

	m2 = modem_mbim.create({
		id: 'm_puk', device: '/dev/mock1',
		config: { apn: 'internet', pincode: '1234' },
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		datapath: { netdev: 'wwan0', fx: dpfx, mux: 'auto',
		            mux_links: [ { id: 1, name: 'wwan0.1', mtu: 1500 } ] },
		deps: {
			transport_open: mock2.transport_open,
			log: () => null,
			on_event: (m, event, data) => {
				if (event == 'sim_blocked' && !m2_done) {
					m2_done = true;
					eq(data.reason, 'puk_required', 'puk: terminal reason puk_required');
					eq(m2.state, 'SIM_BLOCKED', 'puk: state SIM_BLOCKED, no recovery ladder');
					eq(m2.pin1?.state, 1, 'puk: pin1 status populated (MBIM parity)');
					eq(m2.datapath?.backend, 'vlan',
						'datapath: mbim auto-selects the built-in vlan backend');
					eq(m2.datapath?.mux_devs, [ 'wwan0.1' ],
						'datapath: the session child is created');
					ok(dpfx.action_index('link_add_vlan wwan0.1 link wwan0 id 1') >= 0,
						'datapath: through netlink.setup(), not a private path');
					eq(dpfx.action_index('link_set wwan0 down'), -1,
						'datapath: the parent is not bounced for a VLAN mux');
					// map_ids must survive setup() into the datapath the context
					// reads — it was dropped here once, which silently disabled
					// every session-id remap a datapath can ask for
					eq(m2.datapath?.map_ids, { '1': 1 },
						'datapath: the wire-id mapping is carried onto the modem');
					m2.stop();
					assert_radio_off();
					assert_version_function_error();
					assert_unlisted_services();
					assert_subscribe_list();
				}
			},
		},
	});

	m2.start();
}


// inline NwError capture: a denied REGISTER_STATE with a reject cause must
// surface in reg_detail IMMEDIATELY (no telemetry tick involved); a clean
// re-registration clears it. The mock's query handler is switched alongside
// the indication so the re-register probe sees the same state.
function assert_inline_reject() {
	let denied = {
		nw_error: 15, register_state: bc.REGISTER_STATE_DENIED, register_mode: 1,
		available_data_classes: 0, current_cellular_class: 1,
		provider_id: '', provider_name: '', roaming_text: '', registration_flag: 0,
	};

	mock.handlers.REGISTER_STATE = denied;
	mock.indicate('REGISTER_STATE', denied);

	uloop.timer(100, function() {
		eq(modem.reg_detail?.reject_cause, 15, 'inline: NwError captured from the indication');
		eq(modem.reg_detail?.limited, true, 'inline: denied register state -> limited');
		ok(modem.reg_detail?.reject_text != null, 'inline: reject cause mapped to text');

		let home = handlers().REGISTER_STATE;

		mock.handlers.REGISTER_STATE = home;
		mock.indicate('REGISTER_STATE', home);

		uloop.timer(100, function() {
			eq(modem.reg_detail, null, 'inline: clean registration clears the cause');

			// MBIM reports the operator as ONE concatenated string; every
			// consumer was written against QMI's separate mcc/mnc, so an MBIM
			// modem showed no operator at all (ddimension/luci-app-wwand#4).
			// The pair is now emitted alongside the raw id.
			eq(modem.reg?.plmn?.id, '26201', 'plmn: the raw MBIM ProviderId is kept');
			eq(modem.reg?.plmn?.mcc, 262, 'plmn: MCC is the first three digits');
			eq(modem.reg?.plmn?.mnc, 1, 'plmn: MNC is what follows');
			eq(modem.reg?.plmn?.mnc_digits, 2,
				'plmn: ...and its DIGIT COUNT, because 260/06 and 260/060 differ');
			eq(modem.reg?.plmn?.description, 'Telekom.de', 'plmn: name unchanged');
			assert_puk_block();
		});
	});
}

function assert_telemetry() {
	// signal (fast watch loop; native SIGNAL_STATE_V2) — QMI GET_SIGNAL_INFO shape
	ok(modem.signal?.lte != null, 'signal: lte block populated via native backend');
	eq(modem.signal.lte.rssi, -73, 'signal: lte rssi dBm (index 20)');
	eq(modem.signal.lte.rsrp, -57, 'signal: lte rsrp dBm (coded 100)');
	eq(modem.signal.lte.snr, 65, 'signal: lte snr 0.1 dB (coded 60)');
	eq(modem.signal.nr5g?.rsrp, -67, 'signal: nr5g rsrp dBm (coded 90)');

	// cells (fast watch loop; native BASE_STATIONS_INFO) — QMI cell-location
	// shape, read with the v3 offsets this session negotiates.
	ok(modem.cells?.lte_intra != null, 'cells: lte_intra populated via native backend');
	eq(modem.cells.lte_intra.plmn, '262/01', 'cells: lte plmn');
	eq(modem.cells.lte_intra.earfcn, 1300, 'cells: lte earfcn');
	eq(modem.cells.lte_intra.serving_cell_id, 42, 'cells: lte serving pci');
	eq(length(modem.cells.lte_intra.cells), 2, 'cells: serving + 1 neighbour');
	eq(modem.cells.nr5g_arfcn, 632448, 'cells: nr arfcn');
	eq(modem.cells.nr5g_cell?.pci, 7, 'cells: nr pci');
	eq(modem.cells.nr5g_cell?.rsrp, -900, 'cells: nr rsrp coded 66 -> -90 dBm (x10)');
	eq(modem.cells.nr5g_cell?.snr, 200, 'cells: nr sinr coded 43 -> 20 dB (x10)');

	// data-system mode (slow tick; native register-state class mask)
	ok(modem.dsd_status != null, 'dsd_status: populated via native backend');
	eq(modem.dsd_status.mode, 'LTE', 'dsd_status: LTE-only class mask -> LTE');
	eq(modem.dsd_status.source, 'mbim', 'dsd_status: sourced from native mbim');

	// caps.rats derived natively from DEVICE_CAPS data_class (0x3f = GPRS..LTE),
	// no passthrough/AT — and the current RAT from dsd_status even with no AT port
	eq(modem.caps?.rats, [ 'gsm', 'lte', 'umts' ], 'caps: rats from native MBIM data_class (sorted)');
	eq(modem.rat_label, 'LTE', 'rat: current RAT from dsd_status (no AT needed)');

	// registration detail (slow tick; native register state)
	ok(modem.reg_detail != null, 'reg_detail: populated via native backend');
	eq(modem.reg_detail.source, 'mbim', 'reg_detail: source mbim');
	eq(modem.reg_detail.limited, false, 'reg_detail: home registration not limited');

	// the chosen backends settled on native for every capability with one
	ok(modem._sig_be == 'mbim', 'backend: signal chose native mbim');
	ok(modem._cells_be == 'mbim', 'backend: cells chose native mbim');
	ok(modem._dsd_be == 'mbim', 'backend: data_mode chose native mbim');
	ok(modem._regd_be == 'mbim', 'backend: reg_detail chose native mbim');

	// SUBSCRIBER_READY_STATUS notification (SIM hot-swap): a new iccid/imsi is
	// delivered unsolicited -> the native handler refreshes identity and emits
	// sim_refresh (parity with the QMI UIM CARD_STATUS/REFRESH path).
	eq(modem.info.iccid, '89490200099999999999', 'ready-status: iccid refreshed from notification');
	eq(modem.info.imsi, '262019999999999', 'ready-status: imsi refreshed from notification');
	eq(modem._ready_state, bc.READY_STATE_INITIALIZED, 'ready-status: state tracked');
	ok(length(filter(ready_events, function(e) { return e.event == 'sim_refresh' })) >= 1,
		'ready-status: sim_refresh emitted on identity change');

	// --- a transport that STOPS answering must be demoted, not believed --------
	//
	// Field shape (ddimension/wwand#30): on a Quectel RM520F-GL the QMI-over-MBIM
	// passthrough served telemetry for an hour, then failed every request with
	// exactly the error below. The cached choice kept dispatching to it, so signal
	// and cells froze on their last values — a flat line in LuCI for an hour — and
	// the data-mode branch stored its null, which read as `tech=none` on a modem
	// that was registered and carrying traffic the whole time.
	//
	// Driven here against the NATIVE client, which is what this modem chose; the
	// mechanism is the cache, not the transport.
	let live_mbim = modem.mbim;
	let was_mode = modem.dsd_status?.mode;

	modem.mbim = { command: (svc, cid, op, args, cb) => cb({ error: 'mbim', status: 2 }, null) };

	modem._refresh_data_mode(() => {
		eq(modem.dsd_status?.mode, was_mode,
			'demote: a failed read keeps the last known mode instead of storing null');
		eq(modem._dsd_be, 'mbim', 'demote: one failure does not drop the choice');

		modem._refresh_data_mode(() => modem._refresh_data_mode(() => {
			eq(modem._dsd_be, null,
				'demote: three consecutive failures drop it, so the ladder re-probes');

			// --- and what the ladder must land on: the serving cell ----------
			//
			// The case that reached the field (ddimension/wwand#30): an
			// RM520F-GL reporting data class CUSTOM alone (0x80000000) while
			// carrying NR5G-SA. That is a truthy answer with no mode in it, so
			// the mbim rung used to count as answering, kept the choice, and
			// the RAT stayed null — with QENG's serving cell one rung below,
			// knowing the answer. The AT rung reads state only, no port needed.
			modem.mbim = { command: (svc, cid, op, args, cb) => cb(null, {
				nw_error: 0, register_state: bc.REGISTER_STATE_HOME, register_mode: 1,
				available_data_classes: ext.DATA_CLASS_CUSTOM, current_cellular_class: 1,
				provider_id: '26201', provider_name: 'Telekom.de',
				roaming_text: '', registration_flag: 0,
			}) };
			modem.cells = modem.cells ?? {};
			modem.cells.serving = { nr: { arfcn: 504990, band: 'n41' } };
			delete modem._dsd_be;
			delete modem._dsd_be_fails;

			modem._refresh_data_mode(() => {
				eq(modem._dsd_be, 'at',
					'custom: a class that says nothing lets the ladder reach the serving cell');
				eq(modem.dsd_status?.mode, 'SA',
					'custom: ...which knows this is SA, where the mask knew nothing');
				eq(modem.dsd_status?.source, 'at', 'custom: and the source says so');

				modem.mbim = live_mbim;
				assert_inline_reject();
			});
		}));
	});
}

modem = modem_mbim.create({
	id: 'm_tele', device: '/dev/mock0',
	config: { apn: 'internet', mux_id: 0, stats_interval: 1 },   // slow tick at ~1s
	timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
	at: { fx: { read: () => null, glob: () => [] } },   // no AT tty in tests
	deps: {
		transport_open: mock.transport_open,
		log: () => null,
		on_event: (m, event, data) => {
			if (event == 'sim_refresh')
				push(ready_events, { event: event, data: data });
			// ONCE: assert_inline_reject drives a registration loss and a
			// re-registration on this modem, and a second assert_telemetry
			// armed by it fires in whichever later scenario runs the loop
			// long enough — against a modem that is stopped by then
			if (event == 'registered' && !m._telemetry_armed) {
				m._telemetry_armed = true;
				ok(true, 'modem reached READY (OPEN->CAPS->SUBSCRIBER->REGISTER->PACKET_SERVICE)');

				// warm the fast loop (as daemon.modem_signal does), then read back
				// after the fast loop + the first slow telemetry tick have run
				m.watch();
				// simulate a SIM hot-swap: unsolicited ready-status with a new
				// iccid/imsi -> exercises the native SUBSCRIBER_READY_STATUS handler
				mock.indicate('SUBSCRIBER_READY_STATUS', {
					ready_state: bc.READY_STATE_INITIALIZED,
					subscriber_id: '262019999999999', sim_iccid: '89490200099999999999',
					ready_info: 0, telephone_numbers_count: 0,
				});
				uloop.timer(1400, assert_telemetry);
			}
		},
	},
});

guard = uloop.timer(6000, () => { ok(false, 'timed out before telemetry populated'); finish(); });
modem.start();

uloop.run();

// its own loop, because the main one above has ended
assert_sim_poll_teardown();

// --- a reattach interrupted by teardown must stop, not switch transport ------
// reattach is radio OFF, wait, radio ON — half-finished at every await. A
// teardown landing in the middle used to read as "this transport declined, try
// the other one": the cancelled passthrough allocation fell through to via_radio
// and sent a NATIVE MBIM RADIO_STATE_OFF into the teardown. The QMI client
// refuses further requests by itself now, but MBIM is a different transport and
// still reaches the modem. Worse, the settle timers were armed unconditionally
// from those callbacks — teardown cancels its timers BEFORE destroying the
// clients whose callbacks arm them, so such a timer is never cancelled, and by
// the time it fires `self.mbim` is null and the command throws.
(() => {
	let mock3 = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: handlers() });
	let m3 = modem_mbim.create({
		id: 'm_reattach', device: '/dev/mock3',
		config: { apn: 'internet' },
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		deps: { transport_open: mock3.transport_open, log: () => null,
		        on_event: () => null },
	});

	// no MBIM client and no passthrough: the honest answer is "this backend
	// cannot do it", and that must stay distinct from a cancellation
	let plain = 'unset';
	m3._ensure_pt = (cb) => cb(false);
	m3.reattach((err) => plain = err?.error);
	eq(plain, 'unsupported_on_backend', 'reattach: no mbim client is unsupported, not cancelled');

	// Now the race, driven by hand so it is exact: hold the passthrough
	// callback, tear the session down, then let the callback land — which is
	// precisely what a destroy does, synchronously, from inside teardown.
	let got = 'unset', armed = false, pending = null;
	// teardown destroys the client, so the fake needs the shape the real one has
	m3.mbim = { command: () => { armed = true; }, destroy: () => null };
	m3._ensure_pt = (cb) => { pending = cb; };
	m3.reattach((err) => got = err?.error);

	m3.teardown();
	pending(false);   // the passthrough answers after the session is gone

	eq(got, 'cancelled', 'reattach: a teardown mid-flight ends it as cancelled');
	eq(armed, false, 'reattach: ...and no radio command is sent into the teardown');

	// the teardown depth make_fail reads before arming a retry
	// (modem_common.uc). It must come back to zero, or every later retry on
	// this object is silently refused. Review follow-up, 2026-09-19.
	eq(m3._teardown_depth, 0,
		'reattach: the teardown depth is balanced, so retries still work');

	// ...and it stays balanced when a client destroy pays a callback that
	// throws. Destroying a client runs its pending callbacks synchronously
	// (client.uc:249, mbim_client.uc:768) and those are not ours; an unguarded
	// throw would skip the decrement and leave the depth raised for the life of
	// the object, after which make_fail refuses every retry. Review follow-up,
	// 2026-09-19.
	let m4 = modem_mbim.create({
		id: 'teardown-throw', device: '/dev/mock3', config: {},
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: () => null, on_event: () => null },
	});

	m4.mbim = { destroy: () => die('a client callback that throws'), command: () => null };
	m4.teardown();

	eq(m4._teardown_depth, 0,
		'teardown: a throwing client callback still leaves the depth balanced');
	eq(m4.mbim, null, 'teardown: ...and the client is dropped anyway');

	// ...and one throwing cleanup must not skip the ones after it. A single
	// catch around the whole passthrough block let the first bad destroy strand
	// the remaining clients and the shim, after which `self.pt = null` dropped
	// the only handle to a shim still open with clients on it
	// (qmi_over_mbim.uc:137). Raised by review, 2026-09-19.
	let m5 = modem_mbim.create({
		id: 'teardown-partial', device: '/dev/mock4', config: {},
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: () => null, on_event: () => null },
	});

	let destroyed = [], shim_closed = false;

	m5.pt = {
		ctl: { destroy: () => die('the FIRST cleanup throws') },
		nas: { destroy: () => push(destroyed, 'nas') },
		dsd: { destroy: () => push(destroyed, 'dsd') },
		shim: { close: () => { shim_closed = true; } },
	};

	m5.teardown();

	eq(destroyed, [ 'nas', 'dsd' ], 'teardown: the cleanups after a throwing one still run');
	eq(shim_closed, true, 'teardown: ...and the shim is still closed, not stranded');
	eq(m5.pt, null, 'teardown: the passthrough handle is dropped');
	eq(m5._teardown_depth, 0, 'teardown: and the depth is balanced');

	// BOTH passthrough clients go with the shim. ensure_pt_client caches into
	// self[field] and short-circuits when it is set, so a wms left behind
	// survived a teardown+retry on the same object and every later SMS op used
	// a client bound to a shim that is gone — failing forever and feeding the
	// proto-error counter, which eventually power-cycles a healthy modem.
	// Found by a full review, 2026-09-19.
	let m7 = modem_mbim.create({
		id: 'teardown-wms', device: '/dev/mock6', config: {},
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: () => null, on_event: () => null },
	});

	m7.uim = { destroy: () => null };
	m7.wms = { destroy: () => null };
	m7.teardown();

	eq(m7.uim, null, 'teardown: the passthrough UIM client is dropped');
	eq(m7.wms, null, 'teardown: ...and so is the WMS one');

	// A plugin's client over the passthrough (extra_client): allocated from the
	// passthrough's own service list, owned by the modem, released with it.
	let m8 = modem_mbim.create({
		id: 'extra-pt', device: '/dev/mock7', config: {},
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: () => null, on_event: () => null },
	});
	let released = [];
	let shim = { register: () => null, unregister: () => null, send: () => null, close: () => null, failures: 0 };

	m8.pt = {
		shim: shim, services: { '11': true, '50': true },
		ctl: {
			request: (name, args, cb) => (name == 'ALLOCATE_CID')
				? cb(null, { allocation: { service: args.service, cid: 7 } })
				: (name == 'RELEASE_CID') ? (push(released, args.release), cb(null, {})) : cb(null, {}),
			destroy: () => null,
		},
		nas: { destroy: () => null }, dsd: null,
	};

	let xc = null, err = null;

	// before the MBIM session is open: not yet, rather than "cannot"
	m8.extra_client({ service: 0x32, messages: {} }, (e, c) => { err = e; });
	eq(err?.error, 'not_ready', 'extra client (MBIM): before the session is open, not_ready');

	m8.mbim = { destroy: () => null, command: () => null };

	// ...nor while the modem is still in its init chain: a passthrough probe
	// there fails and was remembered as "no passthrough on this modem"
	m8.state = 'INIT_TRANSPORT';
	m8.extra_client({ service: 0x32, messages: {} }, (e, c) => { err = e; });
	eq(err?.error, 'not_ready', 'extra client (MBIM): during its init chain, not_ready');

	m8.state = 'READY';
	m8.extra_client({ service: 0x32, messages: {} }, (e, c) => { err = e; xc = c; });
	eq([ err, xc?.cid, length(m8.extra_clients) ], [ null, 7, 1 ],
	   'extra client (MBIM): a client over the passthrough, owned by the modem');

	m8.extra_client({ service: 0x99, messages: {} }, (e, c) => { err = e; });
	eq(err?.error, 'service_unavailable', 'extra client (MBIM): a service the passthrough does not list is refused');

	// the goodbye (before_release) runs ahead of the RELEASE_CID, once
	let order = [];

	xc.before_release = (c) => push(order, 'goodbye:' + c.cid);
	let rel0 = length(released);
	m8.extra_release(xc);
	eq([ length(m8.extra_clients), released[0]?.cid ], [ 0, 7 ],
	   'extra client (MBIM): given back, its CID released on the wire');
	eq([ order, length(released) - rel0 ], [ [ 'goodbye:7' ], 1 ],
	   'extra client (MBIM): before_release ran, then the release');

	m8.extra_client({ service: 0x32, messages: {} }, (e, c) => { xc = c; });
	xc.before_release = (c) => push(order, 'teardown-goodbye:' + length(filter(released, (r) => r.service == 0x32)));
	released = [];
	m8.teardown();
	eq([ xc?.destroyed, length(filter(released, (r) => r.service == 0x32)) ], [ true, 1 ],
	   'extra client (MBIM): teardown destroys it and releases its CID with the passthrough');
	eq(order[1], 'teardown-goodbye:0', 'extra client (MBIM): ...saying goodbye before the burst');
})();

// --- the slow tick must read the serving cell BEFORE choosing a data mode ----
//
// Not a style point, a trap: the data-mode ladder's last rung probes
// `self.cells.serving`, and backend.choose caches a 'none' verdict PERMANENTLY.
// Walked first, on a modem's very first tick, every rung declines — passthrough
// dead, native MBIM reporting a class that says nothing, serving not read yet —
// and that modem is marked as having no data-mode backend for the rest of its
// life, though QENG answers a moment later in the same tick.
//
// Pinned against the source because the consequence is not reachable from this
// harness: it has no AT port, so `_refresh_serving` cannot populate anything
// here, and the cold start cannot be staged. Reverting the order leaves every
// other check in this file green — which is exactly why this one exists.
{
	let src = fs.readfile('../src-ucode/telemetry_mbim.uc') ?? '';
	let line = '';

	for (let l in split(src, '\n'))
		if (index(l, '_refresh_signal(() =>') >= 0 && index(l, '_refresh_data_mode') >= 0)
			line = l;

	ok(line != '', 'tick order: found the slow-tick chain');
	ok(index(line, '_refresh_serving') < index(line, '_refresh_data_mode'),
		'tick order: the serving cell is read before the data-mode ladder is walked');
	ok(index(line, '_refresh_cells') < index(line, '_refresh_serving'),
		'tick order: ...and the cells before the serving detail that hangs off them');
}

// --- the passthrough gives its CIDs back -------------------------------------
//
// reattach and reset each ALLOCATE a DMS client out of the MODEM's client table
// for the duration of one call, and nothing in the passthrough released
// anything — not on success, not on error, not on cancellation. The table is
// finite and small on some stacks (the E182E class has room for a handful), so
// a scripted reattach loop walked it down and then took passthrough UIM and WMS
// with it. modem.uc has released its clients since :360; the MBIM passthrough
// never did. Found by a full review, 2026-09-19.

function assert_passthrough_releases_cid(after) {
	let qmock = qmi_mockhub.create({ handlers: { SET_OPERATING_MODE: {} } });
	let pthub = qmock.transport_open('/dev/ptmock', {});
	let ctl = client_mod.create(pthub, ctlmod.default, 0);

	// stand in for a negotiated QMI-over-MBIM passthrough: the mock hub IS the
	// shim as far as client.uc is concerned (send/register/unregister)
	modem.pt = { shim: pthub, ctl: ctl };
	modem._ensure_pt = (cb) => cb(true);

	modem.reattach((err, res) => {
		eq(err, null, 'pt-release: the passthrough reattach succeeded');
		eq(res?.via, 'qmi_passthrough', 'pt-release: it really took the passthrough path');

		let alloc = filter(qmock.calls, (c) => c.name == 'ALLOCATE_CID');
		let rel = filter(qmock.calls, (c) => c.name == 'RELEASE_CID');

		eq(length(alloc), 1, 'pt-release: one DMS client was allocated for the call');
		eq(length(rel), 1, 'pt-release: and the CID is given back when it ends');
		eq(rel[0]?.args?.release?.cid, alloc[0] ? qmock.next_cid - 1 : null,
			'pt-release: the CID released is the one allocated');

		after();
	});
}

assert_passthrough_releases_cid(() => uloop.end());
uloop.run();

// --- teardown releases the session-long passthrough CIDs ---------------------
//
// pt.nas / pt.dsd were destroyed and uim / wms were not even that, and none of
// the four was ever RELEASED — client.destroy() deliberately does not
// (client.uc:233). Closing the HOST's MBIM session is not shown to reset the
// modem's embedded QMI client table, so every daemon reload leaked up to four
// CIDs out of a table that has room for a handful on the E182E class. The
// native side has done this burst since modem.uc:1693. Raised by Codex review,
// 2026-09-19.

function assert_teardown_releases_pt_cids() {
	let qmock = qmi_mockhub.create({ handlers: {} });
	let pthub = qmock.transport_open('/dev/ptmock2', {});
	let ctl = client_mod.create(pthub, ctlmod.default, 0);

	modem.pt = {
		shim: pthub, ctl: ctl,
		nas: client_mod.create(pthub, nasmod.default, 11, {}),
		dsd: client_mod.create(pthub, dsdmod.default, 12, {}),
	};
	modem.uim = client_mod.create(pthub, uimmod.default, 13, {});
	modem.wms = client_mod.create(pthub, wmsmod.default, 14, {});

	modem.teardown();

	let rel = filter(qmock.calls, (c) => c.name == 'RELEASE_CID');
	let cids = map(rel, (c) => c.args?.release?.cid);

	eq(length(rel), 4, 'pt-teardown: all four session clients are released');

	for (let want in [ 11, 12, 13, 14 ])
		ok(index(cids, want) >= 0,
			sprintf('pt-teardown: cid %d given back', want));
}

assert_teardown_releases_pt_cids();

// --- a passthrough that stopped answering is rebuilt, not trusted -----------
//
// The modem can drop the QMI clients it handed out over the passthrough while
// the MBIM session stays up: an RM520N answered every passthrough request with
// MBIM_STATUS_FAILURE (2) for ten hours after the network ended its session and
// it re-applied its carrier configuration, and _ensure_pt kept handing the
// ladder the same dead stack (evidence: ddimension/wwand#30). A fake modem side
// that knows which CIDs it has handed out, and can forget them all.
import * as qmux_c from 'wwand/codec/qmux.uc';
import * as tlv_c from 'wwand/codec/tlv.uc';

function passthrough_modem() {
	let pm = { valid: {}, next: 20, sync: 0, calls: [] };
	let ok_result = struct.pack('<BHHH', 0x02, 4, 0, 0);

	pm.command_raw = function(su, cid, frame, cb, opts) {
		let d = qmux_c.decode(frame);

		push(pm.calls, [ d.service, d.msg_id, d.cid ]);

		let answer = (msg, obj) => uloop.timer(0, () => cb(null,
			qmux_c.encode(d.service, d.cid, d.txn, msg.id, ok_result + tlv_c.pack(msg.resp ?? {}, obj ?? {}), 'response')));

		if (d.service == 0) {
			let ctl = ctlmod.default.messages;

			if (d.msg_id == 0x0027) { pm.sync++; return; }
			if (d.msg_id == ctl.GET_VERSION_INFO.id && pm.hold) {
				push(pm.held, () => pm.refuse
					? cb({ error: 'mbim', status: 2 })
					: answer(ctl.GET_VERSION_INFO, { services: [ { service: 3, major: 1, minor: 25 } ] }));
				return;
			}
			if (d.msg_id == ctl.GET_VERSION_INFO.id && pm.refuse)
				return uloop.timer(0, () => cb({ error: 'mbim', status: 2 }));
			if (d.msg_id == ctl.GET_VERSION_INFO.id)
				return answer(ctl.GET_VERSION_INFO, { services: [ { service: 3, major: 1, minor: 25 } ] });
			if (d.msg_id == ctl.ALLOCATE_CID.id) {
				let a = tlv_c.unpack(ctl.ALLOCATE_CID.req, d.tlvs);
				let c = pm.next++;

				pm.valid[sprintf('%d:%d', a.service, c)] = true;
				return answer(ctl.ALLOCATE_CID, { allocation: { service: a.service, cid: c } });
			}
			if (d.msg_id == ctl.RELEASE_CID.id)
				return uloop.timer(0, () => cb({ error: 'mbim', status: 2 }));
		}

		// a client the modem does not know: MBIM_STATUS_FAILURE, as on the RM520N
		if (!pm.valid[sprintf('%d:%d', d.service, d.cid)])
			return uloop.timer(0, () => cb({ error: 'mbim', status: 2 }));

		if (pm.swallow)
			return;   // a request the modem never answers: it stays pending

		answer(nasmod.default.messages.GET_SIGNAL_INFO,
			{ lte_signal: { rssi: -60, rsrq: -10, rsrp: -90, snr: 100 } });
	};
	pm.ons = 0;
	pm.on = function() { pm.ons++; };
	pm.destroy = function() {};
	pm.forget = () => { pm.valid = {}; };
	pm.refuse = false;   // GET_VERSION_INFO refused: a stack caught mid-reset
	pm.hold = false;     // GET_VERSION_INFO answered only when released
	pm.held = [];
	pm.swallow = false;  // NAS requests never answered
	pm.count = (svc, id) => length(filter(pm.calls, (c) => c[0] == svc && c[1] == id));

	return pm;
}

function assert_stale_passthrough_is_rebuilt() {
	let logs = [];
	let m = modem_mbim.create({
		id: 'pt-stale', device: '/dev/mock-pt', config: {},
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: (lvl, msg) => push(logs, msg), on_event: () => null },
	});
	let pm = passthrough_modem();

	m.mbim = pm;

	let first_cid = null, sig = [];
	let step;

	let ask;
	ask = (n, done) => {
		if (n == 0)
			return done();

		m.pt.nas.request('GET_SIGNAL_INFO', {}, (e) => { push(sig, e == null); ask(n - 1, done); },
			{ no_recovery: true });
	};

	step = [
		// the first bring-up
		(next) => m._ensure_pt((up) => {
			eq(up, true, 'pt-stale: the passthrough comes up');
			first_cid = m.pt?.nas?.cid;
			next();
		}),
		// the modem forgets its clients; one failure alone changes nothing
		(next) => {
			pm.forget();
			ask(1, () => m._ensure_pt((up) => {
				eq(m.pt?.nas?.cid, first_cid, 'pt-stale: a single failure keeps the stack');
				next();
			}));
		},
		// failures that an answer interrupts are not a dead stack: an answered
		// request resets the count, and four failures after it keep the stack
		(next) => {

			pm.valid[sprintf('%d:%d', 3, first_cid)] = true;
			sig = [];
			ask(1, () => {
				pm.forget();
				ask(4, () => m._ensure_pt(() => {
					eq(m.pt?.nas?.cid, first_cid, 'pt-stale: an answer in between resets the count');
					sig = [];
					next();
				}));
			});
		},
		// nothing gets through any more: the next ensure rebuilds
		(next) => ask(4, () => {
			eq(sig, [ false, false, false, false ], 'pt-stale: every request fails against forgotten clients');
			m.uim = { cid: 99, service: 11, destroy: () => null };
			// a rebuild caught mid-reset fails, and must not write the
			// passthrough off for good
			pm.refuse = true;
			m._ensure_pt((up0) => {
			eq(up0, false, 'pt-stale: a rebuild the modem refuses fails');
			ok(!m._pt_failed, 'pt-stale: ...without writing the passthrough off');
			pm.refuse = false;
			m._ensure_pt((up) => {
				eq(up, true, 'pt-stale: the rebuilt passthrough is up');
				ok(m.pt?.nas?.cid != null && m.pt.nas.cid != first_cid, 'pt-stale: with a freshly allocated NAS client');
				eq(m.uim, null, 'pt-stale: a client of the dead stack goes with it');
				ok(!m._pt_failed, 'pt-stale: and the passthrough is not written off');
				ok(length(filter(logs, (l) => index(l, 'rebuilding its QMI clients') >= 0)) == 1,
					'pt-stale: the rebuild is logged');
				// the default log keeps notices: when QMI went away and what the
				// modem answered, once per run rather than per request
				let runs = length(filter(logs, (l) => index(l, 'passthrough request failed (svc 3 msg 0x004f') >= 0));
				let errs = length(filter(logs, (l) => index(l, 'passthrough error ') >= 0));
				ok(runs >= 1 && runs * 4 < errs,
					'pt-stale: the first failure of a run is a notice naming the request — once per run, not per request');
				eq(length(filter(logs, (l) => index(l, 'passthrough rebuilt — QMI answering again') >= 0)), 1,
					'pt-stale: ...and the rebuild that took is logged, not only the attempt');
				ok(length(filter(logs, (l) => index(l, 'rebuilding the passthrough failed') >= 0)) == 1,
					'pt-stale: as is the one that did not');
				next();
			});
			});
		}),
		// a cached client on a stack that stopped answering is not handed out:
		// _ensure_uim goes through the rebuild and allocates a new one
		(next) => {
			let cid_before = m.pt.nas.cid;

			pm.forget();
			ask(5, () => {
				m.uim = { cid: 98, service: 11, destroy: () => null };
				m._ensure_uim((u) => {
					ok(u != null && u.cid != 98, 'pt-stale: _ensure_uim does not hand out the dead stack\'s client');
					ok(m.pt?.nas?.cid != cid_before, 'pt-stale: ...it went through the rebuild');
					next();
				});
			});
		},
		(next) => {
			sig = [];
			ask(1, () => {
				eq(sig, [ true ], 'pt-stale: requests are answered again');
				eq(pm.sync, 0, 'pt-stale: no CTL SYNC ever reached the modem');
				next();
			});
		},
	];

	let run_step;
	run_step = (i) => (i < length(step)) ? step[i](() => run_step(i + 1)) : uloop.end();
	run_step(0);
	uloop.run();
}

assert_stale_passthrough_is_rebuilt();

// ...and the bring-up is one, however many callers arrive while it runs: every
// probe of a telemetry tick can reach _ensure_pt before the first finishes, and
// each running its own would allocate CIDs of which only the last stay
// reachable. A callback of the stack being dropped that asks again (destroy()
// pays pending callbacks synchronously) must not start a second one either.
function assert_passthrough_bringup_is_single() {
	let plogs = [];
	let m = modem_mbim.create({
		id: 'pt-single', device: '/dev/mock-pt2', config: {},
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: (lvl, msg) => push(plogs, msg), on_event: () => null },
	});
	let pm = passthrough_modem();
	let ctl = ctlmod.default.messages;
	let answers = [];

	m.mbim = pm;
	pm.hold = true;
	m._ensure_pt((up) => push(answers, up));
	m._ensure_pt((up) => push(answers, up));
	pm.hold = false;

	uloop.timer(5, () => {
		eq(pm.count(0, ctl.GET_VERSION_INFO.id), 1, 'pt-single: two callers, one GET_VERSION_INFO');
		for (let f in pm.held) f();

		uloop.timer(20, () => {
			eq(answers, [ true, true ], 'pt-single: both callers get the one stack');
			eq(pm.count(0, ctl.ALLOCATE_CID.id), 1, 'pt-single: one NAS client allocated, not two');

			// a pending request of the stack being dropped asks again from its
			// cancellation callback
			let reentered = null;

			pm.swallow = true;
			m.pt.nas.request('GET_SIGNAL_INFO', {}, () => {
				m._ensure_pt((up) => { reentered = up; });
			}, { no_recovery: true, timeout: 60000 });
			pm.swallow = false;
			m.pt.shim.failures = 5;

			let versions = pm.count(0, ctl.GET_VERSION_INFO.id);
			let releases = pm.count(0, ctl.RELEASE_CID.id);
			let rebuilt = null;

			m._ensure_pt((up) => { rebuilt = up; });

			uloop.timer(20, () => {
				eq(rebuilt, true, 'pt-single: the rebuild succeeds');
				eq(reentered, true, 'pt-single: the re-entering callback waits for it instead of dropping again');
				eq(pm.count(0, ctl.GET_VERSION_INFO.id) - versions, 1, 'pt-single: one rebuild, not two');
				eq(pm.count(0, ctl.RELEASE_CID.id) - releases, 1,
					'pt-single: the dropped NAS client is released once, not again from the re-entering callback');
				eq(length(filter(plogs, (l) => index(l, 'rebuilding its QMI clients') >= 0)), 1,
					'pt-single: the re-entering callback does not drop the stack a second time');
				uloop.end();
			});
		});
	});
	uloop.run();
}

assert_passthrough_bringup_is_single();

// A modem whose passthrough worked once keeps trying: however many rebuilds a
// stack caught mid-reset refuses, none of them writes the passthrough off
// (a second refusal used to latch it for the session). A teardown during a
// bring-up remembers nothing about the modem either. And a rebuild must not
// leave an indication handler behind: mc.on has no off.
function assert_passthrough_rebuild_edges() {
	let mk = (id) => {
		let m = modem_mbim.create({
			id: id, device: '/dev/' + id, config: {},
			timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
			at: { fx: { read: () => null, glob: () => [] } },
			recovery: { fx: fakefx.create(), state_dir: '/state' },
			deps: { log: () => null, on_event: () => null },
		});
		let pm = passthrough_modem();

		m.mbim = pm;
		return [ m, pm ];
	};
	let seq = [];

	// two refused rebuilds in a row
	let m1_p1 = mk('pt-edge1'), m1 = m1_p1[0], p1 = m1_p1[1];

	push(seq, (next) => m1._ensure_pt(() => {
		p1.forget();
		p1.refuse = true;
		m1.pt.shim.failures = 5;
		m1._ensure_pt((a) => m1._ensure_pt((b) => {
			eq([ a, b ], [ false, false ], 'pt-edge: two rebuilds refused in a row fail');
			ok(!m1._pt_failed, 'pt-edge: ...and the second does not write the passthrough off either');
			p1.refuse = false;
			m1._ensure_pt((c) => {
				eq(c, true, 'pt-edge: the next one, once the modem answers, succeeds');
				eq(p1.ons, 1, 'pt-edge: three bring-ups, one indication handler');
				next();
			});
		}));
	}));

	// a first bring-up that a teardown overtakes: answered after it, and refused after it
	let m2_p2 = mk('pt-edge2'), m2 = m2_p2[0], p2 = m2_p2[1];

	push(seq, (next) => {
		let got = null;

		p2.hold = true;
		m2._ensure_pt((up) => { got = up; });
		p2.hold = false;
		m2.teardown();
		for (let f in p2.held) f();
		p2.held = [];

		uloop.timer(20, () => {
			eq(got, false, 'pt-edge: a bring-up finished after a teardown reports no stack');
			eq(m2.pt, null, 'pt-edge: ...and publishes none into the new session');

			let m3_p3 = mk('pt-edge3'), m3 = m3_p3[0], p3 = m3_p3[1];

			p3.hold = true;
			m3._ensure_pt(() => null);
			p3.hold = false;
			m3.teardown();
			p3.refuse = true;
			for (let f in p3.held) f();

			uloop.timer(20, () => {
				ok(!m3._pt_failed, 'pt-edge: a failure caused by a teardown does not write the passthrough off');
				next();
			});
		});
	});

	// telemetry on a cached 'qmi' rung across a dropped stack: no throw
	let m4_p4 = mk('pt-edge4'), m4 = m4_p4[0], p4 = m4_p4[1];

	push(seq, (next) => m4._ensure_pt(() => {
		m4._dsd_be = 'qmi';
		m4._sig_be = 'qmi';
		p4.forget();
		p4.refuse = true;
		m4.pt.shim.failures = 5;

		let threw = null;

		try {
			m4._refresh_signal(() => {
				ok(true, 'pt-edge: signal on a cached qmi rung completes while the stack is being rebuilt');
				try {
					m4._refresh_data_mode(() => {
						ok(true, 'pt-edge: data mode likewise');
						next();
					});
				} catch (e) { threw = e; next(); }
			});
		} catch (e) { threw = e; next(); }

		uloop.timer(30, () => eq(threw, null, 'pt-edge: telemetry never dereferences a dropped stack'));
	}));

	let run;
	run = (i) => (i < length(seq)) ? seq[i](() => run(i + 1)) : uloop.timer(50, () => uloop.end());
	run(0);
	uloop.run();
}

assert_passthrough_rebuild_edges();

// --- the failure line a human actually reads ---------------------------------
//
// mbim_client hands the command name and the MBIM_STATUS_ERROR to on_error
// (proven in test_mbim_backend); this asserts what modem_mbim then WRITES, and
// it is worth asserting separately because a wrong sprintf produces a line that
// looks fine and says nothing — which is the exact failure this change exists
// to remove. The QMI counterpart is "qmi error (qmi) svc N NAME, counter M"
// (modem.uc); this must read the same way, plus the decoded status.
function assert_error_line_names_the_command() {
	uloop.init();

	let h = handlers();

	// status 21 = MBIM_STATUS_ERROR_INVALID_PARAMETERS (libmbim 1.32.0) — the
	// RM520N-GL answer to a v1-shaped CONNECT while it serves MBIMEx v3
	h.SUBSCRIBER_READY_STATUS = { __error: 21 };
	// a refused ready-state sends init down the PIN path, which the default
	// handler set does not answer — say "no PIN" so the run reaches the
	// assertions instead of dying in the mock
	h.PIN = { pin_type: bc.PIN_TYPE_PIN1, pin_state: bc.PIN_STATE_UNLOCKED,
	          remaining_attempts: 3 };

	let mocke = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: h });
	let lines = [];

	let me = modem_mbim.create({
		id: 'm_errline', device: '/dev/mocke',
		config: { apn: 'internet' },
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5,
		          at_drain: 1, card_poll: 5 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		datapath: { netdev: 'wwan0', fx: fakefx.create(), mux: 'auto' },
		deps: {
			transport_open: mocke.transport_open,
			log: (level, msg) => push(lines, sprintf('%s %s', level, msg)),
			on_event: () => null,
		},
	});

	me.start();

	uloop.timer(60, () => { me.stop(); uloop.end(); });
	uloop.run();

	let errs = filter(lines, (l) => index(l, 'mbim error') >= 0);

	ok(length(errs) > 0, 'error line: a refused command is logged');

	let l = errs[0] ?? '';

	ok(index(l, 'debug ') == 0, 'error line: at debug, like the QMI counterpart');
	ok(index(l, 'mbim error (mbim)') >= 0, 'error line: names the kind');
	ok(index(l, 'basic_connect/SUBSCRIBER_READY_STATUS') >= 0,
		'error line: names the service and the command');
	ok(index(l, 'status 21 (InvalidParameters)') >= 0,
		'error line: the status, decoded — not a bare number');
	ok(index(l, 'counter ') >= 0, 'error line: and the recovery counter, as QMI does');
	// the formatting trap this guards: an unnamed status must not print the
	// empty parentheses that a naive sprintf would leave behind
	ok(index(l, '()') < 0, 'error line: no empty parentheses anywhere');
}

assert_error_line_names_the_command();

// --- a registration that lands DURING the attach diagnostic must not fail ----
//
// The registration timeout now asks LTE Attach Info (and AT+CEER) before it
// reports the failure, which is the point — but asking costs up to seven
// seconds, and the modem can register inside them. The state test that guards
// the timer is a statement about when it FIRED, not about now, so the callback
// has to look again. Reporting a timeout for a modem that had just registered
// would tear down a working session: a far worse bug than the missing
// diagnostic the query adds. Raised by review, 2026-09-20.
function assert_late_registration_survives_the_diagnostic() {
	uloop.init();

	let h = handlers();

	// never registers on its own — the test drives the indication by hand
	h.REGISTER_STATE = { nw_error: 0, register_state: bc.REGISTER_STATE_SEARCHING,
		register_mode: 1, available_data_classes: 0, current_cellular_class: 1,
		provider_id: '', provider_name: '', roaming_text: '', registration_flag: 0 };

	// ...and the attach query is SWALLOWED, so the callback stays outstanding
	// while the registration arrives. That is the window under test.
	h.LTE_ATTACH_INFO = () => null;   /* answered by nobody: the mock swallows it */

	let mock = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: h });
	let failures = [], states = [];
	let m;

	m = modem_mbim.create({
		id: 'm_latereg', device: '/dev/mocklate',
		config: { apn: 'internet' },
		timing: { settle: 1, reg_timeout: 40, backoff_min: 1000, backoff_max: 1000,
		          at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		datapath: { netdev: 'wwan0', fx: fakefx.create(), mux: 'auto' },
		deps: {
			transport_open: mock.transport_open,
			log: () => null,
			on_event: (mm, event, data) => {
				if (event == 'state')
					push(states, data?.state);
				if (event == 'error')
					push(failures, data?.stage ?? '?');
			},
		},
	});

	m.start();

	// past reg_timeout: the timer has fired and the attach query is in flight
	uloop.timer(90, () => {
		// ...and NOW the network answers. Drive the indication the modem would
		// have received, which takes it out of REGISTERING.
		mock.indicate('REGISTER_STATE', { nw_error: 0,
			register_state: bc.REGISTER_STATE_HOME, register_mode: 1,
			available_data_classes: 0x8000, current_cellular_class: 1,
			provider_id: '26201', provider_name: 'Telekom.de',
			roaming_text: '', registration_flag: 0 });
	});

	// well past the attach query's own budget
	uloop.timer(400, () => { m.stop(); uloop.timer(20, () => uloop.end()); });
	uloop.run();

	eq(length(filter(failures, (f) => f == 'registration_timeout')), 0,
		'late-reg: a registration that lands during the diagnostic is not failed');
	ok(index(states, 'REGISTERING') >= 0, 'late-reg: ...and the modem really did wait in REGISTERING');
}

assert_late_registration_survives_the_diagnostic();

// --- the radio hold on MBIM ---------------------------------------------------
//
// A modem with a remote SIM assigned (wwand-rsim) must not register on its own
// card even once. MBIM had no set_opmode, so a held MBIM modem was never
// parked at all: it registered at init and stayed registered, and a daemon
// restart adopted its interfaces into a dial on the local card.

// A modem whose radio state behaves like the real one: the software switch
// persists, the modem registers whenever it is on.
function radio_modem_handlers(st) {
	let h = handlers();

	h.RADIO_STATE = (args, meta) => {
		if (meta.kind == 'set')
			st.on = (args.radio_state == bc.RADIO_STATE_ON);

		return { hw_radio_state: bc.RADIO_STATE_ON,
		         sw_radio_state: st.on ? bc.RADIO_STATE_ON : bc.RADIO_STATE_OFF };
	};
	h.REGISTER_STATE = () => ({ nw_error: 0,
		register_state: st.on ? bc.REGISTER_STATE_HOME : bc.REGISTER_STATE_SEARCHING,
		register_mode: 1, available_data_classes: ext.DATA_CLASS_LTE, current_cellular_class: 1,
		provider_id: st.on ? '26201' : '', provider_name: st.on ? 'Telekom.de' : '',
		roaming_text: '', registration_flag: 0 });
	// asked by a registration timeout (the reject detail) — which is what a
	// held modem must not run into
	h.LTE_ATTACH_INFO = { __error: 9 };

	return h;
}

let reg_ind = (mock, on) => mock.indicate('REGISTER_STATE', { nw_error: 0,
	register_state: on ? bc.REGISTER_STATE_HOME : bc.REGISTER_STATE_SEARCHING,
	register_mode: 1, available_data_classes: on ? ext.DATA_CLASS_LTE : 0, current_cellular_class: 1,
	provider_id: on ? '26201' : '', provider_name: on ? 'Telekom.de' : '',
	roaming_text: '', registration_flag: 0 });

let mk_radio_modem = (id, mock, events) => modem_mbim.create({
	id: id, device: '/dev/' + id,
	config: { apn: 'internet' },
	timing: { settle: 1, reg_timeout: 40, backoff_min: 1000, backoff_max: 1000, at_drain: 1 },
	at: { fx: { read: () => null, glob: () => [] } },
	recovery: { fx: fakefx.create(), state_dir: '/state' },
	datapath: { netdev: 'wwan0', fx: fakefx.create(), mux: 'auto' },
	deps: {
		transport_open: mock.transport_open,
		log: () => null,
		on_event: (mm, event, data) => push(events, event),
	},
});

let radio_sets = (mock) => map(filter(mock.calls, (c) => c.name == 'RADIO_STATE' && c.kind == 'set'),
	(c) => c.args?.radio_state);

// held at init: off right after OPEN, waits, registers once woken
function assert_mbim_hold_at_init() {
	uloop.init();

	let st = { on: true };        // booted with its radio on, as it was left
	let mock = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: radio_modem_handlers(st) });
	let events = [], seen = {};
	let hold = 'rsim: its remote SIM x is not connected yet';
	let m = mk_radio_modem('m_hold', mock, events);

	m.radio_hold = () => hold;
	m.start();

	// several registration timeouts later
	uloop.timer(250, () => {
		let names = map(mock.calls, (c) => c.name);

		seen.state = m.state;
		seen.sets = radio_sets(mock);
		seen.off_first = index(names, 'RADIO_STATE') >= 0 &&
			index(names, 'RADIO_STATE') < index(names, 'DEVICE_CAPS');
		seen.parked = [ m.lowpower_parked, m._plugin_held, m._park_via ];

		hold = null;
		m.set_opmode('online', (e) => {
			seen.wake_err = e;
			reg_ind(mock, true);
		});
	});

	uloop.timer(450, () => { m.stop(); uloop.timer(20, () => uloop.end()); });
	uloop.run();

	eq(seen.off_first, true, 'mbim hold at init: the radio goes off right after OPEN, before the capabilities');
	eq(seen.sets, [ bc.RADIO_STATE_OFF ], 'mbim hold at init: off, and never on behind the hold');
	eq(seen.parked, [ true, true, 'radio' ], 'mbim hold at init: parked over the native switch (no passthrough this early)');
	eq(seen.state, 'REGISTERING', 'mbim hold at init: waits in REGISTERING...');
	eq(length(filter(events, (e) => e == 'error')), 0, '...through several registration timeouts, without a failure');
	eq(seen.wake_err, null, 'mbim hold at init: woken');
	eq(radio_sets(mock), [ bc.RADIO_STATE_OFF, bc.RADIO_STATE_ON ], 'mbim hold at init: ...the way it was parked');
	eq(length(filter(events, (e) => e == 'registered')), 1, 'mbim hold at init: registered once, after the wake');
}

assert_mbim_hold_at_init();

// a burst of register reports while registration is lost: one loss, one
// registration. The state turns REGISTERING only once the radio-state query
// and the preferred-list reads have answered, and a band/RAT change sends
// many reports before that (ddimension/wwand#75).
function assert_mbim_loss_burst() {
	uloop.init();

	let st = { on: true };
	let mock = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: radio_modem_handlers(st) });
	let events = [], seen = {};
	let m = mk_radio_modem('m_burst', mock, events);

	m.start();

	uloop.timer(150, () => {
		seen.ready = m.state;
		seen.queries = length(filter(mock.calls, (c) => c.name == 'RADIO_STATE' && c.kind == 'query'));
		st.on = false;
		for (let i = 0; i < 5; i++)
			reg_ind(mock, false);
	});

	uloop.timer(300, () => {
		seen.lost = length(filter(events, (e) => e == 'deregistered'));
		seen.requery = length(filter(mock.calls, (c) => c.name == 'RADIO_STATE' && c.kind == 'query')) - seen.queries;
		st.on = true;
		reg_ind(mock, true);
	});

	uloop.timer(450, () => {
		seen.final = m.state;
		st.on = false;
		reg_ind(mock, false);
	});

	uloop.timer(600, () => {
		seen.lost2 = length(filter(events, (e) => e == 'deregistered'));
		m.stop();
		uloop.timer(20, () => uloop.end());
	});
	uloop.run();

	eq(seen.ready, 'READY', 'mbim loss burst: READY before the loss');
	eq(seen.lost, 1, 'mbim loss burst: five reports are one loss');
	eq(seen.requery, 1, 'mbim loss burst: ...and start one registration');
	eq(seen.final, 'READY', 'mbim loss burst: READY again once registered');
	eq(seen.lost2, 2, 'mbim loss burst: the next loss is reported again');
}

assert_mbim_loss_burst();

// the park of a running modem: a lost registration is its consequence, the
// wake's registration is reported
function assert_mbim_park_while_ready() {
	uloop.init();

	let st = { on: true };
	let mock = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: radio_modem_handlers(st) });
	let events = [], seen = {};
	let m = mk_radio_modem('m_park', mock, events);

	m.start();

	uloop.timer(150, () => {
		seen.ready = m.state;
		m._pt_opmode = (mode, cb) => cb({ error: 'no_passthrough' });
		m.set_opmode('low_power', (e) => {
			seen.park_err = e;
			reg_ind(mock, false);
		});
	});

	uloop.timer(300, () => {
		seen.parked_state = m.state;
		seen.sets = radio_sets(mock);
		seen.regs = length(filter(events, (e) => e == 'registered'));
		m.set_opmode('online', () => reg_ind(mock, true));
	});

	uloop.timer(450, () => { seen.final = m.state; m.stop(); uloop.timer(20, () => uloop.end()); });
	uloop.run();

	eq([ seen.ready, seen.park_err ], [ 'READY', null ], 'mbim park: a READY modem is parked');
	eq(seen.parked_state, 'READY', 'mbim park: the lost registration is the park\'s consequence, not re-registered');
	eq(seen.sets, [ bc.RADIO_STATE_OFF ], 'mbim park: ...and the radio is not switched back on behind it');
	ok(index(events, 'deregistered') >= 0, 'mbim park: the loss is still reported');
	eq(length(filter(events, (e) => e == 'registered')) - seen.regs, 1,
	   'mbim park: the wake\'s registration is reported as one');
	eq(seen.final, 'READY', 'mbim park: READY again after the wake');
	eq([ m.lowpower_parked, m._wake_pending ], [ false, false ], 'mbim park: nothing pending afterwards');
}

assert_mbim_park_while_ready();

// the transport: the passthrough's DMS first, the native switch without one
// or when DMS refuses, and the wake the way the park went
(() => {
	let m = modem_mbim.create({
		id: 'm_opmode', device: '/dev/mockop', config: {},
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: () => null, on_event: () => null },
	});
	let radio = [], pt = [], err = 'unset';
	let pt_ok = (mode, cb) => { push(pt, mode); cb(null); };

	m.set_opmode('low_power', (e) => { err = e?.error; });
	eq(err, 'unsupported', 'mbim set_opmode: no session, unsupported');

	m.mbim = { destroy: () => null, command: (svc, name, kind, args, cb) => {
		push(radio, args.radio_state);
		cb(null, { hw_radio_state: bc.RADIO_STATE_ON, sw_radio_state: args.radio_state });
	} };
	m.state = 'READY';
	m._pt_opmode = pt_ok;

	m.set_opmode('low_power', () => null);
	eq([ pt, radio, m.lowpower_parked, m._park_via ], [ [ 'low_power' ], [], true, 'dms' ],
	   'mbim set_opmode: parked over the passthrough\'s DMS');
	m.set_opmode('online', () => null);
	eq([ pt, radio, m.lowpower_parked, m._wake_pending ], [ [ 'low_power', 'online' ], [], false, true ],
	   'mbim set_opmode: ...and woken there');

	m._pt_opmode = (mode, cb) => cb({ error: 'no_passthrough' });
	m.set_opmode('low_power', () => null);
	eq([ radio, m._park_via ], [ [ bc.RADIO_STATE_OFF ], 'radio' ], 'mbim set_opmode: no passthrough — the MBIM radio switch');

	pt = [];
	m._pt_opmode = pt_ok;
	m.set_opmode('online', () => null);
	eq([ pt, radio ], [ [], [ bc.RADIO_STATE_OFF, bc.RADIO_STATE_ON ] ],
	   'mbim set_opmode: a radio parked over the switch is woken over the switch');

	radio = [];
	m._pt_opmode = (mode, cb) => cb({ error: 'qmi', code: 1 });
	m.set_opmode('low_power', () => null);
	eq(radio, [ bc.RADIO_STATE_OFF ], 'mbim set_opmode: refused over DMS — the MBIM radio switch');

	radio = [];
	m.lowpower_parked = false;
	m._pt_opmode = (mode, cb) => cb({ error: 'cancelled' });
	m.set_opmode('low_power', (e) => { err = e?.error; });
	eq([ err, radio, m.lowpower_parked ], [ 'cancelled', [], false ],
	   'mbim set_opmode: a session ending meanwhile changes nothing and sends nothing native');
})();

// the recovery ladder's radio cycle leaves a parked radio off: a cycle that
// ends online un-parks it behind the park's back
(() => {
	uloop.init();

	let m = modem_mbim.create({
		id: 'm_cycle', device: '/dev/mockcy', config: {},
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: () => null, on_event: () => null },
	});
	let radio = [], done_action = null;

	m.mbim = { destroy: () => null, command: (svc, name, kind, args, cb) => {
		push(radio, args.radio_state);
		cb(null, { hw_radio_state: bc.RADIO_STATE_ON, sw_radio_state: args.radio_state });
	} };
	m.state = 'READY';
	m.lowpower_parked = true;
	m.counters.proto_ok = 1;          // armed: the modem has answered
	m.counters.attempts = 7;          // the next failure is the opmode-cycle rung
	m.note_connect_failure((a) => { done_action = a; });

	uloop.timer(30, () => uloop.end());
	uloop.run();

	eq([ radio, done_action ], [ [ bc.RADIO_STATE_OFF ], 'opmode_cycle' ],
	   'mbim recovery: the radio cycle of a parked modem does not end online');
})();

// a park left from an earlier init pass (make_fail restarts the same object):
// woken on the way to REGISTERING, the flags go with it
function assert_mbim_reinit_clears_park() {
	uloop.init();

	let st = { on: false };       // parked over the native switch by the earlier pass
	let mock = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: radio_modem_handlers(st) });
	let events = [];
	let m = mk_radio_modem('m_reinit', mock, events);

	m.lowpower_parked = true;
	m._plugin_held = true;
	m._park_via = 'radio';
	m.start();

	uloop.timer(200, () => { m.stop(); uloop.timer(20, () => uloop.end()); });
	uloop.run();

	ok(index(events, 'registered') >= 0, 'mbim re-init: registers once the hold is gone');
	eq([ m.lowpower_parked, m._plugin_held ], [ false, false ], 'mbim re-init: no park left recorded');
}

assert_mbim_reinit_clears_park();

// A held RF-locked modem (fcc_auth quectel): the vendor Radio State = on is a
// radio-on of its own, and sent before the park the modem could register on
// its local card. Held, it waits for the wake, which sends it first and then
// switches the parked radio back on.
function assert_mbim_hold_defers_fcc() {
	uloop.init();

	let st = { on: true, order: [], on_while_held: false };
	let hold = 'rsim: its remote SIM x is not connected yet';
	let h = radio_modem_handlers(st);
	let bc_radio = h.RADIO_STATE;

	h.RADIO_STATE = (args, meta) => {
		if (meta.cid == quectel.commands.RADIO_STATE.cid) {
			push(st.order, 'fcc');
			// the vendor switch turns the radio on — the risk
			st.on = true;
			if (hold)
				st.on_while_held = true;
			return { radio_state: quectel.RADIO_ON };
		}

		if (meta.kind == 'set')
			push(st.order, (args.radio_state == bc.RADIO_STATE_ON) ? 'on' : 'off');

		return bc_radio(args, meta);
	};

	let mock = mbim_mockhub.create({ schemas: [ bc, ext, quectel ], handlers: h });
	let events = [], seen = {};
	let m = mk_radio_modem('m_fcchold', mock, events);

	m.config.fcc_auth = 'quectel';
	m.radio_hold = () => hold;
	m.start();

	uloop.timer(200, () => {
		seen.held_order = [ ...st.order ];
		seen.state = m.state;
		hold = null;
		m.set_opmode('online', () => reg_ind(mock, true));
	});

	uloop.timer(400, () => { m.stop(); uloop.timer(20, () => uloop.end()); });
	uloop.run();

	eq(seen.held_order, [ 'off' ], 'mbim hold + fcc: parked, and no vendor radio-on while held');
	eq(st.on_while_held, false, 'mbim hold + fcc: the radio was never on while held');
	eq(seen.state, 'REGISTERING', 'mbim hold + fcc: the init went on to wait in REGISTERING');
	eq(st.order, [ 'off', 'fcc', 'on' ], 'mbim hold + fcc: the wake unlocks first, then switches the radio on');
	eq(length(filter(events, (e) => e == 'registered')), 1, 'mbim hold + fcc: registered after the wake');
}

assert_mbim_hold_defers_fcc();

// A DMS PARK OUTLIVES THE MODEM OBJECT: a daemon parks over DMS and restarts;
// the new object, held at init, parks over the radio switch and knows nothing
// of the DMS low power — a wake of the switch alone left the modem off.
function assert_mbim_wake_after_restart() {
	uloop.init();

	let st = { on: true, dms: 'online' };
	let h = radio_modem_handlers(st);
	let bc_reg = h.REGISTER_STATE;

	// registers only with both switches on
	h.REGISTER_STATE = (args, meta) => {
		let r = bc_reg(args, meta);

		if (st.dms != 'online') {
			r.register_state = bc.REGISTER_STATE_SEARCHING;
			r.provider_id = '';
		}

		return r;
	};

	let mock = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: h });
	let dms = (mode, cb) => { st.dms = mode; cb(null); };
	let events1 = [], events2 = [], seen = {};
	let m1 = mk_radio_modem('m_restart1', mock, events1);
	let m2 = null, hold = 'rsim: its remote SIM x is not connected yet';

	m1._pt_opmode = dms;
	m1.start();

	uloop.timer(120, () => {
		m1.set_opmode('low_power', () => {
			seen.first = [ m1._park_via, st.dms ];
			m1.stop();               // the daemon restarts

			m2 = mk_radio_modem('m_restart2', mock, events2);
			m2._pt_opmode = dms;
			m2.radio_hold = () => hold;
			m2.start();
		});
	});

	uloop.timer(300, () => {
		seen.second = [ m2.lowpower_parked, m2._park_via, st.on ];
		hold = null;
		m2.set_opmode('online', (e) => {
			seen.wake_err = e;
			reg_ind(mock, st.on && st.dms == 'online');
		});
	});

	uloop.timer(450, () => { m2.stop(); uloop.timer(20, () => uloop.end()); });
	uloop.run();

	eq(seen.first, [ 'dms', 'low_power' ], 'restart: the first object parked over DMS');
	eq(seen.second, [ true, 'radio', false ], 'restart: the second, held at init, over the radio switch');
	eq([ seen.wake_err, st.dms, st.on ], [ null, 'online', true ],
	   'restart: the wake switches BOTH back on — the DMS park of the earlier object too');
	ok(index(events2, 'registered') >= 0, 'restart: ...and the modem registers');
}

assert_mbim_wake_after_restart();

// ...and with NO hold at the new start: the init asks DMS once, and a low
// power an earlier daemon left is switched online — without it the Radio
// State path saw a radio that was on and the modem never registered
function assert_mbim_unheld_start_after_dms_park() {
	uloop.init();

	let st = { on: true, dms: 'online' };
	let h = radio_modem_handlers(st);
	let bc_reg = h.REGISTER_STATE;

	h.REGISTER_STATE = (args, meta) => {
		let r = bc_reg(args, meta);

		if (st.dms != 'online') {
			r.register_state = bc.REGISTER_STATE_SEARCHING;
			r.provider_id = '';
		}

		return r;
	};

	let mock = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: h });
	let set = (mode, cb) => { st.dms = mode; cb(null); };
	let get = (cb) => { push(st.asked, st.dms); cb(null, (st.dms == 'online') ? 0 : 1); };
	let events1 = [], events2 = [], seen = {};
	let m1 = mk_radio_modem('m_unheld1', mock, events1);
	let m2 = null;

	st.asked = [];
	m1._pt_opmode = set;
	m1._pt_get_opmode = get;
	m1.start();

	uloop.timer(120, () => {
		seen.m1_asked = length(st.asked);
		m1.set_opmode('low_power', () => {
			m1.stop();               // the daemon restarts, nothing holds the modem

			m2 = mk_radio_modem('m_unheld2', mock, events2);
			m2._pt_opmode = set;
			m2._pt_get_opmode = get;
			m2.start();
		});
	});

	uloop.timer(300, () => { seen.state = m2.state; m2.stop(); uloop.timer(20, () => uloop.end()); });
	uloop.run();

	eq(seen.m1_asked, 1, 'unheld restart: an unheld init asks DMS once');
	eq(st.dms, 'online', 'unheld restart: the low power the earlier daemon left is switched online');
	eq([ seen.state, index(events2, 'registered') >= 0, index(events2, 'error') ], [ 'READY', true, -1 ],
	   'unheld restart: the modem registers, no failure, no reset needed');

	// a held start does not ask: its radio stays off, the wake does the rest
	uloop.init();

	let asked = 0;
	let mock3 = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: radio_modem_handlers({ on: true }) });
	let m3 = mk_radio_modem('m_heldnoask', mock3, []);

	m3.radio_hold = () => 'rsim: its remote SIM x is not connected yet';
	m3._pt_get_opmode = (cb) => { asked++; cb(null, 0); };
	m3.start();
	uloop.timer(150, () => { m3.stop(); uloop.timer(20, () => uloop.end()); });
	uloop.run();

	eq(asked, 0, 'held start: DMS is not asked (nothing is switched online while held)');
}

assert_mbim_unheld_start_after_dms_park();

// A FAILED WAKE OF AN EARLIER PARK KEEPS THE PARK, and is tried again
function assert_mbim_reinit_wake_fails_once() {
	uloop.init();

	let st = { on: true, dms: 'low_power' };
	let mock = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: radio_modem_handlers(st) });
	let events = [], calls = [], seen = {};
	let m = mk_radio_modem('m_wakefail', mock, events);

	m.lowpower_parked = true;
	m._plugin_held = true;
	m._park_via = 'dms';
	m._pt_opmode = (mode, cb) => {
		push(calls, mode);

		if (length(calls) == 1)
			return cb({ error: 'qmi', code: 1 });

		seen.at_retry = [ m.lowpower_parked, m._park_via ];
		st.dms = mode;
		cb(null);
	};
	m.start();

	uloop.timer(250, () => { seen.final = m.state; m.stop(); uloop.timer(20, () => uloop.end()); });
	uloop.run();

	eq(calls, [ 'online', 'online' ], 'wake fails once: tried again');
	eq(seen.at_retry, [ true, 'dms' ], 'wake fails once: the park and how it was made are kept meanwhile');
	eq([ seen.final, m.lowpower_parked ], [ 'READY', false ], 'wake fails once: woken and registered on the retry');
	eq(length(filter(events, (e) => e == 'error')), 0, 'wake fails once: no failure for one refusal');

	// ...and one that keeps refusing fails the init, bounded
	uloop.init();

	let st2 = { on: true };
	let mock2 = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: radio_modem_handlers(st2) });
	let ev2 = [], n = 0;
	let m2 = mk_radio_modem('m_wakefail2', mock2, ev2);

	m2.lowpower_parked = true;
	m2._park_via = 'dms';
	m2._pt_opmode = (mode, cb) => { n++; cb({ error: 'qmi', code: 1 }); };
	m2.start();

	uloop.timer(200, () => { m2.stop(); uloop.timer(20, () => uloop.end()); });
	uloop.run();

	eq([ n >= 3, index(ev2, 'error') >= 0 ], [ true, true ], 'wake keeps failing: the init fails after its tries');
}

assert_mbim_reinit_wake_fails_once();

// AN UNACKNOWLEDGED RELEASE IS STILL OWED. The real _pt_opmode over a mock QMI
// passthrough: a RELEASE_CID that times out or fails is kept, retried at the
// next use of the stack, given up after its tries, and carried by the release
// burst when the stack is dropped.
function assert_pt_release_owed() {
	uloop.init();

	let rel_mode = 'ok', rel_count = 0;
	let qmock = qmi_mockhub.create({ handlers: {
		SET_OPERATING_MODE: {},
		RELEASE_CID: (a) => {
			rel_count++;
			return (rel_mode == 'timeout') ? null
			     : (rel_mode == 'fail') ? { __error: 1 }
			     : { release: a.release };
		},
	} });
	let pthub = qmock.transport_open('/dev/ptmock_rel', {});
	let ctl = client_mod.create(pthub, ctlmod.default, 0);
	let logs = [];
	let m = modem_mbim.create({
		id: 'm_rel', device: '/dev/mockrel', config: {},
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1, pt_release_ms: 20 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: (l, msg) => push(logs, msg), on_event: () => null },
	});

	m.mbim = { destroy: () => null, command: () => null };
	m.state = 'READY';
	m.pt = { shim: pthub, ctl: ctl };
	m._ensure_pt = (cb) => cb(true);

	let spin = (ms) => { uloop.timer(ms, () => uloop.end()); uloop.run(); };
	let opmode = (mode) => { let r = 'unset'; m._pt_opmode(mode, (e) => { r = e; }); spin(60); return r; };

	eq(opmode('low_power'), null, 'pt release: the set went over the passthrough');
	eq(length(m._pt_unreleased), 0, 'pt release: acknowledged — nothing owed');

	rel_mode = 'timeout';
	opmode('online');
	eq(length(m._pt_unreleased), 1, 'pt release: a release that timed out is still owed');

	rel_mode = 'fail';
	rel_count = 0;
	opmode('low_power');
	// the owed one retried (fails) and the new one (fails)
	eq([ rel_count, length(m._pt_unreleased) ], [ 2, 2 ], 'pt release: retried at the next use; a failed one is owed too');

	rel_mode = 'ok';
	rel_count = 0;
	opmode('online');
	eq([ rel_count, length(m._pt_unreleased) ], [ 3, 0 ], 'pt release: ...and settled once the modem acknowledges');

	// given up after its tries, and said
	rel_mode = 'fail';
	opmode('low_power');
	opmode('online');
	opmode('low_power');
	ok(length(filter(logs, (l) => index(l, 'giving it up') >= 0)) >= 1, 'pt release: given up after its tries, and logged');

	// the burst of a dropped stack carries what is still owed
	rel_mode = 'timeout';
	m._pt_unreleased = [];
	opmode('online');

	let owed = m._pt_unreleased[0]?.cid;

	rel_count = 0;
	m.teardown();
	ok(owed != null && length(filter(qmock.calls, (c) => c.name == 'RELEASE_CID' && c.args?.release?.cid == owed)) >= 2,
	   'pt release: the teardown\'s release burst includes the owed CID');
	eq(length(m._pt_unreleased), 0, 'pt release: ...and nothing is owed on a stack that is gone');
}

assert_pt_release_owed();

// --- the attach cause comes from AT+CEER when MBIM has none ------------------
//
// And that is the normal case, not the exception: MBIM reports the attach
// STATE reliably and leaves NwError empty on most firmware. An RM520N-GL
// answers this query with `detached` and no cause, which tells a reader
// nothing they could not already see — the status page said "searching" and
// "detached" and stopped there. The modem's own extended error report carries
// the reason; asking for it is the same complementarity regdetail.uc already
// relies on for the registration cause (HW-confirmed with a deliberately wrong
// attach APN: "Requested service option not subscribed", 2026-09-20).
function assert_attach_cause_from_ceer(ceer_line, want_text, want_cause, label) {
	uloop.init();

	let h = handlers();

	// the v3 layout with NwError ZERO — present but saying nothing, which is
	// what the hardware does
	h.LTE_ATTACH_INFO = { lte_attach_state: 0, nw_error: 0, ip_type: 1,
		access_string: 'internet', user_name: '', password: '',
		compression: 0, auth_protocol: 0 };

	let mock = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: h });
	let asked = [], got = null, done_ = false;
	let m;

	m = modem_mbim.create({
		id: 'm_ceer', device: '/dev/mockceer',
		config: { apn: 'internet' },
		timing: { settle: 1, reg_timeout: 5000, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		datapath: { netdev: 'wwan0', fx: fakefx.create(), mux: 'auto' },
		deps: {
			transport_open: mock.transport_open,
			log: () => null,
			on_event: (mm, event) => {
				if (event != 'registered' || done_)
					return;

				done_ = true;

				// an AT channel that answers CEER and nothing else
				m.at = {
					send: (cmd, cb) => {
						push(asked, cmd);

						return cb(null, { lines: ceer_line ? [ ceer_line ] : [] });
					},
					close: () => null,
				};

				m._read_attach_info((e, info) => {
					got = info;
					uloop.timer(10, () => uloop.end());
				});
			},
		},
	});

	m.start();
	uloop.timer(3000, () => uloop.end());
	uloop.run();

	ok(index(asked, 'AT+CEER') >= 0, label + ': the modem was asked for its error report');
	eq(got?.state_text, 'detached', label + ': the MBIM attach state is kept');
	eq(got?.apn, 'internet', label + ': ...and the profile it used');
	eq(got?.ceer_text, want_text, label + ': the extended error report is recorded');
	eq(got?.nw_error, want_cause, label + ': ...and a numeric cause only when there is one');
}

// free text: stands on its own, no cause invented for it
assert_attach_cause_from_ceer('+CEER: Requested service option not subscribed',
	'Requested service option not subscribed', null, 'ceer/text');

// a cause number in the text maps through the same 3GPP table the registration
// reject uses
assert_attach_cause_from_ceer('+CEER: EMM cause 33', 'EMM cause 33', 33, 'ceer/cause');

// ...and a modem with nothing to say leaves both null rather than inventing
assert_attach_cause_from_ceer(null, null, null, 'ceer/silent');

// A CARD NOT IN THE MODEM'S OWN SLOT (QMI UIM Remote): MBIM's subscriber
// status names none, and the card's wwand_sim did not match — the interface's
// APN was dialled. The card's own files name it (here over AT), fresh.
{
	let m9 = modem_mbim.create({
		id: 'remote-card', device: '/dev/mock9', config: {},
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: () => null, on_event: () => null },
	});
	let done_ = false;

	m9.mbim = { destroy: () => null, command: (svc, name, op, args, cb) => cb(null, { subscriber_id: '', sim_iccid: '' }) };
	m9.at = { send: (cmd, cb) => cb(null, { lines: [ (cmd == 'AT+CIMI') ? '901280001430235'
		: (cmd == 'AT+QCCID') ? '+QCCID: 89882390000064624748' : 'ERROR' ] }) };
	m9.info = { iccid: null, imsi: null };
	m9.reapply_sim(() => { done_ = true; });

	let t0 = time();
	while (!done_ && time() - t0 < 3)
		uloop.run(50);

	eq([ m9.info.imsi, m9.info.iccid ], [ '901280001430235', '89882390000064624748' ],
	   'remote card on MBIM: its identity read from the card when MBIM names none');
}

// A CARD RE-INITIALISING UNDER A RUNNING MODEM, seen NATIVELY: an eSIM
// enable by somebody else's LPA takes the ready-state out of INITIALIZED. Back
// in time -> nothing; not back -> the eSIM switch's apply (card reset, re-read)
// — on the Basic Connect indication alone, no passthrough, no AT.
function assert_ready_state_reinit(comes_back, label) {
	uloop.init();

	let mock = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: handlers() });
	let resets = 0, refreshed = 0, finished_ = false;
	let m;

	m = modem_mbim.create({
		id: 'm_reinit', device: '/dev/mockreinit', config: { apn: 'internet' },
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1,
		          refresh_end: 30, refresh_apply: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		deps: { transport_open: mock.transport_open, log: () => null,
			on_event: (mm, event, data) => {
				if (event == 'sim_refresh')
					refreshed++;
				if (event != 'registered' || finished_)
					return;

				finished_ = true;
				// a modem with neither the passthrough nor an AT port: the
				// native UICC reset is the only one there is
				m._ensure_uim = (cb) => cb(null);
				m.mbim_uicc = { reset: (cb) => { resets++; cb(null); } };

				mock.indicate('SUBSCRIBER_READY_STATUS', {
					ready_state: bc.READY_STATE_NOT_INITIALIZED,
					subscriber_id: '', sim_iccid: '', ready_info: 0, telephone_numbers_count: 0,
				});

				if (comes_back)
					uloop.timer(5, () => mock.indicate('SUBSCRIBER_READY_STATUS', {
						ready_state: bc.READY_STATE_INITIALIZED,
						subscriber_id: '262011234567890', sim_iccid: '89490200001022832490',
						ready_info: 0, telephone_numbers_count: 0,
					}));

				uloop.timer(150, () => { m.stop(); uloop.timer(20, () => uloop.end()); });
			},
		},
	});

	m.start();
	uloop.timer(3000, () => uloop.end());
	uloop.run();

	ok(finished_, sprintf('%s: the modem came up', label));
	eq(resets, comes_back ? 0 : 1, sprintf('%s: card reset %s', label,
		comes_back ? 'not needed — the card came back on its own' : 'applied natively'));
	ok(comes_back || refreshed >= 1, sprintf('%s: identity re-read after the reset', label));
}

assert_ready_state_reinit(true, 'ready-state reinit/back');
assert_ready_state_reinit(false, 'ready-state reinit/stuck');

// THE RESET WHEN MBIM ITSELF IS WHAT HANGS: no passthrough to send the DMS
// reset over, and no AT engine open yet — the AT port is opened for the one
// write (modem_common.at_reset) instead of answering unsupported_on_backend.
{
	let writes = [];
	let tr = { write: (d) => push(writes, d ?? ''), on_data: (cb) => null,
	           close: () => null, drain: () => null };
	let m10 = modem_mbim.create({
		id: 'hung-mbim', device: '/dev/mock10', config: { tty: '/dev/ttyUSB2' },
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: fakefx.create(), open_transport: () => tr },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: () => null, on_event: () => null },
	});
	let res = null;

	m10.mbim = null;   // the channel that hangs: no passthrough can come up
	m10.reset((e, r) => { res = e ?? r; });

	eq(res, { resetting: true, via: 'at' }, 'hung mbim: the reset goes out over AT');
	ok(length(writes) == 1 && index(writes[0], 'AT+CFUN=1,1') == 0, 'hung mbim: AT+CFUN=1,1 written');
}

// A MODEM A FIRMWARE RESET WOULD STRAND (hwops.firmware_reset_strands: an
// FM350-GL on mtk_t7xx without ACPI _RST, lost until a power cycle after
// AT+CFUN=1,1 — J3455 box, 2026-11-30) gets a radio cycle, never the reset
{
	let writes = [];
	let tr = { write: (d) => push(writes, d ?? ''), on_data: (cb) => null,
	           close: () => null, drain: () => null };
	let m11 = modem_mbim.create({
		id: 't7xx', device: '/dev/mock11', config: { tty: '/dev/ttyUSB2' },
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: fakefx.create(), open_transport: () => tr },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: () => null, on_event: () => null },
		reset_strands: 'mtk_t7xx on PCI 0000:04:00.0 has no ACPI _RST',
	});
	let res = null, reattached = 0, released = 0;

	m11.mbim = null;   // the case that would have gone out over AT above
	m11.reattach = (cb) => { reattached++; cb(null, { ok: true, action: 'reattach' }); };
	m11.with_sessions_released = (why, fn, cb) => { released++; fn((e, r) => cb(e, r, [], [])); };
	m11.reset((e, r) => { res = e ?? r; });

	eq([ reattached, released ], [ 1, 1 ], 'strands: the radio is cycled, sessions released around it');
	eq(writes, [], 'strands: no AT+CFUN=1,1 is written');
	eq([ res?.action, res?.resetting ], [ 'radio_cycle', false ], 'strands: ...and the answer says so');
	ok(index(res?.note ?? '', 'ACPI _RST') >= 0, 'strands: ...with the reason');

	m11.reattach = (cb) => cb({ error: 'mbim' });
	m11.reset((e, r) => { res = e ?? r; });
	eq(res, { error: 'mbim' }, 'strands: a radio cycle that fails is reported, not escalated to a reset');
	eq(writes, [], 'strands: ...still no AT reset');

	// a cycle already running: none started, and none claimed
	reattached = 0;
	m11.reattach = (cb) => { reattached++; cb(null, {}); };
	m11._reattaching = true;
	m11.reset((e, r) => { res = e ?? r; });
	eq([ reattached, res?.action, res?.busy ], [ 0, 'none', true ],
		'strands: a reset during a running cycle starts none and says so');
	m11._reattaching = false;

	m11.lowpower_parked = true;
	m11.reset((e, r) => { res = e ?? r; });
	eq([ reattached, res?.action ], [ 0, 'none' ], 'strands: a parked radio is not switched on by a reset');
}

// NITZ over the MS Voice Extensions service (libmbim 1.32.0
// data/mbim-service-ms-voice-extensions.json): nine guint32, the zone signed
// in practice although declared unsigned
{
	let wire = p32(2026) + p32(10) + p32(3) + p32(11) + p32(56) + p32(7) +
		p32(0xFFFFFF88) + p32(0) + p32(0x20);
	let d = mbimcodec.decode_info(voice.commands.NITZ.notification, wire);

	eq([ d.year, d.month, d.day, d.hour, d.minute, d.second ], [ 2026, 10, 3, 11, 56, 7 ],
		'mbim nitz: the date and time decode from a hand-built buffer');
	eq(voice.tz_minutes(d.tz_offset_min), -120, 'mbim nitz: a zone west of UTC is negative');
	eq(voice.tz_minutes(0xFFFFFFFF), null, 'mbim nitz: 0xFFFFFFFF is no zone, not -1 minute');

	let clocks = [], ons = [], subs = 0, answer = null;
	let m = modem_mbim.create({
		id: 'm_nitz', device: '/dev/mocknitz', config: {},
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: () => null, on_event: () => null,
		        set_clock: (e, tz, src, o) => push(clocks, [ e, tz, src, o?.tolerance ]) },
	});
	let opts_seen = null;

	m.mbim = { destroy: () => null,
		command: (svc, name, kind, args, cb, o) => { opts_seen = o; cb(answer?.err, answer?.data); },
		on: (svc, name, cb) => push(ons, [ svc.service, name ]),
		subscribe_events: () => subs++ };

	// a firmware without the service: no subscription, and no recovery vote
	answer = { err: { error: 'mbim', status: 9 } };
	m._query_nitz();
	eq([ ons, subs, clocks ], [ [], 0, [] ], 'mbim nitz: a refused query subscribes nothing');
	eq(opts_seen?.no_recovery, true, 'mbim nitz: ...and its refusal does not vote on the channel');

	// not yet attached: the modem answers zeros — subscribed, clock untouched
	answer = { data: mbimcodec.decode_info(voice.commands.NITZ.response, p32(0) + p32(0) + p32(0) +
		p32(0) + p32(0) + p32(0) + p32(0xFFFFFFFF) + p32(0) + p32(0)) };
	m._query_nitz();
	eq([ ons, subs, clocks ], [ [ [ voice.service, 'NITZ' ] ], 1, [] ],
		'mbim nitz: an answered query subscribes the indication; zeros set no clock');

	answer = { data: d };
	m._query_nitz();
	eq(length(ons), 1, 'mbim nitz: a second query does not stack a second handler');
	eq(clocks, [ [ 1791028567, -120, 'NITZ', 120 ] ],
		'mbim nitz: a real time reaches set_clock as UTC, with the NITZ tolerance');
	eq(m.network_time?.epoch, 1791028567, 'mbim nitz: ...and is recorded for status');

	m.config = { nitz_time: false };
	m._on_nitz(d);
	eq(length(clocks), 1, 'mbim nitz: nitz_time off leaves the clock alone');
}

// AN UNSET APN IS WRITTEN AS EMPTY, a stale one in the attach contexts is not
// kept (deborah-3, 2026-10-04: an attach APN out of a modem's previous life
// flapped a card) — and an init that saw no interface programs it when the
// first one binds
{
	uloop.init();
	let m = modem_mbim.create({
		id: 'm_attach', device: '/dev/mockat', config: {},
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: () => null, on_event: () => null },
	});
	let sets = [], radio = [];
	m.mbim = { destroy: () => null,
		command: (svc, name, kind, args, cb) => {
			if (name == 'LTE_ATTACH_CONFIG')
				return cb(null, { contexts: [ { roaming: ext.ROAMING_HOME, access_string: 'stale', ip_type: 3 } ] });
			if (name == 'RADIO_STATE')
				push(radio, args.radio_state);
			cb(null, { hw_radio_state: 1, sw_radio_state: args?.radio_state ?? 1 });
		},
		command_raw: (svc, cid, info, cb) => { push(sets, info); cb(null); },
	};
	m.state = 'READY';

	let done_at = 0;
	m.contexts = [];
	m._apply_attach(() => done_at++);
	eq([ done_at, m._attach_pending, length(sets) ], [ 1, true, 0 ],
		'mbim attach: no interface bound yet -> pending, nothing written');

	let ctx = { config: {}, modem: m, modem_event: () => null };
	m.attach_context(ctx);
	uloop.timer(30, () => uloop.end());
	uloop.run();
	eq(length(sets), 1, 'mbim attach: the first interface to bind programs it');
	ok(length(sets) && index(sets[0], "s\x00t\x00a\x00l\x00e\x00") < 0,
		'mbim attach: ...with the empty APN, the stale one is gone');
	eq(m._attach_pending, false, 'mbim attach: ...and only once');
}

// USSD: ussd.uc names the action, the modem puts MbimUssdAction on the wire
// (0 initiate, 1 continue, 2 cancel; libmbim mbim-enums.h); an unknown name
// sends nothing
{
	let m = modem_mbim.create({
		id: 'm_ussd', device: '/dev/mockat', config: {},
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: () => null, on_event: () => null },
	});
	let actions = [], bad;

	m.mbim = { destroy: () => null,
		command_raw: (svc, cid, info, cb) => { push(actions, struct.unpack('<I', info)[0]); cb('x'); } };

	for (let a in [ 'initiate', 'continue', 'cancel' ])
		m.mbim_ussd.set(a, 15, '', () => null);

	m.mbim_ussd.set(2, 15, '', (err) => { bad = err; });
	eq(actions, [ 0, 1, 2 ], 'mbim ussd: the action names on the wire');
	eq(bad?.error, 'invalid_action', 'mbim ussd: a raw number is refused, nothing sent');
}

// --- option modes (#75) -------------------------------------------------------
// Over the QMI passthrough's NAS when there is one, as ModemManager 1.24.0
// does; the Register State DataClass only without it, CUSTOM in place of the
// class it stands for (ModemManager's denormalize). The mock modem keeps
// what a set sends minus the bits it drops (or nothing, told to ignore it),
// and answers the set with the state after it, as a real one does. `o.nas`
// gives the modem a passthrough NAS holding that mode preference.
function run_modes(label, o) {
	uloop.init();

	let x55 = ext.DATA_CLASS_UMTS | ext.DATA_CLASS_HSDPA | ext.DATA_CLASS_HSUPA |
		ext.DATA_CLASS_LTE | ext.DATA_CLASS_5G_NSA | ext.DATA_CLASS_CUSTOM;
	let caps = o.caps ?? x55;
	let st = { pref: o.pref ?? caps };
	let h = handlers();

	h.DEVICE_CAPS = { ...h.DEVICE_CAPS, data_class: caps, custom_data_class: o.custom ?? '5G UWB',
		hardware_info: 'Qualcomm Snapdragon X55 5G' };

	let reg = h.REGISTER_STATE;

	h.REGISTER_STATE = (args, meta) => {
		if (meta.kind == 'set' && !o.ignore_set)
			st.pref = args.data_class & ~(o.drop ?? ext.DATA_CLASS_5G_SA);

		let r = { ...reg, register_mode: o.manual ? bc.REGISTER_MODE_MANUAL : bc.REGISTER_MODE_AUTOMATIC };

		if (o.manual)
			r.provider_id = '24008';

		r.preferred_data_classes = st.pref;

		return r;
	};

	// a v1 modem: the handshake agreed no extensions, so the reply has no
	// PreferredDataClasses (the mock would encode an absent field as 0)
	let mock = mbim_mockhub.create({ schemas: [ bc, ext ], handlers: h,
		mbimex_version: o.v1 ? 0 : 0x0300 });
	let seen = null;

	// Ends the run once the checks have their data: at `registered` (and the
	// native selection's answer, when asked for), not after a fixed time. A
	// fixed 400 ms failed about one run in six on a loaded host, with `seen`
	// still null and every check of the block red. The 5 s cap only ends a
	// run that never registers.
	let done = false;
	let m;
	let finish = () => {
		if (done)
			return;

		done = true;
		m.stop();
		uloop.timer(20, () => uloop.end());
	};
	m = modem_mbim.create({
		id: 'm_modes_' + label, device: '/dev/mock_modes_' + label,
		config: { apn: 'internet', modes: o.modes },
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		datapath: { netdev: 'wwan0', fx: fakefx.create(), mux: 'auto' },
		deps: {
			transport_open: mock.transport_open,
			log: () => null,
			on_event: (mm, event) => {
				if (event != 'registered' || seen)
					return;

				seen = {
					sets: map(filter(mock.calls, (c) => c.name == 'REGISTER_STATE' && c.kind == 'set'),
						(c) => c.args),
					warnings: filter(mm.config_warnings ?? [], (w) => w.check == 'mode_preference'),
					dc: mm._modes_data_class,
				};

				if (o.netsel)
					mm.native_register(null, (e) => { seen.netsel = e; uloop.timer(20, finish); });
				else
					uloop.timer(20, finish);
			},
		},
	});

	let nas_sets = [];

	if (o.nas)
		m.with_nas = (cb) => cb({
			request: (name, args, rcb) => {
				if (name == 'GET_SYSTEM_SELECTION_PREFERENCE')
					return rcb(null, { mode_preference: o.nas.mode_preference });

				// the other NAS readers of the bring-up get an empty answer
				if (name != 'SET_SYSTEM_SELECTION_PREFERENCE')
					return rcb(null, {});

				push(nas_sets, args);
				o.nas.mode_preference = args.mode_preference;
				rcb(o.nas.fail ? { error: 'qmi', code: 1 } : null, {});
			},
		});

	m.start();
	uloop.timer(5000, finish);
	uloop.run();

	if (seen)
		seen.nas_sets = nas_sets;

	return seen ?? { sets: null, warnings: null };
}

{
	let LTE_NR = ext.DATA_CLASS_LTE | ext.DATA_CLASS_5G_NSA | ext.DATA_CLASS_CUSTOM;
	let auto = (dc) => ({ provider_id: null, register_action: bc.REGISTER_ACTION_AUTOMATIC, data_class: dc });
	let NAS_LTE_NR = nasmod.MODE_BITS.lte | nasmod.MODE_BITS.nr5g;

	// without a passthrough: ModemManager's mask, CUSTOM for the 5G SA it
	// stands for on an X55 whose caps list 5G_NSA ("5G UWB")
	let r = run_modes('x55', { modes: 'lte,nr5g' });
	// the empty provider id of an automatic set decodes as null in the mock
	eq(r.sets, [ auto(LTE_NR) ], 'mbim modes: no passthrough: lte,nr5g goes out with CUSTOM for the class it stands for');
	eq([ r.warnings, r.dc ], [ [], LTE_NR ], 'mbim modes: ...read back as held, the mask kept for a network selection');

	r = run_modes('held', { modes: 'lte,nr5g', pref: LTE_NR });
	eq(r.sets, [], 'mbim modes: a modem already on them is not re-registered');

	// "all" on a 4G-only modem (ddimension/wwand#4): it holds every class its
	// caps name, so neither path re-registers it at each start
	let lte_only = { caps: ext.DATA_CLASS_UMTS | ext.DATA_CLASS_LTE };
	r = run_modes('all4g', { ...lte_only, modes: 'all', pref: ext.DATA_CLASS_UMTS | ext.DATA_CLASS_LTE });
	eq([ r.sets, r.warnings ], [ [], [] ], 'mbim modes: "all" on a 4G-only modem holding its classes: no set, no warning');
	r = run_modes('all4g_nas', { ...lte_only, modes: 'all',
		nas: { mode_preference: nasmod.MODE_BITS.umts | nasmod.MODE_BITS.lte } });
	eq(r.nas_sets, [], 'mbim modes: passthrough: "all" on a 4G-only modem holding its RATs: no NAS write');

	// F0.1.0.0.9 caps ("5G" without 5G_NSA in the caps: CUSTOM = NSA)
	let f01 = { caps: ext.DATA_CLASS_UMTS | ext.DATA_CLASS_HSDPA | ext.DATA_CLASS_HSUPA |
		ext.DATA_CLASS_LTE | ext.DATA_CLASS_CUSTOM, custom: '5G' };

	r = run_modes('f01', { ...f01, modes: 'nr5g' });
	eq(r.sets, [ auto(ext.DATA_CLASS_5G_SA | ext.DATA_CLASS_CUSTOM) ],
		'mbim modes: no passthrough: nr5g is CUSTOM for NSA plus the SA bit, as ModemManager sends it');

	// with a passthrough: the NAS mode preference, never the DataClass
	r = run_modes('nas', { ...f01, modes: 'lte,nr5g', nas: { mode_preference: nasmod.MODE_BITS.lte |
		nasmod.MODE_BITS['td-scdma'] | nasmod.MODE_BITS.nr5g } });
	eq(r.sets, [], 'mbim modes: passthrough: no Register State set at all');
	eq(r.nas_sets, [ { mode_preference: NAS_LTE_NR, change_duration: 1 } ],
		'mbim modes: passthrough: lte,nr5g is the NAS mode preference lte|5gnr — the td-scdma CUSTOM had added goes');
	eq([ r.warnings, r.dc ], [ [], ext.DATA_CLASS_LTE | ext.DATA_CLASS_5G_SA | ext.DATA_CLASS_CUSTOM ],
		'mbim modes: passthrough: no warning; a native selection without the passthrough would still send the modes, not 0');

	// td-scdma has no MBIM class: a native selection would widen the modes
	// to "any" or drop it, so it refuses
	r = run_modes('nas_tds', { ...f01, modes: 'td-scdma', netsel: true, nas: { mode_preference: NAS_LTE_NR } });
	eq(r.nas_sets, [ { mode_preference: nasmod.MODE_BITS['td-scdma'], change_duration: 1 } ],
		'mbim modes: passthrough: td-scdma is written over NAS');
	eq(r.netsel?.error, 'modes_not_mbim', 'mbim modes: ...and a native selection refuses rather than send 0');

	r = run_modes('nas_held', { ...f01, modes: 'lte,nr5g', pref: LTE_NR, nas: { mode_preference: NAS_LTE_NR } });
	eq([ r.sets, r.nas_sets ], [ [], [] ], 'mbim modes: passthrough: already held, nothing written');

	r = run_modes('nas_fail', { ...f01, modes: 'lte', nas: { mode_preference: NAS_LTE_NR, fail: true } });
	eq(length(r.warnings), 1, 'mbim modes: passthrough: a refused write is reported');

	r = run_modes('manual', { modes: 'lte', manual: true });
	eq(r.sets, [ { provider_id: '24008', register_action: bc.REGISTER_ACTION_MANUAL, data_class: ext.DATA_CLASS_LTE } ],
		'mbim modes: a manually selected network stays selected');

	r = run_modes('ignored', { modes: 'lte', ignore_set: true });
	eq(length(r.sets), 1, 'mbim modes: a firmware that keeps its own is written once');
	eq(map(r.warnings, (w) => w.actual), [ 'umts,lte,nr5g' ],
		'mbim modes: ...and reported with what it kept');

	r = run_modes('v1', { modes: 'lte', v1: true });
	eq(r.sets, [], 'mbim modes: without PreferredDataClasses nothing is sent blind');
	eq(length(r.warnings), 1, 'mbim modes: ...and, with no passthrough either, reported as not applied');

	r = run_modes('unset', { modes: null });
	eq([ r.sets, r.warnings ], [ [], [] ], 'mbim modes: unset, the modem keeps its own');
}

// --- a forced AT tunnel runs the init list too (#75) -------------------------
// `option at_over_mbim` hands the modem its AT engine without a tty; the init
// steps (here the 5G NR mode of a T99W175) must run there as on a tty.
{
	uloop.init();

	let h = handlers();
	let sent = [];

	let mock;

	h.DEVICE_CAPS = { ...h.DEVICE_CAPS, firmware_info: 'T99W175.F0.1.0.0.9.SC.005' };
	h.AT_COMMAND = (args, meta) => {
		// the raw request bytes, as the mock recorded them: the AT line
		let line = trim(replace(sprintf('%s', mock.calls[length(mock.calls) - 1].info ?? ''), /\r/g, ''));

		push(sent, line);

		if (line == 'AT^NR5G_MODE?')
			return { __raw: sprintf("\r\n^NR5G_MODE:%d\r\n\r\nOK\r\n", (index(sent, 'AT^NR5G_MODE=2') >= 0) ? 2 : 1) };

		return { __raw: "\r\nOK\r\n" };
	};

	mock = mbim_mockhub.create({ schemas: [ bc, ext, fibocom ], handlers: h, mbimex_version: 0x0300 });
	let m = modem_mbim.create({
		id: 'm_aom', device: '/dev/mock_aom',
		config: { apn: 'internet', at_over_mbim: 'fibocom', nr5g_mode: 'sa' },
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		datapath: { netdev: 'wwan0', fx: fakefx.create(), mux: 'auto' },
		deps: { transport_open: mock.transport_open, log: () => null, on_event: () => null },
	});

	m.start();
	uloop.timer(400, () => { m.stop(); uloop.timer(20, () => uloop.end()); });
	uloop.run();

	ok(index(sent, 'AT^NR5G_MODE=2') >= 0, 'at_over_mbim: the forced tunnel runs the init list (nr5g_mode sa written)');
	eq(filter(m.config_warnings ?? [], (w) => w.check == 'nr5g_mode'), [], 'at_over_mbim: ...and the T99W175 is recognised');
}

// RAW MBIM COMMAND (wwandctl mbim): a refusal is an answer, the QMI
// passthrough cannot be reached from here (its never-SYNC block sits in
// qmi_over_mbim.send, which this path would pass by)
{
	uloop.init();
	let m = modem_mbim.create({
		id: 'm_raw', device: '/dev/mockat', config: {},
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },
		recovery: { fx: fakefx.create(), state_dir: '/state' },
		deps: { log: () => null, on_event: () => null },
	});
	let got = [], calls = [];
	let take = (e, r) => push(got, e ?? r);

	m.mbim = null;
	m.mbim_raw({ service: 'basic_connect', cid: 1, kind: 'query' }, take);

	m.mbim = { opened: true, destroy: () => null,
		command_raw: (svc, cid, info, cb, opts) => {
			push(calls, [ svc, cid, info, opts.cmd_type, opts.no_recovery, opts.keep_info ]);
			if (cid == 1)
				return cb(null, "\xab");
			if (cid == 2)
				return cb({ error: 'mbim', status: 9, info: "\x6a\x82" }, null);
			cb({ error: 'timeout' }, null);
		},
	};
	m.mbim_raw({ service: 'nope', cid: 1 }, take);
	m.mbim_raw({ service: 'qmi_passthrough', cid: 1 }, take);
	m.mbim_raw({ service: 'basic_connect', cid: 1, kind: 'query', info: '' }, take);
	m.mbim_raw({ service: 'ms_uicc_low_level', cid: 2, kind: 'set', info: "\x01" }, take);
	m.mbim_raw({ service: 'basic_connect', cid: 3 }, take);

	eq(map(slice(got, 0, 3), (g) => g.error), [ 'not_ready', 'invalid_service', 'refused' ],
		'mbim raw: not open, an unknown service, and the QMI passthrough are refused before sending');
	eq(got[3], { status: 0, status_name: mbimcodec.status_name(0), info: "\xab" }, 'mbim raw: a success with its buffer');
	eq(got[4], { status: 9, status_name: mbimcodec.status_name(9), info: "\x6a\x82" },
		'mbim raw: a failure status is an answer, with the buffer that came along');
	eq(got[5]?.error, 'timeout', 'mbim raw: no answer is the error');
	eq(map(calls, (c) => [ c[1], c[3], c[4], c[5] ]),
		[ [ 1, mbimcodec.CMD_QUERY, true, true ], [ 2, mbimcodec.CMD_SET, true, true ], [ 3, mbimcodec.CMD_QUERY, true, true ] ],
		'mbim raw: query or set as asked, outside recovery, the refusal buffer kept');
	eq(calls[0][0], 'a289cc33-bcbb-8b4f-b6b0-133ec2aae6df', 'mbim raw: the service by its UUID');
}

done('test_modem_mbim');
