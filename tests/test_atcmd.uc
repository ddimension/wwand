// wwand tests — AT engine and AT port discovery.

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as uloop from 'uloop';
import * as fakefx from './lib/fakefx.uc';
import * as atcmd from 'wwand/atcmd.uc';

uloop.init();

const silent = (level, msg) => null;

// --- fake transport ----------------------------------------------------------

function fake_transport()
{
	let self = {
		written: [],
		data_cb: null,
		drained: 0,
		closed: false,
	};

	self.write = (data) => { push(self.written, data); return length(data); };
	self.on_data = (cb) => { self.data_cb = cb; };
	self.drain = () => self.drained++;
	self.close = () => { self.closed = true; };
	self.reply = (text) => self.data_cb(text);

	return self;
}

// --- engine: success with echo -----------------------------------------------

let tr = fake_transport();
let at = atcmd.create(tr, { log: silent });

let got = null;

at.send('ATI', (err, res) => { got = { err: err, res: res }; });

eq(tr.written, [ "ATI\r" ], 'engine: command written with CR');

tr.reply("ATI\r\nQuectel\r\nRG502Q-EA\r\nRevision: R11\r\n\r\nOK\r\n");

eq(got.err, null, 'engine: success');
eq(got.res.lines, [ 'Quectel', 'RG502Q-EA', 'Revision: R11' ], 'engine: echo and blanks filtered');

// --- engine: a STALE echo must not pose as the next command's answer ---------
//
// The buffer is deliberately shared across commands (it belongs to the byte
// stream), so an echo left behind by an earlier exchange is still there when the
// next command reads. Comparing only against the CURRENT command let it through
// as a reply line.
//
// Field evidence, FM350-GL after a re-enumeration (ddimension/wwand#32):
//
//   ncm modem AT+CGMI (AT), imei AT+CGMR\rAT+CGSN, imsi 353165094409590
//
// Manufacturer = the echo of a bare `AT` probe, model = the echo of AT+CGMI,
// IMEI = two echoes glued into one line (the modem terminates an echo with CR
// alone while the line loop splits on LF), and the real IMEI shifted into the
// IMSI. Every field off by one, and the vendor recipe fell to `generic`.
{
	let t = fake_transport();
	let e = atcmd.create(t, { log: silent });
	let cgmi = null, cgsn = null;

	// the port probe completes normally
	e.send('AT', () => null);
	t.reply("AT\r\n\r\nOK\r\n");

	// ...and then its echo turns up AGAIN, glued ahead of the next echo by a
	// bare CR, which is exactly how the field capture reads
	e.send('AT+CGMI', (err, res) => { cgmi = res?.lines; });
	t.reply("AT\rAT+CGMI\r\nFibocom Wireless Inc.\r\n\r\nOK\r\n");

	eq(cgmi, [ 'Fibocom Wireless Inc.' ],
		'engine: a stale echo glued ahead of the current one is not the answer');

	// the same one command further on, where the stale echo belongs to a
	// command that is no longer anywhere near the head of the queue
	e.send('AT+CGMR', () => null);
	t.reply("AT+CGMR\r\n81600\r\n\r\nOK\r\n");

	e.send('AT+CGSN', (err, res) => { cgsn = res?.lines; });
	t.reply("AT+CGMR\rAT+CGSN\r\n353165094409590\r\n\r\nOK\r\n");

	eq(cgsn, [ '353165094409590' ],
		'engine: ...and neither is one from several exchanges back');
}

// ...and the recogniser must not eat a real answer that merely looks like one.
// An operator called AT&T is a legitimate bare value, which is why the rule is
// "exactly a command we wrote" and not "starts with AT".
{
	let t = fake_transport();
	let e = atcmd.create(t, { log: silent });
	let cops = null;

	e.send('AT+COPS?', (err, res) => { cops = res?.lines; });
	t.reply("AT+COPS?\r\nAT&T\r\n\r\nOK\r\n");

	eq(cops, [ 'AT&T' ], 'engine: a value that looks like a command is kept');
}

// An echo glued to a REAL answer must lose the echo, not take the answer with
// it — and not hand the caller both as one value either, which is what a
// whole-line decision would do.
{
	let t = fake_transport();
	let e = atcmd.create(t, { log: silent });
	let lines = null;

	e.send('AT+CGMI', (err, res) => { lines = res?.lines; });
	t.reply("AT+CGMI\rFibocom Wireless Inc.\r\n\r\nOK\r\n");

	eq(lines, [ 'Fibocom Wireless Inc.' ],
		'engine: an echo glued to an answer is removed, the answer survives');
}

// The memory is deliberately bounded: a command far enough back is no longer
// recognised as its own echo. Stated as a property, so the bound is a decision
// rather than an accident.
{
	let t = fake_transport();
	let e = atcmd.create(t, { log: silent });
	let lines = null;

	e.send('AT+OLD', () => null);
	t.reply("AT+OLD\r\n\r\nOK\r\n");

	for (let i = 0; i < 16; i++) {
		e.send(sprintf('AT+NEW%d', i), () => null);
		t.reply("\r\nOK\r\n");
	}

	e.send('AT+FINAL', (err, res) => { lines = res?.lines; });
	t.reply("AT+OLD\r\n\r\nOK\r\n");

	eq(lines, [ 'AT+OLD' ],
		'engine: an echo older than the memory is no longer recognised');
}

// A URC glued BEHIND a late echo must still reach the handler. Same mechanism
// as above, opposite side: while no command is running, a line is only surfaced
// when it looks unsolicited (+/^/$ …), and an echo in front of it kills that
// test — so the event was discarded. On the NCM path that is a lost +CGEV, and
// a dead bearer then goes unnoticed until the next poll.
{
	let t = fake_transport();
	let seen = [];
	let e = atcmd.create(t, { log: silent, on_urc: (l) => push(seen, l) });

	e.send('AT+CGSN', () => null);
	t.reply("AT+CGSN\r\n353165094409590\r\n\r\nOK\r\n");

	// idle now: the modem pushes an event, with a stale echo glued in front —
	// delivered in pieces, because the byte stream does not respect line
	// boundaries and a fix that only works on whole-line delivery is not one
	t.reply("AT+CG");
	t.reply("SN\r+CGEV: ME ");
	t.reply("PDN ACT 1\r");
	t.reply("\n");

	eq(seen, [ '+CGEV: ME PDN ACT 1' ],
		'engine: a chunked urc behind a late echo still reaches the handler');
}

// --- engine: chunked input ---------------------------------------------------

got = null;
at.send('AT+X', (err, res) => { got = { err: err, res: res }; });
tr.reply("AT+X\r\nva");
tr.reply("lue\r\nO");
tr.reply("K\r\n");

eq(got.err, null, 'engine: chunked ok');
eq(got.res.lines, [ 'value' ], 'engine: chunked line assembled');

// --- engine: errors ----------------------------------------------------------

got = null;
at.send('AT+FAIL', (err, res) => { got = { err: err }; });
tr.reply("\r\nERROR\r\n");
eq(got.err.error, 'ERROR', 'engine: plain error');

got = null;
at.send('AT+CPIN?', (err, res) => { got = { err: err }; });
tr.reply("+CME ERROR: 13\r\n");
eq(got.err, { error: 'cme', code: '13' }, 'engine: cme error with code');

// --- engine: queue serialization ---------------------------------------------

tr = fake_transport();
at = atcmd.create(tr, { log: silent });

let order = [];

at.send('AT+ONE', (err) => push(order, 'one'));
at.send('AT+TWO', (err) => push(order, 'two'));

eq(tr.written, [ "AT+ONE\r" ], 'queue: second command held back');

tr.reply("OK\r\n");
eq(tr.written, [ "AT+ONE\r", "AT+TWO\r" ], 'queue: second sent after first');

tr.reply("OK\r\n");
eq(order, [ 'one', 'two' ], 'queue: callbacks in order');

// --- engine: timeout ---------------------------------------------------------

tr = fake_transport();
at = atcmd.create(tr, { log: silent });

let timed = null;

at.send('AT+SLOW', (err) => { timed = err; }, { timeout: 10 });

uloop.timer(50, () => uloop.end());
uloop.run();

eq(timed.error, 'timeout', 'engine: timeout reported');

// --- engine: run_sequence ----------------------------------------------------

tr = fake_transport();
at = atcmd.create(tr, { log: silent });

let seq_done = false;

at.run_sequence([ 'AT+A', 'AT+B' ], () => { seq_done = true; });
tr.reply("OK\r\n");
tr.reply("ERROR\r\n");   // errors do not abort the sequence

eq(tr.written, [ "AT+A\r", "AT+B\r" ], 'sequence: both commands sent');
ok(seq_done, 'sequence: completion after error');

// --- run_sequence: a setting, written only when it differs --------------------
{
	let step = { check: 'AT+QNVFR="/x"', want: '^\\+QNVFR: *"?00"?$', set: 'AT+QNVFW="/x",00', note: 'x allowed', reset: true };
	let t2 = fake_transport(), a2 = atcmd.create(t2, { log: silent });
	let res = null;

	// already as wanted: read only, nothing written, nothing changed
	a2.run_sequence([ step, 'AT+C' ], (ch) => { res = ch; });
	t2.reply('+QNVFR: 00\r\nOK\r\n');
	t2.reply('OK\r\n');
	eq(t2.written, [ 'AT+QNVFR="/x"\r', 'AT+C\r' ], 'setting: already set — only read, then the next command');
	eq(res, [], 'setting: ...and nothing changed');

	// differs (no such item): written, read back, reported
	t2 = fake_transport(); a2 = atcmd.create(t2, { log: silent }); res = null;
	a2.run_sequence([ step ], (ch) => { res = ch; });
	t2.reply('ERROR\r\n');
	t2.reply('OK\r\n');
	t2.reply('+QNVFR: 00\r\nOK\r\n');
	eq(t2.written, [ 'AT+QNVFR="/x"\r', 'AT+QNVFW="/x",00\r', 'AT+QNVFR="/x"\r' ], 'setting: missing — written, then read back');
	eq(res, [ { note: 'x allowed', set: 'AT+QNVFW="/x",00', reset: true } ], 'setting: ...and reported as changed, with its reset (and what it wrote)');

	// written but it does not stick: not reported (no reset for nothing)
	t2 = fake_transport(); a2 = atcmd.create(t2, { log: silent }); res = null;
	a2.run_sequence([ step ], (ch) => { res = ch; });
	t2.reply('+QNVFR: 01\r\nOK\r\n');
	t2.reply('OK\r\n');
	t2.reply('+QNVFR: 01\r\nOK\r\n');
	eq(res, [], 'setting: a write that does not read back is not a change');

	// refused write: the sequence goes on
	t2 = fake_transport(); a2 = atcmd.create(t2, { log: silent }); res = null;
	a2.run_sequence([ step, 'AT+D' ], (ch) => { res = ch; });
	t2.reply('ERROR\r\n');
	t2.reply('ERROR\r\n');
	t2.reply('OK\r\n');
	eq([ t2.written[2], res ], [ 'AT+D\r', [] ], 'setting: a refused write does not stop the sequence');

	// a check that gets NO answer says nothing about the setting: nothing is
	// written (no flash write, no reset on every start), the sequence goes on
	t2 = fake_transport(); a2 = atcmd.create(t2, { log: silent }); res = null;
	a2.run_sequence([ { ...step, timeout: 10 }, 'AT+E' ], (ch) => { res = ch; });
	uloop.timer(60, () => uloop.end());
	uloop.run();
	t2.reply('OK\r\n');
	eq([ t2.written, res ], [ [ 'AT+QNVFR="/x"\r', 'AT+E\r' ], [] ],
	   'setting: an unanswered check writes nothing and the sequence goes on');
}

// --- model quirks ------------------------------------------------------------

// the modem's automatic MBN selection is its own setting: wwand no longer
// switches it on at start (it replaced a user's MBN at every boot, #96)
eq([ atcmd.model_init_commands('EG06'), atcmd.model_init_commands('RG502Q-EA'), atcmd.model_init_commands('RG500Q-GL') ],
	[ [], [], [] ], 'quirks: no AutoSel sent to EG06/RG502Q/RG500Q (ddimension/wwand#96)');
eq(atcmd.model_init_commands('E392'), [], 'quirks: no init for huawei');
eq(atcmd.model_init_commands(null), [], 'quirks: null model');

// eSIM host-access quirk: verified on the RG650E only
eq(atcmd.esim_quirks('RG650E-EU').lpa_disable_for_host, true, 'esim-quirk: RG650E');
eq(atcmd.esim_quirks('RG502Q-EA').lpa_disable_for_host, null, 'esim-quirk: RG502Q not (untested)');
eq(atcmd.esim_quirks('E392').lpa_disable_for_host, null, 'esim-quirk: none for huawei');
eq(atcmd.esim_quirks(null).lpa_disable_for_host, null, 'esim-quirk: null model');
ok(index(atcmd.modes_fallback_command('E392'), 'AT^SYSCFGEX') == 0, 'quirks: syscfgex fallback');

// --- cell lock commands ------------------------------------------------------

eq(atcmd.cell_lock_commands({ lock_4g: '1300:246' }),
	[ 'AT+QNWLOCK="common/4g",1,1300,246' ], 'lock: single 4g string');
eq(atcmd.cell_lock_commands({ lock_4g: [ '1300:246' ], lock_persist: true }),
	[ 'AT+QNWLOCK="common/4g",1,1300,246', 'AT+QNWLOCK="save_ctrl",1,1' ],
	'lock: 4g + persist');
eq(atcmd.cell_lock_commands({ lock_4g: [ '1300:246', '1444:100' ] }),
	[ 'AT+QNWLOCK="common/4g",2,1300,246,1444,100' ],
	'lock: 4g cell list goes through common/4g with a count (#58: EG12 refuses 4g_ext)');
eq(atcmd.cell_lock_commands({ lock_5g: '242:431070:15:1' }),
	[ 'AT+QNWLOCK="common/5g",242,431070,15,1' ], 'lock: 5g sa');
eq(atcmd.cell_lock_commands({}), [], 'lock: nothing configured');

