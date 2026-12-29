// wwand tests — shared modem helpers (modem_common.uc).
// Focus: watch_driver, the adaptive fast-telemetry cadence used identically by
// the QMI (modem.uc) and MBIM (modem_mbim.uc) state machines. The per-backend
// modem suites exercise it through a real modem; this pins the cadence unit's
// own behaviour (guards, immediate kick, reschedule, non-overlap, decay, stop).

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as uloop from 'uloop';
import * as regdetail from 'wwand/regdetail.uc';
import * as mc from 'wwand/modem_common.uc';
import * as fakefx from './lib/fakefx.uc';

uloop.init();

// --- telemetry channel selection (at2) ---------------------------------------
// telemetry_at() is a pure selector: open_at() opens BOTH ports up front (at2 is
// a URC source first and a poll channel second), so this only has to return the
// dedicated engine when there is one and the control channel otherwise.

// (1) direct telemetry_at semantics on a hand-built modem.
//
// Asserted by WHERE THE COMMAND LANDS, not by object identity: telemetry_at()
// wraps the engine (it keeps the refusal memory below), so the returned object
// is a proxy and comparing it to the engine would only prove that the wrapper
// exists. Which port a command reaches is what the selector is for.
// forward-declared: a `let` arrow that names its own binding hits ucode's TDZ
let at2_engine, ctrl_engine;
at2_engine = { tag: 'at2', send: (cmd, cb) => { at2_engine._sent = cmd; cb(null, { lines: [ 'OK' ] }); } };
ctrl_engine = { tag: 'ctrl', send: (cmd, cb) => { ctrl_engine._sent = cmd; cb(null, { lines: [ 'OK' ] }); } };
let s = { at: ctrl_engine, at_telemetry: at2_engine };

mc.telemetry_at(s).send('AT+CSQ', () => null);
eq(at2_engine._sent, 'AT+CSQ', 'at2: telemetry goes to the dedicated engine');
eq(ctrl_engine._sent, null, 'at2: and not to the control channel');

at2_engine._sent = null;
mc.telemetry_at(s).send('AT+CESQ', () => null);
eq(at2_engine._sent, 'AT+CESQ', 'at2: selection is stable across calls');

// no second port -> the control channel (open_at aliased at_telemetry to at)
ctrl_engine._sent = null;
let s2 = { at: ctrl_engine };
s2.at_telemetry = s2.at;
mc.telemetry_at(s2).send('AT+CSQ', () => null);
eq(ctrl_engine._sent, 'AT+CSQ', 'at2: no second port -> control channel');

// --- a command this firmware refuses is retired ------------------------------
// A Quectel EC200A answers ERROR to AT+QRSRP?/QRSRQ?/QSINR?/QCAINFO. The fast
// loop asks every second and atcmd logs every error at warn, so the modem wrote
// four warn lines a second forever (ddimension/wwand#19).
let ret_sent = [];
let ret_modem = {
	_at_log: (l, m) => null,
	at_telemetry: { send: (cmd, cb) => { push(ret_sent, cmd); cb({ error: 'ERROR' }, { lines: [] }); },
	                close: () => null },
};
ret_modem.at = ret_modem.at_telemetry;

for (let i = 0; i < 8; i++)
	mc.telemetry_at(ret_modem).send('AT+QRSRP?', () => null);

eq(length(ret_sent), 3, 'retire: asked three times, then never again');
ok(ret_modem._at_retired['AT+QRSRP?'], 'retire: recorded against the command');

// the caller still gets an error, so every `err ? null : parse(...)` keeps working
let ret_err = 'unset';
mc.telemetry_at(ret_modem).send('AT+QRSRP?', (e) => { ret_err = e; });
eq(ret_err?.error, 'unsupported', 'retire: a retired command answers unsupported');

// ...and only THAT command. A second one is unaffected.
ret_sent = [];
mc.telemetry_at(ret_modem).send('AT+CSQ', () => null);
eq(ret_sent, [ 'AT+CSQ' ], 'retire: other commands keep being sent');

// --- a command that never answers, on a port that does (ddimension/wwand#56) --
// An RG520N-EB behind an MHI DUN bridge echoed AT+QENG="servingcell" and never
// replied, while AT+CSQ answered on the same port: a timeout, every tick,
// forever. A timeout counts only when the port answered something else since
// the command last went silent; five of those retire it.
{
	let sent = [];
	let m = {
		_at_log: (l, msg) => null,
		at_telemetry: { send: (cmd, cb) => {
			push(sent, cmd);
			(cmd == 'AT+QENG="servingcell"') ? cb({ error: 'timeout' }, { lines: [] })
				: cb(null, { lines: [ '+CSQ: 20,99', 'OK' ] });
		} },
	};

	for (let i = 0; i < 8; i++) {
		mc.telemetry_at(m).send('AT+CSQ', () => null);
		mc.telemetry_at(m).send('AT+QENG="servingcell"', () => null);
	}

	eq(length(filter(sent, (c) => c == 'AT+QENG="servingcell"')), 5,
		'silent: a command that never answers while the port does is asked five times, then not again');
	eq(length(filter(sent, (c) => c == 'AT+CSQ')), 8, 'silent: the answering command keeps going');
	let why = null;
	mc.telemetry_at(m).send('AT+QENG="servingcell"', (e) => { why = e?.detail; });
	eq(why, 'retired after repeated timeouts on a port that answers', 'silent: the retired command says why');

	// COUNTERPROOF: a port that answers NOTHING retires nothing — that is the
	// port, not the command
	let dead_sent = [];
	let dead = {
		_at_log: (l, msg) => null,
		at_telemetry: { send: (cmd, cb) => { push(dead_sent, cmd); cb({ error: 'timeout' }, { lines: [] }); } },
	};

	for (let i = 0; i < 8; i++) {
		mc.telemetry_at(dead).send('AT+CSQ', () => null);
		mc.telemetry_at(dead).send('AT+QENG="servingcell"', () => null);
	}

	eq(length(dead_sent), 16, 'silent: a port that answers nothing retires nothing');

	// ...and a slow command that answers now and then is never retired
	let slow_sent = [], k = 0;
	let slow = {
		_at_log: (l, msg) => null,
		at_telemetry: { send: (cmd, cb) => {
			push(slow_sent, cmd);
			(cmd == 'AT+QCAINFO' && (k++ % 3) != 2) ? cb({ error: 'timeout' }, { lines: [] })
				: cb(null, { lines: [ 'OK' ] });
		} },
	};

	for (let i = 0; i < 12; i++) {
		mc.telemetry_at(slow).send('AT+CSQ', () => null);
		mc.telemetry_at(slow).send('AT+QCAINFO', () => null);
	}

	eq(length(filter(slow_sent, (c) => c == 'AT+QCAINFO')), 12,
		'silent: an answer now and then resets the count — never retired');
}

// --- a wholly-dead SEPARATE at2 is given up; the control channel survives (#60) ---
// A side channel that answers NOTHING never trips the per-command retire above
// (its guard needs some other command to answer). After AT_PORT_DEAD_AFTER (20)
// timed-out telemetry commands the whole at2 is closed and telemetry falls back
// to the control engine — which is left untouched.
{
	let closed = 0, at2_sent = 0, ctrl_sent = 0;
	let m = { _at_log: (l, msg) => null };
	m.at = { tag: 'ctrl', send: (cmd, cb) => { ctrl_sent++; cb(null, { lines: [ 'OK' ] }); } };
	let at2 = { tag: 'at2', send: (cmd, cb) => { at2_sent++; cb({ error: 'timeout' }, { lines: [] }); },
	            close: () => { closed++; } };
	m.at_telemetry = at2;

	let trip_err = null;
	for (let i = 0; i < 20; i++)
		mc.telemetry_at(m).send('AT+QCAINFO', (e) => { trip_err = e; });

	eq(closed, 1, 'at2-dead: the side channel is closed exactly once');
	eq(at2_sent, 20, 'at2-dead: at2 given up after AT_PORT_DEAD_AFTER commands');
	eq(m.at_telemetry, m.at, 'at2-dead: telemetry falls back to the control engine');
	eq(trip_err?.error, 'closed', 'at2-dead: the command that tripped it answers closed');

	// later telemetry rides the control engine; the dead at2 is not polled again
	let cs = ctrl_sent;
	mc.telemetry_at(m).send('AT+CSQ', () => null);
	eq(ctrl_sent, cs + 1, 'at2-dead: later telemetry goes to the control channel');
	eq(at2_sent, 20, 'at2-dead: the dead side channel is not polled again');
}

// the give-up ABORTS at2 (its waiting callbacks complete) rather than closing
// it silently, and has switched telemetry over before they run
{
	let order = [];
	let m = { _at_log: (l, msg) => null };
	m.at = { tag: 'ctrl', send: (cmd, cb) => cb(null, { lines: [ 'OK' ] }) };
	m.at_telemetry = { tag: 'at2', send: (cmd, cb) => cb({ error: 'timeout' }, { lines: [] }),
	                   close: () => push(order, 'close'),
	                   abort: () => push(order, m.at_telemetry === m.at ? 'abort-after-switch' : 'abort-before-switch') };

	for (let i = 0; i < 20; i++)
		mc.telemetry_at(m).send('AT+QCAINFO', () => null);

	eq(order, [ 'abort-after-switch' ], 'at2-dead: aborted, not closed silently — and only after telemetry switched to the control engine');
}

// shared engine (no separate at2): a wholly-dead telemetry channel that IS the
// control channel is NEVER closed — doing so would strand the modem on NCM.
{
	let closed = 0, sent = 0;
	let m = { _at_log: (l, msg) => null };
	m.at = { tag: 'ctrl', send: (cmd, cb) => { sent++; cb({ error: 'timeout' }, { lines: [] }); },
	         close: () => { closed++; } };
	m.at_telemetry = m.at;

	for (let i = 0; i < 30; i++)
		mc.telemetry_at(m).send('AT+QCAINFO', () => null);

	eq(closed, 0, 'shared-engine: the control channel is never closed by the port give-up');
	eq(m.at_telemetry, m.at, 'shared-engine: telemetry stays on the control engine');
	eq(sent, 30, 'shared-engine: it keeps being polled — nothing to give up');
}

// COUNTERPROOF 1: a bare ERROR that is not consecutive never retires anything.
// This is the ddimension/wwand#12 shape — AT^CHIPTEMP was latched off on its
// first error and the modem reported no temperature again for the whole
// session, because the command FORM was wrong, not the command absent.
let mix_sent = [];
let mix_fail = true;
let mix = {
	_at_log: (l, m) => null,
	at_telemetry: { send: (cmd, cb) => {
		push(mix_sent, cmd);
		cb(mix_fail ? { error: 'ERROR' } : null, { lines: [ 'OK' ] });
	} },
};

for (let i = 0; i < 6; i++) {
	mix_fail = (i % 2) == 0;   // error, ok, error, ok, ...
	mc.telemetry_at(mix).send('AT+QTEMP', () => null);
}
eq(length(mix_sent), 6, 'retire: a success in between resets the count — never retired');
ok(!(mix._at_retired?.['AT+QTEMP']), 'retire: and nothing is recorded');

// COUNTERPROOF 1b: "three consecutive" has to mean consecutive. A bare ERROR
// on either side of a soft one is NOT a streak — `+CME ERROR` and a timeout say
// the modem is busy or the port is wedged, which are exactly the conditions
// under which a command the firmware DOES implement answers badly. Counting
// through them would retire on evidence that is not about the firmware.
let ivl_sent = [];
let ivl_reply = { error: 'ERROR' };
let ivl = {
	_at_log: (l, m) => null,
	at_telemetry: { send: (cmd, cb) => { push(ivl_sent, cmd); cb(ivl_reply, { lines: [] }); },
	                close: () => null },
};

for (let r in [ { error: 'ERROR' }, { error: 'cme', code: '10' }, { error: 'ERROR' },
                { error: 'timeout' }, { error: 'ERROR' }, { error: 'ERROR' } ]) {
	ivl_reply = r;
	mc.telemetry_at(ivl).send('AT+QNWINFO', () => null);
}
eq(length(ivl_sent), 6, 'retire: a soft error breaks the streak — six sends, nothing retired');
ok(!(ivl._at_retired?.['AT+QNWINFO']), 'retire: and the command is not recorded');

// COUNTERPROOF 2: only a BARE ERROR retires. `+CME ERROR: n` is a runtime
// condition (SIM busy, no network) and a timeout is a wedged port — retiring on
// either would silence telemetry that works perfectly once the modem settles.
for (let kind in [ { error: 'cme', code: '10' }, { error: 'timeout' }, { error: 'closed' } ]) {
	let soft_sent = [];
	let soft = {
		_at_log: (l, m) => null,
		at_telemetry: { send: (cmd, cb) => { push(soft_sent, cmd); cb(kind, { lines: [] }); } },
	};

	for (let i = 0; i < 6; i++)
		mc.telemetry_at(soft).send('AT+QCAINFO', () => null);

	eq(length(soft_sent), 6, sprintf('retire: %s never retires a command', kind.error));
}

// the memory is cleared with the channel: a re-opened AT port re-probes, so a
// protocol switch or a re-enumeration cannot inherit a stale "does not exist"
mc.close_at(ret_modem);
eq(ret_modem._at_retired, null, 'retire: close_at forgets what was retired');

// a torn-down modem (close_at ran: at/at_telemetry nulled) must NOT yield null —
// stale in-flight callbacks call telemetry_at(self).send(...) unguarded; they
// get a stub engine that errors immediately instead of crashing the daemon
// (the Cudy LT300 autosetup-reload crash: reload inside the 'registered' emit)
let s4 = { at: null, at_telemetry: null };
let stub = mc.telemetry_at(s4);
ok(stub != null, 'teardown: telemetry_at never returns null');
let stub_err = 'unset';
stub.send('AT+CSQ', (err, res) => { stub_err = err; eq(res, null, 'teardown: stub send has no result'); });
eq(stub_err, 'closed', 'teardown: stub send errors with closed');
let seq_done = false;
stub.run_sequence([ 'AT' ], () => { seq_done = true; });
ok(seq_done, 'teardown: stub run_sequence completes via callback');
stub.close();   // must not throw

// --- collect_temperature (per-manufacturer AT dispatch) ----------------------
function temp_modem(mfr, resp) {
	let m;
	m = {
		info: { manufacturer: mfr },
		at_telemetry: { send: (cmd, cb) => { m._sent = cmd; cb(null, { lines: resp }); } },
	};
	return m;
}

let tq = temp_modem('Quectel', [ '+QTEMP: "cpu0-0-usr","41"', 'OK' ]);
mc.collect_temperature(tq, () => null);
eq(tq._sent, 'AT+QTEMP', 'temp: quectel sends AT+QTEMP');
eq(tq.temperature.celsius, 41, 'temp: quectel parsed 41 C');
eq(tq.temperature.source, 'at', 'temp: source tagged at');

let tm = temp_modem('MeiG SMART', [ '+TEMP: "soc-thmzone","38500"', 'OK' ]);
mc.collect_temperature(tm, () => null);
eq(tm._sent, 'AT+TEMP', 'temp: meig sends AT+TEMP');
eq(tm.temperature.celsius, 38, 'temp: meig milli /1000');

let ts = temp_modem('SIMCOM INCORPORATED', [ '+CPMUTEMP: 47' ]);
mc.collect_temperature(ts, () => null);
eq(ts._sent, 'AT+CPMUTEMP', 'temp: simcom sends AT+CPMUTEMP');
eq(ts.temperature.celsius, 47, 'temp: simcom parsed 47 C');

// Foxconn T99W175 under both of its names: "QUALCOMM" from AT+GMI (MBIM,
// PCIe) and "QUALCOMM INCORPORATED" from QMI DMS (USB) — ddimension/wwand#70
for (let mfr in [ 'QUALCOMM', 'QUALCOMM INCORPORATED' ]) {
	let tx = temp_modem(mfr, [ 'PA: 32C', 'Skin Sensor: 32C', 'TSENS: 34C', 'OK' ]);
	mc.collect_temperature(tx, () => null);
	eq([ tx._sent, tx.temperature?.celsius ], [ 'AT^TEMP?', 34 ],
		sprintf('temp: "%s" sends AT^TEMP? and reads TSENS', mfr));
}

// unreadable value -> temperature cleared to null (not left stale-as-object)
let tn = temp_modem('Quectel', [ '+QTEMP: "x","5"', 'OK' ]);
mc.collect_temperature(tn, () => null);
eq(tn.temperature, null, 'temp: below-floor reading -> null');

// unknown vendor: no command sent, temperature untouched, and latched off
let tu = temp_modem('AcmeModem', [ '+FOO: 1' ]);
mc.collect_temperature(tu, () => null);
eq(tu._sent, null, 'temp: unknown vendor sends nothing');
eq(tu.temperature, null, 'temp: unknown vendor leaves temperature unset');
ok(tu._temp_unavail === true, 'temp: unknown vendor latches off');

