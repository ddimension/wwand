// wwand tests — backend-neutral SMS dispatch (sms.uc), QMI path.
// Drives the list -> per-entry raw-read -> reassemble flow and delete against a
// fake modem.wms client (the schema + PDU decode are covered by test_wms /
// test_sms_pdu; here we pin the dispatch, storage mapping and index plumbing).

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as sms from 'wwand/sms.uc';
import * as simops from 'wwand/simops.uc';
import * as sms_rx from 'wwand/sms_rx.uc';

// a minimal SMS-DELIVER PDU for gsm7 "hi" (SMSC 00, sender +12, UD e834)
const PDU_HI = [ 0x00, 0x04, 0x02,0x91,0x21, 0x00,0x00,
                 0x20,0x10,0x10,0,0,0,0x00, 0x02, 0xe8,0x34 ];

let deleted = [];

// fake QMI WMS client: LIST returns two entries, RAW_READ returns the same PDU,
// DELETE records its args.
let modem = {
	wms: {
		request: function(name, args, cb) {
			if (name == 'LIST_MESSAGES')
				return cb(null, { list: [ { memory_index: 1, tag: 0 },
				                          { memory_index: 4, tag: 1 } ] });
			if (name == 'RAW_READ')
				return cb(null, { raw: { tag: 0, format: 6, data: PDU_HI } });
			if (name == 'DELETE') {
				push(deleted, args);
				return cb(null);
			}
			return cb({ error: 'unexpected', name: name });
		},
	},
};

// --- list: chooses qmi, reads both entries, reassembles -----------------------
sms.sms_list(modem, 'SM', (err, res) => {
	eq(err, null, 'list: no error');
	eq(length(res.messages), 2, 'list: two messages');
	eq(res.messages[0].text, 'hi', 'list: decoded text');
	eq(modem._sms_be, 'qmi', 'list: qmi backend cached');
});

// --- read one by index --------------------------------------------------------
sms.sms_read(modem, 'ME', 4, (err, res) => {
	eq(err, null, 'read: no error');
	eq(res.message.text, 'hi', 'read: decoded text');
	eq(res.message.index, 4, 'read: index echoed');
	eq(res.message.storage, 'ME', 'read: storage echoed');
});

// --- delete maps storage 'ME' -> NV(1) and passes the index -------------------
sms.sms_delete(modem, 'ME', 4, (err, res) => {
	eq(err, null, 'delete: no error');
	ok(res.ok, 'delete: ok');
});
eq(deleted[0].storage, 1, 'delete: storage ME -> NV(1)');
eq(deleted[0].memory_index, 4, 'delete: index passed');

// --- 'SM' maps to UIM(0) ------------------------------------------------------
sms.sms_delete(modem, 'SM', 2, () => {});
eq(deleted[1].storage, 0, 'delete: storage SM -> UIM(0)');

// --- deleting a SET, which is what the UI actually needs ----------------------
//
// NOT a protocol "delete all", although every backend offers one. A bulk
// primitive deletes what is in the store when the MODEM runs it, not what the
// operator was shown, so a message arriving between the list and the click goes
// with it (ddimension/luci-app-wwand#8). Deleting the listed indices cannot do
// that.
deleted = [];
sms.sms_delete(modem, 'SM', [ 2, 5, 9 ], (err, res) => {
	eq(err, null, 'multi: no error');
	ok(res.ok, 'multi: ok');
	eq(res.deleted, 3, 'multi: all three deleted');
	eq(res.requested, 3, 'multi: and all three were requested');
	eq(length(res.failed), 0, 'multi: nothing failed');
});
eq(map(deleted, (d) => d.memory_index), [ 9, 5, 2 ],
	'multi: DESCENDING — a firmware that compacted its store could not shift a pending index');

// duplicates and junk are dropped rather than sent twice
deleted = [];
sms.sms_delete(modem, 'SM', [ 3, 3, -1, 7 ], (err, res) => {
	eq(res.deleted, 2, 'multi: duplicate collapsed, negative dropped');
});
eq(map(deleted, (d) => d.memory_index), [ 7, 3 ], 'multi: each surviving index sent once');