// SIM hot-plug detection (openwrt-repo#3): a read-first setting step on a
// Quectel, nothing anywhere else and nothing when unset
{
	let q = { manufacturer: 'Quectel' };
	let st = atcmd.sim_detect_commands(q, { sim_detect: 'low' });
	eq([ st[0]?.check, st[0]?.set ], [ 'AT+QSIMDET?', 'AT+QSIMDET=1,0' ], 'simdet: low = on, level 0');
	ok(match('+QSIMDET: 1,0', regexp(st[0].want)) && !match('+QSIMDET: 1,1', regexp(st[0].want)),
		'simdet: the held value is recognised, the other level is not');
	ok(match('+QSIMDET: 0,1', regexp(atcmd.sim_detect_commands(q, { sim_detect: 'off' })[0].want)),
		'simdet: off matches whatever level is stored');
	eq(atcmd.sim_detect_commands(q, {}), [], 'simdet: unset leaves the modem alone');
	eq(atcmd.sim_detect_commands({ manufacturer: 'Fibocom' }, { sim_detect: 'high' }), [],
		'simdet: a vendor known to be another gets nothing sent');
	// MBIM/NCM run the AT init before AT+CGMI identified the modem
	eq(length(atcmd.sim_detect_commands({}, { sim_detect: 'high' })), 1,
		'simdet: a manufacturer not known yet is no reason to skip');
}
// 5G NR mode (#75): the Android NSA/SA split as a vendor AT setting. Both
// dialects number it 0 both / 1 NSA only / 2 SA only
{
	let fox = { model: 'QUALCOMM INCORPORATED', firmware: 'T99W175.F0.1.0.0.9.SC.005' };
	let st = atcmd.nr5g_mode_commands(fox, { nr5g_mode: 'both' });

	eq(atcmd.nr5g_dialect(fox), 'foxconn', 'nr5g: a T99W175 is known by its MBIM firmware string');
	eq([ st[0]?.check, st[0]?.set ], [ 'AT^NR5G_MODE?', 'AT^NR5G_MODE=0' ], 'nr5g: foxconn both = 0');
	ok(match('^NR5G_MODE:0', regexp(st[0].want)) && !match('^NR5G_MODE:1', regexp(st[0].want)),
		'nr5g: foxconn: the held value is recognised (no space after the colon), another is not');
	eq(atcmd.nr5g_mode_commands(fox, { nr5g_mode: 'nsa' })[0].set, 'AT^NR5G_MODE=1', 'nr5g: foxconn nsa = 1');
	eq(atcmd.nr5g_mode_commands(fox, { nr5g_mode: 'sa' })[0].set, 'AT^NR5G_MODE=2', 'nr5g: foxconn sa = 2');

	let q = { manufacturer: 'Quectel', model: 'RG502Q-EA' };
	st = atcmd.nr5g_mode_commands(q, { nr5g_mode: 'nsa' });
	eq([ st[0]?.check, st[0]?.set ], [ 'AT+QNWPREFCFG="nr5g_disable_mode"', 'AT+QNWPREFCFG="nr5g_disable_mode",1' ],
		'nr5g: quectel nsa = disable SA (1)');
	ok(match('+QNWPREFCFG: "nr5g_disable_mode",1', regexp(st[0].want)) &&
	   !match('+QNWPREFCFG: "nr5g_disable_mode",12', regexp(st[0].want)),
		'nr5g: quectel: the held value is recognised, a longer number is not');
	eq(atcmd.nr5g_mode_commands(q, { nr5g_mode: 'sa' })[0].set, 'AT+QNWPREFCFG="nr5g_disable_mode",2',
		'nr5g: quectel sa = disable NSA (2)');
	// an MBIM RM502Q: no manufacturer yet, only the firmware string
	eq(atcmd.nr5g_dialect({ firmware: 'RM502QAEAAR13A04M4G' }), 'quectel', 'nr5g: a Quectel known by its firmware string');
	// the command is documented for the RG50xQ/RM5xxQ only: another Quectel
	// would get a persistent write on a bare ERROR
	eq(atcmd.nr5g_mode_commands({ manufacturer: 'Quectel', model: 'RG650E-EU' }, { nr5g_mode: 'sa' }), [],
		'nr5g: a Quectel outside the documented families gets nothing sent');
	eq(atcmd.nr5g_dialect({ manufacturer: 'Foxconn', model: 'T77W968' }), null,
		'nr5g: another Foxconn module is not taken for a T99W175');

	eq(atcmd.nr5g_mode_commands(q, {}), [], 'nr5g: unset leaves the modem alone');
	eq(atcmd.nr5g_mode_commands({ manufacturer: 'Fibocom', model: 'FM350-GL' }, { nr5g_mode: 'sa' }), [],
		'nr5g: a modem of neither dialect gets nothing sent');
	eq(atcmd.nr5g_mode_commands({}, { nr5g_mode: 'sa' }), [], 'nr5g: an unidentified modem is not guessed at');
}
eq(atcmd.cell_lock_commands({ lock_4g: 'garbage' }), [], 'lock: malformed ignored');
eq(atcmd.cell_lock_commands({ lock_persist: true }), [], 'lock: persist alone is no-op');

// --- AT+QCAINFO parsing ------------------------------------------------------

eq(atcmd.parse_qcainfo([ '+QCAINFO: "PCC",6300,50,"LTE BAND 20",1,409,-94,-10,-65,4' ]),
	[ { rat: 'lte', role: 'PCC', earfcn: 6300, rb: 50, bandwidth_mhz: 10, band: '20', pci: 409 } ],
	'qcainfo: PCC single carrier, 50 RB -> 10 MHz');

eq(atcmd.parse_qcainfo([
	'+QCAINFO: "PCC",1300,100,"LTE BAND 3",1,246,-90,-9,-60,10',
	'+QCAINFO: "SCC",6300,50,"LTE BAND 20","DECONFIGURED",0',
	'+QCAINFO: "SCC",1450,75,"LTE BAND 3","ACTIVE",111,-95,-11,-70,6',
]), [
	{ rat: 'lte', role: 'PCC', earfcn: 1300, rb: 100, bandwidth_mhz: 20, band: '3', pci: 246 },
	{ rat: 'lte', role: 'SCC', earfcn: 6300, rb: 50, bandwidth_mhz: 10, band: '20', state: 0, pci: 0 },
	{ rat: 'lte', role: 'SCC', earfcn: 1450, rb: 75, bandwidth_mhz: 15, band: '3', state: 2, pci: 111 },
], 'qcainfo: PCC + two SCC, RB->MHz across widths');

// THE SECONDARY-CELL STATE, which this fixture carried all along and the parser
// threw away. A listed carrier is not a carrying one: "DECONFIGURED" counted as
// aggregation, so a link on one carrier reported two and 10 MHz of bandwidth it
// was not using. Mapped onto the QMI QmiNasScellState numbers (0 deconfigured,
// 1 deactivated, 2 activated) so both producers speak one vocabulary.
let sccs = atcmd.parse_qcainfo([
	'+QCAINFO: "SCC",100,50,"LTE BAND 1","DECONFIGURED",1',
	'+QCAINFO: "SCC",200,50,"LTE BAND 1","DEACTIVATED",2',
	'+QCAINFO: "SCC",300,50,"LTE BAND 1","ACTIVATED",3',
	'+QCAINFO: "SCC",400,50,"LTE BAND 1","ACTIVE",4',
	'+QCAINFO: "SCC",500,50,"LTE BAND 1",2,5',
	'+QCAINFO: "SCC",600,50,"LTE BAND 1","WHAT",6',
]);
eq(map(sccs, (e) => e.state), [ 0, 1, 2, 2, 2, null ],
	'qcainfo: SCC states mapped onto the QMI numbers, unknown stays null');

// a PCC carries no cell state — the same field is an uplink flag there, and on
// an NR row the sub-carrier spacing. Neither is a state and neither is stored.
let pcc = atcmd.parse_qcainfo([
	'+QCAINFO: "PCC",6300,50,"LTE BAND 20",1,409',
	'+QCAINFO: "PCC",632628,100,"NR5G BAND n78",1,321',
]);
eq([ pcc[0].state, pcc[1].state ], [ null, null ],
	'qcainfo: the field after the band is only a state on an SCC');

eq(atcmd.parse_qcainfo([ 'OK', '' ]), [], 'qcainfo: no carrier lines');

// EN-DC: the 5G rows used to fail the band match ("n78" is not `[0-9]+`) and
// vanish, so a modem aggregating five carriers reported the LTE ones only.
eq(atcmd.parse_qcainfo([
	'+QCAINFO: "PCC",1300,100,"LTE BAND 3",1,246,-90,-9,-60,10',
	'+QCAINFO: "SCC",6300,50,"LTE BAND 20","ACTIVE",111,-95,-11,-70,6',
	'+QCAINFO: "PCC",632628,100,"NR5G BAND n78",1,321',
	'+QCAINFO: "SCC",504990,90,"NR5G BAND n1",1,77',
]), [
	{ rat: 'lte', role: 'PCC', earfcn: 1300,   rb: 100, bandwidth_mhz: 20, band: '3',   pci: 246 },
	{ rat: 'lte', role: 'SCC', earfcn: 6300,   rb: 50,  bandwidth_mhz: 10, band: '20', state: 2, pci: 111 },
	{ rat: 'nr',  role: 'PCC', earfcn: 632628, rb: 100, bandwidth_mhz: null, band: 'n78', pci: 321 },
	{ rat: 'nr',  role: 'SCC', earfcn: 504990, rb: 90,  bandwidth_mhz: null, band: 'n1',  pci: 77 },
], 'qcainfo: EN-DC keeps both legs, tagged, and n78 stays n78');

// An NR SCC carries its SUB-CARRIER SPACING where an LTE SCC carries the cell
// state. Read as a state, "SCS 1" becomes "deactivated" and a real 5G carrier
// drops out of the count.
let nrscc = atcmd.parse_qcainfo([ '+QCAINFO: "SCC",504990,90,"NR5G BAND n1",1,77' ]);
eq(nrscc[0].state, null, 'qcainfo: an NR SCC has no cell state, only a spacing');

// The NR width is NOT run through the LTE resource-block table. 100 there is
// 100 RB = 20 MHz on an LTE row and something else entirely on an NR one; the
// wrong answer would be indistinguishable from a right one.
let endc = atcmd.parse_qcainfo([ '+QCAINFO: "PCC",632628,100,"NR5G BAND n78",1,321' ]);
eq(endc[0].bandwidth_mhz, null, 'qcainfo: an NR width is left unconverted, not guessed');
eq(endc[0].rb, 100, 'qcainfo: ...while the raw field is still carried');

// band 20 and band n20 are different bands — folding both to the integer 20
// would make them indistinguishable to everything downstream
let b20 = atcmd.parse_qcainfo([
	'+QCAINFO: "PCC",6300,50,"LTE BAND 20",1,409',
	'+QCAINFO: "SCC",158200,50,"NR5G BAND n20",1,42',
]);
eq([ b20[0].band, b20[1].band ], [ '20', 'n20' ], 'qcainfo: 20 and n20 stay apart');

// --- AT+QNWLOCK read-back parsing --------------------------------------------

let lk4 = atcmd.parse_qnwlock([ '+QNWLOCK: "common/4g",1,1300,246' ]);
eq(lk4.scope, 'common/4g', 'qnwlock: scope parsed');
eq(lk4.enabled, true, 'qnwlock: enabled flag');
eq(lk4.values, [ 1300, 246 ], 'qnwlock: earfcn/pci values');
eq(atcmd.parse_qnwlock([ '+QNWLOCK: "common/5g",0' ]).enabled, false, 'qnwlock: disabled');
let lk4n = atcmd.parse_qnwlock([ '+QNWLOCK: "common/4g",3,1725,59,75,59,6200,102' ]);
eq([ lk4n.enabled, lk4n.values ], [ true, [ 1725, 59, 75, 59, 6200, 102 ] ],
	'qnwlock: a cell list reads as locked, values are the pairs');
eq(atcmd.parse_qnwlock([ 'OK' ]), null, 'qnwlock: no lock line -> null');
// a locked 5G read has no enable field (RG502Q-EA, 2026-11-17): PCI first
let lk5 = atcmd.parse_qnwlock([ '+QNWLOCK: "common/5g",100,636666,30,78' ]);
eq([ lk5.enabled, lk5.values ], [ true, [ 100, 636666, 30, 78 ] ], 'qnwlock: locked 5G read keeps the PCI');
lk5 = atcmd.parse_qnwlock([ '+QNWLOCK: "common/5g",0,636666,30,78' ]);
eq([ lk5.enabled, lk5.values ], [ true, [ 0, 636666, 30, 78 ] ], 'qnwlock: PCI 0 is a lock, not "off"');
lk5 = atcmd.parse_qnwlock([ '+QNWLOCK: "common/5g",1,100,636666,30,78' ]);
eq([ lk5.enabled, lk5.values ], [ true, [ 100, 636666, 30, 78 ] ], 'qnwlock: the documented <enable> form');

// --- AT+QENG servingcell parsing (LTE + NR5G-NSA) ----------------------------
// real lines from an RG502Q on LTE B3 + NR5G-NSA n1
let sc = atcmd.parse_qeng_servingcell([
	'+QENG: "servingcell","NOCONN"',
	'+QENG: "LTE","FDD",262,01,1C36403,246,1300,3,5,5,BFF,-93,-11,-61,21,15,100,-',
	'+QENG: "NR5G-NSA",262,01,242,-102,19,-11,431070,1,3,0',
]);
eq(sc.state, 'NOCONN', 'qeng: serving state');
eq(sc.lte, { mcc: 262, mnc: '01', cid: 29582339, tac: 3071, band: 3, earfcn: 1300,
	pci: 246, bandwidth_mhz: 20, rsrp: -93, rsrq: -11, rssi: -61, sinr: 21 },
	'qeng: LTE serving cell (dlbw idx 5 -> 20 MHz, mcc/mnc/cid/tac decoded)');
