// wwand tests — native-MBIM telemetry backend (mbim_backend.uc).
//
// Drives each backend op against a real mbim_client wired to the MBIM mock hub.
// The array-bearing responses (Base Stations Info, v2 Signal State) use the mock
// __raw path with hand-built InformationBuffers in the true MBIMEx ms-struct /
// ms-struct-array wire layout (encode_info can't produce them), mirroring
// test_mbim.uc build_ipcfg. Each op is asserted to produce the QMI-shaped
// self.signal / self.cells the daemon already renders.

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as uloop from 'uloop';
import * as struct from 'struct';
import * as mbim from 'wwand/codec/mbim.uc';
import * as mbim_client from 'wwand/mbim_client.uc';
import * as mbim_mockhub from './lib/mbim_mockhub.uc';
import * as backend from 'wwand/mbim_backend.uc';
import * as bc from 'wwand/codec/mbim_schema/basic_connect.uc';
import * as ext from 'wwand/codec/mbim_schema/ms_basic_connect_ext.uc';
import * as fibocom from 'wwand/codec/mbim_schema/fibocom.uc';
import * as compal from 'wwand/codec/mbim_schema/compal.uc';

uloop.init();

function p32(v) { return chr(v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff); }

// UTF-16LE of an ASCII string (no terminator), plus 4-byte padding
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

// --- InformationBuffer builders ---------------------------------------------

// MBIMEx v2 Signal State: 5 u32 fixed + RsrpSnr ms-struct-array pointer
// (offset,size) at 20 -> [count][ {Rsrp,Snr,RsrpThr,SnrThr,SystemType} x N ].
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

// one MBIMEx variable cell struct: a ProviderId string descriptor (offset+len,
// relative to struct start) then the scalar fields; string data appended.
function cell_struct(provider, scalars) {
	let fixed_len = 8 + length(scalars) * 4;   // provider desc + scalars
	let pstr = provider ? u16le(provider) : '';
	let poff = length(pstr) ? fixed_len : 0;
	let fixed = p32(poff) + p32(length(pstr));
	for (let s in scalars)
		fixed += p32(s);
	return pad4(fixed + pstr);
}

// NR serving struct has a guint64 Nci and a trailing guint64 TimingAdvance
function nr_serving_struct(provider, nci, pci, nrarfcn, tac, rsrp, rsrq, sinr) {
	let fixed_len = 8 + 8 + 4 * 6 + 8;   // provider + nci + 6 u32 + ta(u64) = 48
	let pstr = u16le(provider);
	let fixed = p32(fixed_len) + p32(length(pstr)) +
		struct.pack('<Q', nci) +
		p32(pci) + p32(nrarfcn) + p32(tac) + p32(rsrp) + p32(rsrq) + p32(sinr) +
		struct.pack('<Q', 0);
	return pad4(fixed + pstr);
}

// Base Stations Info (v3): 96-byte fixed part (SystemType, SystemSubType, then
// 11 ms-struct/array pointers) + appended data regions.
// m: optional metric overrides. The NR triple on the wire is CODED INDICES,
// not dB — rsrp 66 means -156+66 = -90 dBm, rsrq 32 means -43+32 = -11 dB,
// sinr 43 means -23+43 = 20 dB (libmbim 1.32.0, mbimcli-ms-basic-connect-
// extensions.c:1410-1412). The LTE pair in the same message is signed dBm
// (:1346-1347). Two conventions in one message is the whole trap, so the
// fixture spells both out rather than echoing whatever the decoder does.
function build_base_stations(m) {
	m ??= {};
	let lte_serv = cell_struct('26201', [ 12345678, 1300, 42, 0x1234,
		m.lte_rsrp ?? -95, m.lte_rsrq ?? -10, 0 ]);
	let lte_neigh = cell_struct('', [ 0, 1300, 99, 0, -105, -14 ]);
	let nr_serv = nr_serving_struct('26201', 0x0000000100000002, 7, 632448, 0x5678,
		m.nr_rsrp ?? 66, m.nr_rsrq ?? 32, m.nr_sinr ?? 43);

	let base = 96;
	let lte_serv_off = base;
	let lte_neigh_off = lte_serv_off + length(lte_serv);
	let nr_serv_off = lte_neigh_off + 4 + length(lte_neigh);

	// fixed pointer table (offset -> [off,size]); everything else zeroed
	let ptrs = {};
	ptrs[32] = [ lte_serv_off, length(lte_serv) ];          // LteServingCell
	ptrs[64] = [ lte_neigh_off, 4 + length(lte_neigh) ];    // LteNeighboringCells
	ptrs[80] = [ nr_serv_off, 4 + length(nr_serv) ];        // NrServingCells

	let fixed = '';
	for (let off = 0; off < base; off += 4) {
		if (off == 0)      fixed += p32(ext.DATA_CLASS_LTE | ext.DATA_CLASS_5G_SA); // SystemType
		else if (off == 4) fixed += p32(0);                                        // SystemSubType
		else if (ptrs[off]) fixed += p32(ptrs[off][0]) + p32(ptrs[off][1]);        // pointer lo
		else if (ptrs[off - 4]) continue;   // hi word already written by the pair
		else fixed += p32(0);
	}

	let data = lte_serv + p32(1) + lte_neigh + p32(1) + nr_serv;
	return fixed + data;
}

// The same content in the v1 layout: no SystemSubType, so every pointer after
// SystemType sits 4 bytes earlier, and there are no NR arrays at all (libmbim
// 1.32.0, mbim-service-ms-basic-connect-extensions.json vs -v3.json).
function build_base_stations_v1(neigh_earfcn) {
	let lte_serv = cell_struct('26201', [ 12345678, 1300, 42, 0x1234, -95, -10, 0 ]);
	let lte_neigh = cell_struct('', [ 0, neigh_earfcn ?? 1300, 99, 0, -105, -14 ]);

	let base = 76;   // SystemType + 4 ms-structs + 5 array pointers
	let lte_serv_off = base;
	let lte_neigh_off = lte_serv_off + length(lte_serv);

	let ptrs = {};
	ptrs[28] = [ lte_serv_off, length(lte_serv) ];        // LteServingCell
	ptrs[60] = [ lte_neigh_off, 4 + length(lte_neigh) ];  // LteNeighboringCells

	let fixed = '';
	for (let off = 0; off < base; off += 4) {
		if (off == 0)       fixed += p32(ext.DATA_CLASS_LTE);
		else if (ptrs[off]) fixed += p32(ptrs[off][0]) + p32(ptrs[off][1]);
		else if (ptrs[off - 4]) continue;
		else fixed += p32(0);
	}

	return fixed + lte_serv + p32(1) + lte_neigh;
}

// --- client harness ----------------------------------------------------------

function make_mc(schema, handlers, hooks, opts) {
	// opts.schemas when the case needs more than one service registered — the
	// MBIMEx VERSION cid lives in the extensions schema, not in basic connect
	let mock = mbim_mockhub.create({ schema: schema, schemas: opts?.schemas,
		handlers: handlers, mbimex_version: opts?.mbimex_version });
	let mc = mbim_client.create(mock, hooks ?? {});
	mock.transport_open('/dev/mock', {
		on_raw: (hub, msg) => { let dec = mbim.decode(msg); if (dec) mc.on_message(dec); },
		on_gone: () => null,
	});
	return mc;
}

// --- no_recovery: an optional tunnel must not vote on the channel's health ----
//
// A vendor CID this firmware does not implement answers a non-success status,
// and mbim_client reported every one of those to the recovery hook. The
// QMI-over-MBIM passthrough is the case that bit: an RM520F-GL answers status 2
// to every request through it, once per telemetry tick, while its MBIM is
// working perfectly — and the ladder counted its way toward a repower and a
// reboot (ddimension/wwand#30).
//
// The mock answers a service/cid it knows no schema for with a non-zero status,
// which is exactly the shape of that firmware's refusal. It answers inline, so
// no timer is needed — and must not be used: the scenario chain below ends the
// uloop, and a timer racing that would simply never fire.
(function() {
	let errs = 0;
	let mc = make_mc([], {}, { on_error: () => { errs++; } });
	let unknown = '00000000-0000-0000-0000-0000000000ff';

	// chained through the REPLY callbacks, not timers: the mock delivers on the
	// next uloop iteration, and a timer would race the uloop.end() the scenario
	// chain below issues — which is how an earlier version of this simply never
	// ran and reported two fewer checks with no failures.
	mc.command_raw(unknown, 1, '', () => {
		eq(errs, 1, 'no_recovery: a plain vendor-CID failure still reports to recovery');

		mc.command_raw(unknown, 1, '', () => {
			eq(errs, 1, 'no_recovery: ...and with the flag it does not');
		}, { no_recovery: true });
	});
})();

// --- a failure must say what failed ------------------------------------------
//
// The QMI client reports the failing message to the recovery hook, and modem.uc
// logs it ("qmi error (qmi) svc N NAME"). MBIM reported nothing but the kind,
// so every failure in the log read "mbim proto error (mbim)" — identical
// whether the SIM was missing, the channel wedged, or the buffer had the wrong
// shape. That is how a v1-shaped CONNECT sent to a modem serving MBIMEx v3
// layouts presented as an anonymous status 21, and it cost a day to place
// (HW, RM520N-GL, 2026-09-19). The client must now name the command and pass
// the MBIM_STATUS_ERROR through.
(function() {
	let seen = [];
	// status 21 = MBIM_STATUS_ERROR_INVALID_PARAMETERS, the RM520N-GL answer
	let sch = { service: bc.service, commands: { CONNECT: bc.commands.CONNECT } };
	let mc = make_mc(sch, { CONNECT: { __error: 21 } },
		{ on_error: (c, kind, what, status) => push(seen, [ kind, what, status ]) });

	mc.command(sch, 'CONNECT', 'set', { session_id: 0 }, () => {
		eq(length(seen), 1, 'named errors: the failure reached the recovery hook');
		eq(seen[0]?.[0], 'mbim', 'named errors: kind');
		eq(seen[0]?.[1], 'basic_connect/CONNECT',
			'named errors: the service and the command, not just "mbim"');
		eq(seen[0]?.[2], 21, 'named errors: the MBIM_STATUS_ERROR comes through');
		eq(mbim.status_name(seen[0]?.[2]), 'InvalidParameters',
			'named errors: ...and it decodes to the name that explains the v3 bug');

		// command_raw has no schema to name, so it names the service and the
		// bare CID — the passthrough and the vendor AT tunnels both land here
		let seen2 = [];
		let mc2 = make_mc([], {},
			{ on_error: (c, kind, what, status) => push(seen2, [ kind, what, status ]) });

		mc2.command_raw('00000000-0000-0000-0000-0000000000ff', 7, '', () => {
			eq(seen2[0]?.[1], '00000000-0000-0000-0000-0000000000ff/cid 7',
				'named errors: a schemaless command names its service UUID and CID');
			ok(seen2[0]?.[2] != null, 'named errors: ...and carries a status');

			// ...unless the caller knows better and says so. The v3 CONNECT
			// goes out through command_raw, so without this the one failure
			// the named logging was built for would log as 'cid 12'.
			mc2.command_raw('00000000-0000-0000-0000-0000000000ff', 12, '', () => {
				eq(seen2[1]?.[1], '00000000-0000-0000-0000-0000000000ff/CONNECT',
					'named errors: opts.name wins over the bare CID');
			}, { name: 'CONNECT' });
		});
	});
})();

