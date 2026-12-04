// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — wwandctl's value formatters.
//
// Kept apart from wwandctl.uc so they can be tested. The CLI itself cannot be:
// it ends in a top-level command dispatch, so importing it RUNS it, which is
// why no suite ever touched a line of it. These three are pure — a status
// object in, a string out — and they are the part users actually read, so they
// are the part worth pinning.
//
// They have been wrong in the field before: printing `%d` of a missing mcc gave
// "(0/00)" on a daemon that reported the MBIM shape (ddimension/wwand#8).

'use strict';

import * as tlv from 'wwand.codec.tlv';

export function fmt_plmn(reg)
{
	let p = reg?.plmn;

	if (!p)
		return '-';

	// Two shapes: QMI reports mcc/mnc separately, MBIM reports one concatenated
	// ProviderId ("46015"). The daemon emits both from 1.6.2 on; an older one
	// under a newer wwandctl is a pairing people run, and printing %d of a
	// missing mcc gave "(0/00)" — reported as such (ddimension/wwand#8).
	let mcc = p.mcc, mnc = p.mnc, digits = p.mnc_digits ?? 2;

	// bound it: the padding below loops until this width, and the value comes
	// over ubus. 2 and 3 are the only MNC lengths 3GPP defines.
	if (digits != 2 && digits != 3)
		digits = 2;

	let id = sprintf('%s', p.id ?? '');

	if ((mcc == null || mnc == null) && match(id, /^[0-9]{5,6}$/)) {
		mcc = +substr(id, 0, 3);
		mnc = +substr(id, 3);
		digits = length(id) - 3;
	}

	// The NAME can be unusable — a firmware with no entry for the network emits
	// junk ("-5" for China Broadcasting Network, same over AT+COPS). Then the
	// number is the only thing that identifies the operator, so never drop it,
	// and never print a placeholder pair when there is no number either.
	let name = trim(p.description ?? '');
	// ucode's sprintf has no dynamic field width ('%0*d' is printed verbatim),
	// so pad by hand — and the width matters: 460/15 and 460/015 are different
	// networks.
	let mnc_s = (mnc != null) ? sprintf('%d', mnc) : null;

	while (mnc_s != null && length(mnc_s) < digits)
		mnc_s = '0' + mnc_s;

	let pair = (mcc != null && mnc_s != null)
		? sprintf('%d/%s', mcc, mnc_s) : null;

	if (name && pair)
		return sprintf('%s (%s)', name, pair);

	return pair ?? (length(name) ? name : '-');
};

export function fmt_sig(sig)
{
	let parts = [];
	// -32768 & friends are "not measured" sentinels, never real dBm
	let ok = (v) => v != null && v > -140;
	// whole dBm off the signal TLV, one decimal once the serving cell's own
	// measurement has been overlaid (modem_common.overlay_serving_signal) —
	// %d would print -60.9 as -60
	let dec = (v) => (v == int(v)) ? sprintf('%d', v) : sprintf('%.1f', v);

	if (ok(sig?.nr5g?.rsrp))
		push(parts, sprintf('NR rsrp %d dBm snr %.1f dB', sig.nr5g.rsrp, (sig.nr5g.snr ?? 0) / 10.0));

	if (ok(sig?.lte?.rsrp))
		push(parts, sprintf('LTE rsrp %s dBm rsrq %s dB',
			dec(sig.lte.rsrp), dec(sig.lte.rsrq ?? 0)));
	else if (ok(sig?.lte?.rssi))
		push(parts, sprintf('LTE rssi %s dBm', dec(sig.lte.rssi)));

	if (ok(sig?.wcdma?.rssi))
		push(parts, sprintf('WCDMA rssi %d dBm', sig.wcdma.rssi));

	if (ok(sig?.gsm_rssi))
		push(parts, sprintf('GSM rssi %d dBm', sig.gsm_rssi));

	if (!length(parts) && ok(sig?.rsrp))
		push(parts, sprintf('rsrp %d dBm', sig.rsrp));

	if (!length(parts) && ok(sig?.rssi))
		push(parts, sprintf('rssi %d dBm', sig.rssi));

	return length(parts) ? join(', ', parts) : '-';
};

// MbimDataSubclass -> words (libmbim 1.32.0 mbim-enums.h:1867-1872). A bitmask:
// the modem's own statement of how 5G is attached, where `m.rat` is derived
// from the shape of the cell environment.
//
// DUPLICATED ON PURPOSE, and the duplicate is named so it can be kept in step:
// luci-app-wwand `htdocs/luci-static/resources/wwand/format.js` carries the
// same two tables (DATA_SUBCLASS, FREQUENCY_RANGE) because a browser module and
// a ucode module cannot share one. The words must MATCH — a CLI and a page that
// disagree about the same value are worse than either alone, and they already
// drifted once (the CLI said "FR2 (mmWave)" where the page said "FR2 (mmWave,
// 24 GHz and above)"). Change one, change both.
const DATA_SUBCLASS = [
	[ 1, 'ENDC' ],      // 5G on an LTE anchor — non-standalone
	[ 2, '5G NR' ],     // standalone
	[ 4, 'NEDC' ],
	[ 8, 'ELTE' ],
	[ 16, 'NGENDC' ],
];