// an empty set is an error, not a silent success — a UI bug must not read as
// "deleted nothing, fine"
sms.sms_delete(modem, 'SM', [], (err, res) => {
	eq(err?.error, 'no_index', 'multi: an empty set is refused');
	eq(res, null, 'multi: and returns no result');
});

// A SINGLE index keeps the reply shape it always had, because rpc callers and
// the per-row Delete button still use it.
deleted = [];
sms.sms_delete(modem, 'SM', 6, (err, res) => {
	eq(err, null, 'single: unchanged');
	ok(res.ok, 'single: plain ok');
	eq(res.deleted, null, 'single: no multi bookkeeping in the reply');
});

// AN EMPTY SELECTION MUST NOT DELETE ANYTHING, and the ubus layer is where that
// is decided. ubus fills a declared argument with its default when the caller
// omits it, so `index` arrives as 0 whether or not anyone asked for slot 0 —
// `indices: []` therefore used to fall through to "delete index 0" and issue a
// real delete. HW-confirmed on an NR7101: the modem answered +CMS ERROR 321,
// which it only does because the command was sent (2026-09-12).
(function() {
	let sent = [];
	let fake = { _sms_be: 'qmi', wms: { request: (n, a, cb) => { push(sent, a.memory_index); cb(null); } } };
	let ops = {};

	simops.install(ops, {
		log: (l, m) => null,
		check_modem: (ref, cb) => (ref == 'm0') ? { modem: fake } : cb({ error: 'no_such_modem' }, null),
	});

	let got;
	ops.modem_sms_delete('m0', 'SM', 0, [], (e, r) => { got = e; });
	eq(got?.error, 'no_index', 'ubus: an empty selection is refused');
	eq(length(sent), 0, 'ubus: and NOTHING was sent to the modem');

	ops.modem_sms_delete('m0', 'SM', 0, null, (e, r) => { got = e; });
	eq(got?.error, 'no_index', 'ubus: a bare index 0 is refused too — it is the placeholder');
	eq(length(sent), 0, 'ubus: still nothing sent');

	// ...but slot 0 is real on QMI (wwand#94): reachable as a list
	ops.modem_sms_delete('m0', 'ME', null, [ 0 ], (e, r) => { got = r; });
	eq([ sent, got?.deleted ], [ [ 0 ], 1 ], 'ubus: slot 0 is deleted when listed');
	sent = [];

	// ...and a real request still goes through, both shapes
	ops.modem_sms_delete('m0', 'SM', 3, [], (e, r) => { got = e; });
	eq(sent, [ 3 ], 'ubus: a positive single index is deleted');

	sent = [];
	ops.modem_sms_delete('m0', 'SM', 0, [ 2, 5 ], (e, r) => { got = e; });
	eq(sent, [ 5, 2 ], 'ubus: a list is deleted, highest first');
})();

// --- one bad slot must not strand the rest -----------------------------------
// The case this exists for is a full SIM: index 30 failing is no reason for
// 31..47 to survive, and the caller needs to be told which one went wrong
// rather than just "error".
let flaky_deleted = [];
let flaky = {
	// backend pre-selected: this fixture exercises the LOOP, not the probe
	_sms_be: 'qmi',
	wms: {
		request: function(name, args, cb) {
			if (name != 'DELETE')
				return cb({ error: 'unexpected', name: name });
			if (args.memory_index == 5)
				return cb({ error: 'qmi', result: 1, code: 48 });
			push(flaky_deleted, args.memory_index);
			return cb(null);
		},
	},
};

sms.sms_delete(flaky, 'SM', [ 2, 5, 9 ], (err, res) => {
	eq(err, null, 'partial: not reported as a failed call');
	ok(!res.ok, 'partial: but not ok either');
	eq(res.deleted, 2, 'partial: the other two went');
	eq(length(res.failed), 1, 'partial: one failure recorded');
	eq(res.failed[0].index, 5, 'partial: named by index');
	eq(res.failed[0].error?.detail?.code, 48,
		'partial: with the backend error kept, in the shape it always had');
});
eq(flaky_deleted, [ 9, 2 ], 'partial: the failure did not stop the loop');

// ...and a SINGLE index that fails still reports the bare error it always did
sms.sms_delete(flaky, 'SM', 5, (err, res) => {
	eq(err?.detail?.code, 48, 'single: a failure is still the plain error');
	eq(res, null, 'single: and no result');
});