// --- an out-of-contract version answer leaves BOTH sides on v1 --------------
//
// The client accepts a version answer only if the MBIM version echoes and the
// extended version is non-zero and not above what it asked for (mbim_client.uc
// open()). A modem answering outside that contract gets v1 — and everything
// that follows must be read as v1, or the layouts silently disagree. This is
// end-to-end on purpose: it is the pairing of the two sides that matters, and
// an earlier mock that recorded its CONFIGURED version rather than its ANSWERED
// one made exactly this case decode garbage.
(function() {
	let sch = { service: bc.service,
		commands: { SUBSCRIBER_READY_STATUS: bc.commands.SUBSCRIBER_READY_STATUS } };

	// 0x0400 is above the 3.0 the client asks for -> it must refuse the offer
	let mc = make_mc(sch, {
		VERSION: { __raw: struct.pack('<HH', 0x0100, 0x0400) },
		SUBSCRIBER_READY_STATUS: {
			ready_state: 1, subscriber_id: '262011234567890',
			sim_iccid: '89490200001022832490', ready_info: 0,
			telephone_numbers_count: 0,
		},
	}, {}, { schemas: [ sch, ext ] });

	mc.open(() => {
		eq(mc.mbimex_version, 0, 'version contract: an answer above the request is refused');

		mc.command(sch, 'SUBSCRIBER_READY_STATUS', 'query', {}, (err, d) => {
			eq(err, null, 'version contract: the query still works');
			eq(d?.subscriber_id, '262011234567890',
				'version contract: ...and reads the v1 layout, whole');
			eq(d?.flags, null, 'version contract: no v3 field is invented');
		});
	});
})();

// --- half-assembled fragments are not kept forever --------------------------
//
// An incomplete set is only ever cleaned up by the request timeout, and that
// reaches exactly one key: the COMMAND_DONE of a transaction we are waiting on.
// An INDICATION that starts fragmented and never finishes (transaction 0, or
// any id the modem invents) simply stayed — one entry per id, each holding its
// bytes. Neither the count nor the size had a ceiling. Not a large number in
// practice; unbounded is the part that matters in a daemon meant to run for
// months. Found by review, 2026-09-20.
(function() {
	let mc = make_mc([], {}, {});

	// a fragment 0 of a set that never completes, under many transaction ids
	let start = (txn) => mc.on_message({
		type: mbim.MSG_INDICATE_STATUS, txn: txn, service: bc.service, cid: 1,
		frag_total: 4, frag_index: 0, info: 'AAAA',
	});

	for (let i = 1; i <= 40; i++)
		start(i);

	let n = 0;
	for (let k, v in mc.frags) n++;

	ok(n <= 8, sprintf('frags: the table is capped (%d sets held, not 40)', n));

	// destroy takes the rest with it — the buffers belong to a channel that is
	// going away, and nothing was clearing them
	mc.destroy();

	let after = 0;
	for (let k, v in mc.frags) after++;

	eq(after, 0, 'frags: destroy() drops the half-assembled buffers');

	// ...and one set cannot grow without limit either
	let mc2 = make_mc([], {}, {});
	let big = '';
	for (let i = 0; i < 4096; i++) big += 'xxxxxxxxxxxxxxxx';   // 64 KiB

	mc2.on_message({ type: mbim.MSG_INDICATE_STATUS, txn: 7, service: bc.service,
		cid: 1, frag_total: 4, frag_index: 0, info: big });
	mc2.on_message({ type: mbim.MSG_INDICATE_STATUS, txn: 7, service: bc.service,
		cid: 1, frag_total: 4, frag_index: 1, info: big });

	let held = 0;
	for (let k, v in mc2.frags) held++;

	eq(held, 0, 'frags: a set past the byte ceiling is dropped, not grown');
})();

// --- no_recovery works on a SCHEMA'D command too -----------------------------
//
// It only ever worked on command_raw. The schema path reported every refusal
// to the recovery hook, so an OPTIONAL command a firmware has not implemented
// counted against the control channel and drove the hardware ladder toward a
// repower — for a command nothing depends on. The MBIMEx v3 diagnostics are
// exactly that shape: an RM520N-GL answers NotInitialized to Modem
// Configuration and NoDeviceSupport to Wake Reason, once per start (measured
// 2026-09-20). Same argument as the QMI-over-MBIM tunnel, ddimension/wwand#30.
(function() {
	let errs = [];
	let sch = { service: bc.service, commands: { PACKET_SERVICE: bc.commands.PACKET_SERVICE } };
	let mc = make_mc(sch, { PACKET_SERVICE: { __error: 9 } },
		{ on_error: (c, kind, what, status) => push(errs, what) });

	// without the flag a refusal still votes — mandatory commands must
	mc.command(sch, 'PACKET_SERVICE', 'query', {}, () => {
		eq(length(errs), 1, 'no_recovery/command: a plain refusal still reports');

		mc.command(sch, 'PACKET_SERVICE', 'query', {}, () => {
			eq(length(errs), 1,
				'no_recovery/command: ...and with the flag it does not');
		}, { no_recovery: true });
	});
})();

// --- scenarios ---------------------------------------------------------------

// get_signal: RSSI index + per-RAT coded RSRP/SNR (LTE + 5G-SA)
function s_signal(next) {
	let sig_schema = { service: bc.service,
		commands: { SIGNAL_STATE_V2: bc.commands.SIGNAL_STATE_V2 } };
	let raw = build_signal(20, [   // rssi 20 -> -73 dBm
		// index 1 is the FLOOR, not one step above it: dBm = coded-157 and
		// dB = -23.5 + coded/2 (libmbim 1.32.0, mbimcli-basic-connect.c:1882,1887)
		{ rsrp: 100, snr: 60, system_type: ext.DATA_CLASS_LTE },     // -57 dBm, 6.5 dB
		{ rsrp: 90,  snr: 80, system_type: ext.DATA_CLASS_5G_SA },   // -67 dBm, 16.5 dB
	]);
	let mc = make_mc(sig_schema, { SIGNAL_STATE_V2: { __raw: raw } });

	mc.open(() => backend.get_signal(mc, (sig) => {
		ok(sig != null, 'signal: decoded');
		eq(sig.lte.rssi, -73, 'signal: lte rssi dBm (index 20)');
		eq(sig.lte.rsrp, -57, 'signal: lte rsrp dBm (coded 100)');
		eq(sig.lte.snr, 65, 'signal: lte snr 0.1 dB (coded 60)');
		eq(sig.lte.rsrq, null, 'signal: lte rsrq absent in MBIM v2');
		eq(sig.nr5g.rsrp, -67, 'signal: nr5g rsrp dBm (coded 90)');
		eq(sig.nr5g.snr, 165, 'signal: nr5g snr 0.1 dB (coded 80)');
		next();
	}));
}

// A RESPONSE LARGER THAN MaxControlTransfer ARRIVES IN FRAGMENTS.
//
// The codec skipped the 8-byte fragment header unread, so fragment 0 was handed
// up as the whole answer and every continuation — which carries only the
// message and fragment headers plus more InformationBuffer, no uuid/cid/status
// — was parsed as though those 24 bytes were a service uuid and a cid. Nothing
// errored; the data was simply short. An SMS read-all on a SIM holding enough
// PDUs lost its tail. Found by a full review, 2026-09-19.
function s_fragments(next) {
	// the handler swallows the command, so the request stays pending and we
	// can deliver the answer ourselves, in pieces
	let mc = make_mc(bc, { PACKET_SERVICE: () => null });

	let frag = (txn, total, idx, body) => {
		let payload = struct.pack('<II', total, idx) + body;

		return struct.pack('<III', mbim.MSG_COMMAND_DONE, 12 + length(payload), txn) + payload;
	};

	mc.open(() => {
		let head = '';
		for (let i = 0; i < 40; i++) head += 'A';
		let tail = '';
		for (let i = 0; i < 24; i++) tail += 'B';

		let txn = mc.next_txn;

		mc.command(bc, 'PACKET_SERVICE', 'query', {}, (err, data, info) => {
			eq(err, null, 'frag: the reassembled answer is delivered');
			eq(length(info), length(head) + length(tail),
				'frag: both fragments are in the information buffer');
			eq(substr(info, length(head)), tail,
				'frag: the continuation is appended, not parsed as its own message');
			next();
		});

		// fragment 0: full header, declaring the TOTAL information length
		mc.on_message(mbim.decode(frag(txn, 2, 0,
			mbim.uuid_bytes(bc.service) + struct.pack('<III', 3 /* cid */, 0 /* status */,
				length(head) + length(tail)) + head)));

		// AN OUT-OF-ORDER FRAGMENT MUST NOT COMPLETE THE SET. Counting
		// arrivals rather than checking the index meant fragment 2 arriving
		// where 1 was due still satisfied the total — the answer completed
		// with the wrong bytes, in arrival order. Raised by Codex review,
		// 2026-09-19.
		mc.on_message(mbim.decode(frag(txn, 2, 2, 'XX')));   // 1 was due

		// that dropped the set, so a fresh fragment 0 starts it over
		mc.on_message(mbim.decode(frag(txn, 2, 0,
			mbim.uuid_bytes(bc.service) + struct.pack('<III', 3, 0,
				length(head) + length(tail)) + head)));

		// fragment 1: headers and the rest of the buffer, nothing else
		mc.on_message(mbim.decode(frag(txn, 2, 1, tail)));
	});
}