export function data_subclass(v)
{
	if (v == null || v == 0)
		return null;

	let out = [];
	let rest = v;

	for (let p in DATA_SUBCLASS)
		if (v & p[0]) {
			push(out, p[1]);
			rest &= ~p[0];
		}

	// AN UNKNOWN BIT IS REPORTED, INCLUDING BESIDE KNOWN ONES. The first
	// version only fell back to hex when NOTHING was recognised, so 0x21 came
	// back as a bare "ENDC" and the bit this table does not know was dropped
	// silently — which is the one case where saying nothing is worst, because a
	// modem setting it is telling us something new.
	if (rest)
		push(out, sprintf('0x%x', rest));

	return length(out) ? join(' + ', out) : null;
};

// FR1 is sub-6 GHz, FR2 is mmWave (3GPP TS 38.104 §5.2). Bitmask again —
// aggregation can span both.
export function frequency_range(v)
{
	if (v == null || v == 0)
		return null;

	let out = [];

	if (v & 1) push(out, 'FR1 (sub-6 GHz)');
	if (v & 2) push(out, 'FR2 (mmWave, 24 GHz and above)');

	// same rule as the subclass above: a bit outside FR1/FR2 is carried, not
	// swallowed by the two that were recognised
	let rest = v & ~3;

	if (rest)
		push(out, sprintf('0x%x', rest));

	return length(out) ? join(' + ', out) : null;
};

// The attach-time tracking area. MbimTai gives PlmnMcc and PlmnMnc as bare
// guint16 and NO digit count — so the MNC's width is not recoverable from it,
// and this is exactly where zero-padding to two would invent an operator:
// 310/030 and 310/30 are different networks. The registration's PLMN does carry
// `mnc_digits`, so when it names the same network its width is borrowed; when
// it does not, the number is printed as the modem gave it rather than padded on
// a guess.
export function tai_text(tai, plmn)
{
	// EVERY PART OR NONE. A half-filled TAI rendered as `310/0 tac 0`, which
	// looks like a tracking area and is not one — zero is not an honest stand-in
	// for a field the modem did not send.
	if (tai?.mcc == null || tai?.mnc == null || tai?.tac == null)
		return null;

	let mnc = tai.mnc;
	let digits = (plmn?.mcc == tai.mcc && plmn?.mnc == mnc) ? plmn?.mnc_digits : null;
	let txt = sprintf('%d', mnc);

	while (digits != null && length(txt) < digits)
		txt = '0' + txt;

	return sprintf('%d/%s tac %d', tai.mcc, txt, tai.tac);
};

// The MBIMEx extras as one line, or null when there is nothing to say — which
// is every non-MBIMEx backend, so the caller prints no row at all rather than a
// placeholder.
//
// The bus a modem hangs on, as status `bus` reports it (discovery.attachment):
// "usb 1-1.3" or "pci 0000:04:00.0 (mtk_t7xx)", null when unknown. A PCIe modem
// whose driver cannot bring it back from a firmware reset says so, because
// that changes what `wwandctl reset` does (hwops.firmware_reset_strands:
// mtk_t7xx without an ACPI _RST in reset_method).
export function bus_text(bus)
{
	if (bus?.bus == 'usb')
		return sprintf('usb %s', bus.path ?? '?');

	if (bus?.bus != 'pci')
		return null;

	let s = sprintf('pci %s%s', bus.bdf ?? '?', bus.driver ? sprintf(' (%s)', bus.driver) : '');

	if (bus.driver == 'mtk_t7xx' && index(bus.reset_method ?? [], 'acpi') < 0)
		s += '  [no ACPI reset: a modem reset cycles the radio]';

	return s;
};

// THE DECISION LIVES HERE, not in the printf. wwandctl.uc is a script with a
// top-level dispatch and no seam a test can reach; everything in it that judges
// rather than prints belongs in this module, which is where reg_text and
// fmt_sig already are. A row whose logic sits in the unreachable half is a row
// nothing can hold shut — reverting it would have left every test green.
export function packet_service_text(ps, plmn)
{
	// a scalar here is not a packet-service object, and reading a property off
	// one THROWS in ucode — which would abort the CLI mid-status
	if (type(ps) != 'object')
		return null;

	let bits = [];
	let fr = frequency_range(ps.frequency_range);

	if (fr)
		push(bits, fr);

	let tai = tai_text(ps.tai, plmn);

	if (tai)
		push(bits, sprintf('attach TAI %s', tai));

	return length(bits) ? join(' · ', bits) : null;
};