// failure latch: an AT error (unsupported command / dead AT port) stops retries
let tf;
tf = {
	info: { manufacturer: 'Quectel' },
	at_telemetry: { send: (cmd, cb) => { tf._n = (tf._n ?? 0) + 1; cb('closed', null); } },
};
mc.collect_temperature(tf, () => null);
eq(tf._n, 1, 'temp latch: first attempt sends');
ok(tf._temp_unavail === true, 'temp latch: AT error sets the unavailable latch');
mc.collect_temperature(tf, () => null);
eq(tf._n, 1, 'temp latch: no re-send on later ticks after a failure');

// format_telemetry surfaces the temperature
ok(index(mc.format_telemetry({ reg: { radio_ifs: [] }, temperature: { celsius: 44 } }), 'temp=44C') >= 0,
	'format_telemetry: temperature in the log line');

// (2) open_at must open BOTH ttys up front: at2 is a URC source, and a port
// nobody holds open drops what the modem pushes there. Drive the real open_at
// with a mock fx (RG650E-style 2c7c:0122 -> ttyUSB2 at + ttyUSB3 at2) and a
// transport opener that records which ttys it opens.
function fake_fx(vidpid, ttys) {
	return {
		read: (p) => {
			if (index(p, 'board_name') >= 0) return '';
			if (index(p, 'idVendor') >= 0) return substr(vidpid, 0, 4);
			if (index(p, 'idProduct') >= 0) return substr(vidpid, 5);
			if (index(p, 'bInterfaceNumber') >= 0) {
				for (let t in ttys)
					if (index(p, sprintf(':1.%d/', t.ifn)) >= 0)
						return sprintf('%02x', t.ifn);
				return null;
			}
			return null;
		},
		glob: (pat) => map(ttys, (t) => sprintf('/sys/dev/2-1:1.%d/%s', t.ifn, t.tty)),
	};
}

let opened_ttys = [];
let opened_tr = [];
let fake_transport = () => {
	// A real port answers a bare AT, and open_at now checks that before
	// committing to a channel — a port that opens but stays silent is dropped
	// in favour of the MBIM pipe. The fake has to behave like a modem for that
	// much, or every AT bring-up in these tests looks like a dead channel.
	let t = { close: () => null, drain: () => null };

	t.write = (d) => {
		if (t.data_cb && match(d ?? '', /^AT\r?$/))
			t.data_cb("\r\nOK\r\n");

		return true;
	};

	t.on_data = (cb) => { t.data_cb = cb; };
	return t;
};
let open_transport = (tty) => {
	let t = fake_transport();
	push(opened_ttys, tty);
	push(opened_tr, t);
	return t;
};

// a QMI modem (modem.uc) syncs its cell locks in validate_config, not after
// the AT init (modem_common.run_at_init), so open_at reaches next() at once
let qmi_validate = (cb) => cb?.();
let modem = { device: '/dev/cdc-wdm0', config: {}, info: {}, validate_config: qmi_validate };
let reached_next = false;

mc.open_at(modem, {
	at_opts: {
		fx: fake_fx('2c7c:0122', [ { ifn: 2, tty: 'ttyUSB2' }, { ifn: 3, tty: 'ttyUSB3' } ]),
		open_transport: open_transport,
	},
	log: (level, msg) => null,
	set_drain_timer: () => null,
	next: () => { reached_next = true; },
});

ok(reached_next, 'open_at: completed init');
eq(opened_ttys, [ '/dev/ttyUSB2', '/dev/ttyUSB3' ], 'open_at: both control and at2 ttys are opened up front');
ok(modem.at != null, 'open_at: control engine created');
ok(modem.at_telemetry != modem.at, 'open_at: at2 gets its own engine');
eq(modem.at_telemetry_tty, '/dev/ttyUSB3', 'open_at: at2 engine bound to the second tty');
// ...and telemetry_at() dispatches there. Asserted by swapping a probe in for
// the at2 engine rather than by comparing objects: telemetry_at() returns a
// proxy (it carries the refusal memory), so an identity check would only prove
// the proxy exists, not which port it talks to.
let real_at2 = modem.at_telemetry;
let picked = null;
modem.at_telemetry = { send: (cmd, cb) => { picked = cmd; cb(null, { lines: [] }); }, close: () => null };
mc.telemetry_at(modem).send('AT+CSQ', () => null);
modem.at_telemetry = real_at2;
eq(picked, 'AT+CSQ', 'open_at: telemetry_at selects the at2 engine');

// the at2 engine must dispatch URCs, not just carry polls: a code arriving there
// while no command runs reaches the modem's handler (the whole point of opening
// it before the first poll — on NCM that poll only happens at state READY)
let at2_urcs = [];
modem.at_on_urc = (line, ch) => push(at2_urcs, sprintf('%s/%s', ch, line));
opened_tr[1].data_cb("\r\n^SIMST: 1\r\n");
eq(at2_urcs, [ 'at2/^SIMST: 1' ], 'open_at: at2 dispatches URCs, tagged with its channel');

// and the control channel tags itself distinctly — a modem that mirrors its
// URCs onto both ports is otherwise indistinguishable from one sending twice
opened_tr[0].data_cb("\r\n^SRVST: 2\r\n");
eq(at2_urcs, [ 'at2/^SIMST: 1', 'at/^SRVST: 2' ], 'open_at: control-channel URCs are tagged at');

// a vendor merge on the control engine must NOT leak into at2 (each engine owns
// its list); the backend merges into both explicitly
modem.at.add_urc_prefixes([ '^NDISSTAT' ]);
ok(!length(filter(modem.at_telemetry.urc_prefixes, (p) => p == 'NDISSTAT')),
	'open_at: control-engine prefixes are not aliased into at2');

// at2_external keeps wwand off the second port entirely
opened_ttys = [];
opened_tr = [];
let modem_x = { device: '/dev/cdc-wdm0', config: { at2_external: '1' }, info: {}, validate_config: qmi_validate };
mc.open_at(modem_x, {
	at_opts: {
		fx: fake_fx('2c7c:0122', [ { ifn: 2, tty: 'ttyUSB2' }, { ifn: 3, tty: 'ttyUSB3' } ]),
		open_transport: open_transport,
	},
	log: (level, msg) => null,
	set_drain_timer: () => null,
	next: () => null,
});
eq(opened_ttys, [ '/dev/ttyUSB2' ], 'at2_external: the second tty is left alone');
eq(modem_x.at_telemetry, modem_x.at, 'at2_external: telemetry falls back to control');
eq(modem_x.at2_released, '/dev/ttyUSB3', 'at2_external: the released port is reported');

// huawei_cdc_ncm-style modem: no ttys at all, the control cdc-wdm IS the AT
// channel (the driver registers it as the embedded AT port). open_at must open
// the wdm itself, wire the engine, and skip the MBIM pipe.
opened_ttys = [];
opened_tr = [];
let wdm_fx = (drv) => ({
	read: (p) => null,
	glob: (p) => [],
	readlink: (p) => (index(p, '/cdc-wdm0/device/driver') >= 0)
		? sprintf('/x/%s', drv)
		: null,
});
let modem_w = { device: '/dev/cdc-wdm0', config: {}, info: {}, validate_config: qmi_validate };
let reached_w = false;

mc.open_at(modem_w, {
	at_opts: {
		fx: wdm_fx('huawei_cdc_ncm'),
		open_transport: open_transport,
	},
	log: (level, msg) => null,
	set_drain_timer: () => null,
	next: () => { reached_w = true; },
});

ok(reached_w, 'wdm-at: completed init');
eq(opened_ttys, [ '/dev/cdc-wdm0' ], 'wdm-at: the cdc-wdm itself is the AT channel');
ok(modem_w.at != null, 'wdm-at: engine created on the wdm channel');
eq(modem_w.at_telemetry, modem_w.at, 'wdm-at: one channel — telemetry shares the engine');
eq(modem_w.at_tty, '/dev/cdc-wdm0', 'wdm-at: channel reported as the at tty');

// a QMI-bound wdm must never be poked with AT — falls through to the MBIM
// pipe (absent here: no channel, no engine, clean next)
let modem_q = { device: '/dev/cdc-wdm0', config: {}, info: {}, validate_config: qmi_validate };
let reached_q = false;

mc.open_at(modem_q, {
	at_opts: {
		fx: wdm_fx('qmi_wwan'),
		open_transport: open_transport,
	},
	log: (level, msg) => null,
	set_drain_timer: () => null,
	next: () => { reached_q = true; },
});

ok(reached_q, 'wdm-at: non-AT driver falls through cleanly');
eq(modem_q.at, null, 'wdm-at: no engine on a qmi_wwan control node');

// a huawei_cdc_ncm modem WITH a viable serial AT port: the wdm must still win.
// HW-observed on the E3372H (2026-08-30): the tty answers generic AT, but the
// firmware ignores the NCM dial (^NDISDUP) there — the dial has to go over the
// wdm, so the whole channel belongs there.
let hw_fx = (drv) => {
	let usb = fake_fx('12d1:1506', [ { ifn: 2, tty: 'ttyUSB2' }, { ifn: 3, tty: 'ttyUSB3' } ]);

	return {
		read: usb.read,
		glob: usb.glob,
		readlink: (p) => (index(p, '/cdc-wdm0/device/driver') >= 0)
			? sprintf('/x/%s', drv)
			: null,
	};
};
let modem_hw = { device: '/dev/cdc-wdm0', config: {}, info: {}, validate_config: qmi_validate };
let reached_hw = false;
opened_ttys = [];
opened_tr = [];

mc.open_at(modem_hw, {
	at_opts: { fx: hw_fx('huawei_cdc_ncm'), open_transport: open_transport },
	log: (level, msg) => null,
	set_drain_timer: () => null,
	next: () => { reached_hw = true; },
});

ok(reached_hw, 'huawei-wdm: completed init');
eq(opened_ttys, [ '/dev/cdc-wdm0' ], 'huawei-wdm: the wdm is preferred over the viable tty');
eq(modem_hw.at_tty, '/dev/cdc-wdm0', 'huawei-wdm: channel reported as the wdm');
eq(modem_hw.at_telemetry, modem_hw.at, 'huawei-wdm: one channel — telemetry shares the engine');

// an explicit option tty still wins over the wdm preference
let modem_hwt = { device: '/dev/cdc-wdm0', config: { tty: '/dev/ttyUSB2' }, info: {}, validate_config: qmi_validate };
let reached_hwt = false;
opened_ttys = [];

mc.open_at(modem_hwt, {
	at_opts: { fx: hw_fx('huawei_cdc_ncm'), open_transport: open_transport },
	log: (level, msg) => null,
	set_drain_timer: () => null,
	next: () => { reached_hwt = true; },
});

ok(reached_hwt, 'huawei-wdm: explicit tty completed init');
eq(opened_ttys[0], '/dev/ttyUSB2', 'huawei-wdm: option tty overrides the wdm preference');

// --- scaffolding: shared modem plumbing --------------------------------------
// The state-transition / context / recovery-passthrough plumbing that was
// byte-identical in all three modem state machines.

let events = [];
let repowered = 0, success = 0, rec_can = true;
let self_m = { state: 'ABSENT', contexts: [] };
let sc_logs = [];
let sc = mc.scaffolding(self_m, {
	deps: { on_event: (m, ev, d) => push(events, { m: m, ev: ev, d: d }) },
	log: (l, msg) => push(sc_logs, msg),
	rec: { on_connect_success: () => success++, usb_repower: () => repowered++,
	       can_repower: () => rec_can },
});

// set_state emits 'state' with the merged data, and no-ops on an unchanged state
self_m.set_state('READY', { foo: 1 });
eq(self_m.state, 'READY', 'scaffolding: set_state updates self.state');
eq(length(events), 1, 'scaffolding: set_state emitted one event');
eq(events[0].ev, 'state', 'scaffolding: emits a state event');
eq(events[0].d, { state: 'READY', foo: 1 }, 'scaffolding: state event merges data');
eq(events[0].m, self_m, 'scaffolding: emit passes the modem as subject');

self_m.set_state('READY');
eq(length(events), 1, 'scaffolding: set_state to the same state is a no-op');

// emit / notify_contexts helpers
sc.emit('custom', { x: 1 });
eq(events[1], { m: self_m, ev: 'custom', d: { x: 1 } }, 'scaffolding: emit fans out via deps.on_event');

let ctx_events = [];
let ctx = { modem_event: (ev, d) => push(ctx_events, ev) };
self_m.attach_context(ctx);
eq(self_m.contexts, [ ctx ], 'scaffolding: attach_context registers the context');
eq(ctx_events, [ 'ready' ], 'scaffolding: attach_context replays ready when already READY');

sc.notify_contexts('lost');
eq(ctx_events, [ 'ready', 'lost' ], 'scaffolding: notify_contexts fans out to attached contexts');

// a context attached while NOT ready gets no immediate ready replay
self_m.state = 'REGISTERING';
let ctx2_events = [];
self_m.attach_context({ modem_event: (ev) => push(ctx2_events, ev) });
eq(ctx2_events, [], 'scaffolding: attach_context does not replay ready when not READY');

// recovery passthroughs
self_m.note_connect_success();
eq(success, 1, 'scaffolding: note_connect_success -> rec.on_connect_success');
self_m.trip_zero_rx();
eq(repowered, 1, 'scaffolding: trip_zero_rx -> rec.usb_repower when the board CAN repower');

// zero-rx with NO repower mechanism -> a single, guarded modem reset (#59).
// Give the modem a reset hook (holding the callback = reset in flight) and the
// proto_ok evidence the reset is gated on.
let reset_calls = 0, reset_cb = null;
self_m.reset = (cb) => { reset_calls++; reset_cb = cb; };
self_m.counters = { proto_ok: 1 };
self_m._reattaching = false; self_m.lowpower_parked = false; self_m.detached = false;

rec_can = false;
let rp_before = repowered;
self_m.trip_zero_rx();
eq(reset_calls, 1, 'zero-rx: no repower mechanism -> modem reset');
eq(repowered, rp_before, 'zero-rx: no repower mechanism -> does NOT usb_repower');

// a second context tripping while that reset is still in flight is latched
self_m.trip_zero_rx();
eq(reset_calls, 1, 'zero-rx: a second trip while resetting is latched to one reset');

// once the reset completes the latch clears and a later stall can reset again
reset_cb(null);
self_m.trip_zero_rx();
eq(reset_calls, 2, 'zero-rx: a trip after the reset completes resets again');
reset_cb({ error: 'unsupported_on_backend' });
ok(length(filter(sc_logs, (m) => index(m, 'zero-rx: modem reset failed') == 0)) == 1,
	'zero-rx: a reset that fails says so — the stall stays and the log is where it shows');
self_m.trip_zero_rx();
eq(reset_calls, 3, 'zero-rx: a failed reset also clears the latch');
reset_cb(null);

// a modem that has never answered (no proto_ok) is never reset
self_m.counters = { proto_ok: 0 };
self_m.trip_zero_rx();
eq(reset_calls, 3, 'zero-rx: a modem that never answered is not reset');
self_m.counters = { proto_ok: 1 };

// nor across an in-flight reattach, a parked radio, or a detached modem
self_m._reattaching = true;  self_m.trip_zero_rx();
self_m._reattaching = false; self_m.lowpower_parked = true;  self_m.trip_zero_rx();
self_m.lowpower_parked = false; self_m.detached = true;      self_m.trip_zero_rx();
self_m.detached = false;
eq(reset_calls, 3, 'zero-rx: no reset across reattach / park / detach');

// a board that CAN repower still gets the modem's own reset first: a pulse or
// a power cut stops the modem mid-write (ddimension/wwand#76)
rec_can = true;
self_m.trip_zero_rx();
eq(reset_calls, 4, 'zero-rx: board can repower -> the modem reset comes first');
eq(repowered, rp_before, 'zero-rx: board can repower -> no repower while the reset runs');

// ...and the board steps in at once when that reset is refused
reset_cb({ error: 'timeout' });
eq(repowered, rp_before + 1, 'zero-rx: a refused reset falls back to the board repower');

// the watch trips once per stall, so a board-capable modem is not held back
// by a reattach in flight: it still gets its reset
self_m._reattaching = true;
self_m.trip_zero_rx();
self_m._reattaching = false;
eq(reset_calls, 5, 'zero-rx: board can repower -> reset even with a reattach in flight');
reset_cb({ error: 'timeout' });
eq(repowered, rp_before + 2, 'zero-rx: ...and its refusal still repowers');
rp_before++;
ok(!self_m._zero_rx_resetting, 'zero-rx: the refused reset clears the latch');

// a backend with no reset of its own: the board is all there is
let keep_reset = self_m.reset;
self_m.reset = null;
self_m.trip_zero_rx();
eq(repowered, rp_before + 2, 'zero-rx: no modem reset on the backend -> board repower');
rec_can = false;
self_m.trip_zero_rx();
eq(repowered, rp_before + 2, 'zero-rx: no modem reset and no board -> nothing');
self_m.reset = keep_reset;

// stop(): teardown + ABSENT
let torn_m = 0;
self_m.teardown = () => { torn_m++; };
self_m.state = 'READY';
self_m.stop();
eq(torn_m, 1, 'scaffolding: stop() tears down');
eq(self_m.state, 'ABSENT', 'scaffolding: stop() -> ABSENT');