// A MODEM THAT REFUSES THE HANDSHAKE IS DECODED WITH THE v1 LAYOUT.
//
// Nothing tells the modem the host speaks MBIMEx — deliberately, since v3
// redefines Connect and three more CIDs this client does not implement
// (mbim_client.open()) — so a spec-conforming device answers v1. And v1 has no
// SystemSubType, putting every ms-struct pointer 4 bytes earlier than the v3
// layout wwand used to decode unconditionally. That does not fail: the bounds
// checks absorb it and wwand publishes FABRICATED serving-cell PCI/TAC/RSRP
// into telemetry and LuCI. `mbimex_version` is what settles it, and without a
// request it stays 0. Found by a full review, 2026-09-19.
function s_cells_v1(next) {
	let mc = make_mc(ext, { BASE_STATIONS_INFO: { __raw: build_base_stations_v1() } },
		null, { mbimex_version: 0 });

	mc.open(() => {
		// the mock refuses the handshake for this instance, so v1 applies

		backend.get_cells(mc, (cells) => {
			ok(cells != null, 'cells v1: decoded');
			eq(cells.lte_intra?.serving_cell_id, 42, 'cells v1: the real serving pci, not a shifted read');
			eq(cells.lte_intra?.tac, 0x1234, 'cells v1: tac');
			eq(cells.lte_intra?.earfcn, 1300, 'cells v1: earfcn');
			eq(cells.lte_intra?.cells[0]?.rsrp, -950, 'cells v1: rsrp');
			eq(length(cells.lte_intra?.cells ?? []), 2, 'cells v1: serving + 1 neighbour');
			eq(cells.nr5g_arfcn, null, 'cells v1: no NR arrays exist in the v1 layout');
			eq(cells.nr5g_cell, null, 'cells v1: ...and no NR cell');
			eq(cells.lte_inter, null, 'cells v1: a neighbour on the serving EARFCN is intra-frequency');

			// a neighbour on another EARFCN goes to lte_inter, as QMI carries it
			let mc2 = make_mc(ext, { BASE_STATIONS_INFO: { __raw: build_base_stations_v1(3749) } },
				null, { mbimex_version: 0 });
			mc2.open(() => backend.get_cells(mc2, (c2) => {
				eq(length(c2.lte_intra.cells), 1, 'cells v1: an inter-frequency neighbour leaves the serving layer');
				eq([ c2.lte_inter?.freqs?.[0]?.earfcn, c2.lte_inter?.freqs?.[0]?.cells?.[0]?.pci ], [ 3749, 99 ],
					'cells v1: ...and is listed on its own EARFCN');

				let mc3 = make_mc(ext, { BASE_STATIONS_INFO: { __raw: build_base_stations_v1(0xFFFFFFFF) } },
					null, { mbimex_version: 0 });
				mc3.open(() => backend.get_cells(mc3, (c3) => {
					eq([ length(c3.lte_intra.cells), c3.lte_inter ], [ 2, null ],
						'cells v1: a neighbour without an EARFCN stays on the serving layer');
					next();
				}));
			}));
		});
	});
}

// The top bucket is a READING — "at or above the ceiling" — and the formula
// covers it: -157+127 = -30 dBm, 127*0.5-23.5 = 40.0 dB. libmbim's CLI prints
// 'unknown' for RSRP 127 (mbimcli-basic-connect.c:1879), which on a router
// would blank the bars exactly when the signal is strongest. Out of the index
// space, and the sentinel, are the only things that are not readings.
function s_signal_saturated(next) {
	let sig_schema = { service: bc.service,
		commands: { SIGNAL_STATE_V2: bc.commands.SIGNAL_STATE_V2 } };
	let raw = build_signal(20, [
		{ rsrp: 127, snr: 127, system_type: ext.DATA_CLASS_5G_SA },
	]);
	let mc = make_mc(sig_schema, { SIGNAL_STATE_V2: { __raw: raw } });

	mc.open(() => backend.get_signal(mc, (sig) => {
		ok(sig != null, 'signal saturated: still answers');
		eq(sig.nr5g?.rsrp, -30, 'signal saturated: rsrp 127 is -30 dBm, not unknown');
		eq(sig.nr5g?.snr, 400, 'signal saturated: snr 127 is 40.0 dB, not unknown');
		next();
	}));
}

// AN RSSI-ONLY READING BELONGS TO THE GENERATION THE MODEM IS ON. The ME906s
// (no MBIMEx) answers the v1 Signal State, RSSI alone; on GPRS/EDGE it was
// filed under LTE and shown as "LTE rssi -89 dBm" (2026-11-18). The class
// mask from the registration decides; unknown or LTE keeps the old filing.
function s_signal_generation(next) {
	let sig_schema = { service: bc.service,
		commands: { SIGNAL_STATE_V2: bc.commands.SIGNAL_STATE_V2 } };
	let raw = build_signal(12, []);   // index 12 -> -89 dBm, no RsrpSnr tail
	let cases = [
		[ ext.DATA_CLASS_GPRS | ext.DATA_CLASS_EDGE, (s) => s.gsm_rssi == -89 && !s.lte, 'EDGE -> gsm_rssi' ],
		[ ext.DATA_CLASS_UMTS | ext.DATA_CLASS_HSDPA, (s) => s.wcdma?.rssi == -89 && !s.lte, 'HSPA -> wcdma.rssi' ],
		[ ext.DATA_CLASS_LTE, (s) => s.lte?.rssi == -89 && s.gsm_rssi == null, 'LTE -> lte.rssi' ],
		[ null, (s) => s.lte?.rssi == -89, 'unknown class keeps lte.rssi' ],
	];
	let step;
	step = (i) => {
		if (i >= length(cases))
			return next();

		let mc = make_mc(sig_schema, { SIGNAL_STATE_V2: { __raw: raw } });

		mc.open(() => backend.get_signal(mc, (sig) => {
			ok(sig != null && cases[i][1](sig), sprintf('signal generation: %s', cases[i][2]));
			step(i + 1);
		}, cases[i][0]));
	};
	step(0);
}

// ...whereas these are not readings at all
function s_signal_unusable(next) {
	let sig_schema = { service: bc.service,
		commands: { SIGNAL_STATE_V2: bc.commands.SIGNAL_STATE_V2 } };
	let raw = build_signal(20, [
		{ rsrp: 0xFFFFFFFF, snr: 128, system_type: ext.DATA_CLASS_5G_SA },
	]);
	let mc = make_mc(sig_schema, { SIGNAL_STATE_V2: { __raw: raw } });

	mc.open(() => backend.get_signal(mc, (sig, blank) => {
		eq(blank, [], 'signal unusable: the unknown marker is not reported as an all-zero placeholder');
		eq(sig.nr5g?.rsrp, null, 'signal unusable: 0xFFFFFFFF is the unknown marker');
		eq(sig.nr5g?.snr, null, 'signal unusable: 128 is outside the 7-bit index space');
		next();
	}));
}

// INDEX 0 IS A PLACEHOLDER, NOT A CELL AT -157 dBm. The RM520N of
// ddimension/wwand#30 reported this exact pair for hours on an NR SA
// registration: an LTE entry with both indexes 0 (no LTE carrier in use), and
// an NR entry with a live RSRP beside an SNR index of 0.
function s_signal_placeholder(next) {
	let sig_schema = { service: bc.service,
		commands: { SIGNAL_STATE_V2: bc.commands.SIGNAL_STATE_V2 } };
	let raw = build_signal(99, [
		{ rsrp: 0,  snr: 0, system_type: ext.DATA_CLASS_LTE },
		{ rsrp: 83, snr: 0, system_type: ext.DATA_CLASS_5G_SA },   // -74 dBm
		{ rsrp: 1,  snr: 1, system_type: ext.DATA_CLASS_5G_NSA },  // the floor, a reading
	]);
	let mc = make_mc(sig_schema, { SIGNAL_STATE_V2: { __raw: raw } });

	mc.open(() => backend.get_signal(mc, (sig, blank) => {
		eq(sig.lte, null, 'signal placeholder: an all-zero LTE entry is no LTE reading, not -157 dBm');
		eq(blank, [ 'lte' ], 'signal placeholder: ...and is named, so the caller can log it');
		eq(sig.nr5g?.rsrp, -156, 'signal placeholder: index 1 stays the floor, a reading');
		eq(sig.nr5g?.snr, -230, 'signal placeholder: ...as does SNR index 1');
		next();
	}));
}

function s_signal_placeholder_snr(next) {
	let sig_schema = { service: bc.service,
		commands: { SIGNAL_STATE_V2: bc.commands.SIGNAL_STATE_V2 } };
	let raw = build_signal(99, [
		{ rsrp: 83, snr: 0, system_type: ext.DATA_CLASS_5G_SA },
	]);
	let mc = make_mc(sig_schema, { SIGNAL_STATE_V2: { __raw: raw } });

	mc.open(() => backend.get_signal(mc, (sig, blank) => {
		eq(sig.nr5g?.rsrp, -74, 'signal placeholder: a live NR RSRP is kept');
		eq(sig.nr5g?.snr, null, 'signal placeholder: ...and the SNR index 0 beside it is no reading, not -23.5 dB');
		eq(blank, [], 'signal placeholder: an entry with one reading is not blank');
		next();
	}));
}

// A coded index is seven bits wide. The H5000M of ddimension/wwand#30 puts
// signed physical values in these fields, which arrive as words near 2^32 —
// those must not become astronomic signal levels just because they are not the
// 0xFFFFFFFF sentinel.
function s_cells_out_of_range(next) {
	let raw = build_base_stations({
		nr_rsrp: 0xFFFFFFF5, nr_rsrq: 0xFFFFFFB6, nr_sinr: 128,
	});
	let mc = make_mc(ext, { BASE_STATIONS_INFO: { __raw: raw } });

	mc.open(() => backend.get_cells(mc, (cells) => {
		eq(cells.nr5g_cell?.pci, 7, 'cells out of range: identity still decodes');
		eq(cells.nr5g_cell?.rsrp, null, 'cells out of range: 0xFFFFFFF5 is not a reading');
		eq(cells.nr5g_cell?.rsrq, null, 'cells out of range: 0xFFFFFFB6 is not a reading');
		eq(cells.nr5g_cell?.snr, null, 'cells out of range: coded 128 exceeds the index space');
		next();
	}));
}

// ...and then the same modem told us what those words ARE. miku2365 ran
// `mbimcli --device-open-ms-mbimex-v3 --ms-query-base-stations-info` on the
// H5000M (ddimension/wwand#30, 2026-09-23) and it printed RSRP -266 dBm,
// RSRQ -783 dB, SINR 212 dB. libmbim's transform is `((gint32)number) + scale`
// (1.32.0, mbimcli-ms-basic-connect-extensions.c:1214-1219), so the words on the
// wire were -110, -740 and 235 — the firmware fills the NR block the way the
// spec defines the LTE one, which libmbim itself prints signed and unscaled
// forty lines earlier (:1346-1347).
//
// -110 dBm is a real RSRP and lands inside the domain the coded mapping spans,
// so it is published. The other two are not readable under any scale that makes
// them a dB figure, so they stay refused — a wrong number on a signal page is
// worse than a missing one.
function s_cells_signed_physical(next) {
	let raw = build_base_stations({
		nr_rsrp: 0xFFFFFF92,    // -110
		nr_rsrq: 0xFFFFFD1C,    // -740
		nr_sinr: 235,
	});
	let mc = make_mc(ext, { BASE_STATIONS_INFO: { __raw: raw } });

	mc.open(() => backend.get_cells(mc, (cells) => {
		eq(cells.nr5g_cell?.rsrp, -1100,
		   'cells signed: -110 on the wire is -110.0 dBm, not silence (H5000M, #30)');
		eq(cells.nr5g_cell?.rsrq, null,
		   'cells signed: -740 is outside the domain under every scale — refused');
		eq(cells.nr5g_cell?.snr, null,
		   'cells signed: 235 is positive and past the index space — refused');
		next();
	}));
}