export function reg_text(m)
{
	let r = m.registration;

	if (m.state == 'SIM_BLOCKED')
		return sprintf('SIM blocked: %s%s', m.sim_block?.reason ?? '?',
			m.sim_block?.retries != null ? sprintf(' (%d retries left)', m.sim_block.retries) : '');

	if (r?.registration == 1 || (type(r?.radio_ifs) == 'array' && length(r.radio_ifs))) {
		// the modem's own word for how 5G is attached, beside the derived one
		let sub = data_subclass(m.packet_service?.data_subclass);

		return sprintf('%s%s%s%s', fmt_plmn(r), r.roaming ? ', roaming' : '',
			m.rat ? sprintf(', %s', m.rat) : '',
			sub ? sprintf(' · %s', sub) : '');
	}

	// WHY IT IS NOT REGISTERED, and the attach is a second, independent answer
	// to that: a wrong attach APN registers the radio and never attaches, so the
	// reject cause is empty and only the attach carries the reason. The CLI said
	// a bare "not registered" in exactly the case somebody runs it to find out.
	let why = [];

	if (m.registration_detail?.reject_text)
		push(why, m.registration_detail.reject_text);

	let ai = m.attach_info;

	if (ai?.nw_error_text)
		push(why, sprintf('attach: %s', ai.nw_error_text));
	else if (ai?.ceer_text)
		push(why, sprintf('attach: %s', ai.ceer_text));
	else if (ai?.state_text)
		push(why, sprintf('attach: %s', ai.state_text));

	return length(why)
		? sprintf('not registered: %s', join(' · ', why))
		: 'not registered';
};

// --- collectd exec feed ------------------------------------------------------

// The cadence floor, and the reason for it. `modem_signal` keeps wwand's
// adaptive fast-telemetry loop warm (daemon.uc calls modem.watch()); that loop
// polls the modem at 1 Hz and decays 6 s after the last request
// (modem_common.uc:1348, :1041). One sample therefore costs ~6 s of 1 Hz modem
// traffic, so the duty cycle is 6/interval: 10 % at 60 s, 20 % at 30 s, 60 % at
// 10 s — and at 6 s or below the loop NEVER decays and the modem is polled
// around the clock. A global `Interval 10` in collectd.conf would do exactly
// that without anyone noticing, so it is raised rather than obeyed.
export const COLLECTD_MIN_INTERVAL = 30;

// The card's ISD-R about itself (status `euicc`, daemon probe_euicc) in one
// line, or null when nothing was read. Which IPA runs an SGP.32 card is the
// part worth a line: with its own (IPAe) in charge the router has no ES10
// access, and `esim profiles` failing with 6985 is then expected, not a fault —
// until `option ipa_mode 'ipad'` declares the router's IPA (sim.uc declare_ipad).
export function euicc_text(e)
{
	if (type(e) != 'object' || (!e.sgp32 && !e.svn))
		return null;

	let base = e.svn ? sprintf('SGP.22 %s', e.svn) : null;

	if (!e.sgp32)
		return base;

	let ipa = (e.ipa == 'ipae') ? 'IPA in the card (IPAe) — no ES10 from the router (option ipa_mode \'ipad\')'
		: (e.ipa == 'ipad') ? 'IPA on the device (IPAd)'
		: 'IPA unknown';

	return sprintf('SGP.32 IoT%s · %s', base ? sprintf(' (on %s)', base) : '', ipa);
};

// The recovery ladder in one line, or null when there is nothing to say (armed
// and no failed attempts). `ubus call wwand status` has carried this since the
// arming gate existed, but the CLI people paste into issues never printed it —
// so a reporter told to "look at wwandctl status" for `unarmed_reset` found no
// such line (evidence: ddimension/wwand#40). The unarmed case names the ONE
// thing that can still happen on its own and when, because "not armed" alone
// reads as "nothing will ever happen", which on a board with a reset line is
// no longer true. The pulse is due by time since the outage began
// (`unarmed_reset_after`), so it is stated in seconds, not attempts.
export function recovery_text(r)
{
	if (type(r) != 'object')
		return null;

	let n = +(r.attempts ?? 0);

	// a subscription change holds the card-resetting rungs back; without
	// saying so, "next: modem_reset at 16 (in 0)" reads as overdue
	let hold = (+(r.card_hold ?? 0) > 0)
		? sprintf(' · card-resetting steps held for %d min (subscription changed)',
			int((+r.card_hold + 59) / 60)) : '';

	if (r.armed) {
		if (!n)
			return length(hold) ? sprintf('armed%s', hold) : null;

		let nx = r.next;

		return sprintf('armed · %d failed attempt%s%s%s', n, (n == 1) ? '' : 's',
			nx ? sprintf(' · next: %s at %d%s', nx.action, nx.at,
			             nx.in ? sprintf(' (in %d)', nx.in) : '') : '', hold);
	}

	let tail = (r.unarmed_reset == 'available')
		? ((r.unarmed_reset_in != null && r.unarmed_reset_in > 0)
			? sprintf(' · reset-line pulse in %d s', r.unarmed_reset_in)
			: (r.unarmed_reset_in != null)
				? ' · reset-line pulse on the next failed attempt'
				: ' · reset-line pulse available')
		: (r.unarmed_reset == 'spent')
			? ' · reset-line pulse already used this outage'
			: (r.unarmed_reset_off == 'disabled')
				? ' · nothing physical until the control channel answers (unarmed_reset_after 0)'
				: (r.unarmed_reset_off == 'no_reset_gpio' && r.board_reset_gpio)
					? sprintf(' · nothing physical until the control channel answers (the board\'s reset line %s is used only by an explicit reset; set reset_gpio on this modem for the automatic pulse)', r.board_reset_gpio)
				: (r.unarmed_reset_off == 'no_reset_gpio')
					? ' · nothing physical until the control channel answers (no reset_gpio assigned to this modem)'
					: ' · nothing physical until the control channel answers';

	return sprintf('NOT armed (never answered in this protocol) · %d failed attempt%s%s',
		n, (n == 1) ? '' : 's', tail);
};

