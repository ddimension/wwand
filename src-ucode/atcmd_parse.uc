// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — vendor AT response parsers (volatile per-firmware pieces split from
// atcmd.uc, which re-exports them). Each parser takes the reply's `lines` array
// and returns plain data (null/[] when nothing usable). Covered by test_atcmd.

'use strict';

import * as ratmod from 'wwand.codec.schema.rat';

// parse an AT+QNWLOCK read response into the lock state. Quectel formats:
//   +QNWLOCK: "common/4g",<num_of_cells>[,<earfcn>,<pci>[,...]]
//   +QNWLOCK: "common/4g_ext",<num_of_cells>[,<cell_list>]
//   (the count reads as `enabled` here: 0 cells = no lock)
//   +QNWLOCK: "common/5g",0                         (no 5G lock)
//   +QNWLOCK: "common/5g",<pci>,<arfcn>,<scs>,<band>  (locked: NO enable
//     field — RG502Q-EA, 2026-11-17; read as enabled, values = all four)
//   +QNWLOCK: "common/5g",<enable>,<pci>,<arfcn>,<scs>,<band>  (the form the
//     Quectel note gives; also read)
// returns { scope, enabled, values:[...] } for the first matching line, or null
// when the modem answered with no lock line (unsupported / empty).
export function parse_qnwlock(lines)
{
	for (let l in (lines ?? [])) {
		let m = match(l, /\+QNWLOCK:\s*"([^"]+)",([0-9]+)(.*)/);

		if (!m)
			continue;

		let rest = replace(trim(m[3]), /^,/, '');
		let vals = length(rest) ? map(split(rest, ','), (x) => +trim(x)) : [];

		// the locked 5G read without an enable field: the leading number is
		// the PCI, and PCI 0 is a valid cell, not "off"
		if (m[1] == 'common/5g' && length(vals) == 3)
			return { scope: m[1], enabled: true, values: [ +m[2], ...vals ] };

		return { scope: m[1], enabled: +m[2] > 0, values: vals };
	}

	return null;
};

// LTE downlink bandwidth in resource blocks -> MHz (E-UTRA transmission BW)
const RB_MHZ = { '6': 1.4, '15': 3, '25': 5, '50': 10, '75': 15, '100': 20 };

// parse AT+QCAINFO response lines into the active carriers. Quectel format:
//   +QCAINFO: "PCC",<earfcn>,<rb>,"LTE BAND <n>",<ul>,<pci>[,<rsrp>,<rsrq>,...]
//   +QCAINFO: "SCC",<earfcn>,<rb>,"LTE BAND <n>",<state>,<pci>[,...]
//   +QCAINFO: "PCC"/"SCC",<arfcn>,<bw>,"NR5G BAND n<n>",<scs>,<pci>
// returns [ { rat, role, earfcn, rb, bandwidth_mhz, band, pci }, ... ]
//
// THE 5G ROWS USED TO BE DROPPED ON THE FLOOR. The band token was matched as
// `BAND\s*([0-9]+)`, and a 5G band is written `n78` — so every NR5G row failed
// the match and vanished without a trace, on a command whose whole purpose is
// to enumerate the aggregated carriers. Under EN-DC that is most of the answer:
// the LTE anchor and up to four more carriers were counted and the 5G ones were
// not, which reads as a modem that stopped aggregating the moment it went 5G.
//
// `band` therefore stays the STRING the modem wrote ('20', 'n78'), not a
// number: 20 and n20 are different bands and folding them into one integer
// would make them indistinguishable downstream. `rat` says which is which.
//
// BANDWIDTH IS ONLY CONVERTED FOR LTE. Field 3 is a resource-block count on the
// LTE rows (50 RB = 10 MHz, RB_MHZ above); on the NR5G rows the same position
// is documented as a bandwidth, and the unit is not something to guess at from
// a manual this tree does not carry — putting an NR row through RB_MHZ would
// turn a 100 MHz carrier into 20 MHz and look plausible doing it. So it is left
// null until an EN-DC modem is on hand to settle it, and the aggregate-
// bandwidth graph simply has nothing to add for the 5G leg. A missing number is
// recoverable; a confidently wrong one is not.
// Quectel spells the secondary-cell state in words where QMI reports the
// QmiNasScellState enum (0 deconfigured, 1 deactivated, 2 activated). Mapped
// onto the QMI numbers so every consumer applies ONE rule to both producers
// rather than each learning both vocabularies. An unrecognised token yields
// null — unknown, which downstream counts (a carrier the modem listed and would
// not name a state for is more likely in use than not).
function scc_state(tok)
{
	switch (uc(tok ?? '')) {
	case 'DECONFIGURED': return 0;
	case 'DEACTIVATED':  return 1;
	case 'DEACTIVE':     return 1;
	case 'ACTIVATED':    return 2;
	case 'ACTIVE':       return 2;
	}

	return match(tok, /^[0-9]+$/) ? +tok : null;
}

export function parse_qcainfo(lines)
{
	let out = [];

	for (let l in (lines ?? [])) {
		let m = match(l, /\+QCAINFO:\s*"(PCC|SCC)",([0-9]+),([0-9]+),"([A-Za-z0-9 ]*)BAND\s*(n?[0-9]+)","?([A-Za-z0-9]*)"?,([0-9]+)/);

		if (!m)
			continue;

		let nr = (index(uc(m[4]), 'NR5G') >= 0) || (substr(m[5], 0, 1) == 'n');

		push(out, {
			rat:           nr ? 'nr' : 'lte',
			role:          m[1],
			earfcn:        +m[2],
			rb:            +m[3],
			bandwidth_mhz: nr ? null : (RB_MHZ[m[3]] ?? null),
			band:          m[5],
			// The field after the band means different things per row: an
			// uplink flag on an LTE PCC, the sub-carrier spacing on ANY NR row,
			// and on an LTE SCC the CELL STATE — which is the one that matters,
			// because a secondary cell can be listed while carrying nothing.
			// It was captured by `[^,]*` and thrown away, so a DECONFIGURED
			// carrier counted as an aggregated one: an extra carrier and its
			// bandwidth added to a link that was not using it.
			//
			// `!nr` is load-bearing: an NR SCC puts its SCS in that position,
			// and reading it as a state files "SCS 1" as "deactivated" — which
			// would then subtract a real 5G carrier from the count.
			...((m[1] == 'SCC' && !nr) ? { state: scc_state(m[6]) } : {}),
			pci:           +m[7],
		});
	}

	return out;
};

// Downlink bandwidth index (Quectel QENG/servingcell) -> MHz. TWO TABLES: the
// NR5G rows carry a <NR_DL_bandwidth> in the same position as LTE's <dlbw> and
// it is a DIFFERENT enumeration. Running NR through the LTE table rendered
// index 0 as 1.4 MHz — a bandwidth NR does not have — index 3 as 10 instead of
// 20, and everything from 6 up (40-400 MHz, the usual 5G values) as null. The
// numbers looked plausible and were wrong, which is the failure parse_qcainfo
// refuses twenty lines up. Both tables per the Quectel RG50xQ & RM5xxQ AT
// Commands Manual V1.2, pp. 104-105.
const BW_IDX_MHZ = { '0': 1.4, '1': 3, '2': 5, '3': 10, '4': 15, '5': 20 };
const NR_BW_IDX_MHZ = {
	'0': 5,   '1': 10,  '2': 15,  '3': 20,  '4': 25,
	'5': 30,  '6': 40,  '7': 50,  '8': 60,  '9': 70,
	'10': 80, '11': 90, '12': 100, '13': 200, '14': 400,
};