// _device_gone(): notify contexts lost, teardown, ABSENT, emit removed
ctx_events = []; events = []; torn_m = 0;
self_m.state = 'READY';
self_m._device_gone();
eq(ctx_events, [ 'lost' ], 'scaffolding: _device_gone notifies contexts lost');
eq(torn_m, 1, 'scaffolding: _device_gone tears down');
eq(self_m.state, 'ABSENT', 'scaffolding: _device_gone -> ABSENT');
eq(events[length(events) - 1].ev, 'removed', 'scaffolding: _device_gone emits removed');

// --- note_connect_failure_light: MBIM/NCM recovery passthrough ---------------

let ncf_rc = { action: 'retry', reboots: 0, repowers: 0 };
let ncf_self = {};
mc.note_connect_failure_light(ncf_self, {
	on_attempt: () => ncf_rc.action,
	reboot: () => { ncf_rc.reboots++; },
	usb_repower: () => { ncf_rc.repowers++; },
});

let got_action = null;
ncf_self.note_connect_failure((a) => { got_action = a; });
eq(got_action, 'retry', 'ncf-light: passes the ladder action to done');
eq(ncf_rc.reboots, 0, 'ncf-light: retry does not reboot');
eq(ncf_rc.repowers, 0, 'ncf-light: retry does not repower');

ncf_rc.action = 'usb_repower';
ncf_self.note_connect_failure((a) => { got_action = a; });
eq(ncf_rc.repowers, 1, 'ncf-light: usb_repower action triggers rec.usb_repower');

ncf_rc.action = 'reboot';
ncf_self.note_connect_failure((a) => { got_action = a; });
eq(ncf_rc.reboots, 1, 'ncf-light: reboot action triggers rec.reboot');

// done is optional
ncf_rc.action = 'retry';
ncf_self.note_connect_failure();
ok(true, 'ncf-light: tolerates a missing done callback');

// the ladder's radio cycle (MBIM/NCM opmode_cycle handler) runs with the
// sessions stopped first: a CONNECTED context goes down (reason 'reattach')
// BEFORE the radio goes off, the daemon's reconnect is held off while it
// runs, and the stopped context is handed back afterwards
{
	let seq = [];
	let mk = (state, name) => {
		let c = { state: state, name: name };
		c.down = (cb, reason) => { push(seq, name + ':down:' + reason); c.state = 'IDLE'; cb(); };
		return c;
	};
	let lm = { config: {}, contexts: [ mk('CONNECTED', 'a'), mk('IDLE', 'b') ] };

	mc.scaffolding(lm, { deps: { on_event: (m, ev, d) =>
		push(seq, ev + ':' + join(',', map(d?.contexts ?? [], (c) => c.name))) },
		log: () => null, rec: null });
	mc.note_connect_failure_light(lm, { on_attempt: () => 'opmode_cycle' }, {
		opmode_cycle: (d) => { push(seq, sprintf('radio_cycle:held=%J', lm._reattaching)); d(); },
	});

	let act = null;
	lm.note_connect_failure((a) => { act = a; });
	eq(seq, [ 'a:down:reattach', 'radio_cycle:held=true', 'sessions_released:a' ],
		'ncf-light: opmode_cycle stops the PDN first, cycles held, hands it back');
	eq([ act, lm._reattaching ], [ 'opmode_cycle', false ],
		'ncf-light: opmode_cycle answers with its action and clears the hold');
}

// --- make_fail: shared bring-up failure handler ------------------------------

let mf_events = [];
let mf_action = 'retry';
let torn = 0, started = 0, mf_retry = null;
let fm = {
	state: 'READY',
	counters: { attempts: 3 },
	timing: { backoff_min: 10, backoff_max: 100 },
	note_connect_failure: (done) => done(mf_action),   // yield the ladder action
	teardown: () => { torn++; },
	start: () => { started++; },
};
fm.set_state = (s, d) => { fm.state = s; fm.last_state_data = d; };

let fail = mc.make_fail(fm, {
	log: (l, m) => null,
	timing: fm.timing,
	emit: (ev, d) => push(mf_events, { ev: ev, d: d }),
	set_retry_timer: (t) => { mf_retry = t; },
});

// a 'retry' action: emits error, tears down, schedules a capped-backoff retry
mf_action = 'retry';
fail('register', { error: 'x' });
eq(mf_events[0].ev, 'error', 'make_fail: emits an error event');
eq(mf_events[0].d.action, 'retry', 'make_fail: error carries the ladder action');
eq(mf_events[0].d.attempts, 3, 'make_fail: error carries the attempt count');
eq(mf_events[0].d.stage, 'register', 'make_fail: error carries the failing stage');
eq(torn, 1, 'make_fail: teardown called');
eq(fm.state, 'ABSENT', 'make_fail: state driven to ABSENT');
eq(fm.last_state_data.retry_in, 30, 'make_fail: backoff = backoff_min * attempts (10*3)');
ok(mf_retry != null, 'make_fail: retry timer scheduled for a retry action');
mf_retry.cancel();

// A CANCELLATION IS NOT A FAILURE. Destroying the clients on teardown delivers
// a synchronous `cancelled` to everything in flight, and the init chain does not
// filter it everywhere — so a modem that was deliberately stopped used to walk
// its own failure ladder, bump the PERSISTED attempt counter and arm a retry
// that restarts it. Over enough cycles a ghost climbs to a board power-cycle or
// a reboot. Found by a full review, 2026-09-19.
mf_events = []; torn = 0; started = 0; mf_retry = null;
mf_action = 'retry';
let mf_state_before = fm.state;
fail('register', { error: 'cancelled' });
eq(length(mf_events), 0, 'make_fail: a cancelled stage emits no error');
eq(torn, 0, 'make_fail: ...tears nothing down');
eq(mf_retry, null, 'make_fail: ...and above all schedules no restart');
eq(fm.state, mf_state_before, 'make_fail: the state is left exactly where it was');

// ...and a GENUINE failure reported while a teardown is running must not arm a
// retry either. The ladder's done() can be paid out by teardown retiring the
// continuations it owes; a retry armed there is armed after that teardown's
// cancel pass, so it survives and restarts a modem the operator just stopped.
// The depth counter is what tells that apart from make_fail tearing down on its
// own, which must keep retrying. Raised by review, 2026-09-19.
mf_events = []; torn = 0; started = 0; mf_retry = null;
mf_action = 'retry';
fm._teardown_depth = 1;                      // as if called from inside teardown
fail('register', { error: 'real' });
eq(length(mf_events), 1, 'make_fail: the error is still reported');
eq(mf_retry, null, 'make_fail: ...but no retry is armed from inside a teardown');
fm._teardown_depth = 0;

// and with no teardown running, the same failure DOES retry — the counter must
// not have turned the ladder off altogether
mf_events = []; torn = 0; mf_retry = null;
fail('register', { error: 'real' });
ok(mf_retry != null, 'make_fail: outside a teardown the retry is armed as before');
mf_retry.cancel();

// A CONFIGURATION ERROR IS NOT A FLAKY MODEM: no attempt counted (the ladder
// would reset, power-cycle and finally reboot over a missing `mux_id`, #66), no
// retry armed, and the reason surfaced as the control note until a new
// bring-up re-decides it
mf_events = []; torn = 0; mf_retry = null; mf_action = 'retry';
let ncf_calls = 0;
let ncf_orig = fm.note_connect_failure;
fm.note_connect_failure = (done) => { ncf_calls++; done(mf_action); };
fm.state = 'INIT_DATAPATH';
fail('datapath', { ok: false, config: true, error: 'add `option mux_id`' });
eq(ncf_calls, 0, 'make_fail: a config error never reaches the recovery ladder');
eq(mf_retry, null, 'make_fail: ...arms no retry');
eq(torn, 1, 'make_fail: ...but tears the modem down');
eq(fm.state, 'ABSENT', 'make_fail: ...and parks it ABSENT');
eq(mf_events[0]?.d?.action, 'config', 'make_fail: ...reporting action config');
ok(index(fm.control_note ?? '', 'mux_id') > 0, 'make_fail: ...with the reason as the control note');
fm.note_connect_failure = ncf_orig;
fm.control_note = null; fm.config_error = null;

// a 'reboot' action: tears down but schedules NO retry (reboot pending)
mf_events = []; torn = 0; mf_retry = null;
mf_action = 'reboot';
fail('sync', {});
eq(torn, 1, 'make_fail: teardown on reboot too');
eq(mf_retry, null, 'make_fail: no retry scheduled when a reboot is pending');
eq(fm.state, 'ABSENT', 'make_fail: ABSENT after a reboot action');

// backoff is capped at backoff_max
mf_events = []; mf_retry = null; mf_action = 'retry';
fm.counters.attempts = 50;                 // 10*50 = 500 -> capped to 100
fail('register', {});
eq(fm.last_state_data.retry_in, 100, 'make_fail: backoff capped at backoff_max');
if (mf_retry) mf_retry.cancel();

// --- guards: watch() does nothing unless ready AND alive ----------------------

let calls = 0;
let d = mc.watch_driver({
	alive: () => false, ready: () => true,
	refresh: (fin) => { calls++; fin(); },
	min_interval: 10, decay: 10000,
});
d.watch();
eq(calls, 0, 'guard: not alive -> no refresh');
d.stop();

calls = 0;
d = mc.watch_driver({
	alive: () => true, ready: () => false,
	refresh: (fin) => { calls++; fin(); },
	min_interval: 10, decay: 10000,
});
d.watch();
eq(calls, 0, 'guard: not ready -> no refresh');
d.stop();

// --- immediate kick + no double-start while a cycle is running ---------------

calls = 0;
let hold = null;                 // capture fin to defer completion
d = mc.watch_driver({
	alive: () => true, ready: () => true,
	refresh: (fin) => { calls++; hold = fin; },   // do NOT finish yet
	min_interval: 10, decay: 10000,
});
d.watch();
eq(calls, 1, 'kick: watch() refreshes immediately');
d.watch();
eq(calls, 1, 'non-overlap: a second watch() does not start a parallel cycle');
hold();                          // finish the in-flight cycle -> reschedules
d.stop();

// --- reschedule while watched, then stop() halts it --------------------------
// forward-declare the phase chain (ucode captures only already-declared names)
let phase2, phase3, phase4, phase5, phase6;

let rescheduled = 0;
phase2 = () => {
	rescheduled = 0;
	d = mc.watch_driver({
		alive: () => true, ready: () => true,
		refresh: (fin) => { rescheduled++; fin(); },   // synchronous cycles
		min_interval: 15, decay: 10000,
	});
	d.watch();                   // immediate cycle = 1

	uloop.timer(80, () => {
		ok(rescheduled >= 3, sprintf('reschedule: kept ticking while watched (%d cycles)', rescheduled));
		d.stop();
		let frozen = rescheduled;

		uloop.timer(60, () => {
			eq(rescheduled, frozen, 'stop(): no cycles after stop()');
			phase3();
		});
	});
};

// --- decay: the loop idles out `decay` ms after the last watch() -------------

phase3 = () => {
	let n = 0;
	let dd = mc.watch_driver({
		alive: () => true, ready: () => true,
		refresh: (fin) => { n++; fin(); },
		min_interval: 10, decay: 30,
	});
	dd.watch();                  // one poll, then decay ~30ms later

	uloop.timer(120, () => {
		let after_decay = n;
		uloop.timer(80, () => {
			eq(n, after_decay, sprintf('decay: loop stopped itself after the decay window (%d cycles)', n));
			ok(n < 20, 'decay: bounded number of cycles, not a runaway loop');
			dd.stop();
			phase4();
		});
	});
};

// --- bail: refresh finishing while !alive does not reschedule ----------------

phase4 = () => {
	let n = 0;
	let live = true;
	let db = mc.watch_driver({
		alive: () => live, ready: () => true,
		refresh: (fin) => { n++; live = false; fin(); },   // channel vanished mid-cycle
		min_interval: 10, decay: 10000,
	});
	db.watch();
	eq(n, 1, 'bail: the one kicked cycle ran');

	uloop.timer(60, () => {
		eq(n, 1, 'bail: a cycle that finished !alive did not reschedule');
		db.stop();
		phase5();
	});
};

// --- non-overlap under a slow refresh: never two cycles in flight ------------

phase5 = () => {
	let in_flight = 0, max_in_flight = 0, cycles = 0;
	let ds = mc.watch_driver({
		alive: () => true, ready: () => true,
		refresh: (fin) => {
			cycles++;
			in_flight++;
			if (in_flight > max_in_flight) max_in_flight = in_flight;
			uloop.timer(12, () => { in_flight--; fin(); });   // slow async cycle
		},
		min_interval: 3, decay: 10000,
	});
	ds.watch();

	uloop.timer(120, () => {
		eq(max_in_flight, 1, 'non-overlap: at most one refresh in flight at any time');
		ok(cycles >= 3, sprintf('non-overlap: still made progress (%d cycles)', cycles));
		ds.stop();
		phase6();
	});
};

// --- zero-rx: an acknowledged reset, and the board as its fallback ----------
// The modem said yes to its reset. A modem that really reboots leaves the bus
// (the daemon counts that as _absent_count); one still there `reset_fallback`
// seconds later did not, and only then the board repowers (#76).

phase6 = () => {
	let rcalls = 0, rcb = null;
	self_m.reset = (cb) => { rcalls++; rcb = cb; };
	self_m.counters = { proto_ok: 1 };
	self_m.state = 'READY';
	self_m._reattaching = false; self_m.lowpower_parked = false; self_m.detached = false;
	self_m.timing = { reset_fallback_ms: 20 };
	self_m.config = {};
	rec_can = true;

	let rp0 = repowered;

	self_m.trip_zero_rx();
	rcb(null);
	self_m.trip_zero_rx();
	eq(rcalls, 1, 'zero-rx fallback: a trip inside the fallback window is latched');

	uloop.timer(50, () => {
		eq(repowered, rp0 + 1, 'zero-rx fallback: still on the bus after reset_fallback -> board repower');
		ok(length(filter(sc_logs, (m) => index(m, 'still on the bus') >= 0)) == 1,
			'zero-rx fallback: the log says why the board stepped in');

		// a modem that left the bus rebooted: no repower
		self_m.trip_zero_rx();
		rcb(null);
		self_m._absent_count = (self_m._absent_count ?? 0) + 1;

		uloop.timer(50, () => {
			eq(repowered, rp0 + 1, 'zero-rx fallback: a modem that left the bus is not repowered');

			// the modem's own reset_fallback wins over the default, and a
			// cancelled fallback (daemon stop_local, modem stop) never fires
			self_m.config = { reset_fallback: 0.2 };
			self_m.trip_zero_rx();
			rcb(null);

			uloop.timer(50, () => {
				eq(repowered, rp0 + 1, 'zero-rx fallback: reset_fallback (s) replaces the default window');
				self_m.cancel_zero_rx_fallback();
				ok(!self_m._zero_rx_resetting, 'zero-rx fallback: cancel clears the latch');

				// a reset that answers only after the cancel arms nothing
				self_m.config = {};
				self_m.trip_zero_rx();
				let late = rcb;
				self_m.cancel_zero_rx_fallback();
				late(null);
				ok(self_m._zero_rx_fallback == null, 'zero-rx fallback: a reset answering after the cancel arms no fallback');

				uloop.timer(200, () => {
					eq(repowered, rp0 + 1, 'zero-rx fallback: a cancelled fallback never repowers');
					eq(rcalls, 4, 'zero-rx fallback: one reset per trip');
					rec_can = false;
					uloop.end();
				});
			});
		});
	});
};

phase2();
uloop.run();

// --- format_telemetry: one rich line across the three backend shapes ---------
let qmi = {
	reg: { radio_ifs: [ 8 ], roaming: false, plmn: { mcc: 262, mnc: 2, description: 'vodafone' } },
	cells: { lte_intra: { plmn: '26202', tac: 45195, global_cell_id: 13102082,
	         earfcn: 6300, serving_cell_id: 334, cells: [ { pci: 334, rsrp: -710, rsrq: -110 } ] } },
	signal: { lte: { rssi: -42, rsrp: -71, snr: 72 } }, config: {},
};
let l = mc.format_telemetry(qmi);
ok(index(l, 'tech=LTE') >= 0, 'ft-qmi: tech LTE from numeric radio_ifs');
ok(index(l, 'plmn=262/02 (vodafone)') >= 0, 'ft-qmi: plmn mcc/mnc');
ok(index(l, 'lte=[plmn 26202 tac 45195') >= 0, 'ft-qmi: cell block');
ok(index(l, 'sig_lte=[rssi -42 rsrp -71 snr 7.2]') >= 0, 'ft-qmi: per-tech signal');