// THE NR BANDWIDTH INDEX IS NOT THE LTE ONE. This asserted 10 MHz for index 3
// because the NR branches ran the value through BW_IDX_MHZ — where index 0 is
// 1.4 MHz (a bandwidth NR does not have), index 3 is 10 rather than 20, and
// everything from 6 up (40-400 MHz, the usual 5G values) is null. The numbers
// looked plausible and were wrong. Both tables per the Quectel RG50xQ &
// RM5xxQ AT Commands Manual V1.2, pp. 104-105. Found by a full review,
// 2026-09-19.
eq(sc.nr, { mode: 'NSA', mcc: 262, mnc: '01', band: 1, arfcn: 431070, pci: 242,
	bandwidth_mhz: 20, rsrp: -102, sinr: 19, rsrq: -11 },
	'qeng: NR5G-NSA index 3 is 20 MHz, not the LTE table\'s 10');

// the LTE row in the SAME response uses the OTHER table: its index 5 is also
// 20 MHz, so the two agree here by coincidence and diverge everywhere else
eq(sc.lte.bandwidth_mhz, 20, 'qeng: the LTE bandwidth is unaffected');

// the range the LTE table cannot express at all: NR index 12 is 100 MHz
// (BW_IDX_MHZ stops at 5 and would have yielded null)
let sc_wide = atcmd.parse_qeng_servingcell([
	'+QENG: "servingcell","NOCONN"',
	'+QENG: "NR5G-NSA",262,01,242,-102,19,-11,431070,78,12,1',
]);
eq(sc_wide.nr?.bandwidth_mhz, 100, 'qeng: NR index 12 is 100 MHz');

eq(atcmd.parse_qeng_servingcell([ '+QENG: "servingcell","NOCONN"' ]),
	{ state: 'NOCONN', lte: null, nr: null }, 'qeng: state only, no cells');

// newer Quectel single-line format (real RG650E line, RRC-idle): the whole LTE
// serving cell rides the servingcell line — band/earfcn must survive NOCONN
let sc1 = atcmd.parse_qeng_servingcell([
	'+QENG: "servingcell","NOCONN","LTE","FDD",262,01,C7EC02,334,6300,20,3,3,B08B,-96,-12,-66,9,0,-,34',
]);
eq(sc1.state, 'NOCONN', 'qeng single-line: state');
eq(sc1.lte, { mcc: 262, mnc: '01', cid: 13102082, pci: 334, earfcn: 6300, band: 20,
	bandwidth_mhz: 10, tac: 45195, rsrp: -96, rsrq: -12, rssi: -66, sinr: 9 },
	'qeng single-line: RG650E LTE serving cell decoded inline (band 20, EARFCN 6300)');

// --- AT+QENG="neighbourcell" parsing (intra + inter) -------------------------
// metrics come out in QMI 0.1 dB units (×10). Quectel order after earfcn,pcid is
// rsrq,rsrp,rssi,sinr,srxlev.
let nb = atcmd.parse_qeng_neighbourcell([
	'+QENG: "neighbourcell intra","LTE",1300,155,-13,-99,-70,8,-4,7,0,0,0',
	'+QENG: "neighbourcell inter","LTE",100,88,-15,-105,-75,4,-8,5,0,0',
	'+QENG: "neighbourcell inter","LTE",100,91,-16,-108,-78,2,-10,5,0,0',
]);
eq(length(nb.intra), 1, 'qeng nc: one intra neighbour');
eq(nb.intra[0], { earfcn: 1300, pci: 155, rsrq: -130, rsrp: -990, rssi: -700, srxlev: -40 },
	'qeng nc: intra neighbour (metrics ×10 into 0.1 dB units)');
eq(length(nb.inter), 2, 'qeng nc: two inter neighbours');
eq(nb.inter[1], { earfcn: 100, pci: 91, rsrq: -160, rsrp: -1080, rssi: -780, srxlev: -100 },
	'qeng nc: inter neighbour parsed');
eq(atcmd.parse_qeng_neighbourcell([ 'OK' ]), { intra: [], inter: [], nr: [], layers: { serving: null, freqs: [] } },
	'qeng nc: none -> empty');

// the reselection parameters (SIB3/SIB5) ride on the same lines; an inter-
// frequency layer the modem does not measure still names its priority and
// thresholds with a '-' PCI (RG502Q-EA on a shared B20 cell, 2026-11-21)
let lay = atcmd.parse_qeng_neighbourcell([
	'+QENG: "neighbourcell intra","LTE",6300,334,-9,-62,-35,-,65,3,62,4,58',
	'+QENG: "neighbourcell intra","LTE",6300,409,-10,-62,-43,-,0,3,62,4,58',
	'+QENG: "neighbourcell inter","LTE",6400,-,-,-,-,-,65,3,10,12',
	'+QENG: "neighbourcell inter","LTE",1801,-,-,-,-,-,0,0,12,12',
	'+QENG: "neighbourcell inter","LTE",2850,57,-11,-98,-70,-,8,0,12,12',
	'OK',
]);
eq(lay.layers.serving, { earfcn: 6300, resel_priority: 3, s_non_intra_search: 62,
	thresh_serving_low: 4, s_intra_search: 58 }, 'qeng nc layers: the serving layer\'s parameters');
eq(map(lay.layers.freqs, (f) => [ f.earfcn, f.resel_priority, f.thresh_x_low, f.thresh_x_high, length(f.cells) ]),
	[ [ 6400, 3, 10, 12, 0 ], [ 1801, 0, 12, 12, 0 ], [ 2850, 0, 12, 12, 1 ] ],
	'qeng nc layers: every inter-frequency layer, measured or not');
eq(lay.layers.freqs[2].cells[0], { pci: 57, rsrq: -110, rsrp: -980, rssi: -700, srxlev: 80 },
	'qeng nc layers: a measured inter cell keeps its values (0.1 dB)');
eq(length(lay.inter), 1, 'qeng nc layers: inter[] still lists only measured cells');

// AT+QSCAN=1,1 as the RG502Q-EA printed it (2026-11-21)
let qs = atcmd.parse_qscan([
	'+QSCAN: "LTE",262,02,6300,409,-62,-8,66,26,C7EC01,B08B,50,20',
	'+QSCAN: "LTE",262,01,1300,342,-95,-8,33,121,1C36403,BFF,100,3',
	'+QSCAN: "LTE",262,03,250,202,-128,-19,-,109,AA4034,3A73,50,1',
	'+QSCAN: "NR5G",262,01,636666,100,-90,-11,10,30,ABC,BFF,78',
	'OK',
]);
eq(length(qs), 3, 'qscan: three LTE cells, the NR5G line skipped');
eq(qs[1], { plmn: '262/01', earfcn: 1300, pci: 342, rsrp: -95, rsrq: -8,
	cell_id: 0x1C36403, tac: 0xBFF, band: 3 }, 'qscan: every field of a cell');
eq(qs[0].plmn, '262/02', 'qscan: a two-digit MNC keeps its leading zero');
eq(atcmd.parse_qscan([ 'ERROR' ]), [], 'qscan: no line, no cells');

// AT$QCRSRP? as the Qualcomm modems answered it (2026-11-21)
eq(atcmd.parse_qcrsrp([ '$QCRSRP: 342,1300,"-099.90",483,10020,"-094.00",116,3749,"-087.80"', 'OK' ]),
	[ { earfcn: 1300, pci: 342, rsrp: -100 }, { earfcn: 10020, pci: 483, rsrp: -94 }, { earfcn: 3749, pci: 116, rsrp: -88 } ],
	'qcrsrp: cells on several layers (RG650E-EU), RSRP rounded');
eq(atcmd.parse_qcrsrp([ '$QCRSRP: 409,6300,"-063.50"', '334,6300,"-066.10"', 'OK' ]),
	[ { earfcn: 6300, pci: 409, rsrp: -64 }, { earfcn: 6300, pci: 334, rsrp: -66 } ],
	'qcrsrp: the list continued on a second line (BM806U-E1)');
eq(atcmd.parse_qcrsrp([ '$QCRSRP: 000,9460,"-109.40"' ]), [ { earfcn: 9460, pci: 0, rsrp: -109 } ],
	'qcrsrp: PCI 000 is PCI 0 (T99W175)');
eq(atcmd.parse_qcrsrp([ 'ERROR' ]), [], 'qcrsrp: no answer, no cells');
eq(atcmd.parse_qcrsrp([ '$QCRSRP: 409,6300', '334,6300,"-066.10"' ]), [],
	'qcrsrp: a missing field rejects the answer instead of shifting the triples');
eq(atcmd.parse_qcrsrp([ '$QCRSRP: 409,6300,"-063.50"', 'OK', '334,6300,"-066.10"' ]),
	[ { earfcn: 6300, pci: 409, rsrp: -64 } ], 'qcrsrp: a numeric line after another line is not a continuation');
eq(atcmd.parse_qcrsrp([ '$QCRSRP: 409,6300,"-020.00"' ]), [], 'qcrsrp: an RSRP outside -140..-44 is not one');
eq(atcmd.parse_qcrsrp([ '$QCRSRP: ' ]), [], 'qcrsrp: an empty list');

// NR5G neighbour rows (QMI carries none, so QENG is the only source). Two layouts:
// with an ARFCN (large) and without (PCI first) — told apart by magnitude.
let nrn = atcmd.parse_qeng_neighbourcell([
	'+QENG: "neighbourcell","NR5G",633984,123,-95,-11,15',   // arfcn,pci,rsrp,rsrq,sinr
	'+QENG: "neighbourcell","NR5G",300,-88,-9,20',            // pci,rsrp,rsrq,sinr (no arfcn)
]);
eq(length(nrn.nr), 2, 'qeng nc: two NR neighbours');
eq(nrn.nr[0], { arfcn: 633984, pci: 123, rsrp: -950, rsrq: -110, sinr: 15 },
	'qeng nc: NR neighbour with ARFCN (metrics ×10)');
eq(nrn.nr[1], { arfcn: null, pci: 300, rsrp: -880, rsrq: -90, sinr: 20 },
	'qeng nc: NR neighbour without ARFCN (PCI-first layout)');

// --- per-branch AT+QRSRP?/QRSRQ?/QSINR? --------------------------------------
let qp = atcmd.parse_qrsrp([ '+QRSRP: -95,-98,-140,-140,LTE' ]);
eq(qp.mode, 'LTE', 'qrsrp: sysmode LTE');
eq(qp.branches, [ -95, -98, -140, -140 ], 'qrsrp: four Rx branches');
eq(atcmd.branch_best(qp, -200), -95, 'qrsrp: best (strongest) branch');
eq(atcmd.parse_qsinr([ '+QSINR: 24,22,16,18,NR5G' ]).mode, 'NR5G', 'qsinr: NR5G sysmode');
eq(atcmd.branch_best(atcmd.parse_qsinr([ '+QSINR: 24,22,16,18,NR5G' ]), -200), 24,
	'qsinr: best branch = 24');

// --- AT+CEER reject-cause extraction -----------------------------------------
eq(atcmd.parse_ceer([ '+CEER: EMM cause 33, requested service option not subscribed' ]),
	{ text: 'EMM cause 33, requested service option not subscribed', cause: 33 },
	'ceer: numeric cause after "cause"');
eq(atcmd.parse_ceer([ '+CEER: No cause information available' ]).cause, null,
	'ceer: free text -> no cause');

// --- AT+CESQ (3GPP-generic signal) -------------------------------------------
// +CESQ: rxlev,ber,rscp,ecno,rsrq,rsrp -> LTE rsrp=-140+n, rsrq=-19.5+n*0.5
let cq = atcmd.parse_cesq([ '+CESQ: 99,99,255,255,20,60' ]);
eq(cq.lte, { rsrq: -9.5, rsrp: -80 }, 'cesq: LTE rsrp/rsrq decoded');
eq(cq.gsm_rssi, null, 'cesq: GSM n/a (rxlev 99)');
eq(atcmd.parse_cesq([ '+CESQ: 99,99,60,30,255,255' ]).wcdma, { rscp: -60, ecno: -9.0 },
	'cesq: WCDMA rscp/ecno decoded');

// --- Huawei ^HCSQ signal (best-effort conversion) ----------------------------
let hc = atcmd.parse_hcsq([ '^HCSQ: "LTE",30,29,91,22' ]);
eq(hc.mode, 'LTE', 'hcsq: LTE mode');
eq(hc.lte, { rssi: -91, rsrp: -112, sinr: -1.8, rsrq: -8.5 },
	'hcsq: LTE rssi/rsrp/sinr/rsrq converted (v-121, v-141, v/5-20, v/2-19.5)');
// tolerates the report-config prefix seen on some firmwares
eq(atcmd.parse_hcsq([ '^HCSQ: 2,0,"LTE",63,20,68,151' ]).mode, 'LTE',
	'hcsq: numeric report-config prefix tolerated');

// --- Huawei ^MONSC serving cell (best-effort) --------------------------------
let ms = atcmd.parse_monsc([ '^MONSC: LTE,250,02,6350,1A2B3C,131,ABCD,-104,-12,-81' ]);
eq(ms.mcc, 250, 'monsc: mcc');
eq(ms.earfcn, 6350, 'monsc: earfcn');
eq(ms.pci, 131, 'monsc: pci');
eq(ms.cid, 1715004, 'monsc: cell id from hex');
eq(ms.tac, 43981, 'monsc: tac from hex');
eq(ms.rsrp, -1040, 'monsc: rsrp ×10 into 0.1 dB');
eq(ms.rsrp_dbm, -104, 'monsc: rsrp_dbm kept for self.signal');