// The `radio` line of a modem held by a plugin, or null when none holds it.
// `m` is a status() modem: radio_held is "<plugin>: <reason>", and that
// plugin's own status row usually carries the same reason, so the line then
// names the plugin and leaves the reason to its row — printed twice, the two
// read as two different problems. radio_hold_error means the hold is NOT in
// force (the modem cannot switch its radio off), which "off" would hide.
export function radio_text(m)
{
	if (!m?.radio_held)
		return null;

	let who = match(m.radio_held, /^([^:]+): (.*)$/);
	let dup = who && length(filter(m.plugins ?? [],
		(r) => index(r?.text ?? '', who[2]) >= 0)) > 0;
	let why = dup ? sprintf('held by %s (below)', who[1]) : m.radio_held;

	return m.radio_hold_error
		? sprintf('ON although held — %s; %s', m.radio_hold_error, why)
		: sprintf('off — %s', why);
};

export function collectd_interval(want)
{
	let n = +(want ?? 0);

	if (n != n || n <= 0)          // absent or unparsable -> collectd's own default
		return 60;

	return (n < COLLECTD_MIN_INTERVAL) ? COLLECTD_MIN_INTERVAL : int(n);
};

// One modem's PUTVAL lines.
//
// Types checked against collectd 5.12.0 types.db:
//   signal_power   GAUGE U:0    dBm/dB, always <= 0   (rsrp, rscp, rssi, rsrq, ecio)
//   temperature    GAUGE U:U
//   gauge          GAUGE U:U
// SINR is deliberately NOT `signal_quality` (min 0, would drop every negative
// reading) and NOT `signal_power` (max 0, would drop every positive one): it
// runs roughly -20..+30 dB, so either bound silently discards half its range.
//
// `-32768` is the i16 "not measured" sentinel, filtered on the RAW value with
// the codec's own rule rather than a dBm floor — snr is in 0.1 dB, so a genuine
// -15 dB is -150 and a display heuristic like fmt_sig's `> -140` would throw it
// away. A sentinel reaching RRD is worse than no value at all: it is a real
// data point at -32768 that flattens every graph sharing its scale.
// carrier_counts(cells): aggregated carriers and their summed bandwidth, per
// leg -> { lte: {n, mhz}, nr: {n, mhz} }.
//
// THE SAME RULE THE LuCI GRAPH DRAWS (luci-app-wwand format.js carrierSample),
// deliberately, because a number in an RRD and the line on the status page
// disagreeing is worse than either being absent: an SCC that is configured but
// not activated carries nothing and is not counted; a modem that reports no
// carrier list at all still has its serving cell; and the 5G leg counts only
// while it is actually serving, since a 5G-capable modem parked on LTE still
// reports the NR band it can see (HW-observed on an RG502QEA, 2026-09-12).
export function carrier_counts(cells)
{
	let out = { lte: { n: 0, mhz: 0, have_mhz: false },
	            nr:  { n: 0, mhz: 0, have_mhz: false } };
	let srv = cells?.serving ?? {};

	for (let c in (cells?.ca ?? [])) {
		// `rat` where the producer sets it; the role text is the fallback,
		// because the Fibocom telemetry has said 'PCC NR' in the role since
		// before there was a `rat` field and an installed base still answers
		// that way. Same two-step in the LuCI graph, deliberately.
		let leg = out[(c?.rat == 'nr' ||
		               (c?.rat == null && index(uc(c?.role ?? ''), 'NR') >= 0)) ? 'nr' : 'lte'];

		if (c?.role == 'SCC' && c?.state != null && c.state != 2)
			continue;

		leg.n++;

		if (c?.bandwidth_mhz != null) {
			leg.mhz += c.bandwidth_mhz;
			leg.have_mhz = true;
		}
	}

	if (!out.lte.n && srv.lte) {
		out.lte.n = 1;

		if (srv.lte.bandwidth_mhz != null) {
			out.lte.mhz = srv.lte.bandwidth_mhz;
			out.lte.have_mhz = true;
		}
	}

	if (!out.nr.n && srv.nr && cells?.dsd?.nr) {
		out.nr.n = 1;

		if (srv.nr.bandwidth_mhz != null) {
			out.nr.mhz = srv.nr.bandwidth_mhz;
			out.nr.have_mhz = true;
		}
	}

	return out;
};