// A METRIC THAT IS NOT AVAILABLE MUST NOT BE PRINTED AS ZERO. `null / 10.0` is
// 0 in ucode, so before this the refused MBIM readings of ddimension/wwand#30
// came out as a flawless -0.0 dBm. Both blocks, because both divide.
let nr_full = mc.format_telemetry({
	reg: { radio_ifs: [] },
	cells: { nr5g_arfcn: 632448, nr5g_cell: { plmn: '26201', tac: 9, pci: 7,
	         rsrp: -900, rsrq: -110, snr: 200 } }, config: {},
});
ok(index(nr_full, 'nr5g=[plmn 26201 tac 9 pci 7 arfcn 632448 rsrp -90.0 rsrq -11.0 snr 20.0]') >= 0,
	'ft-nr: all three metrics present');

let nr_partial = mc.format_telemetry({
	reg: { radio_ifs: [] },
	cells: { nr5g_arfcn: 632448, nr5g_cell: { plmn: '26201', tac: 9, pci: 7,
	         rsrp: -900, rsrq: null, snr: null } }, config: {},
});
ok(index(nr_partial, 'nr5g=[plmn 26201 tac 9 pci 7 arfcn 632448 rsrp -90.0]') >= 0,
	'ft-nr: a null metric is omitted, not rendered 0.0');
ok(index(nr_partial, 'rsrq') < 0, 'ft-nr: ...and its label goes with it');

let nr_none = mc.format_telemetry({
	reg: { radio_ifs: [] },
	cells: { nr5g_arfcn: 632448, nr5g_cell: { plmn: '26201', tac: 9, pci: 7,
	         rsrp: null, rsrq: null, snr: null } }, config: {},
});
ok(index(nr_none, 'nr5g=[plmn 26201 tac 9 pci 7 arfcn 632448]') >= 0,
	'ft-nr: identity still published when no metric is readable');

// the LTE block divides the same way and was exposed the same way
let lte_none = mc.format_telemetry({
	reg: { radio_ifs: [] },
	cells: { lte_intra: { plmn: '26202', tac: 45195, global_cell_id: 13102082,
	         earfcn: 6300, serving_cell_id: 334,
	         cells: [ { pci: 334, rsrp: null, rsrq: null } ] } }, config: {},
});
ok(index(lte_none, 'rsrp 0.0') < 0, 'ft-lte: an unreadable serving cell prints no metrics');
ok(index(lte_none, 'neigh 1]') >= 0, 'ft-lte: ...and the block still closes correctly');

// MBIM: no radio_ifs, plmn id, tech from dsd_status, flat signal
let mbim = {
	reg: { roaming: true, plmn: { id: '26201', description: 'Telekom' } },
	dsd_status: { mode: 'NSA' }, signal: { rssi: -65, rsrp: -95 }, config: {},
};
l = mc.format_telemetry(mbim);
ok(index(l, 'tech=NSA') >= 0, 'ft-mbim: tech from dsd_status');
ok(index(l, 'plmn=262/01 (Telekom)') >= 0, 'ft-mbim: numeric provider id split to mcc/mnc');
ok(index(l, 'roaming=yes') >= 0, 'ft-mbim: roaming');
ok(index(l, 'sig=[rssi -65 rsrp -95]') >= 0, 'ft-mbim: flat signal');

// NCM: tech from dsd_status, sig.lte, config lock shown
let ncm = {
	reg: { roaming: false }, dsd_status: { mode: 'LTE' },
	signal: { lte: { rssi: -60, rsrp: -80 } }, config: { lock_4g: [ '1300:246' ] },
};
l = mc.format_telemetry(ncm);
ok(index(l, 'tech=LTE') >= 0, 'ft-ncm: tech from dsd_status');
ok(index(l, 'sig_lte=[rssi -60 rsrp -80]') >= 0, 'ft-ncm: signal');
ok(index(l, 'lock_4g=1300:246') >= 0, 'ft-ncm: cell lock shown');

// the -32768 "no measurement" sentinel drops just that field
l = mc.format_telemetry({ reg: {}, signal: { lte: { rssi: -50, rsrp: -32768, snr: -32768 } }, config: {} });
ok(index(l, 'sig_lte=[rssi -50]') >= 0, 'ft: sentinel fields dropped');

// a fine IoT RAT (from AT QNWINFO) overrides the coarse radio-interface tech:
// the QMI radio_ifs say LTE, but the modem is actually on NB-IoT
l = mc.format_telemetry({
	reg: { radio_ifs: [ 8 ] },
	rat_fine: { rat: 'nb-iot', mode: null, ntn: false, src: 'qnwinfo' }, config: {},
});
ok(index(l, 'tech=NB-IoT') >= 0, 'ft: IoT rat_fine overrides coarse LTE');
ok(index(l, 'tech=LTE') < 0, 'ft: coarse LTE suppressed when IoT identified');

// a non-IoT rat_fine (e.g. plain LTE) does NOT override — coarse path stands
l = mc.format_telemetry({
	reg: { radio_ifs: [ 8 ] },
	rat_fine: { rat: 'lte', mode: null, ntn: false, src: 'qnwinfo' }, config: {},
});
ok(index(l, 'tech=LTE') >= 0, 'ft: non-IoT rat_fine leaves coarse tech intact');

// --- rat_from_radio_ifs: coarse rat_label fallback (E392-class, no DSD/QNWINFO)
eq(mc.rat_from_radio_ifs([ 8 ])?.rat, 'lte', 'radio_ifs: [8] -> lte');
eq(mc.rat_from_radio_ifs([ 5 ])?.rat, 'umts', 'radio_ifs: [5] -> umts');
eq(mc.rat_from_radio_ifs([ 4 ])?.rat, 'gsm', 'radio_ifs: [4] -> gsm');
eq(mc.rat_from_radio_ifs([ 12 ])?.rat, 'nr5g', 'radio_ifs: [12] -> nr5g');
// highest-tech wins when several are present (order-independent)
eq(mc.rat_from_radio_ifs([ 4, 8, 5 ])?.rat, 'lte', 'radio_ifs: mixed -> highest (lte)');
eq(mc.rat_from_radio_ifs([ 8, 12 ])?.rat, 'nr5g', 'radio_ifs: lte+nr -> nr5g');
// empty / absent / unknown -> null (no coarse rat)
ok(mc.rat_from_radio_ifs([]) == null, 'radio_ifs: empty -> null');
ok(mc.rat_from_radio_ifs(null) == null, 'radio_ifs: null -> null');
ok(mc.rat_from_radio_ifs([ 99 ]) == null, 'radio_ifs: unknown value -> null');

// --- check_identity: post-open stable-identity gate --------------------------
let ci_events;
let ci_emit = (ev, d) => push(ci_events, [ ev, d ]);
let ci_log = (lvl, msg) => null;
function mk_modem(imei, cfg_imei) {
	return { info: { imei: imei, model: 'RGx' }, config: { imei: cfg_imei, serial: 'S1' } };
}

// no pinned IMEI -> proceed, but still emits 'identity' (for learn-back)
ci_events = [];
let ci1 = mk_modem('351234567890123', null);
eq(mc.check_identity(ci1, { emit: ci_emit, log: ci_log }), true, 'identity: no pin -> proceed');
eq(ci_events[0][0], 'identity', 'identity: emits identity event');
eq(ci_events[0][1].imei, '351234567890123', 'identity: event carries the imei');
eq(ci_events[0][1].serial, 'S1', 'identity: event carries the serial for learn-back');

// exact match -> proceed
eq(mc.check_identity(mk_modem('351234567890123', '351234567890123'), { emit: ci_emit, log: ci_log }),
	true, 'identity: exact match -> proceed');

// IMEISV (16 digits) matches the pinned IMEI (first 14 TAC+serial compared)
eq(mc.check_identity(mk_modem('3512345678901288', '351234567890123'), { emit: ci_emit, log: ci_log }),
	true, 'identity: IMEISV matches IMEI (first 14)');

// punctuation/spaces ignored
eq(mc.check_identity(mk_modem('35-123456-789012-3', '351234567890123'), { emit: ci_emit, log: ci_log }),
	true, 'identity: punctuation ignored');

// mismatch -> halt (false), records self.identity_mismatch, emits identity_mismatch
ci_events = [];
let ci4 = mk_modem('359999999999999', '351234567890123');
eq(mc.check_identity(ci4, { emit: ci_emit, log: ci_log }), false, 'identity: mismatch -> halt');
ok(ci4.identity_mismatch != null, 'identity: mismatch recorded on self');
eq(ci4.identity_mismatch.found, '359999999999999', 'identity: records the found imei');
eq(length(filter(ci_events, (e) => e[0] == 'identity_mismatch')), 1, 'identity: emits identity_mismatch');

// pinned IMEI but the modem never reported one -> cannot validate, proceed
eq(mc.check_identity(mk_modem(null, '351234567890123'), { emit: ci_emit, log: ci_log }),
	true, 'identity: unknown modem imei -> proceed');

// --- nitz_epoch: NAS Network-Time "Universal Time" -> unix epoch --------------
// QMI month is 1-based (matches timegm). 2026-07-27 13:45:09 UTC.
eq(mc.nitz_epoch({ year: 2026, month: 7, day: 27, hour: 13, minute: 45, second: 9 }),
	timegm({ year: 2026, mon: 7, mday: 27, hour: 13, min: 45, sec: 9 }), 'nitz: full UTC -> epoch');
eq(mc.nitz_epoch({ year: 2000, month: 1, day: 1, hour: 0, minute: 0, second: 0 }),
	timegm({ year: 2000, mon: 1, mday: 1, hour: 0, min: 0, sec: 0 }), 'nitz: lower-bound year accepted');
// implausible / zeroed frames -> null (modem pushed NITZ before it had a time)
eq(mc.nitz_epoch({ year: 0, month: 0, day: 0 }), null, 'nitz: zeroed frame -> null');
eq(mc.nitz_epoch({ year: 1980, month: 6, day: 1 }), null, 'nitz: pre-2000 year -> null');
eq(mc.nitz_epoch({ year: 2026, month: 13, day: 1 }), null, 'nitz: month out of range -> null');
eq(mc.nitz_epoch(null), null, 'nitz: no struct -> null');
eq(mc.nitz_epoch({ year: 2026 }), null, 'nitz: missing month -> null');

// --- last_reg_detail: reject cause survives the failure re-init --------------
// make_fail stashes a fresh registration problem on the persistent recovery
// record; scaffolding re-seeds it (marked stale) onto the recreated modem.
let rec_p = {};
let frd = { reg_detail: { source: 'mbim', reject_cause: 15, limited: true },
	counters: { attempts: 1 },
	note_connect_failure: (cb) => cb('reboot'),   // 'reboot' path: no retry timer
	teardown: () => null, set_state: () => null, state: 'REGISTERING' };
let ffail = mc.make_fail(frd, { log: () => null, emit: () => null,
	timing: { backoff_min: 1, backoff_max: 1 }, set_retry_timer: () => null,
	rec: rec_p });
ffail('registration_timeout', { reg: {} });
eq(rec_p.last_reg_detail, { source: 'mbim', reject_cause: 15, limited: true },
	'last_reg_detail: make_fail stashes the fresh cause on the recovery record');

let seeded = { config: {}, reg_detail: null, state: 'ABSENT', contexts: [] };
mc.scaffolding(seeded, { deps: {}, log: () => null, rec: rec_p });
eq(seeded.reg_detail, { source: 'mbim', reject_cause: 15, limited: true, stale: true },
	'last_reg_detail: scaffolding re-seeds it marked stale');

// a stale detail is NOT re-stashed (would keep resurrecting forever)
let rec_p2 = {};
let frd2 = { ...frd, reg_detail: { source: 'mbim', reject_cause: 15, stale: true } };
mc.make_fail(frd2, { log: () => null, emit: () => null,
	timing: { backoff_min: 1, backoff_max: 1 }, set_retry_timer: () => null,
	rec: rec_p2 })('registration_timeout', { reg: {} });
eq(rec_p2.last_reg_detail, null, 'last_reg_detail: stale detail is not re-stashed');

// --- last_attach_info: the attach cause survives the same way ----------------
//
// Same mechanism, same reason, and the reason is not hypothetical: the EPS
// attach detail is written at the moment of the failure and the teardown that
// follows destroys the modem object holding it. Before this, the attach cause
// existed only in the log line — the status and the LuCI page read null every
// time they looked, measured on a GL-X3000 with a deliberately wrong APN
// (2026-09-20).
let rec_a = {};
let fai = { attach_info: { state: 0, state_text: 'detached', nw_error: 33,
		nw_error_text: 'requested service option not subscribed',
		apn: 'kaputt.invalid.test' },
	counters: { attempts: 1 },
	note_connect_failure: (cb) => cb('reboot'),
	teardown: () => null, set_state: () => null, state: 'REGISTERING' };

mc.make_fail(fai, { log: () => null, emit: () => null,
	timing: { backoff_min: 1, backoff_max: 1 }, set_retry_timer: () => null,
	rec: rec_a })('registration_timeout', { reg: {} });

eq(rec_a.last_attach_info?.nw_error, 33,
	'last_attach_info: make_fail stashes the attach cause on the recovery record');
eq(rec_a.last_attach_info?.apn, 'kaputt.invalid.test',
	'last_attach_info: ...with the APN that was refused');

let seeded_a = { config: {}, reg_detail: null, attach_info: null,
	state: 'ABSENT', contexts: [] };
mc.scaffolding(seeded_a, { deps: {}, log: () => null, rec: rec_a });
eq(seeded_a.attach_info?.nw_error, 33,
	'last_attach_info: the recreated modem gets it back');
eq(seeded_a.attach_info?.stale, true,
	'last_attach_info: ...marked stale, so a fresh read replaces it');

// ...and a stale one is not re-stashed, or it would resurrect forever
let rec_a2 = {};
mc.make_fail({ ...fai, attach_info: { nw_error: 33, stale: true } },
	{ log: () => null, emit: () => null,
	  timing: { backoff_min: 1, backoff_max: 1 }, set_retry_timer: () => null,
	  rec: rec_a2 })('registration_timeout', { reg: {} });
eq(rec_a2.last_attach_info, null, 'last_attach_info: a stale detail is not re-stashed');

// --- preserve_serving: carry AT band forward across a band-less cell refresh --

// same serving cell (EARFCN match) -> serving carried onto the new cells object
let oldc = { serving: { lte: { earfcn: 6300, band: 20, bandwidth_mhz: 10 } } };
let newc = { lte_intra: { earfcn: 6300, serving_cell_id: 334 } };
mc.preserve_serving(newc, oldc);
eq(newc.serving, { lte: { earfcn: 6300, band: 20, bandwidth_mhz: 10 } }, 'preserve_serving: carried when EARFCN matches');

// handover (EARFCN differs) -> stale serving dropped, not mislabelled
newc = { lte_intra: { earfcn: 1500, serving_cell_id: 12 } };
mc.preserve_serving(newc, oldc);
ok(newc.serving == null, 'preserve_serving: dropped on EARFCN mismatch (handover)');

// no comparable identity on the new cells -> conservatively keep
newc = { nr5g_arfcn: null };
mc.preserve_serving(newc, oldc);
ok(newc.serving != null, 'preserve_serving: kept when identity not comparable');

// NR path: ARFCN match carries serving.nr
let oldnr = { serving: { nr: { arfcn: 646272, band: 78, bandwidth_mhz: 100 } } };
newc = { nr5g_arfcn: 646272 };
mc.preserve_serving(newc, oldnr);
eq(newc.serving.nr.band, 78, 'preserve_serving: NR carried when ARFCN matches');

// never clobber a serving the new object already has (gap-only)
newc = { serving: { lte: { band: 3 } }, lte_intra: { earfcn: 6300 } };
mc.preserve_serving(newc, oldc);
eq(newc.serving.lte.band, 3, 'preserve_serving: existing serving not overwritten');

// each leg on its own: NSA -> SA on an unchanged NR channel. The new read
// has no LTE, so the LTE leg goes; the NR leg stays (ddimension/wwand#75)
let old_nsa = { serving: { lte: { earfcn: 6400, band: 20 }, nr: { arfcn: 642048, band: 78 } } };
newc = { nr5g_arfcn: 642048, nr5g_cell: { pci: 650 } };
mc.preserve_serving(newc, old_nsa);
eq(newc.serving, { nr: { arfcn: 642048, band: 78 } }, 'preserve_serving: an LTE leg the new read lacks is dropped');

// SA -> NSA: the NR leg is still on its channel, the LTE leg is new
newc = { lte_intra: { earfcn: 1750 }, nr5g_arfcn: 642048 };
mc.preserve_serving(newc, old_nsa);
eq(newc.serving, { nr: { arfcn: 642048, band: 78 } }, 'preserve_serving: an LTE leg on another channel is dropped, NR kept');

// the NR leg left (EN-DC released): LTE kept, NR dropped
newc = { lte_intra: { earfcn: 6400 } };
mc.preserve_serving(newc, old_nsa);
eq(newc.serving, { lte: { earfcn: 6400, band: 20 } }, 'preserve_serving: an NR leg the new read lacks is dropped');

// QENG's connection state rides along with a carried leg
newc = { lte_intra: { earfcn: 6300 } };
mc.preserve_serving(newc, { serving: { state: 'NOCONN', lte: { earfcn: 6300, band: 20 } } });
eq(newc.serving, { state: 'NOCONN', lte: { earfcn: 6300, band: 20 } }, 'preserve_serving: the read\'s state is carried with a leg');