// ...and the SECOND sample, which broke the first version of that rule. On
// 2026-09-24 the same modem reported RSRP -120 (direct, so the struct is direct)
// alongside SINR **60** — a value that lands INSIDE the 7-bit index space. A
// per-field rule therefore read it as an index and published 37.0 dB, which is
// exactly what mbimcli printed, while the QMI-over-MBIM passthrough and
// SIGNAL_STATE both reported 13-14 dB at that same moment. The convention is now
// decided ONCE per cell from RSRP's sign, so a direct struct cannot have one of
// its fields read as an index (ddimension/wwand#30, 2026-09-24).
function s_cells_signed_sinr_in_index_range(next) {
	let raw = build_base_stations({
		nr_rsrp: 0xFFFFFF88,    // -120
		nr_rsrq: 0xFFFFFC5E,    // -930
		nr_sinr: 60,            // inside 0..127 — and NOT an index on this firmware
	});
	let mc = make_mc(ext, { BASE_STATIONS_INFO: { __raw: raw } });

	mc.open(() => backend.get_cells(mc, (cells) => {
		eq(cells.nr5g_cell?.rsrp, -1200,
		   'cells direct-sinr: -120 on the wire is -120.0 dBm');
		eq(cells.nr5g_cell?.rsrq, null,
		   'cells direct-sinr: -930 gets no reading');
		eq(cells.nr5g_cell?.snr, null,
		   'cells direct-sinr: 60 is NOT read as index 60 (37 dB) — the struct is direct, and no direct reading of it is corroborated');
		next();
	}));
}

// ...and a conformant modem that cannot measure RSRP right now keeps the two it
// CAN. Deciding the convention from RSRP made its absence look like a verdict,
// and the first version of that rule dropped valid RSRQ and SINR indices for the
// want of a third field. A missing RSRP is not evidence against the spec.
// Codex review, 2026-09-24.
function s_cells_unknown_rsrp_keeps_the_rest(next) {
	let raw = build_base_stations({
		nr_rsrp: 0xFFFFFFFF,    // the unknown sentinel
		nr_rsrq: 32, nr_sinr: 43,
	});
	let mc = make_mc(ext, { BASE_STATIONS_INFO: { __raw: raw } });

	mc.open(() => backend.get_cells(mc, (cells) => {
		eq(cells.nr5g_cell?.rsrp, null, 'cells unknown-rsrp: the sentinel is not a reading');
		eq(cells.nr5g_cell?.rsrq, -110, 'cells unknown-rsrp: ...but index 32 still is');
		eq(cells.nr5g_cell?.snr, 200, 'cells unknown-rsrp: ...and so is index 43');
		next();
	}));
}

// ...while a conformant modem is untouched: its indices are still indices.
function s_cells_coded_still_coded(next) {
	let raw = build_base_stations({ nr_rsrp: 66, nr_rsrq: 32, nr_sinr: 43 });
	let mc = make_mc(ext, { BASE_STATIONS_INFO: { __raw: raw } });

	mc.open(() => backend.get_cells(mc, (cells) => {
		eq(cells.nr5g_cell?.rsrp, -900,
		   'cells coded: index 66 is still 66-156 = -90 dBm');
		eq(cells.nr5g_cell?.rsrq, -110, 'cells coded: index 32 is still -11 dB');
		eq(cells.nr5g_cell?.snr, 200, 'cells coded: index 43 is still 20 dB');
		next();
	}));
}

// get_cells: LTE serving + 1 neighbour + NR serving
function s_cells(next) {
	// THE DEFAULT IS v1, because wwand asks for no MBIMEx version — see the
	// comment in mbim_client.open(). A host that negotiates nothing gets the
	// v1 layouts, and decoding those is the whole of what finding 24 needed.
	let mc = make_mc(ext, { BASE_STATIONS_INFO: { __raw: build_base_stations() } });

	mc.open(() => backend.get_cells(mc, (cells) => {
		eq(mc.mbimex_version, 0x0300, 'cells: the handshake agreed MBIMEx 3.0');
		ok(cells != null, 'cells: decoded');
		let li = cells.lte_intra;
		eq(li.plmn, '262/01', 'cells: lte plmn from provider id');
		eq(li.tac, 0x1234, 'cells: lte tac');
		eq(li.global_cell_id, 12345678, 'cells: lte global cell id');
		eq(li.earfcn, 1300, 'cells: lte earfcn');
		eq(li.serving_cell_id, 42, 'cells: lte serving pci');
		eq(length(li.cells), 2, 'cells: serving + 1 neighbour');
		eq(li.cells[0].pci, 42, 'cells: serving cell pci');
		eq(li.cells[0].rsrp, -950, 'cells: serving rsrp 0.1 dB (x10)');
		eq(li.cells[0].rsrq, -100, 'cells: serving rsrq 0.1 dB (x10)');
		eq(li.cells[0].rssi, null, 'cells: rssi unavailable in MBIM');
		eq(li.cells[1].pci, 99, 'cells: neighbour pci');
		eq(li.cells[1].rsrp, -1050, 'cells: neighbour rsrp 0.1 dB');
		eq(cells.nr5g_arfcn, 632448, 'cells: nr arfcn');
		eq(cells.nr5g_cell?.pci, 7, 'cells: nr pci');
		// the point of this suite: NR is the coded-index convention, LTE is not
		eq(cells.nr5g_cell?.rsrp, -900, 'cells: nr rsrp coded 66 -> -90 dBm (x10)');
		eq(cells.nr5g_cell?.rsrq, -110, 'cells: nr rsrq coded 32 -> -11 dB (x10)');
		eq(cells.nr5g_cell?.snr, 200, 'cells: nr sinr coded 43 -> 20 dB (x10)');
		next();
	}));
}

// The unknown marker is a different bit pattern per convention, and both were
// being published as readings: NR carries 0xFFFFFFFF unsigned, LTE the same
// word read signed, i.e. -1 (libmbim 1.32.0, mbimcli-ms-basic-connect-
// extensions.c:1214-1219 vs :1207-1212).
function s_cells_unknown(next) {
	let raw = build_base_stations({
		lte_rsrp: -1, lte_rsrq: -1,
		nr_rsrp: 0xFFFFFFFF, nr_rsrq: 0xFFFFFFFF, nr_sinr: 0xFFFFFFFF,
	});
	let mc = make_mc(ext, { BASE_STATIONS_INFO: { __raw: raw } });

	mc.open(() => backend.get_cells(mc, (cells) => {
		ok(cells != null, 'cells unknown: still decodes the cell identity');
		eq(cells.lte_intra?.cells[0].pci, 42, 'cells unknown: lte pci survives');
		eq(cells.lte_intra?.cells[0].rsrp, null, 'cells unknown: lte rsrp -1 is not a reading');
		eq(cells.lte_intra?.cells[0].rsrq, null, 'cells unknown: lte rsrq -1 is not a reading');
		eq(cells.nr5g_cell?.pci, 7, 'cells unknown: nr pci survives');
		eq(cells.nr5g_cell?.rsrp, null, 'cells unknown: nr rsrp 0xFFFFFFFF is not a reading');
		eq(cells.nr5g_cell?.rsrq, null, 'cells unknown: nr rsrq 0xFFFFFFFF is not a reading');
		eq(cells.nr5g_cell?.snr, null, 'cells unknown: nr sinr 0xFFFFFFFF is not a reading');
		next();
	}));
}

// get_data_mode: register-state data-class mask -> LTE / NSA / SA
function reg_state(data_classes) {
	return {
		nw_error: 0, register_state: 3, register_mode: 1,
		available_data_classes: data_classes, current_cellular_class: 1,
		provider_id: '26201', provider_name: 'Telekom.de',
		roaming_text: '', registration_flag: 0,
	};
}

function s_data_mode(next) {
	let dc_nsa = ext.DATA_CLASS_LTE | ext.DATA_CLASS_5G_NSA;
	let mc = make_mc(bc, { REGISTER_STATE: reg_state(dc_nsa) });

	mc.open(() => backend.get_data_mode(mc, (dm) => {
		eq(dm.mode, 'NSA', 'data_mode: LTE+NR -> NSA');
		eq(dm.lte, true, 'data_mode: nsa lte flag');
		eq(dm.nr, true, 'data_mode: nsa nr flag');

		let mc2 = make_mc(bc, { REGISTER_STATE: reg_state(ext.DATA_CLASS_5G_SA) });
		mc2.open(() => backend.get_data_mode(mc2, (dm2) => {
			eq(dm2.mode, 'SA', 'data_mode: NR only -> SA');
			eq(dm2.lte, false, 'data_mode: sa lte flag');

			// the 5G bit names the mode: an FM350-GL on EN-DC reports 5G_NSA
			// ALONE (0x40, no LTE bit; AT+COPS? AcT 13), and that is NSA with
			// its LTE anchor, not SA (2026-12-02)
			let mcn = make_mc(bc, { REGISTER_STATE: reg_state(ext.DATA_CLASS_5G_NSA) });
			mcn.open(() => backend.get_data_mode(mcn, (dmn) => {
			eq(dmn?.mode, 'NSA', 'data_mode: 5G_NSA alone -> NSA, not SA');
			eq(dmn?.lte, true, 'data_mode: ...with its LTE anchor');

			// both 5G bits: the explicit SA bit wins, LTE beside it or not —
			// the mask is availability, not an anchor (as ratmod.from_mbim)
			let mcb = make_mc(bc, { REGISTER_STATE: reg_state(ext.DATA_CLASS_LTE | ext.DATA_CLASS_5G_NSA | ext.DATA_CLASS_5G_SA) });
			mcb.open(() => backend.get_data_mode(mcb, (dmb) => {
			eq(dmb?.mode, 'SA', 'data_mode: both 5G bits -> SA, even with LTE');
			eq(dmb?.lte, false, 'data_mode: ...and SA has no LTE anchor, whatever the mask offers');

			let mc3 = make_mc(bc, { REGISTER_STATE: reg_state(ext.DATA_CLASS_LTE) });
			mc3.open(() => backend.get_data_mode(mc3, (dm3) => {
				eq(dm3.mode, 'LTE', 'data_mode: LTE only -> LTE');
				eq(dm3.nr, false, 'data_mode: lte nr flag');

				// NO MODE IS NOT A MODE. An object with `mode: null` is truthy,
				// so it reads as a successful answer, the chosen backend keeps
				// the choice it won, and the RAT stays unknown forever — while
				// the rung below could have read it off the serving cell.
				//
				// CUSTOM alone is the case that reached the field: libmbim's
				// name for a class that is proprietary or not in the enum, which
				// some modems report for 5G when the extensions were never
				// negotiated. An RM520F-GL carried NR5G-SA while reporting
				// exactly 0x80000000, and wwand showed no RAT (wwand#30).
				let mc4 = make_mc(bc, { REGISTER_STATE: reg_state(ext.DATA_CLASS_CUSTOM) });
				mc4.open(() => backend.get_data_mode(mc4, (dm4) => {
					eq(dm4, null, 'data_mode: CUSTOM alone says nothing, so it answers nothing');

					// a mask with no known RAT bit at all reads the same way
					// (1xRTT: CDMA, which wwand has no RAT name for)
					let mc5 = make_mc(bc, { REGISTER_STATE: reg_state(ext.DATA_CLASS_1XRTT) });
					mc5.open(() => backend.get_data_mode(mc5, (dm5) => {
						eq(dm5, null, 'data_mode: ...and so does any mask carrying no RAT we know');

						// a mask that carries CUSTOM BESIDE a real class is still
						// a real answer — CUSTOM is not poison, it is silence
						let mc6 = make_mc(bc, {
							REGISTER_STATE: reg_state(ext.DATA_CLASS_CUSTOM | ext.DATA_CLASS_5G_SA) });
						mc6.open(() => backend.get_data_mode(mc6, (dm6) => {
							eq(dm6?.mode, 'SA', 'data_mode: CUSTOM alongside a known class does not hide it');

							// BELOW LTE IS A MODE TOO. An ME906s that fell back to
							// GPRS/EDGE (0x03) answered nothing, the caller kept
							// the last mode, and status said LTE on an EDGE link.
							let legacy = [
								[ ext.DATA_CLASS_GPRS | ext.DATA_CLASS_EDGE, 'EDGE' ],
								[ ext.DATA_CLASS_GPRS, 'GSM' ],
								[ ext.DATA_CLASS_UMTS, 'UMTS' ],
								[ ext.DATA_CLASS_UMTS | ext.DATA_CLASS_HSDPA | ext.DATA_CLASS_HSUPA, 'HSPA' ],
							];
							let step;
							step = (i) => {
								if (i >= length(legacy))
									return next();

								let mcl = make_mc(bc, { REGISTER_STATE: reg_state(legacy[i][0]) });
								mcl.open(() => backend.get_data_mode(mcl, (dml) => {
									eq(dml?.mode, legacy[i][1], sprintf('data_mode: mask 0x%x -> %s', legacy[i][0], legacy[i][1]));
									eq(dml?.lte, false, sprintf('data_mode: %s is not LTE', legacy[i][1]));
									step(i + 1);
								}));
							};
							step(0);
						}));
					}));
				}));
			}));
			}));
			}));
		}));
	}));
}