// --- MeiG AT+MENG serving + neighbour ----------------------------------------
// 16-field manual form (no SINR): last metric is srxlev
let mg = atcmd.parse_meng_servingcell([
	'+MENG: "servingcell",1,"LTE",1,262,03,1A2B3C4,88,1300,3,5,5,BFF,-95,-10,-65,12',
]);
eq(mg.pci, 88, 'meng: serving pci');
eq(mg.earfcn, 1300, 'meng: serving earfcn');
eq(mg.rsrp_dbm, -95, 'meng: serving rsrp dBm');
eq(mg.rsrp, -950, 'meng: serving rsrp ×10');
eq(mg.sinr, null, 'meng: 16-field form has no SINR');
eq(mg.srxlev, 120, 'meng: 16-field form srxlev');
// real SLM770A-R B.0.3 line (17 fields: SINR present, RSRQ with decimal
// fraction — the integer-only match used to null it out -> "rsrq 0.0" bug)
let mg2 = atcmd.parse_meng_servingcell([
	'+MENG: "servingcell","CONNECT","LTE","FDD",262,01,2fc9902,316,1300,3,5,5,fbe,-108,-10.5,-77,-20,19',
]);
eq(mg2.cid, 0x2fc9902, 'meng hw: cid');
eq(mg2.tac, 0xfbe, 'meng hw: tac');
eq(mg2.rsrp, -1080, 'meng hw: rsrp ×10');
eq(mg2.rsrq, -105, 'meng hw: decimal rsrq ×10');
eq(mg2.rsrq_db, -10.5, 'meng hw: rsrq_db plain');
eq(mg2.sinr, -200, 'meng hw: sinr ×10 (manual format line omits it)');
eq(mg2.sinr_db, -20, 'meng hw: sinr_db plain');
eq(mg2.srxlev, 190, 'meng hw: srxlev ×10');
let mgn = atcmd.parse_meng_neighbourcell([
	'+MENG: "neighbourcell intra","LTE",1300,155,-99,-13,-,-,-5',
	'+MENG: "neighbourcell intra","LTE",1300,341,-119,-17.5,-,-,0,0,0,4,0',
	'+MENG: "neighbourcell inter","LTE",6400,36,-93,-9.0,-,-,0,0,0,0',
]);
eq(mgn.intra[0], { earfcn: 1300, pci: 155, rsrp: -990, rsrq: -130, srxlev: -50 },
	'meng nc: intra neighbour (RSRP,RSRQ order, metrics ×10)');
eq(mgn.intra[1], { earfcn: 1300, pci: 341, rsrp: -1190, rsrq: -175, srxlev: 0 },
	'meng nc: decimal rsrq survives (real HW line)');
eq(mgn.inter[0].rsrq, -90, 'meng nc: inter decimal rsrq');

// --- MeiG AT^CELLLOCK? read-back ---------------------------------------------
let cl = atcmd.parse_celllock([
	'^CELLLOCK: 1,"LTE",1,1300,316',
	'^CELLLOCK: 0',
]);
eq(cl[0], { enabled: true, rat: 'LTE', lock_type: 1, arfcn: 1300, pci: 316 },
	'celllock: enabled LTE freq+cell lock');
eq(cl[1].enabled, false, 'celllock: disabled entry');
eq(atcmd.parse_celllock([ 'OK' ]), null, 'celllock: no lines -> null');

// --- AT+COPS? read form (network-selection idempotency guard) ----------------
eq(atcmd.parse_cops_read([ '+COPS: 0,2,"26201"' ]),
	{ mode: 0, format: 2, oper: '26201', plmn: '26201', act: null, rat: null },
	'cops read: numeric auto');
eq(atcmd.parse_cops_read([ '+COPS: 1,0,"Testnet"' ]),
	{ mode: 1, format: 0, oper: 'Testnet', plmn: null, act: null, rat: null },
	'cops read: long-format oper has no plmn digits');
eq(atcmd.parse_cops_read([ '+COPS: 0' ]),
	{ mode: 0, format: null, oper: null, plmn: null, act: null, rat: null },
	'cops read: bare mode');
// with the active access technology tail (<AcT>) — NB-IoT surfaces here
eq(atcmd.parse_cops_read([ '+COPS: 0,2,"26201",9' ]),
	{ mode: 0, format: 2, oper: '26201', plmn: '26201', act: 9, rat: 'NB-IoT' },
	'cops read: AcT 9 -> NB-IoT');
eq(atcmd.parse_cops_read([ '+COPS: 0,2,"26201",7' ]),
	{ mode: 0, format: 2, oper: '26201', plmn: '26201', act: 7, rat: 'LTE' },
	'cops read: AcT 7 -> LTE');
eq(atcmd.parse_cops_read([ 'OK' ]), null, 'cops read: no line -> null');

// --- AT+COPS=? scan parsing --------------------------------------------------

// a real-shaped +COPS=? test response: current + available + forbidden operators
// then the supported <mode>/<AcT> value-range groups (which must be skipped)
eq(atcmd.parse_cops_scan([
	'+COPS: (2,"Telekom.de","TDG","26201",7),(1,"Vodafone.de","Voda","26202",7),' +
	'(3,"o2 - de","o2","26203",2),,(0,1,2,3,4),(0,1,2)',
]), [
	{ mcc: 262, mnc: 1, mnc_digits: 2,   plmn: '262/01', name: 'Telekom.de',  status: 'current',   rats: [ 'LTE' ] },
	{ mcc: 262, mnc: 2, mnc_digits: 2,   plmn: '262/02', name: 'Vodafone.de', status: 'available',  rats: [ 'LTE' ] },
	{ mcc: 262, mnc: 3, mnc_digits: 2,   plmn: '262/03', name: 'o2 - de',     status: 'forbidden',  rats: [ 'UMTS' ] },
], 'cops: current/available/forbidden + AcT->RAT parsed, value-range groups skipped');

// A LEADING-ZERO MNC SURVIVES THE SCAN. 310030 and 31030 name different
// operators and both become the integer 30; the quoted PLMN id is the only
// thing that says which, and reformatting it with a fixed %02d threw that
// away, so an entry picked from this list could not be selected again as what
// it was. Found by a full review, 2026-09-19.
eq(atcmd.parse_cops_scan([ '+COPS: (2,"AT&T MVNO","MVNO","310030",7)' ]), [
	{ mcc: 310, mnc: 30, mnc_digits: 3, plmn: '310/030', name: 'AT&T MVNO',
	  status: 'current', rats: [ 'LTE' ] },
], 'cops: 310/030 keeps its leading zero, and says it has three digits');

// the 2-digit neighbour it would otherwise be confused with
eq(atcmd.parse_cops_scan([ '+COPS: (2,"Other","Oth","31030",7)' ]), [
	{ mcc: 310, mnc: 30, mnc_digits: 2, plmn: '310/30', name: 'Other',
	  status: 'current', rats: [ 'LTE' ] },
], 'cops: ...and 310/30 stays two digits');

// 3-digit MNC and an operator with empty names
eq(atcmd.parse_cops_scan([ '+COPS: (1,,,"310260",7),(2,"AT&T","ATT","310410",7)' ]), [
	{ mcc: 310, mnc: 260, mnc_digits: 3, plmn: '310/260', name: '', status: 'available', rats: [ 'LTE' ] },
	{ mcc: 310, mnc: 410, mnc_digits: 3, plmn: '310/410', name: 'AT&T', status: 'current', rats: [ 'LTE' ] },
], 'cops: 3-digit mnc + nameless operator');

// AcT omitted (4-field group) -> no rat; and AcT for 2G/5G-SA
eq(atcmd.parse_cops_scan([ '+COPS: (2,"A","A","26201"),(1,"B","B","26202",0),(1,"C","C","26203",11)' ]), [
	{ mcc: 262, mnc: 1, mnc_digits: 2, plmn: '262/01', name: 'A', status: 'current',   rats: [] },
	{ mcc: 262, mnc: 2, mnc_digits: 2, plmn: '262/02', name: 'B', status: 'available', rats: [ 'GSM' ] },
	{ mcc: 262, mnc: 3, mnc_digits: 2, plmn: '262/03', name: 'C', status: 'available', rats: [ '5G-SA' ] },
], 'cops: AcT mapping (none/GSM/5G-SA)');

// A FIBOCOM FM350-GL (MediaTek T700, 2026-12-01) splits the answer over three
// lines and puts the TAC before the AcT; the same PLMN once per RAT merges.
// This is the modem's literal answer — parsed line by line it gave nothing.
eq(atcmd.parse_cops_scan([
	'+COPS:',
	'(2,"vodafone.de","","26202","B08B",7),(1,"26201","26201","26201","B08B",7),(1,"26201","26201","26201","007B72",11),',
	',(0-3),(0-2)',
]), [
	{ mcc: 262, mnc: 2, mnc_digits: 2, plmn: '262/02', name: 'vodafone.de', status: 'current',   rats: [ 'LTE' ] },
	{ mcc: 262, mnc: 1, mnc_digits: 2, plmn: '262/01', name: '26201',       status: 'available', rats: [ 'LTE', '5G-SA' ] },
], 'cops: a split answer with the TAC field, one entry per PLMN with both RATs');

// IoT AcT values now surface distinctly instead of being folded into GSM/LTE
eq(atcmd.parse_cops_scan([ '+COPS: (1,"IoTnet","IoT","26201",8),(1,"NBnet","NB","26202",9)' ]), [
	{ mcc: 262, mnc: 1, mnc_digits: 2, plmn: '262/01', name: 'IoTnet', status: 'available', rats: [ 'EC-GSM-IoT' ] },
	{ mcc: 262, mnc: 2, mnc_digits: 2, plmn: '262/02', name: 'NBnet',  status: 'available', rats: [ 'NB-IoT' ] },
], 'cops: AcT 8/9 -> EC-GSM-IoT / NB-IoT');

eq(atcmd.parse_cops_scan([ 'OK' ]), [], 'cops: no operator line');

// --- AT+QNWINFO (active access technology; primary IoT path) -----------------
eq(atcmd.parse_qnwinfo([ '+QNWINFO: "FDD LTE","46000","LTE BAND 3",1650' ]),
	{ act: 'FDD LTE', rat: 'lte', mode: null, label: 'LTE', oper: '46000', band: 'LTE BAND 3', channel: 1650 },
	'qnwinfo: FDD LTE');
eq(atcmd.parse_qnwinfo([ '+QNWINFO: "NB-IoT","26201","LTE BAND 8",3688' ]),
	{ act: 'NB-IoT', rat: 'nb-iot', mode: null, label: 'NB-IoT', oper: '26201', band: 'LTE BAND 8', channel: 3688 },
	'qnwinfo: NB-IoT');
eq(atcmd.parse_qnwinfo([ '+QNWINFO: "eMTC","26201","LTE BAND 20",6300' ]),
	{ act: 'eMTC', rat: 'lte-m', mode: null, label: 'LTE-M', oper: '26201', band: 'LTE BAND 20', channel: 6300 },
	'qnwinfo: eMTC -> LTE-M');
eq(atcmd.parse_qnwinfo([ '+QNWINFO: "NR5G-SA","26201","NR N78",636666' ]),
	{ act: 'NR5G-SA', rat: 'nr5g', mode: 'sa', label: '5G-SA', oper: '26201', band: 'NR N78', channel: 636666 },
	'qnwinfo: NR5G-SA');
eq(atcmd.parse_qnwinfo([ '+QNWINFO: No Service' ]), null, 'qnwinfo: No Service -> null');
eq(atcmd.parse_qnwinfo([ 'OK' ]), null, 'qnwinfo: no line -> null');
eq(atcmd.parse_qnwinfo([ '+QNWINFO: "GARBAGE","x","y",0' ]), null, 'qnwinfo: unknown act -> null');

// --- AT+QCFG="iotopmode" (IoT search-mode capability) ------------------------
eq(atcmd.parse_qcfg_iotopmode([ '+QCFG: "iotopmode",0' ]), [ 'lte-m' ], 'iotopmode 0 -> lte-m');
eq(atcmd.parse_qcfg_iotopmode([ '+QCFG: "iotopmode",1' ]), [ 'nb-iot' ], 'iotopmode 1 -> nb-iot');
eq(atcmd.parse_qcfg_iotopmode([ '+QCFG: "iotopmode",2' ]), [ 'lte-m', 'nb-iot' ], 'iotopmode 2 -> both');
eq(atcmd.parse_qcfg_iotopmode([ 'OK' ]), null, 'iotopmode: no line -> null');

// --- AT+CRSM (restricted SIM access; FPLMN read/write) -----------------------
eq(atcmd.parse_crsm([ '+CRSM: 144,0,"212F810FFFFFFFFFFFFFFFFF"' ]),
	{ sw1: 144, sw2: 0, data: '212F810FFFFFFFFFFFFFFFFF', ok: true },
	'crsm: read success with data');
eq(atcmd.parse_crsm([ '+CRSM: 144,0' ]),
	{ sw1: 144, sw2: 0, data: null, ok: true }, 'crsm: update success, no data');
eq(atcmd.parse_crsm([ '+CRSM: 98,8' ]),
	{ sw1: 98, sw2: 8, data: null, ok: false }, 'crsm: security-status failure (0x98)');
eq(atcmd.parse_crsm([ '+CRSM: 145,20,"deadBEEF"' ]),
	{ sw1: 145, sw2: 20, data: 'DEADBEEF', ok: true }, 'crsm: 0x91 proactive-cmd ok, hex upper-cased');
eq(atcmd.parse_crsm([ 'OK' ]), null, 'crsm: no line -> null');

// --- parse_cpol (preferred PLMN list read) -----------------------------------
let cpol = atcmd.parse_cpol([
	'+CPOL: 1,2,"26201",1,0,1,1,0',   // GSM + UTRAN + E-UTRAN, no NG-RAN
	'+CPOL: 2,2,"310260",0,0,0,1,1',  // E-UTRAN + NG-RAN, 3-digit mnc
	'+CPOL: 3,0,"Telekom.de"',        // alpha format (no numeric plmn)
	'OK',
]);
eq(length(cpol), 3, 'cpol: three records');
eq(cpol[0], { index: 1, format: 2, oper: '26201', mcc: '262', mnc: '01',
	gsm: true, utran: true, eutran: true, ngran: false }, 'cpol: numeric record + AcT flags');
eq(cpol[1].mnc, '260', 'cpol: 3-digit mnc');
eq(cpol[1].ngran, true, 'cpol: NG-RAN flag');
eq(cpol[2].mcc, null, 'cpol: alpha format has no numeric mcc/mnc');
eq(atcmd.parse_cpol([ 'OK' ]), [], 'cpol: empty');