// parse AT+QENG="servingcell" into the serving LTE cell and any NR5G carrier.
// Quectel formats (field counts vary by firmware; parse defensively):
//   +QENG: "servingcell","<state>"
//   +QENG: "LTE","<dup>",<mcc>,<mnc>,<cid>,<pci>,<earfcn>,<band>,<ulbw>,<dlbw>,
//          <tac>,<rsrp>,<rsrq>,<rssi>,<sinr>,...
//   +QENG: "NR5G-NSA",<mcc>,<mnc>,<pci>,<rsrp>,<sinr>,<rsrq>,<arfcn>,<band>,<dlbw>,<scs>
//   +QENG: "NR5G-SA","<dup>",<mcc>,<mnc>,<cid>,<pci>,<tac>,<arfcn>,<band>,<dlbw>,...
// returns { state, lte: {...}|null, nr: {...}|null }. rsrp/rsrq/sinr are dBm/dB.
export function parse_qeng_servingcell(lines)
{
	let out = { state: null, lte: null, nr: null };
	let num = (s) => (s != null && match(s, /^-?[0-9]+$/)) ? +s : null;
	// QENG reports cell id / TAC as hex strings; decode to a decimal integer
	let hnum = (s) => (s != null && match(s, /^[0-9A-Fa-f]+$/)) ? hex(s) : null;

	for (let l in (lines ?? [])) {
		let m = match(l, /\+QENG:\s*"([^"]+)"(.*)/);

		if (!m)
			continue;

		let kind = m[1];
		let rest = replace(trim(m[2]), /^,/, '');
		let f = map(split(rest, ','), (x) => { x = trim(x); return replace(x, /^"|"$/g, ''); });

		if (kind == 'servingcell') {
			out.state = f[0];

			// newer Quectel 5G modems (RG650E, RM520N, …) put the WHOLE serving
			// cell inline on the servingcell line instead of a separate "LTE"/
			// "NR5G-*" line:
			//   "servingcell",<state>,"LTE","FDD",<mcc>,<mnc>,<cid>,<pci>,
			//     <earfcn>,<band>,<ulbw>,<dlbw>,<tac>,<rsrp>,<rsrq>,<rssi>,<sinr>,…
			// (HW-verified on the RG650E). f[1] carries the RAT here — decode it so
			// band/earfcn survive even when RRC-idle (state NOCONN). The older
			// multi-line branches below still handle modems that split the lines.
			if (f[1] == 'LTE') {
				out.lte = {
					mcc: num(f[3]), mnc: f[4], cid: hnum(f[5]), pci: num(f[6]),
					earfcn: num(f[7]), band: num(f[8]),
					bandwidth_mhz: BW_IDX_MHZ[f[10]] ?? null, tac: hnum(f[11]),
					rsrp: num(f[12]), rsrq: num(f[13]), rssi: num(f[14]), sinr: num(f[15]),
				};
			}
		}
		else if (kind == 'LTE') {
			// f: dup,mcc,mnc,cid,pci,earfcn,band,ulbw,dlbw,tac,rsrp,rsrq,rssi,sinr
			out.lte = {
				mcc: num(f[1]), mnc: f[2], cid: hnum(f[3]), tac: hnum(f[9]),
				band: num(f[6]), earfcn: num(f[5]), pci: num(f[4]),
				bandwidth_mhz: BW_IDX_MHZ[f[8]] ?? null,
				rsrp: num(f[10]), rsrq: num(f[11]), rssi: num(f[12]), sinr: num(f[13]),
			};
		}
		else if (kind == 'NR5G-NSA') {
			// mcc,mnc,pci,rsrp,sinr,rsrq,arfcn,band,dlbw,scs (verified on RG502Q)
			out.nr = {
				mode: 'NSA', mcc: num(f[0]), mnc: f[1], band: num(f[7]),
				arfcn: num(f[6]), pci: num(f[2]),
				bandwidth_mhz: NR_BW_IDX_MHZ[f[8]] ?? null,
				rsrp: num(f[3]), sinr: num(f[4]), rsrq: num(f[5]),
			};
		}
		else if (kind == 'NR5G-SA') {
			// dup,mcc,mnc,cid,pci,tac,arfcn,band,dlbw,rsrp,rsrq,sinr (best-effort:
			// SA layout not verified on hardware yet)
			out.nr = {
				mode: 'SA', mcc: num(f[1]), mnc: f[2], cid: hnum(f[3]),
				tac: hnum(f[5]), band: num(f[7]), arfcn: num(f[6]), pci: num(f[4]),
				bandwidth_mhz: NR_BW_IDX_MHZ[f[8]] ?? null,
				rsrp: num(f[9]), rsrq: num(f[10]), sinr: num(f[11]),
			};
		}
	}

	return out;
};