// get_reg_detail: reject cause + limited service from a denied registration
function s_reg_detail(next) {
	let denied = reg_state(0);
	denied.register_state = bc.REGISTER_STATE_DENIED;   // 6
	denied.nw_error = 33;                                // service option not subscribed
	let mc = make_mc(bc, { REGISTER_STATE: denied });

	mc.open(() => backend.get_reg_detail(mc, (rd) => {
		ok(rd != null, 'reg_detail: decoded');
		eq(rd.source, 'mbim', 'reg_detail: source mbim');
		eq(rd.reject_cause, 33, 'reg_detail: nw_error -> reject cause');
		eq(rd.limited, true, 'reg_detail: denied -> limited service');
		next();
	}));
}

// multi-slot: SYS_CAPS count -> DEVICE_SLOT_MAPPINGS active -> per-slot
// SLOT_INFO_STATUS; then a slot switch whose raw SET must carry the exact
// ref-struct-array layout (MapCount + [offset,size] pair + MbimSlot struct).
function s_slots(next) {
	let mock = mbim_mockhub.create({ schema: ext, handlers: {
		SYS_CAPS: { number_of_executors: 1, number_of_slots: 2, concurrency: 1, modem_id: 0 },
		// query: MapCount=1, ref pair [offset=12,size=4], MbimSlot{Slot=0}
		DEVICE_SLOT_MAPPINGS: (args, meta) =>
			(meta.kind == 'set') ? {} : { __raw: p32(1) + p32(12) + p32(4) + p32(0) },
		// slot 0: eSIM with active profile (7); slot 1: plain active card (5)
		SLOT_INFO_STATUS: (args) => ({ slot_index: args.slot_index, state: args.slot_index ? 5 : 7 }),
	} });
	let mc = mbim_client.create(mock, {});
	mock.transport_open('/dev/mock', {
		on_raw: (hub, msg) => { let dec = mbim.decode(msg); if (dec) mc.on_message(dec); },
		on_gone: () => null,
	});

	mc.open(() => backend.slot_status(mc, (err, slots) => {
		eq(err, null, 'slots: no error');
		eq(length(slots), 2, 'slots: SYS_CAPS slot count');
		eq(slots[0], { physical: 1, card: 'present', active: true, logical_slot: 1,
			iccid: null, is_euicc: true, eid: null }, 'slots: slot 1 = active eSIM (state 7)');
		eq(slots[1], { physical: 2, card: 'present', active: false, logical_slot: null,
			iccid: null, is_euicc: false, eid: null }, 'slots: slot 2 = inactive plain card (state 5)');

		backend.slot_switch(mc, 1, (serr, sres) => {
			ok(sres?.unchanged, 'slot-switch: active slot -> unchanged, no SET sent');

			backend.slot_switch(mc, 2, (serr2) => {
				eq(serr2, null, 'slot-switch: SET ok');

				let sets = filter(mock.calls_for('DEVICE_SLOT_MAPPINGS'), (c) => c.kind == 'set');
				eq(length(sets), 1, 'slot-switch: exactly one SET');
				eq(sets[0].info, p32(1) + p32(12) + p32(4) + p32(1),
					'slot-switch: MapCount=1 + [off=12,size=4] + slot index 1');
				next();
			});
		});
	}));
}

// AT over MBIM: Fibocom vendor CID tunnels a raw AT line as a SET; the reply
// blob parses into the same `lines` the tty engine yields (echo + OK stripped),
// and an ERROR reply surfaces as an error.
function s_at_over_mbim(next) {
	let mock = mbim_mockhub.create({ schema: fibocom, handlers: {
		AT_COMMAND: (args, meta) =>
			(meta.count == 1) ? { __raw: "\r\nFibocom Wireless\r\n\r\nOK\r\n" }
			                  : { __raw: "\r\nERROR\r\n" },
	} });
	let mc = mbim_client.create(mock, {});
	mock.transport_open('/dev/mock', {
		on_raw: (hub, msg) => { let dec = mbim.decode(msg); if (dec) mc.on_message(dec); },
		on_gone: () => null,
	});

	mc.open(() => {
		let eng = backend.make_at_engine(mc, 'fibocom');

		eng.send('AT+CGMI', (err, res) => {
			eq(err, null, 'at-mbim: CGMI ok');
			eq(res.lines, [ 'Fibocom Wireless' ], 'at-mbim: reply lines (echo + OK stripped)');

			let c = mock.calls_for('AT_COMMAND')[0];
			eq(c.kind, 'set', 'at-mbim: Fibocom issues a SET');
			eq(c.info, "AT+CGMI\r", 'at-mbim: request is the CR-terminated AT line');

			eng.send('AT+BOGUS', (err2) => {
				eq(err2, { error: 'ERROR' }, 'at-mbim: ERROR reply surfaces as an error');
				next();
			});
		});
	});
}

// AT over MBIM (Compal): same engine, but the vendor CID is a QUERY.
function s_at_over_mbim_compal(next) {
	let mock = mbim_mockhub.create({ schema: compal, handlers: {
		AT_COMMAND: { __raw: "\r\n+CGMI: Compal\r\n\r\nOK\r\n" },
	} });
	let mc = mbim_client.create(mock, {});
	mock.transport_open('/dev/mock', {
		on_raw: (hub, msg) => { let dec = mbim.decode(msg); if (dec) mc.on_message(dec); },
		on_gone: () => null,
	});

	mc.open(() => {
		let eng = backend.make_at_engine(mc, 'compal');

		eng.send('AT+CGMI', (err, res) => {
			eq(err, null, 'at-mbim compal: ok');
			eq(res.lines, [ '+CGMI: Compal' ], 'at-mbim compal: reply line');
			eq(mock.calls_for('AT_COMMAND')[0].kind, 'query', 'at-mbim compal: issues a QUERY');
			next();
		});
	});
}

// --- runner ------------------------------------------------------------------

let scenarios = [ s_signal, s_signal_saturated, s_signal_generation, s_signal_unusable, s_signal_placeholder, s_signal_placeholder_snr, s_cells, s_cells_unknown,
		  s_cells_out_of_range, s_cells_signed_physical, s_cells_signed_sinr_in_index_range, s_cells_unknown_rsrp_keeps_the_rest, s_cells_coded_still_coded, s_cells_v1, s_fragments, s_data_mode, s_reg_detail, s_slots,
	s_at_over_mbim, s_at_over_mbim_compal ];
let i = 0;

function run_next() {
	if (i >= length(scenarios)) {
		uloop.end();
		return;
	}
	scenarios[i++](run_next);
}

let guard = uloop.timer(3000, () => { ok(false, 'timed out'); uloop.end(); });

run_next();
uloop.run();
guard.cancel();

// --- native MBIM MS UICC Low Level Access (eSIM/APDU) ------------------------
// direct command_raw mock: capture the request InformationBuffer, return a canned
// response buffer, and assert both the encoded request and the decoded result.
function h2b(h) { let o = ''; for (let i = 0; i + 1 < length(h); i += 2) o += chr(hex(substr(h, i, 2))); return o; }
function mkuicc(resp_for) {
	return { last: null,
		command_raw: function(svc, cid, info, cb) { this.last = { svc: svc, cid: cid, info: info }; cb(null, resp_for(cid, info)); } };
}

// OPEN_CHANNEL: request layout [len, offset=16, p2=0, group=0x7777 (ours, not lpac's 1)] + AppId
let aid = 'a0000005591010ffffffff8900000100';   // ISD-R (16 bytes)
// response [status=SW 90 00 (0x0090), channel=3, respLen=3, respOff=16] + 3 select bytes
let openc = mkuicc((cid, info) => p32(0x0090) + p32(3) + p32(3) + p32(16) + h2b('6f5aa5'));
backend.uicc_open_channel(openc, aid, (err, r) => {
	ok(!err, 'uicc-open: no error');
	eq(openc.last.cid, 2, 'uicc-open: CID 2');
	eq(openc.last.info, p32(16) + p32(16) + p32(0) + p32(0x7777) + h2b(aid), 'uicc-open: request buffer [len,off=16,p2=0,grp=0x7777]+aid');
	eq(r.channel, 3, 'uicc-open: channel from response');
	eq(r.select_response, '6f5aa5', 'uicc-open: select response bytes');
});