// A numeric <oper> is decoded whatever <format> the record claims. Firmware that
// answers in a format it did not announce would otherwise hand the UI a column of
// {mcc: null, mnc: null} rows — which is how a Fibocom FM350-GL's operator list
// rendered (ddimension/luci-app-wwand#9). An operator NAME is never five or six
// bare digits, so the leniency cannot misread an alphanumeric entry.
let cpol_fmt = atcmd.parse_cpol([
	'+CPOL: 1,0,"26202",0,0,0,1,0',   // numeric payload, format claims alpha
	'+CPOL: 2,2,"Vodafone",0,0,1,1,0', // the reverse: a name under format 2
	'+CPOL: 3,0,"310"',                // too short to be a plmn id
]);
eq(cpol_fmt[0].mcc, '262', 'cpol: numeric oper decoded despite an alpha format claim');
eq(cpol_fmt[0].mnc, '02', 'cpol: ...mnc too');
eq(cpol_fmt[0].eutran, true, 'cpol: ...and the AcT flags are unaffected');
eq(cpol_fmt[1].mcc, null, 'cpol: a NAME is never mistaken for a plmn id');
eq(cpol_fmt[2].mcc, null, 'cpol: three digits are not a plmn id');

// A LOST SEPARATOR PUTS TWO RECORDS ON ONE LINE. Verbatim from a Fibocom
// FM350-GL dumping 60+ preferred-PLMN records (ddimension/luci-app-wwand#9,
// 2026-09-13). Taking everything after the FIRST +CPOL: was not merely
// incomplete, it was WRONG: the trailing record became the leading one's AcT
// fields, so 58 got bogus flags and 59 disappeared without trace.
let cpol_torn = atcmd.parse_cpol([
	'+CPOL: 58,0,"RO Vodafone RO",1,0,1,0,0+CPOL: 59,0,"m:tel",1,0,0,0,0',
	'+CPOL: 56,0,"CLARO ARGENTINA",1,0,1,0,+CPOL: 57,0,"A1 HR",1,0,1,0,0',
]);
eq(length(cpol_torn), 4, 'cpol: a torn line yields BOTH its records, not one');
eq(cpol_torn[0].index, 58, 'cpol: the leading record');
eq(cpol_torn[0].utran, true, 'cpol: ...with its own flags');
eq(cpol_torn[0].ngran, false, 'cpol: ...and no flag invented from the next record');
eq(cpol_torn[1].index, 59, 'cpol: the record that used to vanish');
eq(cpol_torn[1].oper, 'm:tel', 'cpol: ...with its operator intact');
eq(cpol_torn[1].gsm, true, 'cpol: ...and its flags');
// the first of this pair also lost a character: 4 AcT fields, not 5
eq(cpol_torn[2].index, 56, 'cpol: a record truncated mid-field is still read');
eq(cpol_torn[3].index, 57, 'cpol: ...and the one behind it survives');
eq(cpol_torn[3].oper, 'A1 HR', 'cpol: ...intact');

// --- temperature parsers (QModem-derived) ------------------------------------

// Quectel AT+QTEMP: sensor-name digits skipped, out-of-range ignored
eq(atcmd.parse_qtemp([ '+QTEMP: "cpu0-0-usr","35"', '+QTEMP: "pa1","120"' ]), 35, 'qtemp: quoted sensor,val');
eq(atcmd.parse_qtemp([ '+QTEMP: 42' ]), 42, 'qtemp: bare value');
// unnamed three-value form (EG06/BG96, HW-read 2026-11-18): the first (PMIC)
eq(atcmd.parse_qtemp([ '+QTEMP: 27,25,26', 'OK' ]), 27, 'qtemp: unnamed list -> first value');
// RG500Q-EA (ddimension/wwand#93): the first line is the PA, which lags; the
// hottest SoC sensor is the reading
let qtemp_rg500q = [
	'+QTEMP:"qfe_wtr_pa0","35"', '+QTEMP:"qfe_wtr_pa1","0"', '+QTEMP:"qfe_wtr_pa2","0"',
	'+QTEMP:"qfe_wtr_pa3","0"', '+QTEMP:"aoss0-usr","44"', '+QTEMP:"mdm-q6-usr","44"',
	'+QTEMP:"ipa-usr","45"', '+QTEMP:"cpu0-a7-usr","44"', '+QTEMP:"mdm-5g-usr","45"',
	'+QTEMP:"mdm-vpe-usr","44"', '+QTEMP:"mdm-core-usr","45"', '+QTEMP:"xo-therm-usr","43"',
	'+QTEMP:"sdx-case-therm-usr","42"', '+QTEMP:"ambient-therm-usr","43"', 'OK' ];
eq(atcmd.parse_qtemp(qtemp_rg500q), 45, 'qtemp: RG500Q -> hottest SoC sensor, not the PA');
// ...a PA hotter than the SoC still does not win
eq(atcmd.parse_qtemp([ '+QTEMP:"qfe_wtr_pa0","60"', '+QTEMP:"mdm-core-usr","40"' ]), 40, 'qtemp: an RF sensor never beats a SoC one');
// RG650E (HW-read on .245, 2026-11-18): sdr0 first, mmw0 a -273 sentinel
let qtemp_rg650e = [
	'+QTEMP: "sdr0","26"', '+QTEMP: "mmw0","-273"', '+QTEMP: "aoss-0","31"',
	'+QTEMP: "cpuss-0","32"', '+QTEMP: "ethphy-0","33"', '+QTEMP: "mdmss-0","32"',
	'+QTEMP: "sys-therm-1","29"', 'OK' ];
eq(atcmd.parse_qtemp(qtemp_rg650e), 33, 'qtemp: RG650E -> not sdr0, -273 ignored');
// only RF sensors read: report one rather than nothing
eq(atcmd.parse_qtemp([ '+QTEMP:"qfe_wtr_pa0","35"', '+QTEMP:"mdm-core-usr","0"' ]), 35, 'qtemp: RF only -> the RF reading');
// a digit in the name is not the value
eq(atcmd.parse_qtemp([ '+QTEMP:"sensor-55","30"' ]), 30, 'qtemp: value from the second field, not the name');
// a named sentinel next to an unnamed answer does not hide the answer
eq(atcmd.parse_qtemp([ '+QTEMP: 27,25,26', '+QTEMP: "mmw0","-273"' ]), 27, 'qtemp: mixed, named sentinel -> the unnamed value');
// the late EG18 line (urc_common feeds it alone)
eq(atcmd.parse_qtemp([ '+QTEMP: "xo_therm_buf","32"' ]), 32, 'qtemp: single named line');
eq(atcmd.parse_qtemp([ '+QTEMP: "modem-ambient","5"' ]), null, 'qtemp: below floor -> null');
eq(atcmd.parse_qtemp([ 'OK' ]), null, 'qtemp: no line -> null');
// THE DIE TEMPERATURE IS THE SECOND FIELD, and these two captures are the same
// FM350-GL minutes apart — the first when the reported value was right, the
// second when it was 10 °C low (ddimension/wwand#33). Averaging every in-range
// integer pulled field 3, a second sensor, into the answer as soon as it rose
// past the plausibility window's floor.
eq(atcmd.parse_ethermal([ '+ETHERMAL: 3, 39, 9, 0, 32767, 9236, 3, 0',
                          '+ETHERMAL: 3, 39, -127, 0, 32767, 9236, 0, 255' ]), 39.0,
	'ethermal: the die temperature, with the second sensor below the window');
eq(atcmd.parse_ethermal([ '+ETHERMAL: 3, 42, 14, 0, 32767, 9236, 1, 0',
                          '+ETHERMAL: 3, 42, -127, 0, 32767, 9236, 0, 255' ]), 42.0,
	'ethermal: ...and the same when the second sensor is INSIDE it — 42, not 32.7');
// The two above are captures. Everything below tests OUR OWN contract — the
// position rule and the window — not a claim about what some firmware answers:
// the expectations that used to live here (a bare value, an average of two) were
// invented, and inventing them is what made the averaging look right for years.
eq(atcmd.parse_ethermal([ '+ETHERMAL: 47' ]), null,
	'ethermal: no second field, no temperature — field 0 is a sensor count, not degrees');
eq(atcmd.parse_ethermal([ '+ETHERMAL: 3, -127, 0' ]), null, 'ethermal: the -127 sentinel is not a reading');
eq(atcmd.parse_ethermal([ '+ETHERMAL: 3, 10, 0' ]), null, 'ethermal: the window is exclusive at the bottom');
eq(atcmd.parse_ethermal([ '+ETHERMAL: 3, 120, 0' ]), null, 'ethermal: ...and at the top');
eq(atcmd.parse_ethermal([ '+ETHERMAL: 3, 32767, 0' ]), null, 'ethermal: the 32767 filler is not a reading');
eq(atcmd.parse_ethermal([ 'OK' ]), null, 'ethermal: no line -> null');

// Foxconn T99W175 AT^TEMP?: the TSENS line, never PA or skin. The first is
// the reporter's capture (ddimension/wwand#70), the rest test our contract.
eq(atcmd.parse_tsens([ 'PA: 32C', 'Skin Sensor: 32C', 'TSENS: 34C', 'OK' ]), 34,
	'tsens: the SoC sensor out of the three');
eq(atcmd.parse_tsens([ 'PA: 32C', 'Skin Sensor: 32C', 'OK' ]), null,
	'tsens: no TSENS line, no reading — PA is not a stand-in');
eq(atcmd.parse_tsens([ 'TSENS: 5C' ]), null, 'tsens: below the window');
eq(atcmd.parse_tsens([ 'XTSENS: 40C' ]), null, 'tsens: anchored at the line start');
// ...and the engine hands those prefix-less rows over as the answer: nothing
// marks them, so a URC filter that took them would leave the parser empty
{
	let t = fake_transport();
	let e = atcmd.create(t, { log: silent });
	let lines = null;

	e.send('AT^TEMP?', (err, res) => { lines = res?.lines; });
	t.reply("AT^TEMP?\r\nPA: 32C\r\nSkin Sensor: 32C\r\nTSENS: 34C\r\n\r\nOK\r\n");

	eq(lines, [ 'PA: 32C', 'Skin Sensor: 32C', 'TSENS: 34C' ], 'tsens: the engine keeps the bare rows');
}

// Huawei ^CHIPTEMP: first plausible sensor across the CSV
eq(atcmd.parse_chiptemp([ '^CHIPTEMP: 0,38,41,45' ]), 38, 'chiptemp: first in-range (0 skipped)');
// The five-field layout, explained by the reporter (ddimension/wwand#12):
// PA shutdown threshold and PA alarm threshold in TENTHS, a reserved 65535,
// then the chipset temperature and the PA temperature in whole degrees.
eq(atcmd.parse_chiptemp([ '^CHIPTEMP: 389,389,65535,28,19' ]), 28,
	'chiptemp: field 3 is the chipset reading');
eq(atcmd.parse_chiptemp([ '^CHIPTEMP: 420,420,65535,29,23' ]), 29,
	'chiptemp: ...on the second field sample too');
// the case the old "first plausible value" scan would have got WRONG: a
// firmware reporting its thresholds in whole degrees would have handed back
// the threshold, and nothing would have looked amiss
eq(atcmd.parse_chiptemp([ '^CHIPTEMP: 42,42,65535,29,23' ]), 29,
	'chiptemp: a whole-degree threshold is not mistaken for a reading');
// shorter replies keep the scan — this layout is one firmware family's, not a
// promise every Huawei makes
eq(atcmd.parse_chiptemp([ '^CHIPTEMP: 0,38,41,45' ]), 38,
	'chiptemp: a four-field reply falls back to the scan');
eq(atcmd.parse_chiptemp([ 'OK' ]), null, 'chiptemp: none -> null');

// SIMCom AT+CPMUTEMP: single Celsius value
eq(atcmd.parse_cpmutemp([ '+CPMUTEMP: 47' ]), 47, 'cpmutemp: single value');

// MeiG AT+TEMP: quoted sensor, milli-Celsius on Unisoc (soc-thmzone) -> /1000
eq(atcmd.parse_meig_temp([ '+TEMP: "soc-thmzone","38500"' ]), 38, 'meig temp: milli soc-thmzone /1000');
eq(atcmd.parse_meig_temp([ '+TEMP: "cpu0-0-usr","44"' ]), 44, 'meig temp: plain cpu sensor');
eq(atcmd.parse_meig_temp([ '+TEMP: "board","39"' ]), 39, 'meig temp: fallback first plausible');
eq(atcmd.parse_meig_temp([ 'OK' ]), null, 'meig temp: none -> null');

// --- find_tty ----------------------------------------------------------------

const BASE = '/sys/class/usbmisc/cdc-wdm0/device/..';

function quectel_fx(over)
{
	return fakefx.create({
		files: {
			[sprintf('%s/idVendor', BASE)]: "2c7c\n",
			[sprintf('%s/idProduct', BASE)]: "0800\n",
			[sprintf('%s/1-1.2:1.2/bInterfaceNumber', BASE)]: "02\n",
			[sprintf('%s/1-1.2:1.3/bInterfaceNumber', BASE)]: "03\n",
			...(over?.files ?? {}),
		},
		globs: {
			[sprintf('%s/*/tty*', BASE)]: [
				sprintf('%s/1-1.2:1.3/ttyUSB3', BASE),
				sprintf('%s/1-1.2:1.2/ttyUSB2', BASE),
			],
			...(over?.globs ?? {}),
		},
	});
}

// exact lookup: RG502Q AT port is interface 2 -> ttyUSB2
eq(atcmd.find_tty(quectel_fx(), '/dev/cdc-wdm0', null), '/dev/ttyUSB2', 'find: atport lookup');

// PCIe/MHI modem: no USB tty siblings -> AT port is a wwan/MHI char device
let mhi_fx = fakefx.create({
	globs: {
		[sprintf('%s/*/tty*', BASE)]: [],           // no USB ttys under the modem
		'/dev/wwan*at*': [ '/dev/wwan0at0' ],
	},
});
eq(atcmd.find_tty(mhi_fx, '/dev/cdc-wdm0', null), '/dev/wwan0at0', 'find: MHI/wwan AT char-dev fallback');