export function collectd_lines(host, modem, sig, m, interval, cells)
{
	let out = [];

	// THE SENTINEL TYPE IS PER FIELD, not per struct. QMI decodes the LTE/WCDMA/
	// GSM RSSI and the LTE RSRQ as i8 (sentinel -128) and rsrp/snr/ecio/
	// nr5g_rsrq as i16 (sentinel -32768) — see codec/schema/nas.uc:239-245. A
	// blanket i16 test therefore lets an unavailable -128 through as a genuine
	// -128 dBm reading, which is the exact failure this filter exists to
	// prevent. (-128 is below any real RSSI floor, so the i8 test costs nothing
	// on the AT/MBIM paths where the value was parsed from text rather than
	// decoded from a TLV.)
	// The widths, straight from codec/schema/nas.uc: GET_SIGNAL_INFO decodes the
	// LTE block as { rssi i8, rsrq i8, rsrp i16, snr i16 } (:114), WCDMA as
	// { rssi i8, ecio i16 } (:113), gsm_rssi as i8 (:112), and everything 5G as
	// i16 (:116 and the NR cell blocks). Guessing with a fallback does not work
	// — an i8 sentinel of -128 passes the i16 test and comes out as a reading.
	const WIDTH = {
		lte:   { rssi: 'i8',  rsrq: 'i8',  rsrp: 'i16', snr: 'i16', ecio: 'i16' },
		wcdma: { rssi: 'i8',  rsrq: 'i8',  rsrp: 'i16', snr: 'i16', ecio: 'i16' },
		nr5g:  { rssi: 'i16', rsrq: 'i16', rsrp: 'i16', snr: 'i16', ecio: 'i16' },
	};

	let val = (v, w) => tlv.is_unavailable(v, w ?? 'i16') ? null : v;

	let put = (type, inst, v) => {
		if (v == null)
			return;

		push(out, sprintf('PUTVAL "%s/wwand-%s/%s-%s" interval=%d N:%s',
			host, modem, type, inst, interval, sprintf('%.3f', v)));
	};

	// one series per radio technology, never a single line that changes meaning
	// when the modem switches — the same rule the LuCI graph follows
	let tagged = 0;

	for (let rat, b in { lte: sig?.lte, nr5g: sig?.nr5g, wcdma: sig?.wcdma }) {
		if (!b)
			continue;

		let w = WIDTH[rat] ?? {};

		put('signal_power', sprintf('rsrp_%s', rat), val(b.rsrp, w.rsrp) ?? val(b.rscp, w.rsrp));
		put('signal_power', sprintf('rsrq_%s', rat), val(b.rsrq, w.rsrq));
		put('signal_power', sprintf('ecio_%s', rat), val(b.ecio, w.ecio));

		let rssi = val(b.rssi, w.rssi);

		if (rssi != null) {
			put('signal_power', sprintf('rssi_%s', rat), rssi);
			tagged++;
		}

		let snr = val(b.snr, w.snr);

		if (snr != null)
			put('gauge', sprintf('sinr_%s', rat), snr / 10.0);
	}

	// 2G has no struct of its own — just a band RSSI beside the others
	let gsm = val(sig?.gsm_rssi, 'i8');

	if (gsm != null) {
		put('signal_power', 'rssi_gsm', gsm);
		tagged++;
	}

	// the untagged band RSSI, and only when NO radio claimed one — counted
	// rather than spot-checked against two RATs, so a technology added later
	// cannot let the same measurement land in two files under two names
	if (!tagged)
		put('signal_power', 'rssi', val(sig?.rssi, 'i8'));

	// NR RSRQ arrives top-level on some firmware rather than inside nr5g
	put('signal_power', 'rsrq_nr5g', val(sig?.nr5g_rsrq, 'i16'));

	// aggregation, so the RRD carries what the live graph only keeps for the
	// minutes a browser is open — the long-term half of ddimension/wwand#14.
	// `cells` is optional: a caller that does not fetch it simply records no
	// aggregation, rather than recording a zero that would read as "stopped
	// aggregating".
	if (cells != null) {
		let ca = carrier_counts(cells);

		for (let leg, v in ca) {
			if (v.n)
				put('gauge', sprintf('carriers_%s', leg), v.n);

			if (v.have_mhz)
				put('gauge', sprintf('bandwidth_%s', leg), v.mhz);
		}
	}

	// from status(), which costs no modem traffic at all
	put('temperature', 'modem', m?.temperature?.celsius);
	put('gauge', 'registered', (m?.state == 'READY') ? 1 : 0);
	put('gauge', 'attempts', +(m?.attempts ?? 0));
	put('gauge', 'proto_errors', +(m?.proto_errors ?? 0));

	return out;
};