// parse AT+QENG="neighbourcell" (Quectel) into intra- and inter-frequency LTE
// neighbours. rsrp/rsrq/rssi/srxlev come out in QMI 0.1 dB units (×10) so they
// slot straight into the GET_CELL_LOCATION_INFO lte_intra/lte_inter shape and
// render through the same LuCI sig10 (÷10) path as the QMI set. Quectel format
// (QuecCell AT manual), fields after the RAT tag:
//   +QENG: "neighbourcell intra","LTE",<earfcn>,<pcid>,<rsrq>,<rsrp>,<rssi>,<sinr>,<srxlev>,...
//   +QENG: "neighbourcell inter","LTE",<earfcn>,<pcid>,<rsrq>,<rsrp>,<rssi>,<sinr>,<srxlev>,...
//   +QENG: "neighbourcell","LTE",...            (older firmwares; treated as intra)
// QMI Get Cell Location Info carries NO NR neighbour cells (only the NR serving
// cell), so the NR5G neighbour set comes ONLY from here — the single backend-
// neutral source, run over the shared AT side channel. NR field order varies by
// firmware; the ARFCN (large) is told apart from the PCI (<= 1007) by magnitude.
//   +QENG: "neighbourcell","NR5G",<arfcn>,<pci>,<rsrp>,<rsrq>,<sinr>[,...]
//   +QENG: "neighbourcell","NR5G",<pci>,<rsrp>,<rsrq>,<sinr>[,...]  (no arfcn)
// The trailing fields carry the network's idle-mode reselection parameters
// (SIB3/SIB5), which say why a modem camps where it does:
//   intra: …,<srxlev>,<cell_resel_priority>,<s_non_intra_search>,<thresh_serving_low>,<s_intra_search>
//   inter: …,<srxlev>,<cell_resel_priority>,<threshx_low>,<threshx_high>
// (RG502Q-EA, HW-read 2026-11-21: `"neighbourcell intra","LTE",6300,334,-9,
// -62,-35,-,65,3,62,4,58` / `"neighbourcell inter","LTE",1801,-,-,-,-,-,0,0,12,12`).
// An inter-frequency layer the modem does not measure still comes with its
// parameters and a '-' PCI — exactly the layers a modem never reselects to —
// so they are kept in `layers` even without a cell.
// returns { intra:[{earfcn,pci,rsrq,rsrp,rssi,srxlev}], inter:[…],
//           nr:[{arfcn,pci,rsrp,rsrq,sinr}],
//           layers: { serving: { earfcn, resel_priority, s_non_intra_search,
//                                thresh_serving_low, s_intra_search } | null,
//                     freqs: [ { earfcn, resel_priority, thresh_x_low,
//                                thresh_x_high, cells: [ {pci,rsrq,rsrp,rssi,srxlev} ] } ] } }.
export function parse_qeng_neighbourcell(lines)
{
	let out = { intra: [], inter: [], nr: [], layers: { serving: null, freqs: [] } };
	let freq_of = {};
	let num = (s) => (s != null && match(s, /^-?[0-9]+$/)) ? +s : null;
	let x10 = (s) => { let n = num(s); return (n != null) ? n * 10 : null; };

	for (let l in (lines ?? [])) {
		let mn = match(l, /\+QENG:\s*"neighbourcell[^"]*","NR5G",(.*)/);

		if (mn) {
			let f = map(split(mn[1], ','), (x) => trim(x));
			let f0 = num(f[0]);
			let has_arfcn = (f0 != null && f0 > 3300);   // ARFCN >> max PCI (1007)
			let i = has_arfcn ? 1 : 0;
			let cell = {
				arfcn: has_arfcn ? f0 : null, pci: num(f[i]),
				rsrp: x10(f[i + 1]), rsrq: x10(f[i + 2]), sinr: num(f[i + 3]),
			};
			if (cell.pci != null)
				push(out.nr, cell);
			continue;
		}

		let m = match(l, /\+QENG:\s*"neighbourcell([^"]*)","LTE",(.*)/);

		if (!m)
			continue;

		let scope = trim(m[1]);   // '' | 'intra' | 'inter'
		let f = map(split(m[2], ','), (x) => trim(x));
		// f: earfcn,pcid,rsrq,rsrp,rssi,sinr,srxlev,...
		let cell = {
			earfcn: num(f[0]), pci: num(f[1]),
			rsrq: x10(f[2]), rsrp: x10(f[3]), rssi: x10(f[4]), srxlev: x10(f[6]),
		};

		if (scope == 'inter' && cell.earfcn != null) {
			let key = sprintf('%d', cell.earfcn);
			let fr = freq_of[key];

			if (!fr) {
				fr = freq_of[key] = { earfcn: cell.earfcn, resel_priority: num(f[7]),
				                      thresh_x_low: num(f[8]), thresh_x_high: num(f[9]), cells: [] };
				push(out.layers.freqs, fr);
			}

			if (cell.pci != null)
				push(fr.cells, { pci: cell.pci, rsrq: cell.rsrq, rsrp: cell.rsrp,
				                 rssi: cell.rssi, srxlev: cell.srxlev });
		}
		else if (scope == 'intra' && !out.layers.serving && cell.earfcn != null)
			out.layers.serving = { earfcn: cell.earfcn, resel_priority: num(f[7]),
			                       s_non_intra_search: num(f[8]), thresh_serving_low: num(f[9]),
			                       s_intra_search: num(f[10]) };

		if (cell.pci == null)
			continue;

		push((scope == 'inter') ? out.inter : out.intra, cell);
	}

	return out;
};

// parse AT+QSCAN=1,1 (Quectel cell scan, LTE) into cells. Line format on the
// RG502Q-EA (2026-11-21, 26 s for all LTE bands, about 16 s without data):
//   +QSCAN: "LTE",<mcc>,<mnc>,<earfcn>,<pci>,<rsrp>,<rsrq>,<srxlev>,<squal>,<cellid hex>,<tac hex>,<bandwidth>,<band>
//   e.g. +QSCAN: "LTE",262,01,6400,381,-79,-7,50,121,1C36400,BFF,50,20
// rsrp/rsrq in dB(m) as printed; a '-' field comes out null. NR5G lines are
// skipped: their field order differs by firmware and steering locks LTE only.
// returns [ { plmn: 'mcc/mnc', earfcn, pci, rsrp, rsrq, cell_id, tac, band } ].
export function parse_qscan(lines)
{
	let out = [];
	let num = (s) => (s != null && match(s, /^-?[0-9]+$/)) ? +s : null;

	for (let l in (lines ?? [])) {
		let m = match(l, /\+QSCAN:\s*"LTE",(.*)/);

		if (!m)
			continue;

		let f = map(split(m[1], ','), (x) => trim(x));
		let cell = {
			plmn: (num(f[0]) != null && f[1] != null && match(f[1], /^[0-9]{2,3}$/)) ? sprintf('%d/%s', +f[0], f[1]) : null,
			earfcn: num(f[2]), pci: num(f[3]), rsrp: num(f[4]), rsrq: num(f[5]),
			cell_id: (f[8] != null && match(f[8], /^[0-9A-Fa-f]+$/)) ? hex(f[8]) : null,
			tac: (f[9] != null && match(f[9], /^[0-9A-Fa-f]+$/)) ? hex(f[9]) : null,
			band: num(f[11]),
		};

		if (cell.earfcn != null && cell.pci != null)
			push(out, cell);
	}

	return out;
};