// The open's in-band status: SW1 SW2 of the SELECT (SW1 the low byte), success
// 90 00 / 91 XX, and Channel 0 means failed (Microsoft MBIM_MS_UICC_OPEN_
// CHANNEL_INFO). A select the card refused, under an MBIM success, must not
// come back as a channel; status 0 with a channel (lpac never reads the field)
// is let through.
{
	let res = [];
	let try_open = (st, ch) => backend.uicc_open_channel(
		mkuicc(() => p32(st) + p32(ch) + p32(0) + p32(16)), aid,
		(err, r) => push(res, err ? sprintf('err %s', err.sw) : sprintf('ch %d', r.channel)));

	try_open(0x826a, 2);   // SW 6A 82: application not found
	try_open(0x0090, 0);   // 90 00 but channel 0
	try_open(0x1091, 4);   // SW 91 10: proactive command pending, a success
	try_open(0, 5);        // status not filled in
	eq(res, [ 'err 6A82', 'err 9000', 'ch 4', 'ch 5' ],
		'uicc-open: a refused select or channel 0 is an error, 90xx/91xx and an empty status are not');
}

// A FAILED open says where it failed: the MS status is named, and the SW1
// SW2 the modem still sends with it is kept (Microsoft MBIM_MS_UICC_OPEN_
// CHANNEL_INFO). The client hands the buffer over only when asked (keep_info).
{
	let asked = null, got = null;
	let failc = { command_raw: (svc, cid, info, cb, o) => {
		asked = o?.keep_info;
		cb({ error: 'mbim', status: 0x87430002, info: o?.keep_info ? p32(0x826a) : null }, null);
	} };

	backend.uicc_open_channel(failc, aid, (err) => { got = err; }, { no_recovery: true });
	eq(asked, true, 'uicc-open failure: the info buffer is asked for');
	eq([ got?.reason, got?.sw, got?.status ], [ 'select_failed', '6A82', 0x87430002 ],
		'uicc-open failure: SELECT_FAILED named, the card\'s SW 6A82 kept');
}

// APDU: request [channel, secure=0, class=1, len, offset=20] + command; the
// response status is the SW word (0x0090 == SW 90 00), appended as SW1 SW2.
let apducmd = '80e2910006bf3e035c015a';   // an ES10 STORE DATA-ish command
// MBIM status word 0x0090 == card SW1SW2 "90 00" (SW1 low byte, SW2 high byte)
let apduc = mkuicc((cid, info) => p32(0x0090) + p32(2) + p32(12) + h2b('abcd'));
backend.uicc_apdu(apduc, 3, apducmd, (err, resp) => {
	ok(!err, 'uicc-apdu: no error');
	eq(apduc.last.cid, 4, 'uicc-apdu: CID 4');
	let cmd = h2b(apducmd);
	eq(substr(apduc.last.info, 0, 20), p32(3) + p32(0) + p32(1) + p32(length(cmd)) + p32(20), 'uicc-apdu: fixed header');
	eq(substr(apduc.last.info, 20, length(cmd)), cmd, 'uicc-apdu: command bytes appended');
	eq(resp, 'abcd9000', 'uicc-apdu: data + SW1SW2 (status word 9000)');
});

// CLOSE_CHANNEL: [channel, group=0x7777]
let closec = mkuicc(() => p32(0));
backend.uicc_close_channel(closec, 3, (err) => {
	ok(!err, 'uicc-close: no error');
	eq(closec.last.cid, 3, 'uicc-close: CID 3');
	eq(closec.last.info, p32(3) + p32(0x7777), 'uicc-close: [channel,group=0x7777]');

	// by group: Channel 0 closes every channel of OUR group only — lpac's
	// group 1 is never touched (a channel it is using stays open)
	let groupc = mkuicc(() => p32(0x0090));
	backend.uicc_close_group(groupc, (e2) => {
		ok(!e2, 'uicc-close-group: no error');
		eq([ groupc.last.cid, groupc.last.info ], [ 3, p32(0) + p32(0x7777) ],
			'uicc-close-group: CLOSE_CHANNEL with channel 0 and our group, never lpac\'s 1');
	});
});

// RESET (CID 6): [PassThroughAction=0 (disable)] — the SIM hot-reset "apply"
// after an eSIM profile switch on pure-MBIM firmware
let resetc = mkuicc(() => p32(1));
backend.uicc_reset(resetc, (err) => {
	ok(!err, 'uicc-reset: no error');
	eq(resetc.last.cid, 6, 'uicc-reset: CID 6');
	eq(resetc.last.info, p32(0), 'uicc-reset: [passthrough=disable]');
});

// --- IP_CONFIGURATION query is the FULL info buffer, not session_id alone ----
// The MediaTek T7xx (FM350) rejects a 4-byte query with InvalidParameters (21);
// libmbim sends the whole 15-u32 MBIM_IP_CONFIGURATION_INFO structure, zero
// except the session id (mbimcli-basic-connect.c:912, libmbim 1.32.0).
(function () {
	let info = mbim.encode_info(bc.commands.IP_CONFIGURATION.query, { session_id: 7 });
	eq(length(info), 60, 'ip-config query: 15 u32 fields (60 bytes), not 4');
	eq(info, p32(7) + p32(0) + p32(0) + p32(0) + p32(0) + p32(0) + p32(0) +
		p32(0) + p32(0) + p32(0) + p32(0) + p32(0) + p32(0) + p32(0) + p32(0),
		'ip-config query: session id then 14 zero fields');
})();

// --- native MBIM SMS Read parsing (layout confirmed on the EG06) ------------
// Response: Format(u32) MessagesCount(u32), then N [offset,size] ref pairs, each
// to a record { index, status, pduOffset, pduSize }; PDU bytes at pduOffset.
(function () {
	let PDU = '000402912100002010100000000002e834';   // gsm7 "hi"
	let pdu_bytes = '';
	for (let i = 0; i < length(PDU); i += 2)
		pdu_bytes += chr(hex(substr(PDU, i, 2)));

	// [0..8] format=0,count=1 ; [8..16] pair(recOff=16,recSize=16) ;
	// [16..32] record(index=5,status=1,pduOff=32,pduSize=17) ; [32..] pdu
	let resp = p32(0) + p32(1) + p32(16) + p32(16) +
		p32(5) + p32(1) + p32(32) + p32(length(pdu_bytes)) + pdu_bytes;

	let seen = null;
	let fake_mc = { command_raw: (uuid, cid, info, cb) => { seen = { uuid, cid, info }; cb(null, resp); } };

	backend.sms_read_all(fake_mc, (err, recs) => {
		eq(err, null, 'sms-read: no error');
		eq(seen.cid, 2, 'sms-read: CID 2 (SMS Read)');
		eq(seen.info, p32(0) + p32(0) + p32(0), 'sms-read: query [PDU,ALL,index0]');
		eq(length(recs), 1, 'sms-read: one record');
		eq(recs[0].index, 5, 'sms-read: message index');
		eq(recs[0].status, 1, 'sms-read: message status');
		eq(recs[0].pdu, PDU, 'sms-read: extracted PDU hex');
	});

	// the standard layout (libmbim, mbim-message.c:710): the PDU offset counts
	// from the RECORD. Record at 16, PDU at record+16 = 32. Read from the
	// buffer start, offset 16 would be the record header itself.
	let std = p32(0) + p32(1) + p32(16) + p32(16) +
		p32(6) + p32(0) + p32(16) + p32(length(pdu_bytes)) + pdu_bytes;

	eq(backend.sms_records(std)[0]?.pdu, PDU, 'sms-read: the record-relative offset of the standard');

	// two records the EG06 way (buffer-relative): records at 24 and 40, PDUs
	// at 56 and 73. Read record-relative, the first would land on 80 — inside
	// the buffer, but not where any PDU is; the second points past the end, so
	// the response as a whole is buffer-relative.
	let two = p32(0) + p32(2) + p32(24) + p32(16) + p32(40) + p32(16) +
		p32(1) + p32(1) + p32(56) + p32(17) +
		p32(2) + p32(1) + p32(73) + p32(17) + pdu_bytes + pdu_bytes;
	let tr = backend.sms_records(two);

	eq([ length(tr), tr[0]?.index, tr[0]?.pdu, tr[1]?.pdu ], [ 2, 1, PDU, PDU ],
	   'sms-read: one reading for the whole response');

	// delete by index -> CID 4, [flag=INDEX(1), index]
	let delseen = null;
	backend.sms_delete({ command_raw: (u, c, i, cb) => { delseen = { c, i }; cb(null); } }, 7, () => {});
	eq(delseen.c, 4, 'sms-delete: CID 4');
	eq(delseen.i, p32(1) + p32(7), 'sms-delete: [flag=INDEX, index=7]');
})();

// --- MS BCE slot CIDs: wire decodes ------------------------------------------
// ref-struct-array response: MapCount=2, pairs at 4/12, 4-byte structs at 20/24
eq(ext.decode_device_slot_mappings(
	p32(2) + p32(20) + p32(4) + p32(24) + p32(4) + p32(1) + p32(0)),
	{ slots: [ 1, 0 ] }, 'slot-mappings: two-executor decode');
eq(ext.decode_device_slot_mappings(p32(0)), { slots: [] }, 'slot-mappings: empty');
// count larger than the buffer: the in-range pair yields null (struct out of
// range), the rest is dropped — no reads past the buffer
eq(ext.decode_device_slot_mappings(p32(3) + p32(28) + p32(4)),
	{ slots: [ null ] }, 'slot-mappings: truncated buffer stays bounded');

// SYS_CAPS with no slots -> clean unsupported, no per-slot queries
backend.slot_status({ command: (schema, name, kind, args, cb) =>
	cb(null, { number_of_executors: 1, number_of_slots: 0 }) }, (err) =>
	eq(err?.error, 'unsupported', 'slots: zero slots -> unsupported'));

// --- LTE ATTACH CONFIG (CID 3): hand-built wire buffers ----------------------
// Verified vs libmbim 1.32 (MbimLteAttachConfiguration / MbimMsSetLteAttachConfig):
// service UUID + CID 3, 44-byte struct head (IpType,Roaming,Source,3×str
// off/size,Compression,AuthProtocol), in-struct string offsets relative to the
// struct start, ref-struct-array offsets relative to the information-buffer start
// (past Operation+Count), each struct DWORD-padded, LE, Operation=0="overwrite".
// APN 'ims' -> UTF-16LE (6 bytes) padded to 8; struct = 44 + 8 = 52 bytes.
const APN16 = "i" + chr(0) + "m" + chr(0) + "s" + chr(0) + chr(0) + chr(0);
// one context struct head (ip_type varies), APN='ims', empty user/pass.
function attach_ctx_bytes(ip_type) {
	return p32(ip_type) + p32(0) + p32(0) +   // ip_type, roaming, source
	       p32(44) + p32(6) +                 // access_string off(=HEAD), size
	       p32(0) + p32(0) +                  // user_name off/size (empty)
	       p32(0) + p32(0) +                  // password off/size (empty)
	       p32(0) + p32(0) +                  // compression, auth_protocol
	       APN16;
}