// --- no WMS -> unsupported_on_backend ----------------------------------------
sms.sms_list({}, 'SM', (err, res) => {
	eq(err.error, 'unsupported_on_backend', 'no wms -> unsupported_on_backend');
});

// A SEND can be the first SMS operation on a modem, and WMS is allocated
// lazily — the list/read/delete path reaches _ensure_wms through
// sms_backend(), the send path did not. On a QMI-only modem that meant
// send-first found modem.wms null and fell through to an AT path that may not
// exist at all.
{
	let ensured = 0, sent = [];
	// forward-declared: the closure refers to `m` (ucode has no hoisting)
	let m;
	m = {
		_ensure_wms: function(cb) {
			ensured++;
			// what the real one does: allocate, then hand control back
			m.wms = { request: (name, args, rcb) => {
				push(sent, name);
				rcb(null, { message_id: 1 });
			} };
			cb();
		},
	};

	sms.sms_send(m, '+491700000000', 'hi', (err, res) => {
		eq(err, null, 'send-first: succeeds without a prior list');
		eq(res.parts, 1, 'send-first: one part');
	});

	eq(ensured, 1, 'send-first: the WMS client is allocated on the send itself');
	eq(sent, [ 'RAW_SEND' ], 'send-first: and the message goes out over WMS, not AT');
}

// --- AT path: the CMGL header a Fibocom actually sends -----------------------
//
// Verbatim from an FM350-GL holding four messages (ddimension/wwand#29). The
// spaces after the commas are the whole bug: the header regex tolerated
// whitespace only after the colon, so `+CMGL: 1, 1,, 32` did not match, the
// pending entry stayed null, and the PDU line under it was dropped too. The AT
// exchange in the log looks perfect and the list comes back empty.

let at_sent = [];

function at_modem(lines)
{
	return {
		at: {
			send: (cmd, cb) => {
				push(at_sent, cmd);
				cb(null, { lines: (cmd == 'AT+CMGL=4') ? lines : [ 'OK' ] });
			},
		},
	};
}

// index 1 and 3 from his paste, with their real PDUs
let FIB = [
	'+CMGL: 1, 1,, 32',
	'07912618016418F9040B912618420024F00000629041316165820EE8373B0CA297E774D0BC3DAF01',
	'+CMGL: 3, 1,, 81',
	'07912618482452950406D05826080000629041315312824A282C3305A286E5693368DA9C82D665D01B5E9687E96F39881D4EBB41E8B03B1F0649E135D86BDA9CBA40D9FA1A346D4E5B6137885E96D7E72078781D4E83B0CC10',
	'OK',
];

sms.sms_list(at_modem(FIB), 'SM', (err, res) => {
	eq(err, null, 'cmgl: spaced header is not an error');
	eq(length(res?.messages ?? []), 2, 'cmgl: both messages come back, not zero');
	eq(res.messages[0].index, 1, 'cmgl: the index from the spaced header');
	eq(res.messages[1].index, 3, 'cmgl: ...and the second one');
});

// the canonical unspaced form must keep working
let TIGHT = [
	'+CMGL: 2,1,,33',
	'07912618016418F9040B912618420024F000006290413143548210E8373B0C0AB7D3E7F71C74BF87DD',
	'OK',
];

sms.sms_list(at_modem(TIGHT), 'SM', (err, res) => {
	eq(err, null, 'cmgl: unspaced header still parses');
	eq(length(res?.messages ?? []), 1, 'cmgl: ...and yields its message');
	eq(res.messages[0].index, 2, 'cmgl: with its index');
});

// Text mode has a different field layout (`+CMGL: 1,"REC READ","62…","",…`) and
// this modem can produce it — the reporter's cross-check did. The PDU-mode
// header must not match it, or a text-mode listing would be paired with the
// hex line under it and decoded as something it is not.
let TEXT_MODE = [
	'+CMGL: 1,"REC READ","62812400420","","2026/09/14 13:16:56+28"',
	'0068006F006C00610020007400650073007400200073006D00730035',
	'OK',
];

sms.sms_list(at_modem(TEXT_MODE), 'SM', (err, res) => {
	eq(err, null, 'cmgl: a text-mode listing is not an error');
	eq(length(res?.messages ?? []), 0, 'cmgl: ...and is not parsed as PDU mode');
});