// direct find_mhi_at: wwan subsystem preferred, then legacy mhi_DUN, else null
eq(atcmd.find_mhi_at(fakefx.create({ globs: { '/dev/mhi_*DUN*': [ '/dev/mhi_0306_00.01.00_DUN' ] } })),
	'/dev/mhi_0306_00.01.00_DUN', 'find_mhi_at: legacy mhi_DUN node');
eq(atcmd.find_mhi_at(fakefx.create({})), null, 'find_mhi_at: no MHI node -> null');

// Several wwan modems on one host (J3455, 2026-12-13): an X62 on wwan0 with an
// AT port, an RM500Q on wwan1 without one, an FM350 whose firmware never came
// up (no wwan device at all). Each modem gets its OWN port or none — never the
// other modem's.
let multi_fx = fakefx.create({
	globs: {
		'/dev/wwan*at*': [ '/dev/wwan0at0' ],
		'/dev/wwan0at*': [ '/dev/wwan0at0' ],
		'/dev/wwan1at*': [],
		'/sys/devices/pci0000:00/0000:00:13.2/0000:03:00.0/*/wwan/wwan*':
			[ '/sys/devices/pci0000:00/0000:00:13.2/0000:03:00.0/mhi0/wwan/wwan0' ],
		'/sys/devices/pci0000:00/0000:00:13.3/0000:04:00.0/*/wwan/wwan*':
			[ '/sys/devices/pci0000:00/0000:00:13.3/0000:04:00.0/mhi1/wwan/wwan1' ],
	},
});
eq(atcmd.find_tty(multi_fx, '/dev/wwan0mbim0', null), '/dev/wwan0at0',
	'find: wwan modem with its own AT port gets it');
eq(atcmd.find_tty(multi_fx, '/dev/wwan1mbim0', null), null,
	'find: wwan modem WITHOUT an AT port gets none, not another modem\'s');
eq(atcmd.find_tty(multi_fx, null, null, '/sys/devices/pci0000:00/0000:00:13.2/0000:03:00.0'),
	'/dev/wwan0at0', 'find: PCI path anchor -> the AT port of the wwan device below it');
eq(atcmd.find_tty(multi_fx, null, null, '/sys/devices/pci0000:00/0000:00:13.3/0000:04:00.0'),
	null, 'find: PCI path anchor of a modem without an AT port -> none');
eq(atcmd.find_tty(multi_fx, null, null, '/sys/devices/pci0000:00/0000:00:13.1/0000:02:00.0'),
	null, 'find: PCI path anchor with no wwan device yet (firmware down) -> none, so no PPP guess');
eq(atcmd.find_mhi_at(fakefx.create({ globs: { '/dev/wwan10at*': [ '/dev/wwan10at0' ], '/dev/wwan1at*': [] } }),
	[ 'wwan1' ]), null, 'find_mhi_at: scope wwan1 does not take wwan10\'s port');

// NCM: `device` is a netdev name (no usbmisc anchor) — the net-class fallback
// must find the ttys, incl. the LOCAL_PORTS role pick (MeiG SLM770A ECM: if4).
// This is the retry path after a runtime new_id bind created the ttys late.
const NBASE = '/sys/class/net/usb0/device/..';

let ncm_tty_fx = fakefx.create({
	files: {
		[sprintf('%s/idVendor', NBASE)]: "2dee\n",
		[sprintf('%s/idProduct', NBASE)]: "4d58\n",
		[sprintf('%s/1-1:1.2/bInterfaceNumber', NBASE)]: "02\n",
		[sprintf('%s/1-1:1.4/bInterfaceNumber', NBASE)]: "04\n",
	},
	globs: {
		[sprintf('%s/*/tty*', NBASE)]: [
			sprintf('%s/1-1:1.2/ttyUSB0', NBASE),
			sprintf('%s/1-1:1.4/ttyUSB2', NBASE),
		],
	},
});
eq(atcmd.find_tty(ncm_tty_fx, 'usb0', null), '/dev/ttyUSB2', 'find: netdev-anchored lookup (NCM)');

// config override wins
eq(atcmd.find_tty(quectel_fx(), '/dev/cdc-wdm0', '/dev/ttyACM7'), '/dev/ttyACM7', 'find: override wins');

// board quirk wins over lookup
const BOARD_TTY2 = { '/sys/class/tty/ttyUSB2': [ '/sys/class/tty/ttyUSB2' ] };
let bfx = quectel_fx({ files: { '/tmp/sysinfo/board_name': "zyxel,nr7101\n" }, globs: BOARD_TTY2 });
eq(atcmd.find_tty(bfx, '/dev/cdc-wdm0', null), '/dev/ttyUSB2', 'find: board quirk');

// ...but only while the board's port exists. A Zyxel LTE3301-M209 refitted with
// a Huawei ME906s in its MBIM configuration has ONE tty, ttyUSB0 on interface 2,
// and it answers AT (HW-observed 2026-11-18); the board's ttyUSB2 is absent, and
// holding to it left the session without an AT port.
const HBASE = '/sys/class/usbmisc/cdc-wdm0/device/..';
let me906s_fx = fakefx.create({
	files: {
		'/tmp/sysinfo/board_name': "zyxel,lte3301-m209\n",
		[sprintf('%s/idVendor', HBASE)]: "12d1\n",
		[sprintf('%s/idProduct', HBASE)]: "15c1\n",
		[sprintf('%s/1-1:3.2/bInterfaceNumber', HBASE)]: "02\n",
	},
	globs: {
		[sprintf('%s/*/tty*', HBASE)]: [ sprintf('%s/1-1:3.2/ttyUSB0', HBASE) ],
		'/sys/class/tty/ttyUSB2': [],
	},
});
eq(atcmd.find_tty(me906s_fx, '/dev/cdc-wdm0', null), '/dev/ttyUSB0',
	'find: an absent board port falls through to discovery');
eq(atcmd.find_tty(me906s_fx, '/dev/cdc-wdm0', null, null, [ '/dev/ttyUSB2' ]), '/dev/ttyUSB0',
	'find: ...also on the retry after the board port failed to open');

// unknown usb id: heuristic fallback, first sorted tty
let ufx = quectel_fx({ files: { [sprintf('%s/idVendor', BASE)]: "dead\n" } });
eq(atcmd.find_tty(ufx, '/dev/cdc-wdm0', null), '/dev/ttyUSB2', 'find: heuristic first sorted');

// no ttys at all
let nfx = fakefx.create();
eq(atcmd.find_tty(nfx, '/dev/cdc-wdm0', null), null, 'find: none present');

// --- a mute port must not end the search (issue #16) -------------------------
//
// Discovery cannot tell a mute port from the control port by walking sysfs, so
// the caller probes and hands back what stayed silent. Before this, a modem
// whose USB id is not in the port table got ONE guess from the heuristic
// ("first tty, sorted") and wwand then reported "no AT port found" with the
// working port sitting right there: the Quectel EC200A on a Teltonika RUT200
// answers on ttyUSB2, and ttyUSB0/1 are mute (reported 2026-09-10).
const EBASE = '/sys/class/net/usb0/device/..';

let ec200a_fx = fakefx.create({
	files: {
		// an id deliberately absent from the port table -> heuristic territory.
		// NOT the EC200A's own 2c7c:6005 any more: that one is in LOCAL_PORTS
		// now (see the role test below), and this case has to keep exercising
		// the heuristic path that every unlisted modem still falls through to.
		[sprintf('%s/idVendor', EBASE)]: "1234\n",
		[sprintf('%s/idProduct', EBASE)]: "5678\n",
		[sprintf('%s/1-1:1.2/bInterfaceNumber', EBASE)]: "02\n",
		[sprintf('%s/1-1:1.3/bInterfaceNumber', EBASE)]: "03\n",
		[sprintf('%s/1-1:1.4/bInterfaceNumber', EBASE)]: "04\n",
	},
	globs: {
		[sprintf('%s/*/tty*', EBASE)]: [
			sprintf('%s/1-1:1.2/ttyUSB0', EBASE),
			sprintf('%s/1-1:1.3/ttyUSB1', EBASE),
			sprintf('%s/1-1:1.4/ttyUSB2', EBASE),
		],
	},
});

eq(atcmd.find_tty(ec200a_fx, 'usb0', null), '/dev/ttyUSB0',
	'skip: the first guess is unchanged');
eq(atcmd.find_tty(ec200a_fx, 'usb0', null, null, [ '/dev/ttyUSB0' ]), '/dev/ttyUSB1',
	'skip: a mute first port yields the second');
eq(atcmd.find_tty(ec200a_fx, 'usb0', null, null, [ '/dev/ttyUSB0', '/dev/ttyUSB1' ]), '/dev/ttyUSB2',
	'skip: ...and then the third — the one the EC200A answers on');
eq(atcmd.find_tty(ec200a_fx, 'usb0', null, null,
	[ '/dev/ttyUSB0', '/dev/ttyUSB1', '/dev/ttyUSB2' ]), null,
	'skip: exhausted -> null, so the caller stops instead of looping');

// find_at_channels threads it through
eq(atcmd.find_at_channels(ec200a_fx, 'usb0', null, null, [ '/dev/ttyUSB0' ]).primary,
	'/dev/ttyUSB1', 'skip: find_at_channels passes it on');

// The role table still decides where it applies — skipping only removes
// candidates, it must not demote a properly tagged port to the heuristic.
eq(atcmd.find_tty(quectel_fx(), '/dev/cdc-wdm0', null, null, [ '/dev/ttyUSB2' ]),
	'/dev/ttyUSB3', 'skip: role preference still ranks the rest');

// An EXPLICIT port that stays mute is not silently replaced by a guess: the
// operator named it, and substituting another would hide the real fault.
eq(atcmd.find_tty(ec200a_fx, 'usb0', '/dev/ttyUSB0', null, [ '/dev/ttyUSB0' ]), null,
	'skip: a mute explicit override is reported, not worked around');

// same for a board quirk
let bskip = quectel_fx({ files: { '/tmp/sysinfo/board_name': "zyxel,nr7101\n" }, globs: BOARD_TTY2 });
eq(atcmd.find_tty(bskip, '/dev/cdc-wdm0', null, null, [ '/dev/ttyUSB2' ]), null,
	'skip: a mute board-quirk port is not swapped for a guess');

// ...and with the EC200A's real id (2c7c:6005) now carrying its observed role,
// the same layout resolves straight to the working port — no probing at all.
// The walk above is a safety net for unlisted modems, not a substitute for
// knowing one. Interface map from the reporter's kernel log: 1-1:1.2 ttyUSB0,
// 1-1:1.3 ttyUSB1, 1-1:1.4 ttyUSB2 (the port that answers).
let ec200a_known = fakefx.create({
	files: {
		[sprintf('%s/idVendor', EBASE)]: "2c7c\n",
		[sprintf('%s/idProduct', EBASE)]: "6005\n",
		[sprintf('%s/1-1:1.2/bInterfaceNumber', EBASE)]: "02\n",
		[sprintf('%s/1-1:1.3/bInterfaceNumber', EBASE)]: "03\n",
		[sprintf('%s/1-1:1.4/bInterfaceNumber', EBASE)]: "04\n",
	},
	globs: {
		[sprintf('%s/*/tty*', EBASE)]: [
			sprintf('%s/1-1:1.2/ttyUSB0', EBASE),
			sprintf('%s/1-1:1.3/ttyUSB1', EBASE),
			sprintf('%s/1-1:1.4/ttyUSB2', EBASE),
		],
	},
});

eq(atcmd.find_tty(ec200a_known, 'usb0', null), '/dev/ttyUSB2',
	'EC200A: the port table takes it straight to if4, no probing');

// ZTE MF286D (19d2:1485): if2 opens and stays mute, if3 answers, if4 is the
// secondary port. Without the entry the first-tty guess lands on the mute if2.
// Interface -> tty map as reported in ddimension/wwand#85 (AT on ttyUSB1).
let mf286d = fakefx.create({
	files: {
		[sprintf('%s/idVendor', BASE)]: "19d2\n",
		[sprintf('%s/idProduct', BASE)]: "1485\n",
		[sprintf('%s/1-1:1.2/bInterfaceNumber', BASE)]: "02\n",
		[sprintf('%s/1-1:1.3/bInterfaceNumber', BASE)]: "03\n",
		[sprintf('%s/1-1:1.4/bInterfaceNumber', BASE)]: "04\n",
	},
	globs: {
		[sprintf('%s/*/tty*', BASE)]: [
			sprintf('%s/1-1:1.2/ttyUSB0', BASE),
			sprintf('%s/1-1:1.3/ttyUSB1', BASE),
			sprintf('%s/1-1:1.4/ttyUSB2', BASE),
		],
	},
});
let mf286d_ch = atcmd.find_at_channels(mf286d, '/dev/cdc-wdm0', null);
eq(mf286d_ch.primary, '/dev/ttyUSB1', 'MF286D: the port table takes it straight to if3');
eq(mf286d_ch.telemetry, '/dev/ttyUSB2', 'MF286D: if4 is the secondary AT port');

// local override for devices missing in the generated table (RG650E)
let rg650 = quectel_fx({ files: { [sprintf('%s/idProduct', BASE)]: "0122\n" } });
eq(atcmd.find_tty(rg650, '/dev/cdc-wdm0', null), '/dev/ttyUSB2', 'find: RG650E local override');

// --- ATI parse (model-identity fallback) -------------------------------------
let ati1 = atcmd.parse_ati([ 'Manufacturer: huawei', 'Model: E398', 'Revision: 11.810.09.04.00', 'IMEI: 861234567890123', 'OK' ]);
eq(ati1.model, 'E398', 'ati: labeled model');
eq(ati1.manufacturer, 'huawei', 'ati: labeled manufacturer');
eq(ati1.revision, '11.810.09.04.00', 'ati: labeled revision');