// encode: single context -> Operation(0)+Count(1)+[off=16,size=52]+struct.
eq(ext.encode_set_lte_attach_config(
	[ { ip_type: 3, roaming: 0, source: 0, access_string: 'ims',
	    user_name: '', password: '', compression: 0, auth_protocol: 0 } ],
	ext.ATTACH_OP_DEFAULT),
	p32(0) + p32(1) + p32(16) + p32(52) + attach_ctx_bytes(3),
	'lte-attach: encode single context');

// encode: real 3-context Set (home/partner/non-partner), Operation defaults to 0.
// ref-array offsets progress 32,84,136 (8+8*3, then +52 each) from buffer start.
eq(ext.encode_set_lte_attach_config([
		{ ip_type: 1, roaming: ext.ROAMING_HOME,        source: ext.CONTEXT_SOURCE_ADMIN, access_string: 'ims' },
		{ ip_type: 1, roaming: ext.ROAMING_PARTNER,     source: ext.CONTEXT_SOURCE_ADMIN, access_string: 'ims' },
		{ ip_type: 1, roaming: ext.ROAMING_NON_PARTNER, source: ext.CONTEXT_SOURCE_ADMIN, access_string: 'ims' },
	]),
	p32(0) + p32(3) +
	p32(32) + p32(52) + p32(84) + p32(52) + p32(136) + p32(52) +
	(p32(1) + p32(0) + p32(0) + p32(44) + p32(6) + p32(0) + p32(0) + p32(0) + p32(0) + p32(0) + p32(0) + APN16) +
	(p32(1) + p32(1) + p32(0) + p32(44) + p32(6) + p32(0) + p32(0) + p32(0) + p32(0) + p32(0) + p32(0) + APN16) +
	(p32(1) + p32(2) + p32(0) + p32(44) + p32(6) + p32(0) + p32(0) + p32(0) + p32(0) + p32(0) + p32(0) + APN16),
	'lte-attach: encode 3-context set (roaming enums, offset progression)');

// decode: INFO buffer (no Operation) Count(1)+[off=12,size=52]+struct.
eq(ext.decode_lte_attach_config(
	p32(1) + p32(12) + p32(52) + attach_ctx_bytes(2)),
	{ contexts: [ { ip_type: 2, roaming: 0, source: 0, access_string: 'ims',
	                user_name: '', password: '', compression: 0, auth_protocol: 0 } ] },
	'lte-attach: decode single context');

eq(ext.decode_lte_attach_config(p32(0)), { contexts: [] }, 'lte-attach: decode empty');

// decode robustness: a pair whose struct runs past the buffer is dropped, no OOB.
eq(ext.decode_lte_attach_config(p32(1) + p32(12) + p32(52)),
	{ contexts: [] }, 'lte-attach: decode truncated struct stays bounded');

// --- on_answer: what counts as "the modem answered MBIM" ---------------------
// The hardware-recovery gate asks whether this endpoint speaks the protocol we
// chose, not whether the command worked. A FUNCTION_ERROR carrying OUR
// transaction id settles that as firmly as a COMMAND_DONE does — the function
// parsed our frame and rejected it — and leaving it out would let a modem that
// answers only function errors stay unarmed for good.
let fe_answers = 0;
let fe_errs = [];
let fec = mbim_client.create({ send_raw: () => true, register: () => null,
	unregister: () => null },
	{ on_answer: () => fe_answers++, on_error: (c, k) => push(fe_errs, k) });

// a pending request, then a function error naming its transaction
let fe_cb = 'unset';
fec.raw_send('', 7, (err) => { fe_cb = err; });
fec.on_message({ type: mbim.MSG_FUNCTION_ERROR, txn: 7, error: 3 });
eq(fe_answers, 1, 'on_answer: a MATCHED function error is the modem answering MBIM');
eq(fe_cb?.error, 'function_error', 'on_answer: the caller still gets its error');

// ...and one that matches nothing is not our modem answering us: it may not
// even be a reply to this client
fec.on_message({ type: mbim.MSG_FUNCTION_ERROR, txn: 4242, error: 3 });
eq(fe_answers, 1, 'on_answer: an UNMATCHED function error arms nothing');

// an indication is unsolicited, and deliberately not counted either — the
// criterion is a frame answering a transaction of ours
fec.on_message({ type: mbim.MSG_INDICATE_STATUS, service: 'x', cid: 1, info: '' });
eq(fe_answers, 1, 'on_answer: an indication is not an answer to anything we asked');

// --- VISIBLE_PROVIDERS (basic_connect cid 8) --------------------------------
//
// TWO OFFSET BASES, and swapping them decodes into garbage that still looks
// like data. The array's (offset, size) pairs are relative to the information
// buffer; the two string pairs INSIDE a provider are relative to THAT
// PROVIDER's start — libmbim reads the pair at `information_buffer_offset +
// relative_offset` and the data at `information_buffer_offset +
// struct_start_offset + offset` (mbim-message.c:553-565, 1.32.0).
//
// Built by hand for exactly that reason: a round trip through our own encoder
// would agree with itself whichever base it used.
(() => {
	let w = (s) => {
		let out = '';
		for (let i = 0; i < length(s); i++)
			out += struct.pack('<H', ord(s, i));
		return out;
	};

	// one provider: fixed 32 bytes, then the two strings inside its own region
	let mk = (id, name, state, cls, rssi) => {
		let sid = w(id), snm = w(name);
		// strings start after the fixed part, offsets from the struct start
		let fixed = struct.pack('<II', 32, length(sid)) +
			struct.pack('<I', state) +
			struct.pack('<II', 32 + length(sid), length(snm)) +
			struct.pack('<III', cls, rssi, 0);

		return fixed + sid + snm;
	};

	let p1 = mk('26201', 'Telekom.de', 1 /* HOME */ | 16 /* REGISTERED */, 8, 20);
	let p2 = mk('262023', 'Vodafone', 2 /* FORBIDDEN */, 8, 15);
	let head = 4 + 2 * 8;

	let buf = struct.pack('<I', 2) +
		struct.pack('<II', head, length(p1)) +
		struct.pack('<II', head + length(p1), length(p2)) +
		p1 + p2;

	let r = bc.commands.VISIBLE_PROVIDERS.decode(buf);

	eq(length(r.operators), 2, 'providers: both entries decoded');
	eq(r.operators[0].mcc, 262, 'providers: mcc split off the concatenated plmn');
	eq(r.operators[0].mnc, 1, 'providers: ...and the mnc');
	eq(r.operators[0].mnc_digits, 2, 'providers: a 5-digit id is a 2-digit mnc');
	eq(r.operators[0].description, 'Telekom.de', 'providers: the name, read at the struct-relative offset');
	eq(r.operators[0].home, true, 'providers: the home bit');
	eq(r.operators[0].registered, true, 'providers: ...and the registered bit');
	eq(r.operators[0].forbidden, false, 'providers: ...and one that is not set');

	eq(r.operators[1].mnc, 23, 'providers: a 6-digit id is a 3-digit mnc');
	eq(r.operators[1].mnc_digits, 3, 'providers: ...and says so');
	eq(r.operators[1].description, 'Vodafone', 'providers: second name');
	eq(r.operators[1].forbidden, true, 'providers: the forbidden bit');

	// a truncated buffer stops the list rather than inventing entries
	eq(length(bc.commands.VISIBLE_PROVIDERS.decode(substr(buf, 0, head + 10)).operators), 0,
		'providers: an entry running past the buffer ends the list');
	eq(length(bc.commands.VISIBLE_PROVIDERS.decode(struct.pack('<I', 3)).operators), 0,
		'providers: a count with no pair table decodes to nothing');
	eq(length(bc.commands.VISIBLE_PROVIDERS.decode('').operators), 0,
		'providers: an empty buffer decodes to nothing');

	// and a provider with no name is not a provider with an empty one
	let anon = mk('26203', '', 8, 8, 10);
	let abuf = struct.pack('<I', 1) + struct.pack('<II', 12, length(anon)) + anon;

	eq(bc.commands.VISIBLE_PROVIDERS.decode(abuf).operators[0].description, null,
		'providers: a zero-size name reads as none, not as an empty string');

	// A STRING BELONGS TO ITS OWN PROVIDER. Bounding it against the whole
	// buffer only stops a read off the end; it lets a record point at the
	// fixed fields or at the NEXT provider's name, and the answer then looks
	// exactly like a right one.
	let one = mk('26201', 'Telekom.de', 1, 8, 20);

	// name offset 0 = inside this record's own fixed part
	let inside = struct.pack('<II', 32, 10) + struct.pack('<I', 1) +
		struct.pack('<II', 0, 10) + struct.pack('<III', 8, 20, 0) + w('26201');
	let ibuf = struct.pack('<I', 1) + struct.pack('<II', 12, length(inside)) + inside;

	eq(bc.commands.VISIBLE_PROVIDERS.decode(ibuf).operators[0].description, null,
		'providers: a name pointing into the fixed part is refused, not read');

	// a name running past the END of its own record — still inside the buffer,
	// because a second provider follows it
	let over = struct.pack('<II', 32, 10) + struct.pack('<I', 1) +
		struct.pack('<II', 32, 200) + struct.pack('<III', 8, 20, 0) + w('26201');
	let obuf = struct.pack('<I', 2) +
		struct.pack('<II', 20, length(over)) +
		struct.pack('<II', 20 + length(over), length(one)) +
		over + one;

	eq(bc.commands.VISIBLE_PROVIDERS.decode(obuf).operators[0].description, null,
		'providers: a name running into the next provider is refused');
	eq(bc.commands.VISIBLE_PROVIDERS.decode(obuf).operators[1].description, 'Telekom.de',
		'providers: ...and the next provider still decodes');

	// an odd byte count is not UTF-16
	let odd = struct.pack('<II', 32, 10) + struct.pack('<I', 1) +
		struct.pack('<II', 42, 5) + struct.pack('<III', 8, 20, 0) + w('26201') + w('Telekom');
	let dbuf = struct.pack('<I', 1) + struct.pack('<II', 12, length(odd)) + odd;

	eq(bc.commands.VISIBLE_PROVIDERS.decode(dbuf).operators[0].description, null,
		'providers: an odd byte count is not a UTF-16 string');

	// AND AN ID THAT IS NOT A PLMN IS NOT SPLIT INTO ONE. "at least five
	// characters" made a seven-digit id an mnc_digits of 4, and a non-numeric
	// one was coerced to a number — both then travelled as usable results.
	let bad = (id) => {
		let pr = mk(id, 'X', 1, 8, 20);
		let b = struct.pack('<I', 1) + struct.pack('<II', 12, length(pr)) + pr;
		return bc.commands.VISIBLE_PROVIDERS.decode(b).operators[0];
	};

	eq(bad('2620111').mcc, null, 'providers: a seven-digit id is not a plmn');
	eq(bad('2620111').mnc_digits, null, 'providers: ...and claims no mnc width');
	eq(bad('26x01').mcc, null, 'providers: a non-numeric id is not a plmn');
	eq(bad('2620').mcc, null, 'providers: a four-digit id is not a plmn');
	eq(bad('26x01').description, 'X', 'providers: ...but the name still comes through');
	eq(bad('26x01').provider_id, '26x01', 'providers: ...and the raw id is kept');
})();