// A LINE BETWEEN A HEADER AND ITS PDU. Accepting "any non-empty line that does
// not start with +" as the payload meant an interleaved status word — RING here,
// but OK or a bare vendor notice just as well — was stored as the PDU, cleared
// `pending`, and the real PDU under it was then dropped with nothing pending to
// attach it to. Requiring even-length hex makes the status word invisible and
// the message survives.
let INTERLEAVED = [
	'+CMGL: 7, 1,, 32',
	'RING',
	'07912618016418F9040B912618420024F00000629041316165820EE8373B0CA297E774D0BC3DAF01',
	'OK',
];

sms.sms_list(at_modem(INTERLEAVED), 'SM', (err, res) => {
	eq(length(res?.messages ?? []), 1, 'cmgl: a status line between header and PDU does not lose the message');
	eq(res.messages[0].index, 7, 'cmgl: ...and it keeps its index');
});

// --- write (an SMS over IMS into the modem's store) and modem_sms_deliver ---
(function() {
	let HI = '0004029121000020101000000000' + '02e834';	// PDU_HI: no SMSC field, "hi"
	let reqs = [];
	let fake = { _sms_be: 'qmi', wms: { request: (n, a, cb) => {
		push(reqs, [ n, a ]);
		if (n == 'RAW_WRITE')
			return cb(null, { memory_index: 7 });
		cb(null, {});
	} } };
	let got;
	sms.sms_write(fake, 'ME', HI, (e, r) => { got = [ e, r ]; });
	eq(got, [ null, { index: 7 } ], 'write qmi: the memory index');
	eq([ reqs[0][0], reqs[0][1].raw.storage_type, reqs[0][1].raw.format, length(reqs[0][1].raw.data) ],
		[ 'RAW_WRITE', 1, 6, 17 ], 'write qmi: Raw Write into NV, GSM/WCDMA PP, the whole PDU');
	eq([ reqs[1][0], reqs[1][1].tag ], [ 'MODIFY_TAG', { storage_type: 1, memory_index: 7, tag: 1 } ],
		'write qmi: then tagged MT not read');
	sms.sms_write(fake, 'SM', '', (e, r) => { got = e; });
	eq(got?.error, 'invalid_pdu', 'write: no PDU');

	let bad = { _sms_be: 'qmi', wms: { request: (n, a, cb) => cb({ qmi_error: 0x15 }, null) } };
	sms.sms_write(bad, 'SM', HI, (e, r) => { got = e; });
	eq(got?.error, 'qmi', 'write qmi: a refused write is an error');

	// AT: CMGW=<TPDU octets>,0 with the PDU after the prompt; the index from +CMGW
	let at_cmds = [], pdus = [];
	let fat = { _sms_be: 'at', at: {
		send: (c, cb) => { push(at_cmds, c); cb(null, { lines: [ 'OK' ] }); },
		send_pdu: (c, p, cb) => { push(at_cmds, c); push(pdus, p); cb(null, { lines: [ '+CMGW: 12', 'OK' ] }); },
	} };
	sms.sms_write(fat, 'ME', HI, (e, r) => { got = [ e, r ]; });
	eq([ got, at_cmds, pdus ], [ [ null, { index: 12 } ],
		[ 'AT+CPMS="ME","ME","ME"', 'AT+CMGF=0', 'AT+CMGW=16,0' ], [ HI ] ], 'write at: CPMS, PDU mode, CMGW REC UNREAD');

	let fmb = { _sms_be: 'mbim' };
	sms.sms_write(fmb, 'ME', HI, (e, r) => { got = e; });
	eq(got?.error, 'unsupported_on_backend', 'write mbim: native MBIM has no write');

	// simops: deliver -> write + the event sms
	let events = [];
	reqs = [];
	fake._emit = (ev, d) => push(events, [ ev, d ]);
	let ops = {};
	simops.install(ops, {
		log: () => null,
		check_modem: (ref, cb) => (ref == 'm0') ? { modem: fake } : cb({ error: 'no_such_modem' }, null),
	});
	ops.modem_sms_deliver('m0', null, HI, 'ims', (e, r) => { got = [ e, r ]; });
	eq(got, [ null, { ok: true, storage: 'ME', index: 7 } ], 'deliver: written, ME by default');
	eq([ events[0][0], events[0][1].storage, events[0][1].index, events[0][1].text, events[0][1].via ],
		[ 'sms', 'ME', 7, 'hi', 'ims' ], 'deliver: announced like a received SMS');
	ops.modem_sms_deliver('m0', 'SM', HI, 'ims', (e, r) => { got = r; });
	eq([ got.storage, reqs[2][1].raw.storage_type ], [ 'SM', 0 ], 'deliver: SM on request');
	ops.modem_sms_deliver('m0', 'ME', 'zz', 'ims', (e, r) => { got = e; });
	eq(got?.error, 'invalid_pdu', 'deliver: not an SMS-DELIVER, nothing written');

	// send: a plugin that carries the SMS takes it first
	let taken = [];
	ops.plugins_sms_send = (ref, number, text, cb) => {
		push(taken, number);
		cb(null, { parts: 1, via: 'ims' });
		return true;
	};
	ops.modem_sms_send('m0', '+4915550000003', 'x', (e, r) => { got = r; });
	eq([ taken, got ], [ [ '+4915550000003' ], { parts: 1, via: 'ims' } ], 'send: the plugin took it');
	ops.modem_sms_send('m0', '', 'x', (e, r) => { got = e; });
	eq(got?.error, 'invalid_argument', 'send: no number -> refused before any plugin');
})();