// null guards
ok(mc.preserve_serving(null, oldc) == null, 'preserve_serving: null new cells -> null');
newc = { lte_intra: { earfcn: 6300 } };
mc.preserve_serving(newc, { serving: null });
ok(newc.serving == null, 'preserve_serving: no old serving -> no-op');

// --- serving_from_ca: vendor-neutral BANDWIDTH from the CA-info PCC -----------
// (band is left to EARFCN derivation; the QMI CA band TLV is the ActiveBand enum)

// no serving yet -> seed serving.lte with bandwidth + earfcn/pci from the PCC
let sca = { cells: { ca: [
	{ role: 'PCC', earfcn: 6300, pci: 334, bandwidth_mhz: 10 },
	{ role: 'SCC', earfcn: 1500, bandwidth_mhz: 20 },
] } };
mc.serving_from_ca(sca);
eq(sca.cells.serving.lte, { bandwidth_mhz: 10, earfcn: 6300, pci: 334 },
	'serving_from_ca: PCC seeds serving.lte (bw+earfcn+pci, no band); SCC ignored');

// an AT-QENG serving already there wins (gap-fill only fills the missing bw)
sca = { cells: { serving: { lte: { earfcn: 6300, band: 20 } },
	ca: [ { role: 'PCC', earfcn: 6300, bandwidth_mhz: 15 } ] } };
mc.serving_from_ca(sca);
eq(sca.cells.serving.lte, { earfcn: 6300, band: 20, bandwidth_mhz: 15 },
	'serving_from_ca: existing serving (AT) kept, missing bandwidth filled from PCC');

// EARFCN mismatch -> guarded out (bandwidth not filled)
sca = { cells: { serving: { lte: { earfcn: 6300 } },
	ca: [ { role: 'PCC', earfcn: 1500, bandwidth_mhz: 20 } ] } };
mc.serving_from_ca(sca);
ok(sca.cells.serving.lte.bandwidth_mhz == null, 'serving_from_ca: EARFCN mismatch does not fill');

// no PCC (or PCC without bandwidth) -> no-op
sca = { cells: { ca: [ { role: 'SCC', earfcn: 1500, bandwidth_mhz: 20 } ] } };
mc.serving_from_ca(sca);
ok(sca.cells.serving == null, 'serving_from_ca: no PCC -> no serving created');

// EN-DC: the carrier list has a PRIMARY ROW PER LEG. "the first PCC" is then
// whichever the modem printed first, and on a 5G-first modem that is an NR
// carrier — which would be written straight into serving.LTE. It must pick the
// LTE one wherever it sits in the list.
sca = { cells: { ca: [
	{ rat: 'nr',  role: 'PCC', earfcn: 632628, pci: 321, bandwidth_mhz: 100 },
	{ rat: 'lte', role: 'PCC', earfcn: 1300,   pci: 246, bandwidth_mhz: 20 },
] } };
mc.serving_from_ca(sca);
eq(sca.cells.serving.lte, { bandwidth_mhz: 20, earfcn: 1300, pci: 246 },
	'serving_from_ca: EN-DC picks the LTE PCC, not the NR one printed first');

// an entry with no `rat` is the QMI message, LTE by construction — absence of
// the tag must not read as "unknown, skip it"
sca = { cells: { ca: [ { role: 'PCC', earfcn: 6300, pci: 334, bandwidth_mhz: 10 } ] } };
mc.serving_from_ca(sca);
eq(sca.cells.serving.lte, { bandwidth_mhz: 10, earfcn: 6300, pci: 334 },
	'serving_from_ca: an untagged PCC is still the LTE one');

// the RF-band rows (qmi_backend.ca_with_rf) carry no PCI: the cell-location
// serving cell of the same channel supplies it, per leg
sca = { cells: {
	lte_intra: { earfcn: 6300, serving_cell_id: 409 },
	nr5g_arfcn: 642048, nr5g_cell: { pci: 650 },
	ca: [
		{ rat: 'lte', role: 'PCC', earfcn: 6300, pci: null, bandwidth_mhz: 10 },
		{ rat: 'nr', role: 'PCC', earfcn: 642048, pci: null, band: 'n78', bandwidth_mhz: 100 },
	] } };
mc.serving_from_ca(sca);
eq([ sca.cells.ca[0].pci, sca.cells.ca[1].pci ], [ 409, 650 ],
	'serving_from_ca: a PCI-less PCC takes the serving PCI of its channel');
eq(sca.cells.serving.nr, { bandwidth_mhz: 100, arfcn: 642048, pci: 650, band: 78 },
	'serving_from_ca: the NR PCC seeds serving.nr with its bandwidth and the modem\'s band');
// NR-ARFCN 642048 (3630.72 MHz) is in n48 as well as n77/n78: deriving the
// band from the channel afterwards must not replace the one the modem named
// (ddimension/wwand#75: serving band 48 next to the modem's n78)
mc.fill_serving_band(sca);
eq(sca.cells.serving.nr.band, 78, 'fill_serving_band: the modem\'s NR band stays, not the first overlapping one');

// the Fibocom rows carry the band as a number, and a QCAINFO NR row leaves
// its bandwidth unknown: the band is still the modem's and must win
sca = { cells: { ca: [
	{ rat: 'nr', role: 'PCC NR', earfcn: 642048, pci: 650, band: 78, bandwidth_mhz: null },
] } };
mc.serving_from_ca(sca);
mc.fill_serving_band(sca);
eq([ sca.cells.serving.nr.arfcn, sca.cells.serving.nr.pci, sca.cells.serving.nr.band ], [ 642048, 650, 78 ],
	'serving_from_ca: a numeric band survives, and a row without bandwidth still seeds serving.nr');

// a band derived by an earlier read and carried forward is a guess: the
// band the modem names replaces it (ddimension/wwand#75, NSA -> SA)
sca = { cells: {
	nr5g_arfcn: 642048,
	serving: { nr: { arfcn: 642048, band: 48, dl_freq_mhz: 3630.72 } },
	ca: [ { rat: 'nr', role: 'PCC', earfcn: 642048, pci: 650, band: 'n78', bandwidth_mhz: 100 } ] } };
mc.serving_from_ca(sca);
eq([ sca.cells.serving.nr.band, sca.cells.serving.nr.bandwidth_mhz ], [ 78, 100 ],
	'serving_from_ca: the modem\'s NR band replaces a carried-forward derived one');

// ...but not across a channel mismatch (a handover between the two reads)
sca = { cells: {
	lte_intra: { earfcn: 1300, serving_cell_id: 409 },
	nr5g_arfcn: 643000, nr5g_cell: { pci: 650 },
	serving: { nr: { arfcn: 643000 } },
	ca: [
		{ rat: 'lte', role: 'PCC', earfcn: 6300, pci: null, bandwidth_mhz: 10 },
		{ rat: 'nr', role: 'PCC', earfcn: 642048, pci: null, bandwidth_mhz: 100 },
	] } };
mc.serving_from_ca(sca);
eq([ sca.cells.ca[0].pci, sca.cells.ca[1].pci ], [ null, null ],
	'serving_from_ca: no PCI from a serving cell on another channel');
eq(sca.cells.serving.nr, { arfcn: 643000 },
	'serving_from_ca: NR-ARFCN mismatch does not fill serving.nr');

// --- qeng_ok: vendor gate for AT+QENG ----------------------------------------

ok(mc.qeng_ok({ info: { manufacturer: 'Quectel' } }), 'qeng_ok: Quectel');
ok(mc.qeng_ok({ info: { manufacturer: 'ASR' } }), 'qeng_ok: ASR');
ok(!mc.qeng_ok({ info: { manufacturer: 'Fibocom' } }), 'qeng_ok: Fibocom -> no');
ok(!mc.qeng_ok({ info: { manufacturer: 'Foxconn' } }), 'qeng_ok: Foxconn -> no');
ok(!mc.qeng_ok({ info: {} }), 'qeng_ok: unknown -> no');

// --- urc_common: NITZ + PDN events are backend-neutral -----------------------
//
// Until now only the NCM backend consumed URCs: open_at passed on_urc: null
// unless the backend defined a handler, and only modem_ncm did. A QMI or MBIM
// modem with an AT port emits the same codes and dropped every one of them.

let uc_clock = [], uc_liveness = 0, uc_settings = 0;
let uc_self = {
	contexts: [
		{ cid: 1, liveness_poke: () => uc_liveness++, settings_poke: () => uc_settings++ },
		{ cid: 2, liveness_poke: () => uc_liveness++, settings_poke: () => uc_settings++ },
	],
};
let uc_h = mc.urc_common(uc_self, {
	log: (lvl, msg) => null,
	deps: { set_clock: (e, tz) => push(uc_clock, [ e, tz ]) },
});

uc_h('+CTZV: "26/08/22,10:15:00+08"');
eq(length(uc_clock), 1, 'urc_common: NITZ reaches set_clock');
eq(uc_self.network_time?.tz_offset_min, 120, 'urc_common: NITZ tz offset decoded (8 quarters)');

// nitz_apply: the NITZ rule's tolerance goes along, and `option nitz_time '0'`
// keeps the clock out of it (the time is still recorded for status)
let na_calls = [];
let na_deps = { set_clock: (e, tz, src, opts) => push(na_calls, [ e, src, opts?.tolerance ]) };
mc.nitz_apply({ config: {} }, na_deps, 1789978872, 0);
eq(na_calls, [ [ 1789978872, 'NITZ', mc.NITZ_TOLERANCE_S ] ],
	'nitz_apply: on by default, with the NITZ tolerance');
mc.nitz_apply({ config: { nitz_time: false } }, na_deps, 1789978872, 0);
eq(length(na_calls), 1, 'nitz_apply: nitz_time false leaves the clock alone');
mc.nitz_apply({ config: {} }, {}, 1789978872, 0);
eq(length(na_calls), 1, 'nitz_apply: no set_clock dep is not an error');

uc_h('+CGEV: ME PDN DEACT 1');
eq(uc_liveness, 1, 'urc_common: PDN DEACT pokes only the matching cid');
eq(uc_settings, 0, 'urc_common: PDN DEACT does not poke settings');

uc_h('+CGEV: ME PDN ACT 2');
eq(uc_settings, 1, 'urc_common: PDN ACT pokes settings on the matching cid');

// no cid -> every context
uc_liveness = 0;
uc_h('+CGEV: ME PDN DEACT');
eq(uc_liveness, 2, 'urc_common: a cid-less PDN event reaches every context');

// an eSIM operation drives its own long AT sequence — PDN pokes are suppressed
uc_self._esim_op = true;
uc_liveness = 0;
uc_h('+CGEV: ME PDN DEACT 1');
eq(uc_liveness, 0, 'urc_common: PDN events suppressed during an eSIM op');
uc_self._esim_op = false;

// an unrelated line is simply ignored
uc_h('+CEREG: 5,"718B","01D8A467",13,0,0');
eq(length(uc_clock), 1, 'urc_common: unrelated URCs are left alone');

// wwand-mbim absent: atcmd_mbim lives there (it needs that package's MBIM
// client and codec), and an MHI box installs wwand-qmi + wwand-mhi without it.
// A bare require() threw straight out of open_at; the capability must simply be
// reported absent instead.
(function() {
	let modem = { device: '/dev/wwan0qmi0', config: {}, info: {}, mbim: {} };
	let reached = false, logs = [];

	mc.open_at(modem, {
		at_opts: {
			fx: fake_fx('none', []),          // no tty at all -> the MBIM path
			open_transport: () => null,
			load_at_mbim: () => null,         // wwand-mbim not installed
		},
		log: (level, msg) => push(logs, msg),
		set_drain_timer: () => null,
		next: () => { reached = true; },
	});

	ok(reached, 'no wwand-mbim: open_at still completes instead of throwing');
	eq(modem.at, null, 'no wwand-mbim: no AT engine is left behind');
})();

// --- option gnss: start the receiver, and only where we know how -------------
// Reporting the NMEA port is half the job: on most modems the port exists from
// boot and stays silent until GNSS is started, and the command that starts it is
// vendor AT. Sending an invented one to a modem that does not know it is at best
// an ERROR and at worst a DIFFERENT command its firmware does implement, so the
// table is small on purpose and an unknown vendor gets nothing sent.
(() => {
	let sent = [];
	let mk = (mfr, cfg, answer) => ({
		info: { manufacturer: mfr },
		config: cfg,
		at: { send: (cmd, cb) => { push(sent, cmd); cb(...(answer ?? [ null, { lines: [ 'OK' ] } ])); } },
	});

	sent = [];
	let m = mk('Quectel', { gnss: true });
	mc.start_gnss(m, () => null);
	eq(sent, [ 'AT+QGPS=1' ], 'gnss: a Quectel modem is started');
	eq(m.gnss_started, true, 'gnss: ...and the start is latched');

	// second call does nothing: the receiver is already on
	mc.start_gnss(m, () => null);
	eq(length(sent), 1, 'gnss: an already-started receiver is left alone');

	// ALREADY RUNNING IS SUCCESS, and the code that says so is in the ERROR,
	// not in the response lines. atcmd parses `+CME ERROR: 504` into
	// { error: 'cme', code: '504' } and leaves the lines empty, so a match
	// against the lines alone never saw it — the receiver was on, the start
	// was reported as a failure, and `gnss_started` never latched. HW-seen on
	// the GL-X3000 / RM520N (2026-09-20) on the second start after a reload.
	sent = [];
	let busy = mk('Quectel', { gnss: true }, [ { error: 'cme', code: '504' }, null ]);
	let busy_err = 'unset';

	mc.start_gnss(busy, () => null, (e) => { busy_err = e; });
	eq(sent, [ 'AT+QGPS=1' ], 'gnss: a busy receiver is still asked once');
	eq(busy_err, null, 'gnss: "session is ongoing" is success, not a failure');
	eq(busy.gnss_started, true, 'gnss: ...and it latches as started');

	// a REAL failure still fails, and is not latched — so the next bring-up
	// tries again rather than remembering a start that never happened
	sent = [];
	let dead = mk('Quectel', { gnss: true }, [ { error: 'cme', code: '3' }, null ]);
	let dead_err = null;

	mc.start_gnss(dead, () => null, (e) => { dead_err = e; });
	eq(dead_err?.code, '3', 'gnss: another CME code is still an error');
	eq(dead.gnss_started, null, 'gnss: ...and is not remembered as started');

	sent = [];
	mc.start_gnss(mk('Fibocom', { gnss: true }), () => null);
	eq(sent, [ ], 'gnss: an unknown vendor gets NO invented command');

	sent = [];
	mc.start_gnss(mk('Quectel', {}), () => null);
	eq(sent, [ ], 'gnss: off by default, nothing is sent');

	// "+CME ERROR: 504" is Quectel's "session is ongoing" — already running,
	// which is success, and must latch like one
	sent = [];
	let m2 = mk('Quectel', { gnss: true },
		[ { error: 'cme', code: 504 }, { lines: [ '+CME ERROR: 504' ] } ]);
	mc.start_gnss(m2, () => null);
	eq(m2.gnss_started, true, 'gnss: "session is ongoing" counts as started');

	// a REAL failure must not latch, or the next bring-up would skip the retry
	let m3 = mk('Quectel', { gnss: true },
		[ { error: 'cme', code: 4 }, { lines: [ '+CME ERROR: 4' ] } ]);
	mc.start_gnss(m3, () => null);
	eq(m3.gnss_started, null, 'gnss: a failed start is not latched away');
})();