let ati2 = atcmd.parse_ati([ 'Quectel', 'RG650E-EU', 'Revision: RG650EEUAAR11A05M8G', 'OK' ]);
eq(ati2.model, 'RG650E-EU', 'ati: bare model (line 2)');
eq(ati2.manufacturer, 'Quectel', 'ati: bare manufacturer (line 1)');
eq(ati2.revision, 'RG650EEUAAR11A05M8G', 'ati: labeled revision wins over bare');

let ati3 = atcmd.parse_ati([ '^RSSI:26', 'Manufacturer: huawei', '^LTERSRP:-87,-12', 'Model: E398', '+CSQ: 26,99', 'OK' ]);
eq(ati3.model, 'E398', 'ati: URC/+ noise ignored');

eq(atcmd.parse_ati([ '^RSSI:26', 'OK' ]), null, 'ati: nothing useful -> null');

// --- parse_monnc / parse_qrsrq gap fill --------------------------------------

let monnc = atcmd.parse_monnc([ '^MONNC: LTE,1300,155,-99,-13,0,8',
                                '^MONNC: LTE,100,88,-105,-15', 'garbage', 'OK' ]);
eq(length(monnc), 2, 'monnc: two neighbour lines parsed');
eq(monnc[0], { earfcn: 1300, pci: 155, rsrp: -990, rsrq: -130 },
	'monnc: metrics in 0.1 dB units');
eq(monnc[1].pci, 88, 'monnc: second line pci');
eq(atcmd.parse_monnc([ 'OK' ]), [], 'monnc: no lines -> empty list');

let qrsrq = atcmd.parse_qrsrq([ '+QRSRQ: -11,-12,-20,-20,LTE' ]);
eq(qrsrq.branches, [ -11, -12, -20, -20 ], 'qrsrq: all rx branches');
eq(atcmd.branch_best(qrsrq, -19), -11, 'qrsrq: branch_best picks strongest above floor');
eq(atcmd.branch_best({ branches: [ -140, -140 ] }, -139), null,
	'branch_best: all-sentinel branches -> null');

// --- robustness: no vendor parser may throw on garbage -----------------------
// Feed every lines-taking parser hostile input (ERROR, binary junk, truncated
// reports, huge line). A parser that throws would kill the telemetry tick.
let hostile = [
	[ 'ERROR' ],
	[ '+CME ERROR: 100' ],
	[ '\x00\x01\xffbinary\x7f' ],
	[ '+QENG: "servingcell"' ],           // truncated: no payload
	[ '^MONSC: LTE' ],                    // truncated
	[ '+MENG: "servingcell"' ],           // truncated
	[ '^HCSQ: "LTE"' ],                   // no values
	[ '+CEER:' ],
	[ sprintf('+QCAINFO: %s', substr('x' + 'y', 0, 1)) ],
	[ '1,2,3,4,5,6,7,8,9' ],              // bare numbers, no prefix
	[],
	null,
];
let parsers = [ 'parse_qnwlock', 'parse_qcainfo', 'parse_qeng_servingcell',
	'parse_qeng_neighbourcell', 'parse_qrsrp', 'parse_qrsrq', 'parse_qsinr',
	'parse_ceer', 'parse_cesq', 'parse_hcsq', 'parse_monsc', 'parse_monnc',
	'parse_meng_servingcell', 'parse_meng_neighbourcell', 'parse_celllock',
	'parse_ati', 'parse_cops_read', 'parse_cops_scan', 'parse_qnwinfo', 'parse_crsm', 'parse_qtemp',
	'parse_chiptemp', 'parse_cpmutemp', 'parse_meig_temp' ];
let threw = [];
for (let name in parsers)
	for (let input in hostile)
		try { atcmd[name](input); }
		catch (e) { push(threw, sprintf('%s(%J)', name, input)); }
eq(threw, [], 'robustness: no parser throws on hostile input');

// --- send_pdu: two-phase '>' prompt (AT+CMGS PDU mode) -----------------------

tr = fake_transport();
at = atcmd.create(tr, { log: silent });

got = null;
at.send_pdu('AT+CMGS=18', '0011000C9194...', (err, res) => { got = { err: err, res: res }; });

eq(tr.written, [ "AT+CMGS=18\r" ], 'send_pdu: command written, payload withheld');

// modem answers with a bare '> ' prompt (no newline) -> payload + Ctrl-Z sent
tr.reply('\r\n> ');
eq(tr.written[1], "0011000C9194...\x1a", 'send_pdu: payload + Ctrl-Z sent on prompt');

// final reply carries the message reference
tr.reply("\r\n+CMGS: 42\r\n\r\nOK\r\n");
eq(got.err, null, 'send_pdu: success');
eq(got.res.lines, [ '+CMGS: 42' ], 'send_pdu: +CMGS reference line');

// error before the prompt (e.g. +CMS ERROR) still surfaces
got = null;
at.send_pdu('AT+CMGS=18', 'DEAD', (err) => { got = { err: err }; });
tr.reply("\r\n+CMS ERROR: 500\r\n");
eq(got.err?.error, 'cms', 'send_pdu: CMS error surfaces');

// --- engine: idle URC dispatch ----------------------------------------------

let urcs = [];
let tr2 = fake_transport();
let at2 = atcmd.create(tr2, { log: silent, on_urc: (line) => push(urcs, line) });

tr2.reply('+CTZV: "26/08/19,14:00:00"\r\n');
tr2.reply('+EONSNWNAME: "TestNet"\r\n');
tr2.reply('garbage line\r\n');

eq(urcs, [ '+CTZV: "26/08/19,14:00:00"', '+EONSNWNAME: "TestNet"' ],
	'engine: idle URC lines dispatched, garbage discarded');

// URCs arriving in the SAME read as the previous command's OK must dispatch
// too (the T700's first +CTZV lands right behind AT+CTZR=1's OK)
let urcs2 = [];
let tr3 = fake_transport();
let at3 = atcmd.create(tr3, { log: silent, on_urc: (l) => push(urcs2, l) });

at3.send('AT+CEREG?', () => null);
tr3.reply('AT+CEREG?\r\n+CEREG: 2,1\r\nOK\r\n+CGEV: ME PDN DEACT 1\r\n+CTZV: "26/08/19,14:00:00+32"\r\n');

eq(urcs2, [ '+CGEV: ME PDN DEACT 1', '+CTZV: "26/08/19,14:00:00+32"' ],
	'engine: URCs buffered behind OK dispatch');

// --- engine: URCs arriving INSIDE a command window ---------------------------
//
// They used to be pushed into the response lines and never reached on_urc at
// all — on a chatty modem a third of every PDN/registration event was lost, and
// the reply carried lines that were never an answer. A URC is framed exactly
// like a result code (manual 2.4.3), so the decision is per LINE.

let urcs3 = [], got3 = null;
let tr5 = fake_transport();
let at5 = atcmd.create(tr5, { log: silent, on_urc: (l) => push(urcs3, l) });

at5.send('AT+CGACT=1,1', (e, r) => got3 = r);
tr5.reply('\r\n+CTZV: +32,0\r\n+CGEV: ME PDN ACT 1\r\nOK\r\n');

eq(urcs3, [ '+CTZV: +32,0', '+CGEV: ME PDN ACT 1' ],
	'engine: URCs inside a command window reach on_urc');
eq(got3?.lines, [], 'engine: ... and stay OUT of the response lines');

// THE PDU URCS ARE TWO LINES (27.005 3.4.1): `+CBM: <len>` / `+CMT: ,<len>`
// and then the PDU. Inside a command the PDU line was taken for the answer;
// idle it was dropped as no URC. Both go out as one `header\npdu` — and only a
// hex line of the announced length is that PDU: a command's own answer can be
// hex as well.
{
	let u = [], r = null;
	let t = fake_transport();
	let e = atcmd.create(t, { log: silent, on_urc: (l) => push(u, l) });
	let cbm = '';
	let tpdu = '';

	for (let i = 0; i < 88; i++) cbm += 'AB';
	for (let i = 0; i < 24; i++) tpdu += '11';

	e.send('AT+CSQ', (err, res) => r = res);
	t.reply('\r\n+CBM: 88\r\n' + cbm + '\r\n+CSQ: 20,99\r\nOK\r\n');
	eq(u, [ '+CBM: 88\n' + cbm ], 'engine: +CBM and its PDU inside a command, as one URC');
	eq(r?.lines, [ '+CSQ: 20,99' ], 'engine: ...and the PDU is not the answer');

	t.reply('\r\n+CMT: "",24\r\n00' + tpdu + '\r\n');
	eq(u[1], '+CMT: "",24\n00' + tpdu, 'engine: +CMT and its PDU (SMSC not counted) while idle');

	t.reply('\r\n+CMT: "Doe, John",24\r\n00' + tpdu + '\r\n');
	eq(u[2], '+CMT: "Doe, John",24\n00' + tpdu, 'engine: an alias with a comma');
	splice(u, 2, 1);

	t.reply('\r\n+CBM: 88\r\n+CEREG: 1\r\n');
	eq([ u[2], u[3] ], [ '+CBM: 88', '+CEREG: 1' ], 'engine: a header without its PDU goes out alone');

	t.reply('\r\n+CMTI: "SM",3\r\n');
	eq(u[4], '+CMTI: "SM",3', 'engine: +CMTI is one line as before');

	// a command's hex answer right behind a held header stays the answer
	let r2 = null;

	t.reply('\r\n+CBM: 88\r\n');
	e.send('AT+CCID', (err, res) => r2 = res);
	t.reply('\r\n89490200001844967110\r\nOK\r\n');
	eq(r2?.lines, [ '89490200001844967110' ], 'engine: a hex answer of another length is not the PDU');
	eq(u[5], '+CBM: 88', 'engine: ...and the header went out alone');
}

// the running command's OWN prefix is its answer, never a URC — AT+CEREG?
// legitimately replies "+CEREG:", and a +CEREG URC may ride along with it
let urcs4 = [], got4 = null;
let tr6 = fake_transport();
let at6 = atcmd.create(tr6, { log: silent, on_urc: (l) => push(urcs4, l) });

at6.send('AT+CEREG?', (e, r) => got4 = r);
tr6.reply('\r\n+CEREG: 3,5,"718B","01D8A467",13,0,0\r\n+EONSNWNAME: 0\r\nOK\r\n');

eq(got4?.lines, [ '+CEREG: 3,5,"718B","01D8A467",13,0,0' ],
	'engine: the command\'s own prefix stays an answer');
eq(urcs4, [ '+EONSNWNAME: 0' ], 'engine: the foreign URC beside it is dispatched');

// a BARE-value answer (AT+CGMI -> "Fibocom") must survive a URC in the same
// window: losing it degraded the modem to the generic vendor recipe for the
// rest of the session
let urcs5 = [], got5 = null;
let tr7 = fake_transport();
let at7 = atcmd.create(tr7, { log: silent, on_urc: (l) => push(urcs5, l) });

at7.send('AT+CGMI', (e, r) => got5 = r);
tr7.reply('\r\n+CGEV: ME PDN DEACT 1\r\nFibocom\r\nOK\r\n');

eq(got5?.lines, [ 'Fibocom' ], 'engine: bare-value answer survives a URC beside it');
eq(urcs5, [ '+CGEV: ME PDN DEACT 1' ], 'engine: the URC went to on_urc instead');

// ... and a PREFIX-LESS urc must not be mistaken for that bare value
let urcs6 = [], got6 = null;
let tr8 = fake_transport();
let at8 = atcmd.create(tr8, { log: silent, on_urc: (l) => push(urcs6, l) });

at8.send('AT+CGMI', (e, r) => got6 = r);
tr8.reply('\r\nRING\r\nFibocom\r\nOK\r\n');

eq(got6?.lines, [ 'Fibocom' ], 'engine: a bare RING never becomes the manufacturer');
eq(urcs6, [ 'RING' ], 'engine: prefix-less URC dispatched');

// ... but to a dial a call-progress code IS the final result (V.250 6.3.1):
// the dial ends with it at once instead of waiting for an OK that never comes
let urcs6d = [], got6d = null, err6d = null;
let tr8d = fake_transport();
let at8d = atcmd.create(tr8d, { log: silent, on_urc: (l) => push(urcs6d, l) });

at8d.send('ATD+491701234567;', (e, r) => { err6d = e; got6d = r; });
tr8d.reply('\r\nNO CARRIER\r\n');

eq(err6d, { error: 'no carrier' }, 'engine: NO CARRIER ends a dial as its result');
eq(urcs6d, [], 'engine: ... and is not dispatched as a URC');

let err6b = null;
let tr8b = fake_transport();
let at8b = atcmd.create(tr8b, { log: silent });

at8b.send('ATA', (e) => err6b = e);
tr8b.reply('\r\nBUSY\r\n');
eq(err6b, { error: 'busy' }, 'engine: BUSY ends an ATA');

// a RING inside a dial window still announces a call, it does not answer it
let urcs6r = [], err6r = 'unset';
let tr8r = fake_transport();
let at8r = atcmd.create(tr8r, { log: silent, on_urc: (l) => push(urcs6r, l) });

at8r.send('ATD+491701234567;', (e) => err6r = e);
tr8r.reply('\r\nRING\r\nOK\r\n');
eq(err6r, null, 'engine: a dial still ends on OK');
eq(urcs6r, [ 'RING' ], 'engine: RING during a dial stays a URC');

let urcs6s = [], err6s = 'unset';
let tr8s = fake_transport();
let at8s = atcmd.create(tr8s, { log: silent, on_urc: (l) => push(urcs6s, l) });

at8s.send('ATD+491701234567;', (e) => err6s = e);
tr8s.reply('\r\nRING 1\r\nOK\r\n');
eq([ err6s, urcs6s ], [ null, [ 'RING 1' ] ], 'engine: ...and so does the numbered form (RING 1)');

// one buffer for the whole stream: a line split across a command boundary used
// to be torn in half — its head dropped and its tail pushed into the NEXT
// command's answer as if it were a reply
let urcs7 = [], got7 = null;
let tr9 = fake_transport();
let at9 = atcmd.create(tr9, { log: silent, on_urc: (l) => push(urcs7, l) });