// An index announced by one transport, read through another (wwand#104): MBIM's
// Message Store Status said 1, the modem's AT store holds the message at 0.
(() => {
	let hi = join('', map(PDU_HI, (b) => sprintf('%02X', b)));
	let unread = [ [ 0, hi ] ], cmds = [];
	let fat = { _sms_be: 'at', at: {
		send: (c, cb) => {
			push(cmds, c);
			if (c == 'AT+CMGL=0') {
				let lines = [];
				for (let u in unread) {
					push(lines, sprintf('+CMGL: %d,0,,%d', u[0], length(PDU_HI) - 1));
					push(lines, u[1]);
				}
				push(lines, 'OK');
				return cb(null, { lines: lines });
			}
			if (match(c, /^AT\+CMGR=/))
				return cb(null, { lines: [ '+CMS ERROR: 321' ] });
			cb(null, { lines: [ 'OK' ] });
		},
	} };
	let got;

	sms.sms_read_announced(fat, 'ME', 1, 'mbim', (e, r) => { got = [ e, r ]; });
	eq([ got[0], got[1].foreign, map(got[1].messages, (m) => [ m.index, m.text ]) ], [ null, true, [ [ 0, 'hi' ] ] ],
		'announced mbim, read at: the unread message, with the AT index');
	eq(index(cmds, 'AT+CMGR=1'), -1, 'announced mbim, read at: the MBIM index is never sent to AT');

	unread = [ [ 0, hi ], [ 3, hi ] ];
	sms.sms_read_announced(fat, 'ME', 1, 'mbim', (e, r) => { got = [ e, r ]; });
	eq(map(got[1].messages, (m) => m.index), [ 0, 3 ],
		'announced mbim, read at: two unread -> both, each with its index (the listing marks both read)');

	cmds = [];
	sms.sms_read_announced(fat, 'ME', 5, 'at', (e, r) => { got = [ e, r ]; });
	ok(index(cmds, 'AT+CMGR=5') >= 0 && !got[1]?.foreign, 'announced at, read at: by its own index');

	// end to end through sms_rx: the event carries the AT index; none found -> no event
	let ev = [];
	fat._emit = (n, d) => push(ev, [ n, d ]);
	sms_rx.arm(fat, () => null);
	unread = [ [ 0, hi ] ];
	fat._sms_note('mbim_stored', 1);
	eq([ length(ev), ev[-1][0], ev[-1][1].index, ev[-1][1].text, ev[-1][1].via ], [ 1, 'sms', 0, 'hi', 'mbim' ],
		'sms_rx: an MBIM-announced SMS is reported with the AT index and its text');
	unread = [];
	fat._sms_note('mbim_stored', 2);
	eq(length(ev), 1, 'sms_rx: nothing unread -> no event with a foreign index');
})();

done('test_sms');