// `option gnss_nmea` (#69): the NMEA masks are set read-before-write ahead of
// the start. `fix` writes GPS GGA+RMC+GSA (11) and ONLY zeros elsewhere — the
// non-GPS bit layouts differ between Quectel families, 0 is off in all of them;
// `full` takes each mask's maximum from the firmware's own `=?` ranges.
(() => {
	// the RG502Q's answer to AT+QGPSCFG=? (HW, 2026-10-25), trimmed
	const RANGES = [
		'+QGPSCFG: "outport",("none","usbnmea","uartdebug")',
		'+QGPSCFG: "gpsnmeatype",(0-31)',
		'+QGPSCFG: "glonassnmeatype",(0-7)',
		'+QGPSCFG: "galileonmeatype",(0-31)',
		'+QGPSCFG: "beidounmeatype",(0-3)',
	];
	let mk = (cfg, held, ranges) => {
		let m = { info: { manufacturer: 'Quectel' }, config: cfg, sent: [] };

		m.at = { send: (cmd, cb) => {
			push(m.sent, cmd);

			if (cmd == 'AT+QGPSCFG=?')
				return ranges ? cb(null, { lines: ranges }) : cb({ error: 'cme', code: '4' }, null);

			let rd = match(cmd, /^AT\+QGPSCFG="([a-z]+)"$/);

			if (rd)
				return cb(null, { lines: [ sprintf('+QGPSCFG: "%s",%d', rd[1], held[rd[1]]) ] });

			let wr = match(cmd, /^AT\+QGPSCFG="([a-z]+)",([0-9]+)$/);

			if (wr)
				held[wr[1]] = +wr[2];

			cb(null, { lines: [] });
		} };

		return m;
	};
	let writes = (m) => filter(m.sent, (c) => match(c, /",[0-9]+$/));

	let held = { gpsnmeatype: 31, glonassnmeatype: 7, galileonmeatype: 31, beidounmeatype: 1 };
	let m = mk({ gnss: true, gnss_nmea: 'fix' }, held, RANGES);
	mc.start_gnss(m, () => null);
	eq(held, { gpsnmeatype: 11, glonassnmeatype: 0, galileonmeatype: 0, beidounmeatype: 0 },
		'gnss_nmea fix: GPS GGA+RMC+GSA, every other constellation off');
	eq(m.sent[length(m.sent) - 1], 'AT+QGPS=1', 'gnss_nmea: ...set BEFORE the receiver starts');
	eq(m.gnss_started, true, 'gnss_nmea: ...and the start still latches');

	// already as wanted: read, nothing written
	let m2 = mk({ gnss: true, gnss_nmea: 'fix' }, held, RANGES);
	mc.start_gnss(m2, () => null);
	eq(writes(m2), [ ], 'gnss_nmea: a mask the modem already holds is not rewritten');

	// full: each maximum the firmware lists, whatever the bits mean
	let m3 = mk({ gnss: true, gnss_nmea: 'full' }, held, RANGES);
	mc.start_gnss(m3, () => null);
	eq(held, { gpsnmeatype: 31, glonassnmeatype: 7, galileonmeatype: 31, beidounmeatype: 3 },
		'gnss_nmea full: every listed bit on, from the firmware\'s own ranges');

	// a mask the firmware does not list is never sent
	let h4 = { gpsnmeatype: 31 };
	let m4 = mk({ gnss: true, gnss_nmea: 'fix' }, h4, [ '+QGPSCFG: "gpsnmeatype",(0-31)' ]);
	mc.start_gnss(m4, () => null);
	eq(writes(m4), [ 'AT+QGPSCFG="gpsnmeatype",11' ], 'gnss_nmea: only the masks the firmware lists');

	// a firmware without the command: the receiver starts anyway
	let m5 = mk({ gnss: true, gnss_nmea: 'fix' }, {}, null);
	mc.start_gnss(m5, () => null);
	eq(m5.sent, [ 'AT+QGPSCFG=?', 'AT+QGPS=1' ], 'gnss_nmea: no NMEA masks -> started unchanged');

	// unset: not a single QGPSCFG — the modem's setting is left alone
	let m6 = mk({ gnss: true }, held, RANGES);
	mc.start_gnss(m6, () => null);
	eq(m6.sent, [ 'AT+QGPS=1' ], 'gnss_nmea unset: the NMEA output is not touched');

	// an unreadable mask is not written blind, and the receiver still starts
	let m7 = mk({ gnss: true, gnss_nmea: 'fix' }, { gpsnmeatype: 31 },
		[ '+QGPSCFG: "gpsnmeatype",(0-31)' ]);
	let send7 = m7.at.send;
	m7.at.send = (cmd, cb) => {
		if (cmd == 'AT+QGPSCFG="gpsnmeatype"') {
			push(m7.sent, cmd);
			return cb({ error: 'timeout' }, null);
		}

		send7(cmd, cb);
	};
	mc.start_gnss(m7, () => null);
	eq(writes(m7), [ ], 'gnss_nmea: a mask that cannot be read is left unchanged');
	eq(m7.sent[length(m7.sent) - 1], 'AT+QGPS=1', 'gnss_nmea: ...and the receiver starts anyway');

	// an answer for another mask is not this mask's value
	let m8 = mk({ gnss: true, gnss_nmea: 'fix' }, { gpsnmeatype: 31 },
		[ '+QGPSCFG: "gpsnmeatype",(0-31)' ]);
	let send8 = m8.at.send;
	m8.at.send = (cmd, cb) => (cmd == 'AT+QGPSCFG="gpsnmeatype"')
		? cb(null, { lines: [ '+QGPSCFG: "glonassnmeatype",11' ] })
		: send8(cmd, cb);
	mc.start_gnss(m8, () => null);
	eq(writes(m8), [ ], 'gnss_nmea: another mask\'s line is not read as this one');

	// a teardown mid-chain (the AT engine closed or replaced) ends it: no
	// write and no start on the engine that came after
	let m9 = mk({ gnss: true, gnss_nmea: 'fix' }, { gpsnmeatype: 31 },
		[ '+QGPSCFG: "gpsnmeatype",(0-31)' ]);
	let send9 = m9.at.send;
	let other = { send: (cmd, cb) => die('the replaced engine must not be used') };
	m9.at.send = (cmd, cb) => {
		if (cmd == 'AT+QGPSCFG=?')
			m9.at = other;   // the teardown lands while the ranges are answered

		send9(cmd, cb);
	};
	let e9 = 'unset';
	mc.start_gnss(m9, () => null, (e) => { e9 = e; });
	eq(e9?.detail, 'no at channel', 'gnss_nmea: a chain whose AT engine went away ends there');
	eq(m9.gnss_started, null, 'gnss_nmea: ...and latches nothing');
})();


// --- a temperature that arrives after its own OK ------------------------------
//
// The EG18 answers AT+QTEMP with a bare OK and prints the reading a moment
// later, so it lands in a window where no command is running
// (ddimension/wwand#12, picocom transcript). urc_common has to pick it up, and
// the polling side must not blank a value it already has just because its own
// parse came back empty.
(function() {
	let self = { temperature: null };
	let urc = mc.urc_common(self, { log: () => null, deps: {} });

	urc('+QTEMP: "xo_therm_buf","32"');
	eq(self.temperature, { celsius: 32, source: 'at' },
		'temp urc: a late +QTEMP is captured');

	// a line below the plausibility floor must not overwrite a good reading
	urc('+QTEMP: "modem-ambient","3"');
	eq(self.temperature?.celsius, 32,
		'temp urc: an implausible value leaves the last one standing');

	// and an unrelated URC must not touch it
	urc('+CIEV: 2,3');
	eq(self.temperature?.celsius, 32, 'temp urc: other URCs are ignored here');
})();

// --- a mute control port must not end the AT search (issue #16) --------------
//
// A port that OPENS but never answers is indistinguishable from the real one
// until it is probed, and discovery's last resort for an unlisted USB id is
// "first tty, sorted". So on the Quectel EC200A (Teltonika RUT200) wwand landed
// on ttyUSB0, got silence, and logged "no AT port found" — while the modem was
// answering on ttyUSB2 the whole time (reported 2026-09-10). The warning even
// said "trying the next channel", but the only next channels were the cdc-wdm
// and MBIM fallbacks, and this modem has neither.
(function () {
	let opened = [];

	// only ttyUSB2 answers a bare AT; the other two accept the write and stay
	// silent, which is exactly the failure shape being reproduced
	let mk = (tty) => {
		let t = { close: () => null, drain: () => null };

		t.write = (d) => {
			if (t.data_cb && match(d ?? '', /^AT\r?$/) && tty == '/dev/ttyUSB2')
				t.data_cb("\r\nOK\r\n");
			// the port that answers is a modem of no known lock dialect: the
			// cell-lock read after the init list gets the ERROR such a modem
			// gives, and the bring-up goes on (cell_lock.sync)
			else if (t.data_cb && tty == '/dev/ttyUSB2')
				t.data_cb("\r\nERROR\r\n");

			return true;
		};

		t.on_data = (cb) => { t.data_cb = cb; };
		return t;
	};

	// 'dead:beef' is deliberately absent from the port table, so the heuristic
	// decides and the walk is what has to find the working port
	let fx = fake_fx('dead:beef', [ { ifn: 2, tty: 'ttyUSB0' },
	                                { ifn: 3, tty: 'ttyUSB1' },
	                                { ifn: 4, tty: 'ttyUSB2' } ]);

	let m = { device: 'usb0', config: {}, info: {} };
	let reached = false;

	mc.open_at(m, {
		at_opts: {
			fx: fx,
			open_transport: (tty) => { push(opened, tty); return mk(tty); },
			probe_timeout: 20,
		},
		log: (level, msg) => null,
		set_drain_timer: () => null,
		next: () => { reached = true; uloop.end(); },
	});

	// guard: without the fix `next` is never called and this ends the run
	uloop.timer(3000, () => uloop.end());
	uloop.run();

	ok(reached, 'mute walk: open_at completes on the third port');
	eq(opened, [ '/dev/ttyUSB0', '/dev/ttyUSB1', '/dev/ttyUSB2' ],
		'mute walk: every port is probed once, in order');
	eq(m.at_tty, '/dev/ttyUSB2', 'mute walk: settles on the port that answers');
	ok(m.at != null, 'mute walk: a control engine is left behind');
})();

// --- a port that will not OPEN does not end the search either --------------
// T99W175 in USB mode (ddimension/wwand#52): ttyUSB0 mute, ttyUSB1 listed in
// sysfs but "No such file or directory" on open, AT on ttyUSB2. The open
// failure used to jump straight to the MBIM pipe.
(function () {
	let opened = [];
	let mk = (tty) => {
		let t = { close: () => null, drain: () => null };

		t.write = (d) => {
			if (t.data_cb && match(d ?? '', /^AT\r?$/) && tty == '/dev/ttyUSB2')
				t.data_cb("\r\nOK\r\n");
			// the port that answers is a modem of no known lock dialect: the
			// cell-lock read after the init list gets the ERROR such a modem
			// gives, and the bring-up goes on (cell_lock.sync)
			else if (t.data_cb && tty == '/dev/ttyUSB2')
				t.data_cb("\r\nERROR\r\n");

			return true;
		};

		t.on_data = (cb) => { t.data_cb = cb; };
		return t;
	};
	let fx = fake_fx('dead:beef', [ { ifn: 2, tty: 'ttyUSB0' },
	                                { ifn: 3, tty: 'ttyUSB1' },
	                                { ifn: 4, tty: 'ttyUSB2' } ]);
	let m = { device: 'usb0', config: {}, info: {} };
	let reached = false;

	mc.open_at(m, {
		at_opts: {
			fx: fx,
			open_transport: (tty) => { push(opened, tty); return (tty == '/dev/ttyUSB1') ? null : mk(tty); },
			probe_timeout: 20,
		},
		log: (level, msg) => null,
		set_drain_timer: () => null,
		next: () => { reached = true; uloop.end(); },
	});

	uloop.timer(3000, () => uloop.end());
	uloop.run();

	ok(reached, 'unopenable walk: open_at completes');
	eq(opened, [ '/dev/ttyUSB0', '/dev/ttyUSB1', '/dev/ttyUSB2' ],
		'unopenable walk: the port that will not open is skipped, not the end');
	eq(m.at_tty, '/dev/ttyUSB2', 'unopenable walk: settles on the port that answers');
})();

// --- normalise_qmi_signal: the not-available sentinels never reach the bus ----
//
// A modem fills every metric it is not measuring with the sentinel for that
// field's WIDTH — i8 -128, i16 -32768 (codec/tlv.uc SENTINEL; widths in
// codec/schema/nas.uc SIGNAL_INFO_F). Measured on an RG650E parked on LTE
// (2026-09-12): ubus carried nr5g.rsrp -32768, nr5g.snr -32768 and
// nr5g_rsrq -32768 as if they were readings.

let ns = mc.normalise_qmi_signal({
	lte:       { rssi: -67, rsrq: -13, rsrp: -100, snr: 142 },
	nr5g:      { rsrp: -32768, snr: -32768 },
	nr5g_rsrq: -32768,
});
eq(ns.lte, { rssi: -67, rsrq: -13, rsrp: -100, snr: 142 },
	'signal: a real LTE reading passes through untouched');
eq(ns.nr5g, null, 'signal: an all-sentinel nr5g block is dropped, not emptied');
eq(ns.nr5g_rsrq, null, 'signal: the scalar nr5g_rsrq sentinel is dropped');

// width matters per field: -128 is unavailable for the i8 rssi/rsrq, and a
// PERFECTLY VALID reading for the i16 rsrp/snr
ns = mc.normalise_qmi_signal({ lte: { rssi: -128, rsrq: -128, rsrp: -128, snr: -128 } });
eq(ns.lte, { rsrp: -128, snr: -128 },
	'signal: -128 drops from the i8 fields and stays in the i16 ones');

// a partially-measured block keeps what it has
ns = mc.normalise_qmi_signal({ nr5g: { rsrp: -95, snr: -32768 } });
eq(ns.nr5g, { rsrp: -95 }, 'signal: a half-populated block keeps the real half');

// non-metric keys are carried, and ecio keeps its -0.5 dB scaling
ns = mc.normalise_qmi_signal({ ok: true, wcdma: { rssi: -70, ecio: 20 } });
eq(ns.ok, true, 'signal: non-metric keys survive');
eq(ns.wcdma, { rssi: -70, ecio: -10.0 }, 'signal: ecio still scaled by -0.5 (a float, as before)');

ns = mc.normalise_qmi_signal({ wcdma: { rssi: -128, ecio: -32768 } });
eq(ns.wcdma, null, 'signal: an all-sentinel wcdma block is dropped before scaling');

eq(mc.normalise_qmi_signal(null), null, 'signal: null in, null out');

// --- the serving cell's measurement outranks a latched signal TLV -----------
//
// GET_SIGNAL_INFO's LTE rssi/rsrq stand still on some firmware. The numbers
// below are not invented: they are one paired sample off the RG502Q-EA in a
// NR7101 (192.168.203.242, firmware RG502QEAACR13A04M4G_ZYXEL, 2026-09-21),
// where the 0x14 TLV held rssi -35 / rsrq -14 / rsrp -61 for ten minutes while
// the cell measurement from the SAME poll cycle moved and AT+QENG agreed with
// the cell measurement, not with the TLV.

let latched = { lte: { rssi: -35, rsrq: -14, rsrp: -61, snr: 98 } };
let live = { lte_intra: { serving_cell_id: 334, cells: [
	{ pci: 409, rsrq: -104, rsrp: -599, rssi: -400 },
	{ pci: 334, rsrq: -114, rsrp: -609, rssi: -333 },
] } };

eq(mc.serving_lte_cell(live).pci, 334,
   'serving cell: picked by PCI, not by position in the neighbour list');

// the stash carries the moment it was read; `now` is injected so the age rules
// below are asserted rather than raced against the wall clock
let meas = mc.serving_meas(live, 1000);

eq(meas.cell.pci, 334, 'serving_meas: stamps the serving row');
eq(meas.ts, 1000, 'serving_meas: ...with the time it was read off the wire');
eq(mc.serving_meas({ lte_intra: { serving_cell_id: 77, cells: [] } }, 1000), null,
   'serving_meas: nothing measured, nothing stashed');

eq(mc.overlay_serving_signal(latched, meas, 1000).lte,
   { rssi: -33.3, rsrq: -11.4, rsrp: -60.9, snr: 98 },
   'overlay: the serving cell supplies rssi/rsrq/rsrp in 0.1 dB, snr is left alone');

// AGE. The stash is evidence about now only for so long: the slow telemetry
// tick is 60 s by default, and a measurement that has outlived several of those
// means the cell query stopped answering.
eq(mc.overlay_serving_signal(latched, meas, 1000 + 150).lte.rssi, -33.3,
   'overlay: a measurement right on the TTL is still used');
eq(mc.overlay_serving_signal(latched, meas, 1000 + 151), latched,
   'overlay: one second past it, the signal TLV stands — stale is not better than latched');

// an unstamped row is refused: the age cap is stated as a guarantee, so it has
// to hold for a caller that hands the helper a bare row rather than a stash
eq(mc.overlay_serving_signal(latched, { cell: { pci: 334, rsrq: -114,
	rsrp: -609, rssi: -333 } }, 1000), latched,
   'overlay: no timestamp, no overlay — an unaged measurement is not trusted');

// the ways there is nothing to take
eq(mc.overlay_serving_signal(latched, null, 1000), latched,
   'overlay: no cell environment at all, the signal TLV stands');
eq(mc.overlay_serving_signal(latched, mc.serving_meas({ lte_intra: { serving_cell_id: 77,
	cells: [ { pci: 334, rsrq: -114, rsrp: -609, rssi: -333 } ] } }, 1000), 1000), latched,
   'overlay: the serving PCI is not in the list, nothing is taken from a neighbour');
eq(mc.overlay_serving_signal({ nr5g: { rsrp: -80 } }, meas, 1000), { nr5g: { rsrp: -80 } },
   'overlay: an LTE cell list NEVER fabricates an lte block that the modem did not report');

// a field outside its sanity window is refused ON ITS OWN, not as a whole row
let bad = mc.overlay_serving_signal(latched, mc.serving_meas({ lte_intra: {
	serving_cell_id: 334,
	cells: [ { pci: 334, rsrq: -114, rsrp: 4200, rssi: null } ] } }, 1000), 1000);
eq(bad.lte, { rssi: -35, rsrq: -11.4, rsrp: -61, snr: 98 },
   'overlay: an impossible rsrp and an absent rssi are skipped, the good rsrq still lands');

// the log prints what the value actually is, rather than truncating it
let line = mc.format_telemetry({ signal: mc.overlay_serving_signal(latched, meas, 1000),
	cells: null, reg: null });
ok(index(line, 'rssi -33.3') >= 0 && index(line, 'rsrp -60.9') >= 0,
   'telemetry line: an overlaid dBm keeps its decimal instead of being cut by %d');
ok(index(line, 'snr 9.8') >= 0,
   'telemetry line: snr is still the 0.1 dB field it always was');

// an AT+CEER text is the modem's last error report, not a reject: a data
// call's end read as one sent a reader after a registration problem that was
// not there (ddimension/wwand#4)
let ceer = mc.format_telemetry({ reg: null, reg_detail: { reject_text: 'PDP unknown reason', reject_from_ceer: true } });
ok(index(ceer, 'last_error=PDP unknown reason') >= 0 && index(ceer, 'reject=') < 0,
   'telemetry line: a CEER text is the last error, not reject=');
ok(index(mc.format_telemetry({ reg: null, reg_detail: { reject_text: 'EMM cause 33', reject_cause: 33,
	reject_from_ceer: true } }), 'reject=EMM cause 33') >= 0,
   'telemetry line: ...but a CEER text with a cause stays a reject');

// ... and regdetail is where that flag is set: an AT+CEER answer without a
// numeric cause from QMI (no NAS here) comes back marked
{
	let rd = null;
	regdetail.collect({ at: { send: (c, cb) => cb(null, { lines: [ '+CEER: PDP unknown reason' ] }) } },
		() => null, (d) => { rd = d; });
	eq([ rd?.reject_text, rd?.reject_from_ceer, rd?.reject_cause ], [ 'PDP unknown reason', true, null ],
	   'regdetail: an AT+CEER text is flagged as the last error report');
}

// --- make_recovery: the hand-off the daemon relies on ------------------------
// Every backend builds its ladder through here, so a field the daemon sets and
// this function forgets to copy is dropped in silence. `reset_line` is the
// newest of them and the one with teeth: it is what lets the ladder pulse a
// named RESET line on a modem that has never answered (ddimension/wwand#40),
// and dropping it would not fail anything — it would just quietly restore the
// old behaviour on the one board the exception was written for.
let hand_fx = fakefx.create();
let hand_self = {};
let hand_pulses = [];
// `unarmed_reset_after` and the clock travel the same way, and are checked the
// same way: a configured 60 s must be what the ladder waits.
let hand_clk = 5000;
let hand_rec = mc.make_recovery(hand_self, {
	id: 'handoff',
	protocol: 'qmi',
	config: { failreboot: 30, unarmed_reset_after: 60 },
	recovery: {
		fx: hand_fx,
		state_dir: '/state',
		now: () => hand_clk,
		repower: () => { push(hand_pulses, 'board'); return true; },
		reset_line: () => 'gpio515',
	},
}, (l, m) => null, 'qmi');

let hand_acts = [];
for (let i = 1; i <= 6; i++) { push(hand_acts, hand_rec.on_attempt()); hand_clk += 10; }

eq(hand_acts, [ 'retry', 'retry', 'retry', 'retry', 'retry', 'retry' ],
   'make_recovery: nothing before the configured 60 s');
eq(hand_rec.on_attempt(), 'usb_repower',
   'make_recovery: reset_line and unarmed_reset_after survive the hand-off — the unarmed pulse is offered at 60 s');
eq(hand_rec.usb_repower(), true, 'make_recovery: and the primitive honours it');
eq(hand_pulses, [ 'board' ], 'make_recovery: the board action ran');
// --- diag port resolution (resolve_diag_port) --------------------------------
// The Qualcomm DM/DIAG node, resolved and NEVER opened — exactly like the NMEA
// port beside it. It is published as status.diag_port for the optional
// wwand-qlog add-on. Four sources, in a fixed order of specificity.

function diag_fx(o) {
	return {
		glob: (pat) => o?.glob?.[pat] ?? [],
		read: (p) => o?.read?.[p] ?? null,
	};
}

// 1. the explicit config override beats everything: no table is ever complete
eq(mc.resolve_diag_port({ config: { diag_port: '/dev/ttyUSB7' }, device: '/dev/cdc-wdm0' },
		diag_fx(), { qcdm: '/dev/ttyUSB0' }),
	'/dev/ttyUSB7', 'diag: option diag_port wins over the port table');

// 2. the generated USB role table ('qcdm'), as resolved by find_at_channels
eq(mc.resolve_diag_port({ config: {}, device: '/dev/cdc-wdm0' }, diag_fx(), { qcdm: '/dev/ttyUSB0' }),
	'/dev/ttyUSB0', 'diag: the qcdm role from the port table');

// 3. Quectel's out-of-tree pcie_mhi driver names it /dev/mhi_DIAG — and that is
// the ONLY PCIe node QLog 1.5.8 routes (main.c:1180)
eq(mc.resolve_diag_port({ config: {}, device: '/dev/wwan0qmi0' },
		diag_fx({ glob: { '/dev/mhi_DIAG*': [ '/dev/mhi_DIAG' ] } }), { qcdm: null }),
	'/dev/mhi_DIAG', 'diag: the vendor pcie_mhi node');

// 4. mainline mhi_wwan_ctrl publishes it on the wwan device instead. Reported
// even though QLog refuses the name (qlog.uc port_supported) — knowing the port
// exists and why it cannot be used beats reporting nothing.
eq(mc.resolve_diag_port({ config: {}, device: '/dev/wwan0qmi0' },
		diag_fx({ glob: { '/sys/class/wwan/*': [ '/sys/class/wwan/wwan0qmi0',
		                                         '/sys/class/wwan/wwan0qcdm0' ] },
		          read: { '/sys/class/wwan/wwan0qcdm0/type': 'QCDM\n',
		                  '/sys/class/wwan/wwan0qmi0/type': 'QMI\n' } }), { qcdm: null }),
	'/dev/wwan0qcdm0', 'diag: the mainline kernel-wwan node');

// nothing anywhere -> null, never a guessed tty
eq(mc.resolve_diag_port({ config: {}, device: '/dev/cdc-wdm0' }, diag_fx(), { qcdm: null }),
	null, 'diag: no source knows one -> null');
eq(mc.resolve_diag_port({ config: {}, device: '/dev/cdc-wdm0' }, diag_fx(), null),
	null, 'diag: a modem with no AT channels at all does not throw');

// --- the init list: plugin steps after the configured ones ---------------------------
{
	let seen = null, changed = null, nexted = 0;
	let m = { info: { model: 'RG502Q-EA' }, config: { at_init: [ 'AT+CONF' ], lock_4g: '1300:246' },
	          at_init_extra: (info) => { seen = info; return [ { check: 'AT+X?', want: '^1$', set: 'AT+X=1', note: 'x', reset: true } ]; },
	          at_init_changed: (c) => { changed = c; } };
	let cmds = mc.init_commands(m);

	eq(cmds[0], 'AT+CONF', 'init list: the configured at_init first (no model quirk for an RG502Q any more)');
	eq(cmds[1]?.set, 'AT+X=1', 'init list: then what plugins add');
	// a configured lock is NOT in the list: it is read before it is written,
	// in the modem's own dialect (cell_lock.sync, after the list)
	eq(length(filter(cmds, (c) => type(c) == 'string' && index(c, 'QNWLOCK') >= 0)), 0,
		'init list: no cell-lock command in it');
	eq(seen?.model, 'RG502Q-EA', 'init list: plugins see the identity');

	let d = mc.init_done(m, { next: () => nexted++ });

	d([]);
	eq([ changed, nexted ], [ null, 1 ], 'init done: nothing changed — no report, the bring-up goes on');
	d([ { note: 'x', reset: true } ]);
	eq([ changed, nexted ], [ [ { note: 'x', reset: true } ], 2 ], 'init done: a change is reported to the daemon');

	let bad = { info: {}, config: {}, at_init_extra: () => die('boom') };

	eq(mc.init_commands(bad), [], 'init list: a failing extra adds nothing and breaks nothing');

	// the 5G NR mode last; an option no known command can apply is a warning
	let fox = { info: { firmware: 'T99W175.F0.0.0.3.0.GC.003' }, config: { nr5g_mode: 'sa' } };
	let fc = mc.init_commands(fox);

	eq(fc[length(fc) - 1]?.set, 'AT^NR5G_MODE=2', 'init list: the 5G NR mode step last');
	eq(fox.config_warnings, [], 'init list: an applicable nr5g_mode warns nothing');

	let other = { info: { manufacturer: 'Fibocom' }, config: { nr5g_mode: 'nsa' },
	              config_warnings: [ { check: 'nr5g_mode' }, { check: 'quirk' } ] };

	eq(mc.init_commands(other), [], 'init list: nothing for a modem of neither dialect');
	eq(map(other.config_warnings, (w) => w.check), [ 'quirk', 'nr5g_mode' ],
		'init list: ...reported once as not applied, other warnings kept');
}

// --- an AT port that was only not ready yet (ddimension/wwand#47) ----------
// Mute for the bring-up probe after a cold boot, answering a little later: a
// QMI/MBIM modem gets its AT side channel on a later try of the SAME modem
// object instead of only after a modem reset.
{
	uloop.init();

	let alive = false;
	let mute_tr = () => {
		let t = { close: () => null, drain: () => null };

		t.write = (d) => {
			if (alive && t.data_cb && match(d ?? '', /^AT/))
				t.data_cb("\r\nOK\r\n");
			return true;
		};
		t.on_data = (cb) => { t.data_cb = cb; };
		return t;
	};

	let m = { device: '/dev/cdc-wdm0', config: { at_mbim: '0' }, info: {}, _gen: 1 };
	let logs = [];
	let o = {
		at_opts: {
			fx: { ...fake_fx('2c7c:0800', [ { ifn: 2, tty: 'ttyUSB2' } ]), readlink: () => null },
			open_transport: (tty) => mute_tr(),
			probe_timeout: 20,
			late_retry_s: [ 0.05, 0.05 ],
		},
		log: (level, msg) => push(logs, msg),
		set_drain_timer: () => null,
	};
	let late = 0;

	mc.open_at(m, { ...o, next: () => null });
	uloop.timer(100, () => {
		eq(m.at, null, 'late at: the bring-up went on without AT');
		eq(m._at_mute_port, '/dev/ttyUSB2', 'late at: the mute port is remembered');

		mc.at_late_retry(m, { ...o, next: () => late++ });
		alive = true;   // the port wakes up before the first late try
	});
	uloop.timer(400, () => {
		ok(m.at != null, 'late at: a later try opens the port');
		eq(late, 1, 'late at: and runs the caller\'s next once');
		ok(length(filter(logs, (l) => index(l, 'answers now') >= 0)) == 1, 'late at: and says so');

		// a rebuilt modem object ends the tries of the old one
		let m2 = { device: '/dev/cdc-wdm0', config: {}, info: {}, _gen: 1, _at_mute_port: '/dev/ttyUSB2' };
		let tries = 0;

		mc.at_late_retry(m2, { ...o, at_opts: { ...o.at_opts, open_transport: () => { tries++; return mute_tr(); } },
			next: () => null });
		m2._gen = 2;

		// a late probe that times out never shows its engine: telemetry and
		// ubus would queue behind it, and a close drops that queue silently
		let m3 = { device: '/dev/cdc-wdm0', config: { at_mbim: '0' }, info: {}, _gen: 1,
		           _at_mute_port: '/dev/ttyUSB2' };
		let seen = [];

		alive = false;
		mc.at_late_retry(m3, { ...o, at_opts: { ...o.at_opts, late_retry_s: [ 0.01 ] }, next: () => null });
		uloop.timer(20, () => push(seen, m3.at));    // probe in flight
		uloop.timer(60, () => push(seen, m3.at));    // probe timed out

		uloop.timer(200, () => {
			eq(tries, 0, 'late at: no tries for a modem object that is gone');
			eq(seen, [ null, null ], 'late at: a probing or failed late try never publishes its engine');
			uloop.end();
		});
	});
	uloop.run();
}

// --- attach_owner: whose settings the attach profile (profile 1) follows ----
{
	let wwand0 = { config: { interface: 'wwand0', mux_id: 1 } };
	let wwand1 = { config: { interface: 'wwand1', mux_id: 2, profile: 2, auto: false } };

	// the NR7101 case: the auto-0 interface on profile 2 bound first
	eq(mc.attach_owner([ wwand1, wwand0 ]), wwand0,
		'attach_owner: the interface dialling profile 1 wins over bind order');
	// both automatic: only the profile decides
	let p2 = { config: { interface: 'p2', profile: 2 } };
	let p1 = { config: { interface: 'p1', mux_id: 1 } };
	eq(mc.attach_owner([ p2, p1 ]), p1, 'attach_owner: profile 1 decides when both come up automatically');
	eq(mc.attach_owner([ { config: { apn: '#1', mux_id: 3 } } ])?.config?.apn, '#1',
		'attach_owner: an apn #1 names profile 1');
	eq(mc.attach_owner([ { config: { profile: 1, mux_id: 4 } } ])?.config?.profile, 1,
		'attach_owner: an explicit profile 1 does too');

	// nobody dials profile 1: an automatic interface before an auto-0 one
	let a = { config: { interface: 'a', profile: 3, auto: false } };
	let b = { config: { interface: 'b', profile: 4 } };
	eq(mc.attach_owner([ a, b ]), b, 'attach_owner: then an interface brought up automatically');
	eq(mc.attach_owner([ a ]), a, 'attach_owner: then the first bound');
	eq(mc.attach_owner([]), null, 'attach_owner: nothing bound');

	// option iccid: an interface bound to another card is not this card's
	// connection, whatever profile it dials (HW, NR7101, 2026-11-07)
	let modem_b = { info: { iccid: '89882390001186977790' } };
	let home = { config: { interface: 'wwand0', mux_id: 1, iccid: '89490200001022832490' }, modem: modem_b };
	let away = { config: { interface: 'wwand1', mux_id: 2, profile: 2, auto: false, iccid: '89882390001186977790' }, modem: modem_b };
	eq(mc.attach_owner([ home, away ]), away, 'attach_owner: never an interface bound to another card');
	eq(mc.attach_owner([ home ]), null, 'attach_owner: ...not even as the only one');
	let unread = { info: { iccid: null } };
	eq(mc.attach_owner([ { ...home, modem: unread } ])?.config?.interface, 'wwand0',
		'attach_owner: nothing is excluded while the card is not read yet');

	// the EFFECTIVE apn: a wwand_sim `#N` decides which profile is dialled
	let card = { active_sim: { apn: '#1' } };
	let sim_p1 = { config: { interface: 's1', apn: '#2' }, modem: card };
	let raw_p1 = { config: { interface: 's2', apn: '#1' }, modem: { active_sim: { apn: '#2' } } };
	eq(mc.attach_owner([ raw_p1, sim_p1 ]), sim_p1, 'attach_owner: the per-SIM #N decides, not the interface\'s');

	// the attach profile is the modem's to name (modem.attach_index, from its
	// LTE attach PDN list): 5 on the EG06-E. Mux 0/1 dials it, so it owns the
	// attach; `option profile 5` does too; profile 1 by number no longer does
	let eg06 = { attach_index: 5 };
	let x_mux1 = { config: { interface: 'x0', mux_id: 1, auto: false }, modem: eg06 };
	let x_p1 = { config: { interface: 'x1', profile: 1 }, modem: eg06 };
	let x_p5 = { config: { interface: 'x5', profile: 5, auto: false }, modem: eg06 };
	eq(mc.attach_owner([ x_p1, x_mux1 ]), x_mux1, 'attach_owner: mux 0/1 dials the attach profile the modem names');
	eq(mc.attach_owner([ x_p1, x_p5 ]), x_p5, 'attach_owner: so does `option profile` with that index');
	// mux 2+ without `option profile` dials a profile of its own (#88): never
	// the attach one, so it never takes rule 1 from a mux 1 interface
	let own2 = { config: { interface: 'w2', mux_id: 2 } };
	let mux1 = { config: { interface: 'w1', mux_id: 1, auto: false } };
	eq(mc.attach_owner([ own2, mux1 ]), mux1, 'attach_owner: a mux 2 interface does not dial the attach profile');
	// ...unless its `auto` channel was demoted to the parent (raw_ip): then
	// it is the one PDN there and dials the attach profile
	let demoted = { config: { interface: 'w2', mux_id: 2, mux_auto: true }, modem: { datapath: { backend: 'raw_ip' } } };
	eq(mc.attach_owner([ demoted, mux1 ]), demoted, 'attach_owner: a demoted auto channel 2 dials the attach profile');

	// MBIM: the attach configuration is no numbered profile — session 1 owns nothing
	let m_down = { config: { mux_id: 1, auto: false } };
	let m_auto = { config: { mux_id: 2 } };
	eq(mc.attach_owner([ m_down, m_auto ], false), m_auto, 'attach_owner: unnumbered (MBIM) skips the profile rule');
	eq(mc.attach_owner([ m_down, m_auto ]), m_down, 'attach_owner: ...which numbered backends apply');
}

// a later interface that takes the attach profile over reprograms it: the
// first one to bind is only provisional
{
	let reapplied = 0;
	let m = { state: 'REGISTERING', contexts: [], reapply_sim: () => reapplied++ };
	mc.scaffolding(m, { deps: {}, log: () => null, rec: {} });

	m.attach_context({ config: { interface: 'w1', profile: 2, auto: false }, modem_event: () => null });
	eq(reapplied, 0, 'attach owner: the first bind needs no reapply (nothing pending)');
	m.attach_context({ config: { interface: 'w0', mux_id: 1 }, modem_event: () => null });
	eq(reapplied, 1, 'attach owner: a later profile-1 interface reprograms the attach profile');
	m.attach_context({ config: { interface: 'w2', profile: 3 }, modem_event: () => null });
	eq(reapplied, 1, 'attach owner: a bind that does not change the owner does not');
}

// a config error's note lasts until a new bring-up starts: that attempt
// re-decides it, and a note left behind would report a failure it may cure.
// Another component's note (the MBIM radio switch) is not ours to clear.
{
	let m = { state: 'ABSENT', contexts: [] };
	mc.scaffolding(m, { deps: {}, log: () => null, rec: {} });

	m.config_error = m.control_note = 'configuration error in datapath: x';
	m.set_state('INIT_TRANSPORT');
	eq(m.control_note, null, 'config note: a new bring-up clears it');
	eq(m.config_error, null, 'config note: ...and the error with it');

	m.state = 'ABSENT';
	m.config_error = 'configuration error in datapath: x';
	m.control_note = 'radio disabled by the hardware switch';
	m.set_state('INIT_TRANSPORT');
	eq(m.control_note, 'radio disabled by the hardware switch', 'config note: a foreign note is kept');
}

// fill_serving_band stores the bare band number, the shape every vendor source
// uses; LuCI adds the B / n itself (luci-app-wwand#16 showed 'BB3' / 'nn48')
{
	let m = { cells: { lte_intra: { earfcn: 1750 }, nr5g_arfcn: 642000 } };
	mc.fill_serving_band(m);
	eq(m.cells.serving.lte.band, 3, 'serving band: EARFCN 1750 -> 3, not "B3"');
	eq(m.cells.serving.nr.band, 48, 'serving band: NR-ARFCN 642000 -> 48, not "n48"');

	let v = { cells: { serving: { lte: { earfcn: 1750, band: 7 } } } };
	mc.fill_serving_band(v);
	eq(v.cells.serving.lte.band, 7, 'serving band: a vendor band is kept');
}

// at_reset through the open AT engine: the answer reaches cb exactly once, and
// the guard timer it cancels is in scope (wwand#72: the EG12's tx-stall reset
// threw "access to undeclared variable guard" on the modem's answer)
{
	let run = (err) => {
		let sent = [], got = [];
		let self = { at: { send: (cmd, cb, o) => { push(sent, cmd); cb(err, err ? null : { lines: [ 'OK' ] }); } } };

		mc.at_reset(self, null, () => null, 'test', (v) => push(got, v));
		return { sent, got };
	};
	let r = run(null);

	eq(r.sent, [ 'AT+CFUN=1,1' ], 'at_reset: AT+CFUN=1,1 goes through the open engine');
	eq(r.got, [ true ], 'at_reset: an answered reset reports sent, once');
	eq(run({ error: 'timeout' }).got, [ true ], 'at_reset: a timeout after the write counts as sent');
	eq(run({ error: 'ERROR' }).got, [ false ], 'at_reset: a refused reset reports not sent');
}

// --- apply_nr5g_mode: QMI SSP nr5g_disable_mode first, vendor AT otherwise ----
{
	// a NAS that answers synchronously; `ssp` is the GET reply (null = refused),
	// `set_err` what the SET returns
	let mknas = (ssp, set_err) => {
		let n = { sets: [] };
		n.request = (name, args, cb) => {
			if (name == 'GET_SYSTEM_SELECTION_PREFERENCE')
				return ssp ? cb(null, ssp) : cb({ error: 'qmi', code: 71 }, null);
			push(n.sets, args);
			cb(set_err, set_err ? null : {});
		};
		return n;
	};
	let mkself = (mode, model) => {
		let s = { config: { nr5g_mode: mode }, info: { manufacturer: 'Quectel', model: model ?? 'RG502Q-EA' },
			config_warnings: [], ran: null };
		s.at = { run_sequence: (cmds, done) => { s.ran = cmds; done([]); } };
		return s;
	};
	let quiet = () => null;
	let n, s, called;

	// differs -> one SET, permanent, with the mapped value (nsa = SA off = 1)
	n = mknas({ nr5g_disable_mode: 0 }); s = mkself('nsa'); called = 0;
	mc.apply_nr5g_mode(s, n, quiet, () => called++);
	eq(n.sets, [ { nr5g_disable_mode: 1 } ], 'apply_nr5g_mode: nsa writes 1 over QMI, alone (no change_duration)');
	ok(called == 1 && s.ran == null && s._nr5g_via == 'qmi', 'apply_nr5g_mode: ...no AT, cb once');

	// already set -> read only
	n = mknas({ nr5g_disable_mode: 2 }); s = mkself('sa');
	mc.apply_nr5g_mode(s, n, quiet, () => null);
	eq(n.sets, [], 'apply_nr5g_mode: a matching value is only read');

	// no 0x2B in the reply -> the vendor AT command
	n = mknas({ mode_preference: 0x10 }); s = mkself('both');
	mc.apply_nr5g_mode(s, n, quiet, () => null);
	ok(n.sets == null || length(n.sets) == 0, 'apply_nr5g_mode: no QMI write without 0x2B');
	ok(length(s.ran ?? []) == 1 && s._nr5g_via == 'at', 'apply_nr5g_mode: ...falls back to the AT step');

	// SET refused -> AT
	n = mknas({ nr5g_disable_mode: 0 }, { error: 'qmi', code: 94 }); s = mkself('sa');
	mc.apply_nr5g_mode(s, n, quiet, () => null);
	ok(length(s.ran ?? []) == 1, 'apply_nr5g_mode: a refused QMI write falls back to AT');

	// no NAS and no known AT command -> a config warning, cb still once
	s = mkself('sa', 'EG06-E'); called = 0;
	mc.apply_nr5g_mode(s, null, quiet, () => called++);
	ok(called == 1 && s.ran == null && length(filter(s.config_warnings, (w) => w.check == 'nr5g_mode')) == 1,
		'apply_nr5g_mode: nothing to send it with -> one warning, no command');

	// a known AT command but no AT channel -> warned, not silently dropped
	n = mknas({ mode_preference: 0x10 }); s = mkself('sa'); s.at = null; called = 0;
	mc.apply_nr5g_mode(s, n, quiet, () => called++);
	ok(called == 1 && length(filter(s.config_warnings, (w) => w.check == 'nr5g_mode')) == 1,
		'apply_nr5g_mode: no AT channel for the fallback -> one warning');

	// unset -> nothing at all, and an old warning goes
	s = mkself(null); push(s.config_warnings, { check: 'nr5g_mode' }); called = 0;
	mc.apply_nr5g_mode(s, mknas({ nr5g_disable_mode: 1 }), quiet, () => called++);
	ok(called == 1 && !length(s.config_warnings), 'apply_nr5g_mode: unset touches nothing and clears the warning');

	// a deferring backend leaves the vendor command out of its AT init list
	s = mkself('sa'); s._nr5g_deferred = true; s.config.at_init = [];
	ok(length(filter(mc.init_commands(s), (c) => index(c?.set ?? '', 'nr5g') >= 0)) == 0,
		'init_commands: a QMI/MBIM modem defers nr5g_mode to apply_nr5g_mode');
}

// --- nr5g_blocker: why an LTE link stays off 5G NSA ---------------------------
{
	let st = (o) => ({ nsa_available: true, dcnr_restricted: false, endc_enabled: true, disabled: 'none', ...o });
	eq(mc.nr5g_blocker(st({}), { nr: false }, null), null, 'nr5g_blocker: nothing in the way -> null');
	ok(index(mc.nr5g_blocker(st({ disabled: 'nsa' }), { nr: false }, null) ?? '', 'NSA is switched off') >= 0,
		'nr5g_blocker: nr5g_disable_mode NSA named first');
	ok(index(mc.nr5g_blocker(st({ endc_enabled: false }), null, null) ?? '', 'EN-DC is off') >= 0,
		'nr5g_blocker: EN-DC off');
	ok(index(mc.nr5g_blocker(st({ dcnr_restricted: true }), null, 'lte,nr5g') ?? '', 'DCNR') >= 0,
		'nr5g_blocker: DCNR restriction');
	eq(mc.nr5g_blocker(st({ endc_enabled: false }), { nr: true }, null), null, 'nr5g_blocker: 5G up -> null');
	eq(mc.nr5g_blocker(st({ endc_enabled: false, nsa_available: false }), null, null), null,
		'nr5g_blocker: no anchor in this cell -> nothing to explain');
	eq(mc.nr5g_blocker(st({ endc_enabled: false }), null, 'lte'), null,
		'nr5g_blocker: modes without nr5g are the operator\'s choice');
	ok(index(mc.nr5g_blocker(st({ endc_enabled: false }), null, 'all') ?? '', 'EN-DC is off') >= 0,
		'nr5g_blocker: modes all includes NR');
	eq(mc.nr5g_blocker(null, null, null), null, 'nr5g_blocker: no state -> null');
}

// collect_nr5g: an all-empty settled poll retires NR collection for the
// current data-system mode only; a mode change (LTE -> NSA) re-polls, so a RAT
// transition does not leave the modem's NR status stuck empty for its life.
{
	let calls = 0;
	// every read answers OK but empty (settled, no NR fact)
	let empty_nas = { request: (msg, req, cb) => { calls++; cb(null, {}); } };

	let m = { dsd_status: { mode: 'LTE' }, config: {} };
	mc.collect_nr5g(m, empty_nas, () => null, () => null);
	eq(calls, 3, 'collect_nr5g: polls all three reads');
	ok(m._nr5g_state_none, 'collect_nr5g: an all-empty settled poll retires NR collection');
	eq(m._nr5g_none_mode, 'LTE', 'collect_nr5g: remembers the mode it retired on');

	calls = 0;
	mc.collect_nr5g(m, empty_nas, () => null, () => null);
	eq(calls, 0, 'collect_nr5g: stays retired while the data-system mode is unchanged');

	calls = 0;
	let done_cb = false;
	m.dsd_status = { mode: 'NSA' };
	mc.collect_nr5g(m, empty_nas, () => null, () => { done_cb = true; });
	eq(calls, 3, 'collect_nr5g: a data-system mode change (LTE -> NSA) lifts the retirement and re-polls');
	ok(done_cb, 'collect_nr5g: cb still fires after a mode-change re-poll');
}

// === cell_layers / merge_layers: where the modem camps and why ===============
{
	// connected the RG502Q-EA prints '-' for the idle parameters (2026-11-21):
	// the last idle reading of the same serving EARFCN is carried, with its time
	let idle = { serving: { earfcn: 6300, resel_priority: 3, s_non_intra_search: 62,
		thresh_serving_low: 4, s_intra_search: 58 },
		freqs: [ { earfcn: 1801, resel_priority: 0, thresh_x_low: 12, thresh_x_high: 12, cells: [] } ] };
	let m1 = mc.merge_layers(idle, null, 100);
	eq([ m1.serving.params_at, m1.freqs_at ], [ 100, 100 ], 'merge_layers: a fresh idle read is stamped');

	let conn = { serving: { earfcn: 6300, resel_priority: null, s_non_intra_search: null,
		thresh_serving_low: null, s_intra_search: null }, freqs: [] };
	let m2 = mc.merge_layers(conn, m1, 160);
	eq([ m2.serving.resel_priority, m2.serving.s_non_intra_search, m2.serving.params_at ], [ 3, 62, 100 ],
		'merge_layers: connected, the idle values of the same layer are carried with their time');
	eq([ length(m2.freqs), m2.freqs_at ], [ 1, 100 ], 'merge_layers: ...and so are the other layers');

	let moved = { serving: { earfcn: 6400, resel_priority: null }, freqs: [] };
	let m3 = mc.merge_layers(moved, m1, 170);
	eq([ m3.serving.resel_priority, length(m3.freqs) ], [ null, 0 ],
		'merge_layers: on another layer nothing is carried over');

	// a hosted cell: the cell's PLMN is not the registered one
	let cells = {
		lte_intra: { ue_idle: 0, plmn: '262/02', earfcn: 6300, serving_cell_id: 334,
			resel_priority: 0, cells: [ { pci: 334, rsrp: -625, srxlev: 0 } ] },
		lte_inter: { ue_idle: 0, freqs: [] },
		at_layers: m2,
	};
	let cl = mc.cell_layers(cells, '262/01', { nsa_available: false });
	eq([ cl.source, cl.serving.band, cl.serving.pci, cl.serving.shared, cl.serving.anchor ],
		[ 'at', 20, 334, true, false ], 'cell_layers: AT source while connected, a hosted B20 cell');
	eq([ cl.serving.rsrp, cl.serving.resel_priority ], [ -62.5, 3 ],
		'cell_layers: RSRP in dB, the carried priority');
	ok(cl.serving.params_age_s != null, 'cell_layers: the carried values say how old they are');
	eq([ cl.freqs[0].band, cl.freqs[0].resel_priority, cl.freqs[0].thresh_x_high ], [ 3, 0, 12 ],
		'cell_layers: the other layers with band and parameters');
	eq(mc.cell_layers(cells, '262/02', null).serving.shared, false, 'cell_layers: the own network is not shared');

	// idle, QMI carries the parameters itself and wins
	cells.lte_intra.ue_idle = 1;
	cells.lte_intra.resel_priority = 5;
	eq([ mc.cell_layers(cells, '262/01', null).source, mc.cell_layers(cells, '262/01', null).serving.resel_priority ],
		[ 'qmi', 5 ], 'cell_layers: idle QMI values win over AT');
	eq(mc.cell_layers({}, null, null), null, 'cell_layers: no LTE serving cell, null');

	// a cell refresh between two layer reads keeps them, on the same layer only
	let fresh = { lte_intra: { earfcn: 6300, serving_cell_id: 334, cells: [] } };
	mc.preserve_serving(fresh, cells);
	ok(fresh.at_layers === cells.at_layers, 'preserve_serving: the layers survive a cell refresh');
	let other = { lte_intra: { earfcn: 6400, serving_cell_id: 381, cells: [] } };
	mc.preserve_serving(other, cells);
	eq(other.at_layers, null, 'preserve_serving: ...not onto another serving layer');
}

// --- device_holders (a second cdc-wdm reader is the un-named cause of a
// transport that answers nothing — see modem_common.uc) ----------------------
// The /proc accessors are injected, so the shape of /proc is ours to draw:
// two foreign pids, one holding the node and one holding something else,
// plus /proc/self pointing at one of them (the daemon itself — excluded).

let proc_pids = {
	'2311': '/dev/cdc-wdm0',
	'2312': '/dev/ttyUSB2',
	'2313': '/dev/cdc-wdm0',   // the daemon's own fd: /proc/self -> 2313
};

let fake_sys = {
	readlink: (p) => (p == '/proc/self') ? '2313'
		: (match(p, /^\/proc\/(\d+)\/fd\/\d+$/)?.[1] in proc_pids) ? proc_pids[match(p, /^\/proc\/(\d+)\/fd\/\d+$/)?.[1]]
		: null,
	glob: (p) => [ '/proc/2311/fd/3', '/proc/2312/fd/4', '/proc/2313/fd/5' ],
	readfile: (p) => (p == '/proc/2311/cmdline') ? 'uqmi\x00-d\x00/dev/cdc-wdm0\x00--sync\x00'
		: (p == '/proc/2313/cmdline') ? 'ucode\x00/usr/sbin/wwand\x00'
		: '',
};

let holders = mc.device_holders('/dev/cdc-wdm0', fake_sys);
eq(length(holders), 1, 'device_holders: one foreign holder of the node');
eq(holders[0]?.pid, 2311, 'device_holders: its pid');
eq(holders[0]?.cmd, 'uqmi -d /dev/cdc-wdm0 --sync', 'device_holders: its cmdline, NULs to spaces');

eq(length(mc.device_holders('/dev/ttyUSB2', fake_sys)), 1, 'device_holders: another node finds its own holder');
eq(length(mc.device_holders('/dev/cdc-wdm9', fake_sys)), 0, 'device_holders: a node nobody holds finds nobody');
eq(length(mc.device_holders(null, fake_sys)), 0, 'device_holders: no path, no scan');

// the real /proc, run against this very test process: the interpreter holds
// its own fds, and the node it holds is not a cdc-wdm path — the scan must
// come back empty rather than crash, and must not report the test itself
eq(length(mc.device_holders('/proc/self/exe')), 0, 'device_holders: live /proc scan of a node the process itself does not hold');

done('test_modem_common');