// Cell/frequency lock read-back for the CLI, mirroring luci-app-wwand's
// fmt.fmtLocks (format.js:645) so the two surfaces spell the same thing.
//
// The CLI printed `%J` of whatever the daemon held, which on an EC200A came out
// as `locks lte={ "enabled": false, "values": [ 0, 0 ] }` — raw JSON at the
// user, and worse, a lock reported on a modem that is not locked to anything
// (ddimension/wwand#19). A DISARMED lock is not a lock: "locks" should not list
// something the modem is not locked to.
//
// Daemon shape: { lte: { enabled, values: [earfcn, pci, …] },
//                 nr5g: { enabled, values: [pci, arfcn, scs, band, …] } }
// Rendered in the colon spelling the lock editor accepts. Returns null when
// nothing is armed, so the caller can omit the line entirely.
//
// The fidelity claim is about THE SHAPES THE DAEMON EMITS, not about matching
// JavaScript's string coercion for shapes that cannot arrive: a review noted
// that a composite inside `values` would print `[ 1, 2 ]` here and `1,2` there,
// and an object `{ }` against `[object Object]`. Both are unreachable over
// ubus/JSON from this producer, and reproducing `[object Object]` would be
// faithful to JS while being worse to read. Not done on purpose.
export function fmt_locks(locks)
{
	// a lock container is an object; a scalar here is not "no locks", it is a
	// caller error, and reading locks.lte off it would throw rather than say so
	if (!locks || type(locks) != 'object')
		return null;

	let out = [];

	let group = (l, width, label) => {
		if (!l)
			return;

		// NOTE the object test comes first: unlike the JS this mirrors, ucode
		// THROWS on a property read off ANY scalar — boolean, integer, double,
		// string — so `l.enabled` on the bare `{ lte: true }` shape is not
		// merely undefined, it ends the process.
		//
		// The check itself is loose on purpose: the daemon emits a real boolean
		// today, but an `enabled: 0` from a future producer must skip too.
		if (type(l) == 'object' && l.enabled != null && !l.enabled)
			return;

		// the payload arrives in more shapes than { values: [...] }; reading
		// only `.values` would render every other one as a bare "armed" and
		// silently drop what the lock actually holds.
		let v;

		if (l === true)
			v = [];
		else if (type(l) == 'array')
			v = l;
		else if (type(l) != 'object')
			v = [ l ];
		else if (type(l.values) == 'array')
			v = l.values;
		else if (l.values != null)
			v = [ l.values ];
		else {
			v = [];
			for (let kk, vv in l)
				if (kk != 'enabled')
					push(v, sprintf('%s=%s', kk, vv));
			width = 0;   // k=v pairs are not positional
		}

		let items = [];

		if (width && length(v) && length(v) % width == 0)
			for (let i = 0; i < length(v); i += width)
				push(items, join(':', slice(v, i, i + width)));
		else if (length(v))
			push(items, join(', ', v));

		push(out, length(items) ? sprintf('%s %s', label, join(', ', items))
		                        : sprintf('%s armed', label));
	};

	group(locks.lte, 2, 'LTE');
	group(locks.nr5g, 4, 'NR5G');

	// anything the daemon grows later is shown rather than silently dropped,
	// just without a specific spelling
	for (let k, v in locks)
		if (k != 'lte' && k != 'nr5g')
			group(v, 0, k);

	return length(out) ? join(' · ', out) : null;
};

// `wwandctl select <mcc> <mnc>` -> the modem_set_network_selection args, or
// null when either is not a number. The ubus policy declares mcc and mnc as
// INTEGERS and ucode refuses an argument of another blob type outright
// (lib/ubus.c:2377-2385, ucode 2026.07.09~b885dd0f) — the argv strings sent
// as they are made every manual selection fail with "Invalid argument". The
// width is taken from the string first: `310 030` and `310 30` are different
// operators, and the integer no longer knows which one was typed.
export function select_args(modem, mcc, mnc)
{
	if (!match(mcc ?? '', /^[0-9]{3}$/) || !match(mnc ?? '', /^[0-9]{2,3}$/))
		return null;

	return { modem: modem, mode: 'manual', mcc: +mcc, mnc: +mnc,
	         mnc_digits: length(mnc) };
};

// --- SMS (wwandctl sms, wwandctl sms-delete) ---------------------------------

// The storage slots of one listed message, as `sms-delete` takes them back:
// `4` for a single part, `4,5` for a concatenated one. A joined multi-part
// message carries `indexes` and no `index` (sms.uc), and `%d` of the missing
// one printed 0 for every such message (ddimension/wwand#94).
export function sms_slots(m)
{
	let idx = (type(m?.indexes) == 'array' && length(m.indexes)) ? m.indexes
		: (m?.index != null ? [ m.index ] : []);

	return length(idx) ? join(',', idx) : '?';
};

// `sms-delete [SM|ME] <index>[,<index>...]` (the modem already taken off) ->
// the modem_sms_delete args, or null when it is not that shape. The storage
// defaults to SM like `wwandctl sms`, so the numbers a listing printed delete
// what it showed. Always sent as `indices`: slot 0 is a real slot on QMI
// (the report in ddimension/wwand#94 lists one in ME), and the daemon takes
// slot 0 only from a list — a bare `index` 0 is what an empty LuCI selection
// sends as its placeholder (simops modem_sms_delete).
export function sms_delete_args(modem, rest)
{
	let r = [ ...(rest ?? []) ];
	let storage = (r[0] == 'SM' || r[0] == 'ME') ? shift(r) : 'SM';
	let idx = [];

	for (let a in r)
		for (let s in split(a, ',')) {
			if (s == '')
				continue;

			if (!match(s, /^[0-9]+$/))
				return null;

			push(idx, +s);
		}

	return length(idx) ? { modem: modem, storage: storage, indices: idx } : null;
};