// parse AT$QCRSRP? (Qualcomm's generic AT set) into the LTE cells the modem
// measures: triples of <pci>,<earfcn>,"<rsrp dBm>" after the tag. It is the
// one cell list every Qualcomm modem here answers — RG650E-EU, EG06-E, BG96,
// BM806U-E1, T99W175 (2026-11-21) — and it carries other layers too
// (`$QCRSRP: 342,1300,"-099.90",483,10020,"-094.00",116,3749,"-087.80"` on
// the RG650E). Not a scan: only what the modem measures by itself, and no
// PLMN per cell. The BM806U-E1 continues the list on a second line without
// the tag (`$QCRSRP: 409,6300,"-063.50"` then `334,6300,"-066.10"`), so the
// lines after the tag are joined. A '000' PCI is PCI 0.
// returns [ { earfcn, pci, rsrp } ] (rsrp rounded to whole dBm), [] when none.
export function parse_qcrsrp(lines)
{
	let body = null, open = false;

	// continuation lines directly after the tag only: the first line that is
	// not one ends the list (an unrelated numeric line later is not part of it)
	for (let l in (lines ?? [])) {
		let m = match(l, /^\s*\$QCRSRP:\s*(.*)$/);

		if (m) {
			body = m[1];
			open = true;
		}
		else if (open && match(l, /^\s*[0-9]+,[0-9]+,/))
			body += ',' + trim(l);
		else
			open = false;
	}

	let out = [];

	if (body == null)
		return out;

	let f = map(split(body, ','), (x) => trim(replace(x, /"/g, '')));

	// all or nothing: one missing field shifts every later triple, and
	// '409,6300' + '334,6300,"-066.10"' would read as PCI 409 at "334 dBm"
	if (length(f) % 3)
		return out;

	for (let i = 0; i < length(f); i += 3) {
		let ok = match(f[i], /^[0-9]+$/) && match(f[i + 1], /^[0-9]+$/) &&
			match(f[i + 2], /^-[0-9]+(\.[0-9]+)?$/);
		let rsrp = ok ? -int(-(+f[i + 2]) + 0.5) : null;

		// a reported RSRP is -140..-44 dBm (TS 36.133); anything else is not one
		if (!ok || +f[i] > 503 || rsrp < -140 || rsrp > -44)
			return [];

		push(out, { earfcn: +f[i + 1], pci: +f[i], rsrp: rsrp });
	}

	return out;
};

// per-Rx-branch signal (Quectel), the antenna-alignment source:
//   +QRSRP: <b0>,<b1>,<b2>,<b3>,<sysmode>   (dBm; sysmode = LTE | NR5G | ...)
//   +QRSRQ: <b0>,<b1>,<b2>,<b3>,<sysmode>   (dB)
//   +QSINR: <b0>,<b1>,<b2>,<b3>,<sysmode>   (dB)
// returns { mode, branches:[ints] } for the first matching line (or null).
function qbranch(lines, re)
{
	for (let l in (lines ?? [])) {
		let m = match(l, re);

		if (!m)
			continue;

		let mode = null, branches = [];

		for (let x in split(m[1], ',')) {
			x = trim(x);

			if (match(x, /^-?[0-9]+$/))
				push(branches, +x);
			else if (x != '')
				mode = x;   // trailing sysmode token
		}

		return { mode: mode, branches: branches };
	}

	return null;
}

export function parse_qrsrp(lines) { return qbranch(lines, /\+QRSRP:\s*(.*)/); };
export function parse_qrsrq(lines) { return qbranch(lines, /\+QRSRQ:\s*(.*)/); };
export function parse_qsinr(lines) { return qbranch(lines, /\+QSINR:\s*(.*)/); };

// pick the strongest valid Rx branch from a qbranch() result, ignoring the
// modem's not-available sentinels (RSRP -140, RSRQ/SINR very negative, 0 fill).
export function branch_best(b, floor)
{
	if (!b || !length(b.branches))
		return null;

	let best = null;

	for (let v in b.branches)
		if (v > (floor ?? -900) && (best == null || v > best))
			best = v;

	return best;
};

// AT+CEER extended error report -> { text, cause }. Firmwares return either a
// free-text reason or a numeric cause; extract a cause number when one follows
// the word "cause" (or the payload is purely numeric) so the caller can map it
// through the QMI REJECT_CAUSE table. Best-effort (format varies by vendor).
export function parse_ceer(lines)
{
	for (let l in (lines ?? [])) {
		let m = match(l, /\+CEER:\s*(.*)/);

		if (!m)
			continue;

		let text = trim(m[1]);

		if (text == '')
			continue;

		let cause = null;
		let mc = match(text, /cause[^0-9-]*(-?[0-9]+)/i);

		if (mc)
			cause = +mc[1];
		else if (match(text, /^-?[0-9]+$/))
			cause = +text;

		return { text: text, cause: cause };
	}

	return null;
};

// AT+CESQ extended signal quality (3GPP TS 27.007 §8.69), the always-available
// 3GPP-generic signal source:
//   +CESQ: <rxlev>,<ber>,<rscp>,<ecno>,<rsrq>,<rsrp>
// coded indices -> dBm/dB (99 GSM / 255 non-GSM = not available). Returns
// { gsm_rssi, wcdma:{rscp,ecno}, lte:{rsrp,rsrq} } (dBm / dB) for self.signal.
export function parse_cesq(lines)
{
	for (let l in (lines ?? [])) {
		let m = match(l, /\+CESQ:\s*([0-9]+),([0-9]+),([0-9]+),([0-9]+),([0-9]+),([0-9]+)/);

		if (!m)
			continue;

		let rxlev = +m[1], rscp = +m[3], ecno = +m[4], rsrq = +m[5], rsrp = +m[6];
		let out = { gsm_rssi: null, wcdma: null, lte: null };

		if (rxlev != 99)
			out.gsm_rssi = -110 + rxlev;

		if (rscp != 255 || ecno != 255)
			out.wcdma = { rscp: (rscp != 255) ? (-120 + rscp) : null,
			              ecno: (ecno != 255) ? (-24 + ecno * 0.5) : null };

		if (rsrq != 255 || rsrp != 255)
			out.lte = { rsrq: (rsrq != 255) ? (-19.5 + rsrq * 0.5) : null,
			            rsrp: (rsrp != 255) ? (-140 + rsrp) : null };

		return out;
	}

	return null;
};

// Huawei ^HCSQ signal (BEST-EFFORT — conversion formulas per the Huawei ME909 /
// NetEngine AR AT spec, not verified on wwand hardware):
//   ^HCSQ: "GSM",<rssi>
//   ^HCSQ: "WCDMA",<rssi>,<rscp>,<ecio>
//   ^HCSQ: "LTE",<rssi>,<rsrp>,<sinr>,<rsrq>
// raw index -> dBm/dB: rssi=v-121, rsrp=v-141, sinr=v/5-20, rsrq=v/2-19.5.
// Some firmwares prefix the report-config pair `<n>,<m>,` — tolerated.
export function parse_hcsq(lines)
{
	for (let l in (lines ?? [])) {
		// optional leading report-config pair `<n>,<m>,` (m[1]) then "<mode>",rest
		let m = match(l, /\^HCSQ:\s*([0-9]+,[0-9]+,)?"([^"]+)",(.*)/);

		if (!m)
			continue;

		let mode = m[2];
		let f = map(split(m[3], ','), (x) => trim(x));
		let v = (i) => (f[i] != null && match(f[i], /^[0-9]+$/)) ? +f[i] : null;
		let out = { mode: mode, gsm_rssi: null, wcdma: null, lte: null };

		if (mode == 'LTE') {
			let rssi = v(0), rsrp = v(1), sinr = v(2), rsrq = v(3);

			out.lte = {
				rssi: (rssi != null) ? rssi - 121 : null,
				rsrp: (rsrp != null) ? rsrp - 141 : null,
				sinr: (sinr != null) ? (sinr * 0.2 - 20) : null,
				rsrq: (rsrq != null) ? (rsrq * 0.5 - 19.5) : null,
			};
		}
		else if (mode == 'WCDMA') {
			let rssi = v(0), rscp = v(1), ecio = v(2);

			out.wcdma = { rssi: (rssi != null) ? rssi - 121 : null,
			              rscp: (rscp != null) ? rscp - 121 : null,
			              ecio: (ecio != null) ? (ecio * 0.5 - 32) : null };
		}
		else if (mode == 'GSM') {
			let rssi = v(0);

			out.gsm_rssi = (rssi != null) ? rssi - 121 : null;
		}

		return out;
	}

	return null;
};

// Huawei ^MONSC serving cell (BEST-EFFORT). LTE form:
//   ^MONSC: LTE,<mcc>,<mnc>,<arfcn>,<cellid-hex>,<pci>,<tac-hex>,<rsrp>,<rsrq>,<rxlev>
// rsrp/rsrq are already dBm/dB; returned in QMI 0.1 dB units (×10) plus the
// mcc/mnc/earfcn/pci/tac/cid identifiers for the lte_intra shape.
export function parse_monsc(lines)
{
	for (let l in (lines ?? [])) {
		let m = match(l, /\^MONSC:\s*LTE,(.*)/);

		if (!m)
			continue;

		let f = map(split(m[1], ','), (x) => trim(x));
		let num = (s) => (s != null && match(s, /^-?[0-9]+$/)) ? +s : null;
		let hn = (s) => (s != null && match(s, /^[0-9A-Fa-f]+$/)) ? hex(s) : null;

		return {
			rat: 'LTE', mcc: num(f[0]), mnc: f[1], earfcn: num(f[2]),
			cid: hn(f[3]), pci: num(f[4]), tac: hn(f[5]),
			rsrp: (num(f[6]) != null) ? num(f[6]) * 10 : null,
			rsrq: (num(f[7]) != null) ? num(f[7]) * 10 : null,
			rssi: (num(f[8]) != null) ? num(f[8]) * 10 : null,
			rsrp_dbm: num(f[6]), rsrq_db: num(f[7]),
		};
	}

	return null;
};

// Huawei ^MONNC neighbour cells (BEST-EFFORT; field layout not verified —
// parsed defensively as earfcn,pci,rsrp,rsrq,...). Metrics in 0.1 dB units.
export function parse_monnc(lines)
{
	let out = [];
	let num = (s) => (s != null && match(s, /^-?[0-9]+$/)) ? +s : null;

	for (let l in (lines ?? [])) {
		let m = match(l, /\^MONNC:\s*LTE,(.*)/);

		if (!m)
			continue;

		let f = map(split(m[1], ','), (x) => trim(x));

		if (num(f[1]) == null)
			continue;

		push(out, { earfcn: num(f[0]), pci: num(f[1]),
			rsrp: (num(f[2]) != null) ? num(f[2]) * 10 : null,
			rsrq: (num(f[3]) != null) ? num(f[3]) * 10 : null });
	}

	return out;
};

// MeiG (ASR) AT+MENG="servingcell" — MeiG's QENG analogue (HW-verified on the
// SLM770A-R B.0.3 / Cudy LT300 v3). LTE form:
//   +MENG: "servingcell",<state>,"LTE",<is_tdd>,<MCC>,<MNC>,<cellID>,<PCI>,
//          <EARFCN>,<freq_band_ind>,<UL_bw>,<DL_bw>,<TAC>,<RSRP>,<RSRQ>,
//          <RSSI>[,<SINR>],<srxlev>
// Two firmware traps: the manual's format line omits <SINR>, but its parameter
// table (SINR range -20..30 dB), the manual's own example AND real hardware all
// carry it — so accept both the 16- and 17-field form. And RSRQ (also
// neighbour RSRP/RSRQ) can come with a decimal fraction ("-10.5"), which an
// integer-only match silently turned into null.
// rsrp/rsrq/rssi/sinr/srxlev returned in QMI 0.1 dB units (×10);
// rsrp_dbm/rsrq_db/sinr_db kept as plain dBm/dB for self.signal.
export function parse_meng_servingcell(lines)
{
	for (let l in (lines ?? [])) {
		let m = match(l, /\+MENG:\s*"?\s*servingcell\s*"?,(.*)/);

		if (!m)
			continue;

		let f = map(split(m[1], ','), (x) => replace(trim(x), /^"|"$/g, ''));

		if (f[1] != 'LTE')
			continue;   // only LTE mapped (MeiG SLM7xx are Cat4 LTE)

		let num = (s) => (s != null && match(s, /^-?[0-9]+$/)) ? +s : null;
		let numf = (s) => (s != null && match(s, /^-?[0-9]+(\.[0-9]+)?$/)) ? +s : null;
		let x10 = (v) => (v != null) ? int(v * 10) : null;
		let hn = (s) => (s != null && match(s, /^[0-9A-Fa-f]+$/)) ? hex(s) : null;

		// 17 metric-bearing fields when SINR is present, 16 without
		let sinr = (length(f) >= 17) ? numf(f[15]) : null;
		let srxlev = numf(f[(length(f) >= 17) ? 16 : 15]);

		return {
			rat: 'LTE', mcc: num(f[3]), mnc: f[4], cid: hn(f[5]), pci: num(f[6]),
			earfcn: num(f[7]), band: num(f[8]), tac: hn(f[11]),
			rsrp: x10(numf(f[12])),
			rsrq: x10(numf(f[13])),
			rssi: x10(numf(f[14])),
			sinr: x10(sinr),
			srxlev: x10(srxlev),
			rsrp_dbm: numf(f[12]), rsrq_db: numf(f[13]), sinr_db: sinr,
		};
	}

	return null;
};

// MeiG (ASR) AT+MENG="neighbourcell" (BEST-EFFORT). LTE form — NOTE the metric
// order is RSRP,RSRQ (opposite of Quectel's neighbourcell rsrq,rsrp):
//   +MENG: "neighbourcell intra","LTE",<EARFCN>,<PCI>,<RSRP>,<RSRQ>,-,-,<srxlev>,...
export function parse_meng_neighbourcell(lines)
{
	let out = { intra: [], inter: [] };
	let num = (s) => (s != null && match(s, /^-?[0-9]+$/)) ? +s : null;
	// metrics may carry a decimal fraction on real firmware (e.g. rsrq -17.5)
	let numf = (s) => (s != null && match(s, /^-?[0-9]+(\.[0-9]+)?$/)) ? +s : null;
	let x10 = (v) => (v != null) ? int(v * 10) : null;

	for (let l in (lines ?? [])) {
		let m = match(l, /\+MENG:\s*"?\s*neighbourcell([^",]*)"?,"LTE",(.*)/);

		if (!m)
			continue;

		let scope = trim(m[1]);
		let f = map(split(m[2], ','), (x) => trim(x));

		if (num(f[1]) == null)
			continue;

		let cell = { earfcn: num(f[0]), pci: num(f[1]),
			rsrp: x10(numf(f[2])),
			rsrq: x10(numf(f[3])),
			srxlev: x10(numf(f[6])) };

		push((scope == 'inter') ? out.inter : out.intra, cell);
	}

	return out;
};

// MeiG AT^CELLLOCK? read-back — one line per RAT:
//   ^CELLLOCK: <enable>[,<rat>,<lock_type>,<arfcn>[,<pci/psc>]]
// (lock_type 0 = frequency, 1 = frequency+cell, per the SLM770A manual 8.12).
// Returns a list of { enabled, rat, lock_type, arfcn, pci } or null.
export function parse_celllock(lines)
{
	let out = [];
	let num = (s) => (s != null && match(s, /^-?[0-9]+$/)) ? +s : null;

	for (let l in (lines ?? [])) {
		let m = match(l, /\^CELLLOCK:\s*(.*)/);

		if (!m)
			continue;

		let f = map(split(m[1], ','), (x) => replace(trim(x), /^"|"$/g, ''));

		if (num(f[0]) == null)
			continue;

		push(out, { enabled: num(f[0]) == 1, rat: f[1] ?? null,
			lock_type: num(f[2]), arfcn: num(f[3]), pci: num(f[4]) });
	}

	return length(out) ? out : null;
};

// AT+COPS? read form — the idempotency guard for network selection:
//   +COPS: <mode>[,<format>,"<oper>"[,<AcT>]]
// Returns { mode, format, oper, plmn } (plmn = digits-only oper when the
// read format is numeric, i.e. format 2) or null.
// parse ATI output into { manufacturer, model, revision } (null when nothing
// useful). Two shapes in the wild:
//   labeled: "Manufacturer: huawei" / "Model: E398" / "Revision: 11.x"
//   bare:    "Quectel\nRG650E-EU\n..." (line 1 manufacturer, line 2 model)
// URC noise (^RSSI etc.) and +-prefixed lines are ignored — old sticks spew
// unsolicited status on the same port.
export function parse_ati(lines)
{
	let out = {};
	let bare = [];

	for (let l in (lines ?? [])) {
		l = trim(l);

		if (!length(l) || l == 'OK' || uc(substr(l, 0, 3)) == 'ATI')
			continue;

		let m = match(l, /^([A-Za-z ]+): *(.+)$/);

		if (m) {
			let k = lc(trim(m[1]));

			if (k == 'manufacturer')
				out.manufacturer = trim(m[2]);
			else if (k == 'model')
				out.model = trim(m[2]);
			else if (k == 'revision')
				out.revision = trim(m[2]);
		}
		else if (substr(l, 0, 1) != '+' && substr(l, 0, 1) != '^')
			push(bare, l);
	}

	if (!out.model && length(bare) >= 2) {
		out.manufacturer = out.manufacturer ?? bare[0];
		out.model = bare[1];

		if (length(bare) >= 3)
			out.revision = out.revision ?? bare[2];
	}

	return (out.model || out.manufacturer) ? out : null;
};

export function parse_cops_read(lines)
{
	for (let l in (lines ?? [])) {
		// plain capturing group for the optional tail — ucode regexes are
		// POSIX ERE underneath, (?:...) is not portable across builds. The
		// trailing (,<AcT>) is the active access technology (3GPP 27.007).
		let m = match(l, /\+COPS:\s*([0-9]+)(\s*,\s*([0-9]+)\s*,\s*"([^"]*)"(\s*,\s*([0-9]+))?)?/);

		if (!m)
			continue;

		let format = (m[3] != null) ? +m[3] : null;
		let oper = m[4] ?? null;
		let act = (m[6] != null) ? +m[6] : null;

		return { mode: +m[1], format: format, oper: oper,
			plmn: (format == 2 && oper != null && match(oper, /^[0-9]+$/)) ? oper : null,
			act: act, rat: (act != null) ? ratmod.label(ratmod.from_at_cops_act(act)) : null };
	}

	return null;
};

// parse an AT+COPS=? test response into the visible operators (the AT-backend
// network scan, COPS being the AT equivalent of QMI Network Scan). The +COPS:
// line carries a list of parenthesised operator descriptors followed by the
// supported <mode>/<AcT> value ranges:
//   +COPS: (<stat>,"<long>","<short>","<mccmnc>"[,<AcT>]),(...),,(0-4),(0,1,2)
// <stat>: 0 unknown, 1 available, 2 current, 3 forbidden. Returns
// [ { mcc, mnc, name, status:'available'|'current'|'forbidden' }, ... ]; the
// trailing numeric value-range groups (no quoted mccmnc) are skipped.
//
// TWO VENDOR DEPARTURES, both HW-seen on a Fibocom FM350-GL (MediaTek T700,
// 81600.0000.00.29.23.06_GC, 2026-12-01), which scanned "nothing" because of them:
// - the answer is SPLIT over lines: `+COPS:` alone, the descriptors on the next
//   line, the value ranges on a third. So the lines are read as one text.
// - a descriptor carries the TAC as a quoted 5th field before the AcT:
//   (2,"vodafone.de","","26202","B08B",7). The AcT is the first BARE number
//   after the PLMN id, which is 3GPP's 5th field and MediaTek's 6th.
// The same PLMN listed once per RAT (26201 as LTE and as NR) becomes one entry
// with both in `rats`, as the QMI scan reports it.
export function parse_cops_scan(lines)
{
	let out = [], seen = {};
	let all = join('', lines ?? []);

	let m = match(all, /\+COPS:\s*(.*)/);

	if (!m)
		return out;

	for (let g in (match(m[1], /\(([^()]*)\)/g) ?? [])) {
		let f = split(g[1], ',');

		if (length(f) < 4)
			continue;   // a mode/AcT value-range group, not an operator

		let numeric = replace(trim(f[3]), /"/g, '');

		if (!match(numeric, /^[0-9]{5,6}$/))
			continue;   // no quoted PLMN id -> not an operator descriptor

		let stat = +trim(f[0]);
		let mnc_s = substr(numeric, 3);
		let mcc = +substr(numeric, 0, 3), mnc = +mnc_s;

		// THE QUOTED PLMN ID SAYS HOW MANY MNC DIGITS THERE ARE, and it is
		// the only thing that does: 310030 and 31030 name different
		// operators and both become the integer 30. Reformatting with a
		// fixed %02d below threw that away, so an entry picked from this
		// list could not be selected again as what it was.
		let mnc_digits = length(mnc_s);

		// the access technology (3GPP 27.007 <AcT>): the first bare number
		// after the PLMN id (see above); normalise through the canonical RAT
		// map so NB-IoT (AcT 9) and EC-GSM-IoT (AcT 8) are reported as
		// such, not folded into LTE/GSM
		let rat = null;

		for (let i = 4; i < length(f); i++)
			if (match(trim(f[i]), /^[0-9]+$/)) {
				rat = ratmod.label(ratmod.from_at_cops_act(+trim(f[i])));
				break;
			}

		let status = (stat == 2) ? 'current' : (stat == 3) ? 'forbidden' : 'available';
		let key = sprintf('%s|%s', numeric, status);

		if (seen[key]) {
			if (rat && index(seen[key].rats, rat) < 0)
				push(seen[key].rats, rat);

			continue;
		}

		push(out, seen[key] = {
			mcc:    mcc,
			mnc:    mnc,
			mnc_digits: mnc_digits,
			plmn:   sprintf('%d/%s', mcc, mnc_s),
			name:   replace(trim(f[1]), /"/g, ''),
			status: status,
			rats:   rat ? [ rat ] : [],
		});
	}

	return out;
};

// AT+QNWINFO (Quectel) — the currently active access technology, the primary
// AT path to the IoT variants QMI/MBIM cannot see. Formats seen in the wild:
//   +QNWINFO: "<Act>","<oper>","<band>",<channel>
//   +QNWINFO: <Act>,<oper>,<band>,<channel>          (some firmwares unquoted)
//   +QNWINFO: No Service                             (unregistered)
// <Act> strings include eMTC / NB-IoT / NR5G-NSA / NR5G-SA / FDD LTE / … .
// Returns { act, rat, mode, label, oper, band, channel } (rat = canonical slug)
// or null when out of service / unparsable.
export function parse_qnwinfo(lines)
{
	for (let l in (lines ?? [])) {
		let m = match(l, /\+QNWINFO:\s*(.+)/);

		if (!m)
			continue;

		let body = trim(m[1]);

		if (!length(body) || match(uc(body), /NO SERVICE/))
			return null;

		let f = map(split(body, ','), (x) => replace(trim(x), /^"|"$/g, ''));
		let ro = ratmod.from_qnwinfo(f[0]);

		if (!ro)
			return null;

		return {
			act:     f[0] ?? null,
			rat:     ro.rat,
			mode:    ro.mode,
			label:   ratmod.label(ro),
			oper:    f[1] ?? null,
			band:    f[2] ?? null,
			channel: (f[3] != null && match(trim(f[3]), /^[0-9]+$/)) ? +trim(f[3]) : null,
		};
	}

	return null;
};

// AT+QCFG="iotopmode" (Quectel) — which cellular-IoT modes the modem is set to
// search: +QCFG: "iotopmode",<mode>  where 0 = eMTC (LTE-M), 1 = NB-IoT,
// 2 = eMTC + NB-IoT. Returns the canonical IoT slugs enabled ([ 'lte-m' ] /
// [ 'nb-iot' ] / [ 'lte-m', 'nb-iot' ]), or null when unsupported/absent. A
// read-only capability probe (never set from here).
export function parse_qcfg_iotopmode(lines)
{
	for (let l in (lines ?? [])) {
		let m = match(l, /\+QCFG:\s*"iotopmode",\s*([0-9]+)/);

		if (!m)
			continue;

		let mode = +m[1];

		return (mode == 0) ? [ 'lte-m' ] :
		       (mode == 1) ? [ 'nb-iot' ] :
		       (mode == 2) ? [ 'lte-m', 'nb-iot' ] : [];
	}

	return null;
};

// AT+CRSM restricted SIM access (3GPP TS 27.007 §8.18) — the portable path to
// EF files a modem's QMI UIM rejects (e.g. Huawei E392) and the only AT way to
// write EF_FPLMN. Response: +CRSM: <sw1>,<sw2>[,"<hex>"]. Returns
// { sw1, sw2, data } (data = uppercase hex string on a READ, else null), or
// null when no +CRSM line. sw1=0x90,sw2=0x00 (144,0) = success; 0x91xx also ok.
export function parse_crsm(lines)
{
	for (let l in (lines ?? [])) {
		// plain groups (no (?:...) — POSIX ERE across ucode builds)
		let m = match(l, /\+CRSM:\s*([0-9]+)\s*,\s*([0-9]+)(\s*,\s*"?([0-9A-Fa-f]*)"?)?/);

		if (!m)
			continue;

		return {
			sw1:  +m[1],
			sw2:  +m[2],
			data: (m[4] != null && length(m[4])) ? uc(m[4]) : null,
			ok:   (+m[1] == 0x90 && +m[2] == 0x00) || +m[1] == 0x91,
		};
	}

	return null;
};

// AT+CPOL? preferred-PLMN list read (3GPP 27.007 §7.19). One line per record:
//   +CPOL: <index>,<format>,"<oper>"[,<GSM>,<GSM_compact>,<UTRAN>[,<E-UTRAN>[,<NG-RAN>]]]
// <format> 2 = numeric "mccmnc". Returns [ { index, format, oper, mcc, mnc,
// gsm, utran, eutran, ngran } ]; the per-RAT flags default false when the
// firmware omits the AcT fields (older LTE modems report only up to E-UTRAN).
export function parse_cpol(lines)
{
	let out = [];

	// ONE LINE CAN CARRY MORE THAN ONE RECORD. A lost separator joins two:
	//
	//   +CPOL: 58,0,"RO Vodafone RO",1,0,1,0,0+CPOL: 59,0,"m:tel",1,0,0,0,0
	//
	// field-seen on a Fibocom FM350-GL dumping 60+ records
	// (ddimension/luci-app-wwand#9, 2026-09-13). Taking everything after the
	// FIRST +CPOL: made that silently WRONG rather than merely incomplete:
	// the trailing '+CPOL: 59...' became record 58's AcT fields, so 58 got
	// bogus flags and 59 vanished without trace. Splitting on the prefix
	// recovers both. An operator name cannot contain '+CPOL:', so this
	// cannot tear a legitimate record.
	//
	// This is recovery, NOT a fix for the loss itself — the separator went
	// missing below this layer and that is still open.
	for (let raw in (lines ?? [])) {
		// no lookahead in ucode's POSIX ERE, and a NUL sentinel does not survive
		// a ucode string — cut the fragments by hand
		let frags = [], rest = raw, at;

		while ((at = index(rest, '+CPOL:')) >= 0) {
			let nxt = index(substr(rest, at + 6), '+CPOL:');

			if (nxt < 0) {
				push(frags, substr(rest, at));
				break;
			}

			push(frags, substr(rest, at, 6 + nxt));
			rest = substr(rest, at + 6 + nxt);
		}

		for (let l in frags) {
		let m = match(l, /\+CPOL:\s*(.*)/);

		if (!m)
			continue;

		let f = map(split(m[1], ','), (x) => trim(x));

		if (length(f) < 3 || !match(f[0], /^[0-9]+$/))
			continue;

		let fmt = +f[1];
		let oper = replace(f[2], /"/g, '');
		let flag = (i) => (f[i] != null && trim(f[i]) == '1');
		let rec = {
			index: +f[0], format: fmt, oper: oper,
			mcc: null, mnc: null,
			gsm: flag(3), utran: flag(5), eutran: flag(6), ngran: flag(7),
		};

		// A numeric <oper> is decoded whatever <format> the record CLAIMS. The
		// claim is not reliable, and leniency costs nothing: an operator NAME is
		// never five or six bare digits, so this cannot misread an alphanumeric
		// entry as a PLMN id.
		if (match(oper, /^[0-9]{5,6}$/)) {
			rec.mcc = substr(oper, 0, 3);
			rec.mnc = substr(oper, 3);
		}

		push(out, rec);
		}
	}

	return out;
};

// --- temperature (QModem-derived, per-vendor AT) -----------------------------
// Modem die/board temperature in whole degrees Celsius, or null. Each vendor
// reports it differently; the shapes below are ported from FUjr/QModem's
// per-vendor scripts. A plausibility window (10..120 C) rejects sensor-name
// digits and "no reading" sentinels — the same heuristic QModem uses, since the
// exact field/sensor set varies across firmware revisions.

// scan every integer token on the marker lines, return the first in-range value
function first_temp(lines, marker)
{
	for (let l in (lines ?? [])) {
		if (!match(l, marker))
			continue;

		for (let m in (match(l, /-?[0-9]+/g) ?? [])) {
			let v = +m[0];

			if (v > 10 && v < 120)
				return v;
		}
	}

	return null;
}

// RF sensors of a named +QTEMP list: the Qualcomm front end and PAs (qfe_*,
// *pa<n>), the transceiver (sdr<n>) and the mmWave module (mmw<n>). They sit
// away from the modem SoC and move rarely and in coarse steps: the RG500Q-EA's
// qfe_wtr_pa0 stayed at 35 while its *-usr sensors read 42-45 and moved
// (ddimension/wwand#93, 2026-11-18); the RG650E's list starts with sdr0
// (HW-read 2026-11-18).
const QTEMP_RF = /^(qfe_|sdr[0-9]|mmw[0-9])|(^|[-_])pa[0-9]*$/;

// Quectel AT+QTEMP, two shapes:
//   unnamed  "+QTEMP: 27,25,26" (EG06, BG96: PMIC first) or "+QTEMP: 42"
//            -> the first in-range number;
//   named    +QTEMP: "sensor","35", one line per sensor (RG50xQ, RG650E, the
//            late EG18 line) -> the HOTTEST in-range non-RF sensor, an RF one
//            only when nothing else reads. Not the first line: on every named
//            list seen so far that line is an RF sensor. The value is the
//            second quoted field, so a digit in a sensor name is never read
//            as a temperature. Out of range (the -273 and 0 sentinels) never
//            counts.
export function parse_qtemp(lines)
{
	let best = null, rf = null, unnamed = [];

	for (let l in (lines ?? [])) {
		let m = match(l, /\+QTEMP:\s*"([^"]*)"\s*,\s*"?(-?[0-9]+)"?/);

		if (!m) {
			push(unnamed, l);
			continue;
		}

		let v = +m[2];

		if (!(v > 10 && v < 120))
			continue;

		if (match(lc(m[1]), QTEMP_RF))
			rf = (rf == null || v > rf) ? v : rf;
		else
			best = (best == null || v > best) ? v : best;
	}

	// a named reading wins; an unnamed line still counts when no named one
	// is in range (a late named sentinel next to an unnamed answer)
	return best ?? rf ?? first_temp(unnamed, /\+QTEMP:/);
};

// Huawei AT^CHIPTEMP? — five comma-separated fields, whose meaning comes from
// community testing rather than Huawei documentation (ddimension/wwand#12):
//
//   0  PA shutdown threshold, TENTHS of a degree (420 = 42.0 C)
//   1  PA alarm threshold, tenths
//   2  reserved, usually 65535 (0xFFFF) = not available
//   3  chipset/board temperature, whole degrees   <- the reading we want
//   4  PA temperature, whole degrees
//
// Taking field 3 by POSITION rather than "first plausible value". The heuristic
// happened to give the same answer on the samples seen so far, but only because
// the thresholds are in tenths and therefore fall outside the 10..120 window —
// a firmware that reports them in whole degrees would have handed us a
// threshold as if it were a reading, and nothing would have looked wrong.
//
// Shorter replies (four fields, or a single value) keep the old scan: this is
// one firmware family's layout, not a promise every Huawei makes.
export function parse_chiptemp(lines)
{
	for (let l in (lines ?? [])) {
		if (!match(l, /\^CHIPTEMP:/i))
			continue;

		let f = match(l, /-?[0-9]+/g);

		if (f && length(f) >= 5) {
			let v = +f[3][0];

			return (v > 10 && v < 120) ? v : null;
		}
	}

	return first_temp(lines, /\^CHIPTEMP:/i);
};

// SIMCom AT+CPMUTEMP: "+CPMUTEMP: 35" (single value, already Celsius).
export function parse_cpmutemp(lines) { return first_temp(lines, /\+CPMUTEMP:/i); };

// Fibocom AT+MTSM=1: "+MTSM: <temp>" (Celsius) — the MTK thermal-sensor read
// the 3ginfo-lite parser uses on the NL952 family (the FM350/T700 rejects it).
export function parse_mtsm(lines) { return first_temp(lines, /\+MTSM:/); };

// Fibocom/MediaTek AT+ETHERMAL?: the die temperature is the SECOND field.
//
//   +ETHERMAL: 3, 42, 14, 0, 32767, 9236, 1, 0
//   +ETHERMAL: 3, 42, -127, 0, 32767, 9236, 0, 255
//              ^  ^   ^
//              |  |   second sensor: -127 when unavailable, a real reading when not
//              |  die temperature
//              sensor count / type, never a temperature
//
// This used to average every integer in a plausibility window instead, which is
// the same thing as trusting the window to tell sensors apart. It cannot: field 3
// is a second sensor, and the moment it rises past 10 it joins the average and
// drags the answer down — 42 and 14 and 42 report as 32.7 °C on a modem that is
// at 42. Field-diagnosed on an FM350-GL, firmware 81600.0000.00.29.23.24, with
// the same modem captured in both states (ddimension/wwand#33).
//
// A line WITHOUT a second field carries no temperature, and is not one either:
// field 1 is the position this answer keeps, so falling back to field 0 would
// report the sensor count as degrees. No firmware is known to answer the short
// form — reading it would be a guess, and guessing is what this fix removes.
// The plausibility window stays on top: it rejects the -127 sentinel and the
// 32767 filler.
export function parse_ethermal(lines)
{
	for (let l in (lines ?? [])) {
		// anchored at the prefix so a number in front of it cannot shift the
		// positions, and both fields matched in one go so field 1 is field 1.
		let m = match(l, /\+ETHERMAL:\s*-?[0-9]+\s*,\s*(-?[0-9]+)/);

		if (!m)
			continue;

		let v = +m[1];

		if (v > 10 && v < 120)
			return +sprintf('%.1f', v);
	}

	return null;
};

// Foxconn T99W175 AT^TEMP?: one bare "<sensor>: <n>C" line per sensor, no
// response prefix (terminal capture in ddimension/wwand#70, 2026-10-24):
//
//   PA: 32C
//   Skin Sensor: 32C
//   TSENS: 34C
//   OK
//
// TSENS (the SoC sensor) is the reading, the same die temperature the other
// vendors' commands report. Only that line is read: PA and skin are other
// places on the board, and falling back to one of them would put a different
// quantity under the same name. Anchored at the line start, because nothing
// else marks these lines as the answer.
export function parse_tsens(lines)
{
	for (let l in (lines ?? [])) {
		let m = match(l, /^\s*TSENS:\s*(-?[0-9]+)\s*C\s*$/);

		if (!m)
			continue;

		let v = +m[1];

		return (v > 10 && v < 120) ? v : null;
	}

	return null;
};

// MeiG AT+TEMP: '+TEMP: "sensor","value"'. The value is milli-Celsius on some
// platforms (Unisoc soc-thmzone) — divide by 1000 when it is clearly milli
// (magnitude > 200). Prefers an soc/cpu sensor, else the first plausible reading.
export function parse_meig_temp(lines)
{
	let best = null;

	for (let l in (lines ?? [])) {
		let m = match(l, /\+TEMP:\s*"([^"]*)"\s*,\s*"?(-?[0-9]+)"?/);

		if (!m)
			continue;

		let name = m[1], v = +m[2];

		if ((v < 0 ? -v : v) > 200)
			v = int(v / 1000);

		if (match(name, /thmzone|cpu|soc/i))
			return int(v);

		if (best == null && v > 10 && v < 120)
			best = int(v);
	}

	return best;
};