tr9.reply('\r\n+CGEV: ME PDN');            // partial line, no newline yet
at9.send('AT+CGMI', (e, r) => got7 = r);
tr9.reply(' DEACT 1\r\nFibocom\r\nOK\r\n');

eq(got7?.lines, [ 'Fibocom' ], 'engine: split line does not leak into the next answer');
eq(urcs7, [ '+CGEV: ME PDN DEACT 1' ], 'engine: split URC is reassembled, not lost');

// --- idle and in-command recognition must agree ------------------------------
//
// The two paths drifted: the in-command classifier took +, ^ and $ while the
// idle drain took only +. The whole huawei `urcs:` list is ^-prefixed, so those
// codes reached on_urc when a command happened to be running and were dropped
// the rest of the time — which is most of it.

let urcs10 = [];
let tr10 = fake_transport();
let at10 = atcmd.create(tr10, { log: silent, on_urc: (l) => push(urcs10, l) });

tr10.reply('^RSSI: 21\r\n');
tr10.reply('$MYURC: 1\r\n');
tr10.reply('+CGEV: ME PDN ACT 1\r\n');
tr10.reply('RING\r\n');
tr10.reply('not a result code\r\n');

eq(urcs10, [ '^RSSI: 21', '$MYURC: 1', '+CGEV: ME PDN ACT 1', 'RING' ],
	'idle: ^ and $ codes dispatch like + ones, bare call progress too, garbage dropped');

// the same codes inside a command window reach the same handler
let urcs11 = [], got11 = null;
let tr11 = fake_transport();
let at11 = atcmd.create(tr11, { log: silent, on_urc: (l) => push(urcs11, l) });

at11.add_urc_prefixes([ '^RSSI' ]);
at11.send('AT^NDISSTATQRY?', (e, r) => got11 = r);
tr11.reply('\r\n^RSSI: 21\r\n^NDISSTATQRY: 1\r\nOK\r\n');

eq(urcs11, [ '^RSSI: 21' ], 'in-command: the same ^ code is dispatched, not kept as an answer');
eq(got11?.lines, [ '^NDISSTATQRY: 1' ], 'in-command: the command\'s own answer survives');

// --- vendor URC prefixes are merged, not replaced ----------------------------
//
// Which codes a modem pushes unsolicited is a property of the manufacturer, and
// the AT port is open before identify resolves it — so the set is extended at
// runtime. The generic 3GPP defaults must survive that.

let urcs8 = [], gotv = null;
let trv = fake_transport();
let atv = atcmd.create(trv, { log: silent, on_urc: (l) => push(urcs8, l) });

// before the merge: a vendor code is NOT a URC, so it stays in the response
atv.send('AT+QNETDEVCTL?', (e, r) => gotv = r);
trv.reply('\r\n+QIND: SMS DONE\r\n+QNETDEVCTL: 1,1,1,1\r\nOK\r\n');

eq(gotv?.lines, [ '+QIND: SMS DONE', '+QNETDEVCTL: 1,1,1,1' ],
	'urc-merge: an unknown vendor code stays a response line');
eq(urcs8, [], 'urc-merge: ... and is not dispatched');

atv.add_urc_prefixes([ '+QIND', '+QUSIM' ]);

gotv = null;
atv.send('AT+QNETDEVCTL?', (e, r) => gotv = r);
trv.reply('\r\n+QIND: SMS DONE\r\n+QNETDEVCTL: 1,1,1,1\r\nOK\r\n');

eq(gotv?.lines, [ '+QNETDEVCTL: 1,1,1,1' ], 'urc-merge: after the merge it is filtered out');
eq(urcs8, [ '+QIND: SMS DONE' ], 'urc-merge: ... and dispatched instead');

// the generic set still applies after a merge
gotv = null;
atv.send('AT+CGMI', (e, r) => gotv = r);
trv.reply('\r\n+CGEV: ME PDN ACT 1\r\nQuectel\r\nOK\r\n');

eq(gotv?.lines, [ 'Quectel' ], 'urc-merge: generic defaults survive the merge');

// sigils are optional and the merge is idempotent
let before = length(atv.urc_prefixes);
atv.add_urc_prefixes([ 'QIND', '+QIND', '^QIND' ]);
eq(length(atv.urc_prefixes), before, 'urc-merge: duplicates and sigil spellings collapse');

// A vendor code that shares its name with a DIFFERENT command's answer is the
// dangerous case. Huawei's dial-status URC is ^NDISSTAT, while the status query
// AT^NDISSTATQRY? answers ^NDISSTATQRY — different names, so exact matching
// keeps the query answer intact.
let urcs9 = [], goth = null;
let trh = fake_transport();
let ath = atcmd.create(trh, { log: silent, on_urc: (l) => push(urcs9, l) });

ath.add_urc_prefixes([ '^NDISSTAT', '^RSSI' ]);
ath.send('AT^NDISSTATQRY?', (e, r) => goth = r);
trh.reply('\r\n^NDISSTAT: 1,,,,IPV4\r\n^NDISSTATQRY: 1,,,,IPV4\r\nOK\r\n');

eq(goth?.lines, [ '^NDISSTATQRY: 1,,,,IPV4' ],
	'urc-merge: ^NDISSTATQRY answer survives while ^NDISSTAT is taken as a URC');
eq(urcs9, [ '^NDISSTAT: 1,,,,IPV4' ], 'urc-merge: the ^-sigil URC is dispatched');

// a PROBE's bare ERROR is an answer ("not in this firmware"), not a warning —
// printed on every modem start otherwise (ddimension/wwand#47); a +CME ERROR
// or a plain command's ERROR still warns
{
	let lv = [];
	let trp = fake_transport();
	let atp = atcmd.create(trp, { log: (level, msg) => push(lv, [ level, msg ]) });

	atp.send('AT+QCFG="autoconnect"', () => null, { probe: true });
	trp.reply('\r\nERROR\r\n');
	atp.send('AT+QCFG="iotopmode"', () => null, { probe: true });
	trp.reply('\r\n+CME ERROR: 3\r\n');
	atp.send('AT+QSINR?', () => null);
	trp.reply('\r\nERROR\r\n');

	eq(map(lv, (x) => x[0]), [ 'info', 'warn', 'warn' ],
		'probe: bare ERROR to a probe is info; +CME and a plain ERROR stay warnings');
	ok(index(lv[0][1], 'declined by the modem') >= 0, 'probe: and says only what was seen');
}

// A probe can say what its bare ERROR means (the eUICC probe: "no ISD-R"),
// and an error the caller handles itself (expect_errors) is info, not a
// warning — AT+QGPS=1's 504 "session is ongoing" is success for gnss
// (ddimension/wwand#51). A DIFFERENT code still warns, and every error line
// now carries its code: "error: cme" alone said nothing.
{
	let lv = [];
	let tre = fake_transport();
	let ate = atcmd.create(tre, { log: (level, msg) => push(lv, [ level, msg ]) });

	ate.send('AT+CCHO="A0000005591010FFFFFFFF8900000100"', () => null,
		{ probe: 'no eUICC answered on this card' });
	tre.reply('\r\nERROR\r\n');
	ate.send('AT+QGPS=1', () => null, { expect_errors: /504/ });
	tre.reply('\r\n+CME ERROR: 504\r\n');
	ate.send('AT+QGPS=1', () => null, { expect_errors: /504/ });
	tre.reply('\r\n+CME ERROR: 505\r\n');

	eq(map(lv, (x) => x[0]), [ 'info', 'info', 'warn' ],
		'expect: named probe and expected CME are info; an unexpected code warns');
	ok(index(lv[0][1], 'no eUICC answered on this card') >= 0, 'expect: the probe names its own meaning');
	ok(index(lv[1][1], 'error: cme 504') >= 0, 'expect: the error line carries the code');
	ok(index(lv[2][1], 'error: cme 505') >= 0, 'expect: ...on the warning too');
}

// auth commands never log credentials
let auth_logs = [];
let tr4 = fake_transport();
let at4 = atcmd.create(tr4, { log: (level, msg) => push(auth_logs, msg) });

at4.send('AT+CGAUTH=1,3,"user","secret123"', () => null);
tr4.reply('\r\nOK\r\n');

ok(length(auth_logs) > 0, 'auth: exchange logged');
ok(!match(join(' ', auth_logs), /secret123/), 'auth: password redacted');
ok(match(join(' ', auth_logs), /"\*\*\*"/), 'auth: mask present');

// the full auth class: every form must mask, incl. the AUTHDATA one-credential
// shapes (a missing password/username must not un-mask the other) and PIN/PUK
// entry — the redaction matrix the log-leak fix added
let auth_matrix = [
	'AT+MGAUTH=1,2,"joe","secret"',
	'AT+QICSGP=1,3,"web","joe","secret",2',
	'AT$QCPDPP=1,1,"secret","joe"',
	'AT^NDISDUP=1,1,"web","joe","secret",2',
	'AT^AUTHDATA=1,2,,secret,joe',
	'AT^AUTHDATA=1,2,,,joe',           // password empty — must still mask
	'AT^AUTHDATA=1,2,,secret,',        // username empty — must still mask
	'AT+CPIN="1234"',
	'AT+CPIN="12345678","1234"',       // PUK entry form
	'AT+CPUK="12345678","1234"',       // the CPUK class must mask like CPIN
];

for (let c in auth_matrix) {
	let logs = [];
	let trx = fake_transport();
	let atx = atcmd.create(trx, { log: (level, msg) => push(logs, msg) });

	atx.send(c, () => null);
	trx.reply('\r\nOK\r\n');

	ok(!match(join(' ', logs), /secret|joe|1234|12345678/),
		sprintf('auth: %s masked', substr(c, 0, 22)));
}

// --- AT command injection ----------------------------------------------------
//
// Config values (apn/username/password) are interpolated into quoted AT strings
// by the per-vendor tables, and a quoted AT string has no escape mechanism: a CR
// inside one ends the command and makes the rest a SECOND command the modem
// executes. The engine is the one point every command passes through, so it
// refuses the write there instead of relying on each build site to escape.
let tri = fake_transport();
let ilogs = [];
let ati = atcmd.create(tri, { log: (level, msg) => push(ilogs, msg) });
let ierr = null;

ati.send("AT+CGDCONT=1,\"IP\",\"evil\rATD*99#\"", (err) => { ierr = err; });

eq(tri.written, [ ], 'injection: command with embedded CR never written');

// the NUL case is not academic: ucode's regexes run on a C string and stop at
// the first NUL, so a match(/[[:cntrl:]]/) check reports "clean" for the third
// one here and would let the CR behind the NUL straight through
for (let c in [ "AT+CGDCONT=1,\"IP\",\"a\nb\"", "ATI\x00", "ATI\x00x\rATD*99#" ])
	ati.send(c, () => null);

eq(tri.written, [ ], 'injection: LF, NUL and CR-behind-NUL refused too');
ok(length(filter(ilogs, (m) => match(m, /control characters/))) == 4,
	'injection: each refusal logged');

// a plain quote cannot inject anything (the modem just answers ERROR), so it
// must still go out — config.uc warns about it instead
ati.send('AT+CGDCONT=1,"IP","in"ternet"', () => null);
eq(length(tri.written), 1, 'injection: a bare quote is not the engine\'s business');

// --- on_answer: the port answered, whatever it answered ----------------------
// This is what arms hardware recovery on an NCM modem, where AT *is* the
// control protocol. The question it answers is "does the modem speak AT here",
// not "did the command work" — so an ERROR counts and only silence does not.
let ansn = 0;
let tra = fake_transport();
let ata = atcmd.create(tra, { log: silent, on_answer: () => ansn++ });

ata.send('AT+CGMI', () => null);
tra.reply('Quectel\r\nOK\r\n');
eq(ansn, 1, 'on_answer: OK is an answer');

ata.send('AT+NOSUCH', () => null);
tra.reply('ERROR\r\n');
eq(ansn, 2, 'on_answer: a bare ERROR is just as much an answer');

ata.send('AT+CPIN?', () => null);
tra.reply('+CME ERROR: 10\r\n');
eq(ansn, 3, 'on_answer: a CME error too — the modem parsed and refused');

// ...and the one completion that proves nothing about the port
let anst = 0;
let trs = fake_transport();
let ats = atcmd.create(trs, { log: silent, on_answer: () => anst++ });

ats.send('AT', () => null, { timeout: 100 });

// the timeout log path redacts too
let tlogs = [];
let trt = fake_transport();
let att = atcmd.create(trt, { log: (level, msg) => push(tlogs, msg) });

att.send('AT+CGAUTH=1,3,"user","secret123"', () => null, { timeout: 200 });
uloop.timer(600, () => {
	ok(!match(join(' ', tlogs), /secret123/), 'auth: timeout log redacted');
	eq(anst, 0, 'on_answer: a timeout is silence, and silence is not an answer');
	eq(ierr, { error: 'invalid_command' }, 'injection: caller gets an error back');
	// --- close() drops, abort() completes (#60) ----------------------------------
// close() discards what was queued WITHOUT its callback, and every teardown is
// written against that. abort() is for the one owner that drops a port while
// the modem lives on: what was in flight completes with `closed`, after the
// engine is closed.
{
	let t = fake_transport();
	let e = atcmd.create(t, { log: silent });
	let got = [];

	e.send('AT+CSQ', (err) => push(got, err?.error));
	e.send('AT+COPS?', (err) => push(got, err?.error));
	e.close();
	eq([ got, t.closed ], [ [], true ], 'close: queued callbacks are dropped silently, as every teardown expects');

	let t2 = fake_transport();
	let e2 = atcmd.create(t2, { log: silent });
	let seen = [];

	e2.send('AT+CSQ', (err) => push(seen, [ 'csq', err?.error, e2.closed ]));
	e2.send('AT+QENG="servingcell"', (err) => push(seen, [ 'qeng', err?.error, e2.closed ]));
	e2.abort();
	eq(seen, [ [ 'csq', 'closed', true ], [ 'qeng', 'closed', true ] ],
		'abort: the command in flight and the queued one complete with closed — on an engine already closed');
	ok(t2.closed, 'abort: the transport is closed');
}

done('test_atcmd');
});

uloop.run();