// --- raw QMI / MBIM (wwandctl qmi, wwandctl mbim) ----------------------------

// QMI service ids by libqmi's names (QmiService, qmi-enums.h:102-154, libqmi
// 1.38.0), lower case. Only the ones a QMUX frame can address: its service
// field is one byte, so SSC (0x190) and IMSDCM (0x302), QRTR-only, are left
// out. CTL is in the table so that naming it gets the daemon's refusal, not
// "unknown service".
const QMI_SERVICES = {
	ctl: 0x00, wds: 0x01, dms: 0x02, nas: 0x03, qos: 0x04, wms: 0x05,
	pds: 0x06, auth: 0x07, at: 0x08, voice: 0x09, cat2: 0x0a, uim: 0x0b,
	pbm: 0x0c, qchat: 0x0d, rmtfs: 0x0e, test: 0x0f, loc: 0x10, sar: 0x11,
	ims: 0x12, adc: 0x13, csd: 0x14, mfs: 0x15, time: 0x16, ts: 0x17,
	tmd: 0x18, sap: 0x19, wda: 0x1a, tsync: 0x1b, rfsa: 0x1c, csvt: 0x1d,
	qcmap: 0x1e, imsp: 0x1f, imsvt: 0x20, imsa: 0x21, coex: 0x22, pdc: 0x24,
	stx: 0x26, bit: 0x27, imsrtp: 0x28, rfrpe: 0x29, dsd: 0x2a, ssctl: 0x2b,
	dpm: 0x2f, cat: 0xe0, rms: 0xe1, oma: 0xe2, fox: 0xe3, fota: 0xe6,
	gms: 0xe7, gas: 0xe8, atr: 0xed,
};

// QMI protocol error names (QmiProtocolError nicks, qmi-errors.h:230-354,
// libqmi 1.38.0). The number alone is what a log or an issue quotes, and
// nobody remembers which one 26 is.
const QMI_ERRORS = {
	'0': 'None', '1': 'MalformedMessage', '2': 'NoMemory', '3': 'Internal',
	'4': 'Aborted', '5': 'ClientIdsExhausted',
	'6': 'UnabortableTransaction', '7': 'InvalidClientId',
	'8': 'NoThresholdsProvided', '9': 'InvalidHandle',
	'10': 'InvalidProfile', '11': 'InvalidPinId', '12': 'IncorrectPin',
	'13': 'NoNetworkFound', '14': 'CallFailed', '15': 'OutOfCall',
	'16': 'NotProvisioned', '17': 'MissingArgument',
	'19': 'ArgumentTooLong', '22': 'InvalidTransactionId',
	'23': 'DeviceInUse', '24': 'NetworkUnsupported',
	'25': 'DeviceUnsupported', '26': 'NoEffect', '27': 'NoFreeProfile',
	'28': 'InvalidPdpType', '29': 'InvalidTechnologyPreference',
	'30': 'InvalidProfileType', '31': 'InvalidServiceType',
	'32': 'InvalidRegisterAction', '33': 'InvalidPsAttachAction',
	'34': 'AuthenticationFailed', '35': 'PinBlocked',
	'36': 'PinAlwaysBlocked', '37': 'UimUninitialized',
	'38': 'MaximumQosRequestsInUse', '39': 'IncorrectFlowFilter',
	'40': 'NetworkQosUnaware', '41': 'InvalidQosId',
	'42': 'RequestedNumberUnsupported', '43': 'InterfaceNotFound',
	'44': 'FlowSuspended', '45': 'InvalidDataFormat', '46': 'GeneralError',
	'47': 'UnknownError', '48': 'InvalidArgument', '49': 'InvalidIndex',
	'50': 'NoEntry', '51': 'DeviceStorageFull', '52': 'DeviceNotReady',
	'53': 'NetworkNotReady', '54': 'WmsCauseCode',
	'55': 'WmsMessageNotSent', '56': 'WmsMessageDeliveryFailure',
	'57': 'WmsInvalidMessageId', '58': 'WmsEncoding',
	'59': 'AuthenticationLock', '60': 'InvalidTransition',
	'61': 'NotMcastInterface', '62': 'MaximumMcastRequestsInUse',
	'63': 'InvalidMcastHandle', '64': 'InvalidIpFamilyPreference',
	'65': 'SessionInactive', '66': 'SessionInvalid',
	'67': 'SessionOwnership', '68': 'InsufficientResources',
	'69': 'Disabled', '70': 'InvalidOperation', '71': 'InvalidQmiCommand',
	'72': 'WmsTPduType', '73': 'WmsSmscAddress',
	'74': 'InformationUnavailable', '75': 'SegmentTooLong',
	'76': 'SegmentOrder', '77': 'BundlingNotSupported',
	'78': 'OperationPartialFailure', '79': 'PolicyMismatch',
	'80': 'SimFileNotFound', '81': 'ExtendedInternal',
	'82': 'AccessDenied', '83': 'HardwareRestricted', '84': 'AckNotSent',
	'85': 'InjectTimeout', '90': 'IncompatibleState', '91': 'FdnRestrict',
	'92': 'SupsFailureCase', '93': 'NoRadio', '94': 'NotSupported',
	'95': 'NoSubscription', '96': 'CardCallControlFailed',
	'97': 'NetworkAborted', '98': 'MsgBlocked',
	'100': 'InvalidSessionType', '101': 'InvalidPbType', '102': 'NoSim',
	'103': 'PbNotReady', '104': 'PinRestriction', '105': 'Pin1Restriction',
	'106': 'PukRestriction', '107': 'Puk2Restriction',
	'108': 'PbAccessRestricted', '109': 'PbDeleteInProgress',
	'110': 'PbTextTooLong', '111': 'PbNumberTooLong',
	'112': 'PbHiddenKeyRestriction', '113': 'PbNotAvailable',
	'114': 'DeviceMemoryError', '115': 'NoPermission', '116': 'TooSoon',
	'117': 'TimeNotAcquired', '118': 'OperationInProgress',
	'388': 'FwWriteFailed', '389': 'FwInfoReadFailed',
	'390': 'FwFileNotFound', '391': 'FwDirNotFound',
	'392': 'FwAlreadyActivated', '393': 'FwCannotGenericImage',
	'400': 'FwFileOpenFailed', '401': 'FwUpdateDiscontinuousFrame',
	'402': 'FwUpdateFailed', '61441': 'CatEventRegistrationFailed',
	'61442': 'CatInvalidTerminalResponse',
	'61443': 'CatInvalidEnvelopeCommand',
	'61444': 'CatEnvelopeCommandBusy', '61445': 'CatEnvelopeCommandFailed',
};