// a hub that holds a frame back ('held', see client.uc) fails the request at
// once, without counting it and without leaving a pending transaction
{
	let herrs = [], hcb = 'unset';
	let hc = mbim_client.create({ send_raw: () => 'held', register: () => null,
		unregister: () => null }, { on_error: (c, k) => push(herrs, k) });

	eq(hc.raw_send('', 9, (err) => { hcb = err; }), false, 'held: raw_send refuses');
	eq([ hcb?.error, herrs, length(keys(hc.pending)) ], [ 'send', [], 0 ],
		'held: a send error for the caller, no counted error, nothing pending');
}

// --- network modes <-> MBIM data class (option modes, natively) --------------
{
	let M = { gsm: 1 << 2, umts: 1 << 3, lte: 1 << 4, tds: 1 << 5, nr5g: 1 << 6 };
	let NR = ext.DATA_CLASS_5G_NSA | ext.DATA_CLASS_5G_SA;

	// standard bits: 5G is both, the way ModemManager sends it
	eq(backend.data_class_from_modes(M.lte | M.nr5g), ext.DATA_CLASS_LTE | NR,
		'modes: lte,nr5g -> LTE | 5G_NSA | 5G_SA');
	eq(backend.data_class_from_modes(M.umts),
		ext.DATA_CLASS_UMTS | ext.DATA_CLASS_HSDPA | ext.DATA_CLASS_HSUPA, 'modes: umts is the whole 3G family');
	eq(backend.data_class_from_modes(M.tds), 0,
		'modes: td-scdma alone names nothing MBIM can select (0 would read as "any")');

	// the T99W175 (HW-read 2026-11-08): caps "umts, hsdpa, hsupa, lte,
	// 5g-nsa, custom", custom name "5G UWB" — CUSTOM is its 5G SA
	let x55 = ext.DATA_CLASS_UMTS | ext.DATA_CLASS_HSDPA | ext.DATA_CLASS_HSUPA |
		ext.DATA_CLASS_LTE | ext.DATA_CLASS_5G_NSA | ext.DATA_CLASS_CUSTOM;

	eq(backend.custom_class(x55, '5G UWB'), ext.DATA_CLASS_5G_SA,
		'custom: "5G" on caps that list 5G_NSA already stands for 5G SA');
	eq(backend.data_class_custom(ext.DATA_CLASS_LTE | NR, x55, '5G UWB'),
		ext.DATA_CLASS_LTE | ext.DATA_CLASS_5G_NSA | ext.DATA_CLASS_CUSTOM,
		'modes: the CUSTOM fallback on that modem is 5G_NSA | CUSTOM, in place of 5G_SA');
	eq(backend.data_class_custom(ext.DATA_CLASS_LTE, x55, '5G UWB'), null,
		'modes: ...and there is none for a mask without the bit CUSTOM stands for');
	eq(backend.data_class_custom(ext.DATA_CLASS_LTE | NR, 0x3f | NR, ''), null,
		'modes: ...nor on caps without CUSTOM');
	eq(backend.modes_from_data_class(x55, x55, '5G UWB'), M.umts | M.lte | M.nr5g,
		'modes: its default preferred classes read back as umts,lte,nr5g');
	eq(backend.modes_from_data_class(ext.DATA_CLASS_LTE | ext.DATA_CLASS_CUSTOM, x55, '5G UWB'), M.lte | M.nr5g,
		'modes: CUSTOM alone beside LTE still reads as nr5g on that modem');

	// "5GSA/TDS" (RM502Q) without 5G_SA in its caps: CUSTOM is the SA bit;
	// "5G" without 5G_NSA: CUSTOM is NSA (mm-modem-helpers-mbim.c:34-66, 1.24.0)
	eq(backend.custom_class(ext.DATA_CLASS_LTE | ext.DATA_CLASS_5G_NSA | ext.DATA_CLASS_CUSTOM, '5GSA/TDS'),
		ext.DATA_CLASS_5G_SA, 'custom: "5GSA" is 5G SA');
	eq(backend.custom_class(ext.DATA_CLASS_LTE | ext.DATA_CLASS_CUSTOM, '5G/TDS'),
		ext.DATA_CLASS_5G_NSA, 'custom: "5G" on caps without 5G_NSA is NSA');
	eq(backend.custom_class(ext.DATA_CLASS_LTE, '5G'), 0,
		'custom: a name without the CUSTOM bit stands for nothing');
}

// --- MBIM Auth: AKA run by the modem (libmbim 1.32.0 data/mbim-service-auth.json)
// Hand-built wire buffers: a wrong offset here would hand IMS a key that is
// half CK and half AUTS, and nothing downstream could tell.
{
	let R = '00112233445566778899aabbccddeeff', A = 'ffeeddccbbaa99887766554433221100';
	let rb = backend.auth_request(hexdec(R), hexdec(A), null);

	eq(length(rb), 32, 'auth: an AKA query is RAND then AUTN, 32 bytes');
	eq(hexenc(rb), R + A, 'auth: ...in that order, raw');

	let ab = backend.auth_request(hexdec(R), hexdec(A), 'WLAN');
	eq(struct.unpack('<II', substr(ab, 32, 8)), [ 40, 8 ], 'auth: AKAP names its network at offset 40, UTF-16');
	eq(substr(ab, 40, 8), 'W\0L\0A\0N\0', 'auth: ...the name itself');

	// Res[16] ResLen IK[16] CK[16] Auts[14]
	let res = hexdec('0102030405060708') + "\0\0\0\0\0\0\0\0";
	let ik = hexdec('11111111111111111111111111111111'), ck = hexdec('22222222222222222222222222222222');
	let auts = hexdec('3333333333333333333333333333');
	let wire = res + struct.pack('<I', 8) + ik + ck + auts;

	eq(backend.auth_response(wire, false),
		{ res: '0102030405060708', ik: hexenc(ik), ck: hexenc(ck) },
		'auth: RES cut to ResLen, then IK, then CK');
	eq(backend.auth_response(wire, true), { sync: true, auts: hexenc(auts) },
		'auth: a sync failure answers the AUTS from the same layout');
	eq(backend.auth_response(substr(wire, 0, 60), false), null, 'auth: a short buffer is no answer');
	eq(backend.auth_response(res + struct.pack('<I', 2) + ik + ck + auts, false), null,
		'auth: a RES shorter than 4 bytes is no answer');

	let seen = null, reply = null, got = null;
	let mc = { command_raw: (u, c, i, cb, o) => { seen = { u, c, i, o }; reply(cb); } };

	reply = (cb) => cb(null, wire);
	backend.auth_aka(mc, R, A, null, (e, r) => got = e ?? r);
	eq([ seen.u, seen.c, seen.o.cmd_type ], [ backend.AUTH_SERVICE, 1, mbim.CMD_QUERY ],
		'auth: AKA is a QUERY of cid 1 on the Auth service');
	eq(seen.o.no_recovery, true, 'auth: a refused challenge does not count against the channel');
	eq(got.res, '0102030405060708', 'auth: the keys come back in hex');

	backend.auth_aka(mc, R, A, 'WLAN', (e, r) => got = e ?? r);
	eq(seen.c, 2, "auth: AKA' (a network name given) is cid 2");

	reply = (cb) => cb({ error: 'mbim', status: 36, info: wire });
	backend.auth_aka(mc, R, A, null, (e, r) => got = e ?? r);
	eq(got, { sync: true, auts: hexenc(auts) }, 'auth: status 36 is a resync, not an error');

	// the FM350-GL answers a made-up challenge with status 36 and a zero AUTS
	let zero = res + struct.pack('<I', 8) + ik + ck + substr("\0\0\0\0\0\0\0\0\0\0\0\0\0\0", 0, 14);
	reply = (cb) => cb({ error: 'mbim', status: 36, info: zero });
	backend.auth_aka(mc, R, A, null, (e, r) => got = e ?? r);
	eq(got, { error: 'no_auts' }, 'auth: a resync with an all-zero AUTS is a failure, not a resync');

	reply = (cb) => cb({ error: 'mbim', status: 35 });
	backend.auth_aka(mc, R, A, null, (e, r) => got = e ?? r);
	eq(got, { error: 'mac' }, 'auth: status 35 is a MAC failure');

	reply = (cb) => cb({ error: 'unsupported_service', detail: 'auth/AKA' });
	backend.auth_aka(mc, R, A, null, (e, r) => got = e ?? r);
	eq(got.error, 'unsupported_service', 'auth: a modem without the service says so');
}

// --- Intel USB Profile: u32 byte length + UTF-16LE text, both ways
// (Wireshark packet-mbim.c MBIM_CID_INTC_USBPROFILE)
{
	let req = backend.usb_profile_request('AT+X?');
	eq(struct.unpack('<I', substr(req, 0, 4))[0], 10, 'usb profile: the length counts bytes, not characters');
	eq(substr(req, 4), 'A\0T\0+\0X\0?\0', 'usb profile: the text in UTF-16LE, unpadded');

	let ans = struct.pack('<I', 4) + 'O\0K\0';
	eq(backend.usb_profile_response(ans), 'OK', 'usb profile: the answer decodes');
	eq(backend.usb_profile_response(struct.pack('<I', 40) + 'O\0K\0'), null,
		'usb profile: a length past the buffer is no answer');
	eq(backend.usb_profile_response(struct.pack('<I', 3) + 'O\0K\0'), null,
		'usb profile: an odd byte count is no UTF-16');

	let seen = null, got = null;
	backend.usb_profile({ command_raw: (u, c, i, cb, o) => { seen = { u, c, o }; cb(null, ans); } },
		'AT+X?', (e, r) => got = e ?? r);
	eq([ seen.u, seen.c, seen.o.cmd_type, seen.o.no_recovery, got ],
		[ backend.USB_PROFILE_SERVICE, 1, null, true, 'OK' ],
		'usb profile: a SET of cid 1, never a recovery vote');
	eq(mbim.service_name(backend.USB_PROFILE_SERVICE), 'intel_usb_profile', 'usb profile: named in the logs');
}

// --- MS Host Shutdown: NOTIFY is an empty SET (data/mbim-service-ms-host-shutdown.json)
{
	let seen = null, got = 'unset';
	backend.host_shutdown({ command_raw: (u, c, i, cb, o) => { seen = { u, c, i, o }; cb(null, ''); } },
		(e) => got = e);
	eq([ seen.u, seen.c, seen.i ], [ '883b7c26-985f-43fa-9804-27d7fb80959c', 1, '' ],
		'host shutdown: cid 1 on the MS Host Shutdown service, no body');
	eq([ seen.o.cmd_type, seen.o.no_recovery, got ], [ null, true, null ],
		'host shutdown: a SET (the default), never a recovery vote');
}

done('test_mbim_backend');