// "26", "0x1a" -> 26; anything else -> null. One parser for every number on
// these command lines, because message ids are written in hex everywhere
// (libqmi's JSON, the QMI documents) and TLV types as often in decimal.
export function raw_num(s)
{
	if (type(s) != 'string')
		return null;

	if (match(s, /^0[xX][0-9a-fA-F]+$/))
		return hex(substr(s, 2));

	if (match(s, /^[0-9]+$/))
		return +s;

	return null;
};

// a QMI service by name (nas, uim, ...) or number -> id, or null
export function qmi_service_id(s)
{
	let id = QMI_SERVICES[lc(s ?? '')];

	return (id != null) ? id : raw_num(s);
};

// The request TLVs from `TYPE=HEX` arguments, packed the way they go on the
// wire: type (u8), length (u16, LITTLE endian), value — the one place a hand
// typist gets it wrong, so it is built here, not typed. The value may carry
// ':' or ' ' between bytes. -> { payload: hex } or { error: text }.
export function qmi_raw_payload(args)
{
	let out = '';

	for (let a in (args ?? [])) {
		let m = match(a, /^([^=]+)=(.*)$/);
		let t = m ? raw_num(m[1]) : null;

		if (t == null || t > 255)
			return { error: sprintf('%J is not TYPE=HEX (type 0..255)', a) };

		let v = lc(replace(m[2], /[: ]/g, ''));

		if (!match(v, /^([0-9a-f]{2})*$/))
			return { error: sprintf('%J: the value is not whole bytes of hex', a) };

		let n = length(v) / 2;

		if (n > 0xffff)
			return { error: sprintf('%J: a TLV holds at most 65535 bytes', a) };

		out += sprintf('%02x%02x%02x%s', t, n & 0xff, n >> 8, v);
	}

	return { payload: out };
};

// "0a0b0c..." -> "0a 0b 0c ...", wrapped at 16 bytes and indented by `ind`
// from the second line on
function hex_bytes(h, ind)
{
	let lines = [];

	for (let i = 0; i < length(h ?? ''); i += 32) {
		let row = [];

		for (let j = i; j < i + 32 && j < length(h); j += 2)
			push(row, substr(h, j, 2));

		push(lines, join(' ', row));
	}

	return length(lines) ? join('\n' + ind, lines) : '(empty)';
}

// ubus modem_qmi_raw's answer as text: the result first, then each TLV in
// wire order. The result TLV (0x02) is printed as a TLV too — the line
// above already says what it means, and hiding it would make the dump
// disagree with a capture of the same frame.
export function qmi_raw_text(res)
{
	let out = [];

	if (res?.result == null)
		push(out, 'result   (no result TLV)');
	else if (res.result == 0)
		push(out, 'result   success');
	else
		push(out, sprintf('result   failure, error %d (0x%04x) %s', res.error_code ?? -1,
			res.error_code ?? 0, QMI_ERRORS[sprintf('%d', res.error_code ?? -1)] ?? 'unknown'));

	for (let t in (res?.tlvs ?? []))
		push(out, sprintf('tlv 0x%02x %5d  %s', t.type, length(t.value) / 2,
			hex_bytes(t.value, '               ')));

	if (res?.truncated)
		push(out, '(the last TLV claims more bytes than the frame carried)');

	return join('\n', out);
};

// ubus modem_mbim_raw's answer as text
export function mbim_raw_text(res)
{
	return sprintf('status   %d %s\ninfo %5d  %s', res?.status ?? -1, res?.status_name ?? '',
		length(res?.info ?? '') / 2, hex_bytes(res?.info, '           '));
};
