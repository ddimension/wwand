// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — protocol-neutral helpers shared by the QMI/MBIM/NCM modem state
// machines (operate on the modem `self` object).

'use strict';

import * as fs from 'fs';
import * as uloop from 'uloop';
import * as atcmd from 'wwand.atcmd';
import * as cell_lock from 'wwand.cell_lock';
import * as protoswitch from 'wwand.protocol_switch';
import * as recovery_mod from 'wwand.recovery';
import * as netlink from 'wwand.netlink';
import * as cfgmod from 'wwand.config';
import * as tlv from 'wwand.codec.tlv';
import * as nasmod from 'wwand.codec.schema.nas';
import * as ratmod from 'wwand.codec.schema.rat';
import * as merge from 'wwand.codec.schema.merge';
import * as arfcn_bands from 'wwand.codec.arfcn_bands';
import * as discovery from 'wwand.discovery';
import * as context_common from 'wwand.context_common';
import * as siminventory from 'wwand.siminventory';

// scrub NAS cell-info sentinel metrics (-32768 = "not measured") to null so
// consumers never render the sentinel as a real dBm value.
export function clean_cell_metrics(cells)
{
	let scrub = (c) => {
		for (let f in [ 'rsrp', 'rsrq', 'rssi', 'srxlev', 'snr' ])
			if (c[f] == tlv.SENTINEL.i16)   // only the actual sentinel, not absent keys
				c[f] = null;
	};

	for (let c in (cells?.lte_intra?.cells ?? []))
		scrub(c);

	for (let fr in (cells?.lte_inter?.freqs ?? []))
		for (let c in (fr.cells ?? []))
			scrub(c);

	if (cells?.nr5g_cell)
		scrub(cells.nr5g_cell);

	return cells;
};

// preserve_serving(newc, oldc): carry the AT-`+QENG`-derived `serving` (which
// alone carries LTE/NR `band` + `bandwidth_mhz`) forward across a cells refresh
// that came from a band-less transport (NAS / MBIM passthrough / native MBIM).
// Only when the new object lacks `serving` (gap). Without this, `serving.band`
// is only re-read on the slow loop, so band flickers out during 1 s LuCI
// polling on backends whose fast loop refreshes cells but not the serving
// detail (MBIM). Returns newc. Mirrors the existing `cells.ca` carry-over.
//
// Each leg is checked on its own against the new read: serving.lte against
// lte_intra.earfcn, serving.nr against nr5g_arfcn. A leg is carried only while
// the new read still has that RAT on the same channel (a leg without a channel
// of its own is kept while the RAT is there), so a handover drops the stale
// band instead of mislabelling it, and a leg the modem left is dropped with it.
// Checking the whole object against whichever channel matched first carried an
// LTE cell into SA: after an NSA -> SA switch the NR channel was unchanged, the
// new read had no LTE at all, and the LTE leg of the earlier read stayed
// (evidence: ddimension/wwand#75, 2026-11-13). A read with neither identity
// cannot judge either leg and keeps the object as it was (conservative).
export function preserve_serving(newc, oldc)
{
	let os = oldc?.serving;

	// the AT layer read (fetch_lte_layers) runs every 10 s, the cell read every
	// second while watched: without the carry a modem_cells between the two saw
	// no layers at all (RG650E-EU, 2026-11-21). Only while the serving EARFCN
	// is the one the layers were read on.
	if (newc != null && newc.at_layers == null && oldc?.at_layers?.serving != null &&
	    oldc.at_layers.serving.earfcn == (newc.lte_intra?.earfcn ?? newc.serving?.lte?.earfcn))
		newc.at_layers = oldc.at_layers;

	if (newc == null || os == null || newc.serving != null)
		return newc;

	let le = newc.lte_intra?.earfcn, ne = newc.nr5g_arfcn;

	if (le == null && ne == null) {
		newc.serving = os;
		return newc;
	}

	let lte = (os.lte != null && le != null && (os.lte.earfcn == null || os.lte.earfcn == le));
	let nr  = (os.nr != null && ne != null && (os.nr.arfcn == null || os.nr.arfcn == ne));

	if (!lte && !nr)
		return newc;

	// the rest of a QENG serving (its connection `state`) belongs to the read
	// and goes with whichever leg is carried
	let s = {};

	for (let k, v in os)
		if ((k != 'lte' || lte) && (k != 'nr' || nr))
			s[k] = v;

	newc.serving = s;

	return newc;
};

// 'B3' / 'n78' / 78 -> 3 / 78; the bare number is how serving bands are
// stored (see fill_serving_band). Quectel QCAINFO and arfcn_bands spell the
// band with its prefix, the Fibocom rows (telemetry_ncm.uc ca_entries) carry
// the number already.
function band_number(name)
{
	if (type(name) == 'int')
		return (name > 0) ? name : null;

	let m = match(name ?? '', /^[Bn]([0-9]+)$/);

	return m ? +m[1] : null;
}

// serving_from_ca(self): the QMI LTE-CPHY CA-info PCC (self.cells.ca[role=PCC])
// IS the serving LTE cell and — unlike the cell-location decode — carries the
// channel BANDWIDTH (dl_bandwidth). It reaches every QMI/MBIM modem over the
// (passthrough) QMI stack, so this is the VENDOR-NEUTRAL bandwidth source: no AT
// parser, works on Fibocom/Foxconn/Sierra/… all the same. Gap-fill serving.lte
// from it (a Quectel AT-QENG value already there wins), EARFCN-guarded; seeds
// serving.lte when the modem has no AT serving read. The BAND is left to EARFCN
// derivation (LuCI, disjoint ranges) / AT-QENG — the QMI CA `band` TLV is the
// non-3GPP ActiveBand enum.
// The NR PCC (from QMI RF band info, qmi_backend.ca_with_rf) gap-fills
// serving.nr the same way, NR-ARFCN-guarded — the vendor-neutral NR bandwidth,
// and its BAND: that row names the band the modem reports, and the NR-ARFCN
// alone cannot. The NR bands overlap (n48 3550–3700 MHz lies inside n77 and
// n78), so fill_serving_band, deriving from the channel, takes the first match:
// a T99W175 on n78 in Sweden showed serving band 48 next to the modem's n78
// (evidence: ddimension/wwand#75, 2026-11-13).
// Before either, a carrier row without a PCI takes it from the cell-location
// read when the channel matches: RF band info has no PCI, and the serving cell
// of that channel is the carrier.
export function serving_from_ca(self)
{
	let ca = self.cells?.ca;

	if (!self.cells || type(ca) != 'array')
		return;

	let lc = self.cells.lte_intra, nr_arfcn = self.cells.nr5g_arfcn;
	// a primary row as every producer spells it: the Fibocom AT rows say
	// 'PCC LTE' / 'PCC NR' (telemetry_ncm.uc ca_entries)
	let is_pcc = (c) => match(c?.role ?? '', /^PCC( LTE| NR)?$/);

	for (let c in ca) {
		if (!is_pcc(c) || c.pci != null || c.earfcn == null)
			continue;

		if (c.rat == 'nr' && nr_arfcn == c.earfcn && self.cells.nr5g_cell?.pci != null)
			c.pci = self.cells.nr5g_cell.pci;
		else if ((c.rat ?? 'lte') == 'lte' && lc?.earfcn == c.earfcn && lc?.serving_cell_id != null)
			c.pci = lc.serving_cell_id;
	}

	let nrp = null;
	for (let c in ca)
		if (is_pcc(c) && c?.rat == 'nr') { nrp = c; break; }

	// gated on the row, not its bandwidth: a QCAINFO NR row names its band
	// and channel but leaves the bandwidth unknown (atcmd_parse.uc), and
	// merge.fill skips a null source field, so a missing one overwrites nothing
	if (nrp) {
		self.cells.serving = self.cells.serving ?? {};
		self.cells.serving.nr = merge.fill(self.cells.serving.nr,
			{ arfcn: nrp.earfcn, bandwidth_mhz: nrp.bandwidth_mhz, pci: nrp.pci,
			  band: band_number(nrp.band) }, {
			src:   'qmi-rf',
			gap:   [ 'bandwidth_mhz', 'arfcn', 'pci' ],
			// the band the modem names outranks one already there, which is
			// either derived from the channel (fill_serving_band) by an
			// earlier read and carried forward (preserve_serving) — on an
			// overlapping NR channel a guess, the 48 next to the modem's n78 —
			// or an AT+QENG band, the modem's word as well but possibly
			// carried from an earlier read too, where this row is this read's
			prefer: [ 'band' ],
			guard: (dst, src) => dst.arfcn == null || src.arfcn == null || dst.arfcn == src.arfcn,
		});
	}

	// THE LTE PCC, not the first PCC. Under EN-DC the AT carrier list carries a
	// primary row for each leg — one "LTE BAND 3", one "NR5G BAND n78" — so
	// "the first PCC" is whichever the modem happened to print first, and on a
	// 5G-first modem that is an NR carrier being written into serving.LTE. An
	// entry with no `rat` is the QMI path (GET_LTE_CPHY_CA_INFO), LTE by
	// construction, so its absence means LTE rather than unknown.
	let pcc = null;
	for (let c in ca)
		if (is_pcc(c) && (c?.rat ?? 'lte') == 'lte') { pcc = c; break; }

	if (!pcc || pcc.bandwidth_mhz == null)
		return;

	self.cells.serving = self.cells.serving ?? {};
	self.cells.serving.lte = merge.fill(self.cells.serving.lte, pcc, {
		src:   'qmi-ca',
		gap:   [ 'bandwidth_mhz', 'earfcn', 'pci' ],
		guard: (dst, src) => dst.earfcn == null || src.earfcn == null || dst.earfcn == src.earfcn,
	});
};

// fill_serving_band(self): gap-fill serving.lte.band / serving.nr.band from the
// serving-cell EARFCN / NR-ARFCN when no vendor source (AT +QENG, QMI CA-info)
// already named the band. For the band-less transports (native MBIM on Intel /
// MediaTek modems) this is the ONLY band source. Call AFTER serving_from_ca so a
// real vendor band always wins — band is only ever set when currently absent.
// The serving EARFCN comes from cells.serving.lte.earfcn (seeded by
// serving_from_ca / AT) or, failing that, the serving cell-info earfcn
// (cells.lte_intra.earfcn); NR from cells.nr5g_arfcn.
// The band is stored as the bare NUMBER, like every vendor source (AT+QENG,
// telemetry_ncm): arfcn_bands names it 'B3' / 'n48', and a consumer that adds
// its own prefix (LuCI status) then showed 'BB3' / 'nn48'
// (evidence: ddimension/luci-app-wwand#16).

export function fill_serving_band(self)
{
	let cells = self.cells;

	if (!cells)
		return;

	let earfcn = cells.serving?.lte?.earfcn ?? cells.lte_intra?.earfcn;
	let arfcn  = cells.serving?.nr?.arfcn ?? cells.nr5g_arfcn;

	if (earfcn != null) {
		let d = arfcn_bands.lte_band(earfcn);
		if (d?.band != null) {
			cells.serving = cells.serving ?? {};
			cells.serving.lte = cells.serving.lte ?? {};
			cells.serving.lte.earfcn ??= earfcn;
			cells.serving.lte.band ??= band_number(d.band);
			cells.serving.lte.dl_freq_mhz ??= d.mhz;
		}
	}

	if (arfcn != null) {
		let d = arfcn_bands.nr_band(arfcn);
		if (d != null) {
			cells.serving = cells.serving ?? {};
			cells.serving.nr = cells.serving.nr ?? {};
			cells.serving.nr.arfcn ??= arfcn;
			if (d.band != null)
				cells.serving.nr.band ??= band_number(d.band);
			cells.serving.nr.dl_freq_mhz ??= d.mhz;
		}
	}
};

// manufacturers whose AT firmware answers AT+QENG (serving/neighbour cell). Gate
// the QENG reads on this so a non-Quectel modem (Fibocom, Foxconn, Sierra, Telit,
// SIMCom, …) is not sent an unsupported command every cycle — its band/bandwidth
// come from the vendor-neutral QMI CA-info (serving_from_ca) + EARFCN derivation.
// Defined before fetch_nr_neighbours, which calls it (ucode does not hoist exports).
const QENG_VENDORS = /quectel|asr/;

export function qeng_ok(self)
{
	return !!match(lc(sprintf('%s', self.info?.manufacturer ?? '')), QENG_VENDORS);
};

// `option gnss`: switch the receiver on so the NMEA port actually streams.
// Reporting the port (see open_at_tty) is only half of it — on most modems the
// port exists from boot and stays silent until GNSS is started, and the command
// that starts it is vendor AT, not QMI. So wwand does it, because wwand owns the
// AT port; what comes out of the NMEA port is then gpsd's business.
//
// Deliberately a small table, not a guess: an unknown vendor gets a log line and
// nothing sent. An AT command invented for a modem that does not know it is at
// best an ERROR and at worst a different command that firmware DOES implement.
const GNSS_START = [
	// Quectel (and the ASR-based modems that copy its AT set). "+CME ERROR: 504"
	// is "session is ongoing" — already running, which is success for us.
	{ vendors: /quectel|asr/, cmd: 'AT+QGPS=1', ok_errors: /504/, nmea: 'quectel' },
];

// `option gnss_nmea`: which sentences the receiver streams. A multi-GNSS
// Quectel sends most of its NMEA as GSV (satellites in view) and one GSA per
// constellation, and wwand-gps parses every line (ddimension/wwand#69). The
// mask per constellation is AT+QGPSCFG "<x>nmeatype"; the GPS bits, measured
// one at a time on the RG502Q (RG502QEAACR13A04M4G, 2026-10-25): 1 GGA,
// 2 RMC, 4 GSV, 8 GSA, 16 VTG.
//   fix   GPS GGA+RMC+GSA, every other constellation 0. Measured there: 28
//         parsed sentences/s down to 3, fix type and DOPs unchanged; the
//         satellites-in-view list goes, and satellites_used drops to the GPS
//         satellites (9 -> 7) because the other constellations' GSA is gone.
//         The OTHER masks are written only as 0: their bits are not one
//         layout (beidounmeatype is 1 GBGSA, 2 GBGSV on the RG502Q, while
//         galileonmeatype there has the five GPS bits), and 0 is off in each.
//   full  every bit the firmware lists for each mask (`AT+QGPSCFG=?`, "(0-N)"),
//         so no bit meaning has to be known: it undoes `fix`.
// Applied at every receiver start. Unset leaves the modem's own setting
// alone — including one an earlier `fix` left behind; set `full` to undo it.
const NMEA_MASKS = [ 'gpsnmeatype', 'glonassnmeatype', 'galileonmeatype', 'beidounmeatype' ];
const NMEA_FIX_GPS = 1 | 2 | 8;

// { mask: max } for every mask the firmware lists in its AT+QGPSCFG=? answer
function nmea_ranges(lines)
{
	let out = {};

	for (let l in lines ?? []) {
		let m = match(l, /^\+QGPSCFG: *"([a-z]+nmeatype)", *\(0-([0-9]+)\)/);

		if (m)
			out[m[1]] = +m[2];
	}

	return out;
}

// { mask: value } to have, for the masks this firmware lists; null = nothing
function nmea_plan(profile, ranges)
{
	let plan = {};

	for (let k in NMEA_MASKS) {
		let max = ranges?.[k];

		if (max == null)
			continue;

		if (profile == 'full')
			plan[k] = max;
		else if (profile == 'fix')
			plan[k] = (k == 'gpsnmeatype') ? (NMEA_FIX_GPS & max) : 0;
	}

	return length(keys(plan)) ? plan : null;
}

// Apply the plan read-before-write (a write the modem already holds is not
// sent), then cb(). Best-effort: a firmware without the command, or a refused
// write, is logged and the receiver starts anyway — fewer sentences is an
// optimisation, the fix is the feature. A mask that cannot be READ is not
// written: not knowing what the modem holds is no evidence it differs.
// `at` is the engine the chain started on; a teardown that closes it (or a
// restart that opens a new one) ends the chain rather than continuing on
// whatever self.at is by then.
function apply_gnss_nmea(self, log, recipe, at, cb)
{
	let profile = self.config?.gnss_nmea;

	if (!profile || recipe.nmea != 'quectel')
		return cb();

	at.send('AT+QGPSCFG=?', (err, res) => {
		let plan = err ? null : nmea_plan(profile, nmea_ranges(res?.lines));

		if (!plan) {
			log('info', sprintf('gnss: gnss_nmea %s — this firmware lists no NMEA type masks, its output is left as it is', profile));
			return cb();
		}

		let todo = sort(keys(plan));
		let changed = [];
		let step;

		step = (i) => {
			if (i >= length(todo)) {
				if (length(changed))
					log('notice', sprintf('gnss: NMEA output set to %s (%s)', profile, join(', ', changed)));

				return cb();
			}

			if (self.at !== at)
				return cb();

			let k = todo[i];
			let want = plan[k];

			at.send(sprintf('AT+QGPSCFG="%s"', k), (rerr, rres) => {
				let held = null;

				for (let l in (rerr ? null : rres?.lines) ?? []) {
					let m = match(l, /^\+QGPSCFG: *"([a-z]+nmeatype)", *([0-9]+)/);

					if (m && m[1] == k) {
						held = +m[2];
						break;
					}
				}

				if (held == null) {
					log('warn', sprintf('gnss: AT+QGPSCFG="%s" could not be read — left unchanged', k));
					return step(i + 1);
				}

				if (held == want)
					return step(i + 1);

				if (self.at !== at)
					return cb();

				at.send(sprintf('AT+QGPSCFG="%s",%d', k, want), (werr) => {
					if (werr)
						log('warn', sprintf('gnss: AT+QGPSCFG="%s",%d refused: %J', k, want, werr));
					else
						push(changed, sprintf('%s %d', k, want));

					step(i + 1);
				}, { timeout: 5000 });
			}, { timeout: 5000 });
		};

		step(0);
	}, { timeout: 5000 });
}

// The extra_client contract's goodbye: run each plugin client's
// `before_release(client)` once, right before the modem releases its CID —
// the place to end a session the client opened, which RELEASE_CID alone does
// not (QMI LOC: modem.uc teardown). Cleared before the call, so a teardown
// that reaches the same client twice says goodbye once; guarded per client,
// because a plugin's goodbye that throws must not cost the release burst it
// precedes the CIDs of every client after it.
// Whether a context dials the modem's ATTACH profile, the way the QMI and NCM
// contexts resolve their index (context.uc resolve_profile, context_ncm.uc
// resolve_cid): an `apn '#N'` names profile N, else `option profile` names
// one; without either, a context on mux 0 or 1 dials the attach profile and
// one on mux 2 and up a profile of its own (QMI, context.uc own_profile) or
// the cid of its mux (NCM) — never the attach one. The attach profile is the
// first entry of the modem's LTE attach PDN list on QMI (modem.attach_index,
// read at init), 1 elsewhere. The APN is the EFFECTIVE one — a matching
// wwand_sim overrides the interface's (context_common.conn_cfg), and its `#N`
// is what gets dialled.
function dials_attach(ctx)
{
	let cfg = ctx?.config;
	let at = +(ctx?.modem?.attach_index ?? 1) || 1;
	let apn = context_common.conn_cfg(ctx ?? {}, 'apn');

	if (type(apn) == 'string' && substr(apn, 0, 1) == '#')
		return +substr(apn, 1) == at;

	if (+(cfg?.profile ?? 0))
		return +cfg.profile == at;

	// the mux in force (config.uc effective_mux_id), as the context decides
	// with it: an `auto` channel demoted to the parent dials the attach profile
	return (cfgmod.effective_mux_id(cfg, ctx?.modem?.datapath) || 1) == 1;
}

// The interface whose settings the modem's ATTACH profile follows. The attach
// bearer the modem brings up on its own is the attach profile (QMI
// ensure_attach_profile(modem.attach_index), NCM step_attach cid 1), and it IS
// the data connection of the interface that dials that profile — so that
// interface's APN, IP family and profile flags have to win. Bind order did
// not: after a modem reset on an NR7101 the `auto 0`, administratively-down
// `wwand1`, which dials profile 2, bound first and put its APN into the attach
// profile (2026-10-10). In order:
//   1. an interface that dials the attach profile (dials_attach) — only where
//      the attach IS a numbered profile (QMI, NCM); MBIM's LTE attach
//      configuration is not, and a session/mux 1 means nothing for it
//      (`numbered` false);
//   2. one that is brought up automatically (`auto` not 0);
//   3. the first one bound, as before.
// Never an interface bound to ANOTHER card (`option iccid`): the attach is the
// card in use, and after a switch to the card of `wwand1` the attach was
// programmed with `wwand0`'s APN for the card switched away from, which the
// new card's network rejected (HW, NR7101, 2026-11-07). While the card is not
// read yet nothing is excluded.
// null when nothing is bound.
export function attach_owner(contexts, numbered)
{
	let list = contexts ?? [];
	let active = siminventory.norm_iccid(list[0]?.modem?.info?.iccid);

	if (active)
		list = filter(list, (c) => !c?.config?.iccid || siminventory.norm_iccid(c.config.iccid) == active);

	if (numbered !== false)
		for (let c in list)
			if (dials_attach(c))
				return c;

	for (let c in list)
		if (c?.config?.auto !== false)
			return c;

	return list[0] ?? null;
};

export function before_release(clients, log)
{
	for (let c in clients) {
		let f = c?.before_release;

		if (type(f) != 'function')
			continue;

		c.before_release = null;

		try {
			f(c);
		}
		catch (e) {
			log('warn', sprintf('a plugin client\'s before_release threw: %s', e));
		}
	}
};

export function start_gnss(self, log, cb)
{
	cb = cb ?? (() => null);

	if (!self.config?.gnss || self.gnss_started)
		return cb(null);

	if (!self.at)
		return cb({ error: 'unsupported', detail: 'no at channel' });

	let mfr = lc(sprintf('%s', self.info?.manufacturer ?? ''));
	let recipe = null;

	for (let r in GNSS_START)
		if (match(mfr, r.vendors)) {
			recipe = r;
			break;
		}

	if (!recipe) {
		log('info', sprintf('option gnss is set but no GNSS start command is known for %J — leaving the receiver alone',
			self.info?.manufacturer ?? '?'));
		return cb({ error: 'unsupported', detail: 'unknown vendor' });
	}

	let at = self.at;

	apply_gnss_nmea(self, log, recipe, at, () => (self.at !== at) ? cb({ error: 'unsupported', detail: 'no at channel' }) : at.send(recipe.cmd, (err, res) => {
		// THE CODE IS IN THE ERROR, not in the lines. `+CME ERROR: 504` is
		// parsed by atcmd into { error: 'cme', code: '504' } and the response
		// lines are then empty — so matching only `res.lines` never saw it, and
		// "session is ongoing" (the receiver is ALREADY RUNNING, which is
		// success for us) was reported as a failure and never latched
		// `gnss_started`. HW-seen on the GL-X3000 / RM520N, 2026-09-20: the
		// second start after a reload logged a warning and left the status
		// saying the receiver was not started while it was.
		let line = trim(sprintf('%s %s', join(' ', res?.lines ?? []), err?.code ?? ''));
		let already = err && recipe.ok_errors && match(line, recipe.ok_errors);

		if (err && !already) {
			log('warn', sprintf('gnss: %s failed: %J', recipe.cmd, err));
			return cb(err);
		}

		// latch only on success, so a failed start is retried on the next
		// bring-up instead of being remembered as done
		self.gnss_started = true;
		log('notice', sprintf('gnss: receiver on (%s)%s%s', recipe.cmd,
			already ? ' — was already running' : '',
			self.gps_tty ? sprintf(', NMEA on %s', self.gps_tty) : ''));
		cb(null);
	}, { timeout: 10000, expect_errors: recipe.ok_errors }));
};

export function dsd_from_serving(serving)
{
	let lte = serving?.lte != null;
	let nr  = serving?.nr != null;
	let mode = nr ? (serving.nr.mode ?? (lte ? 'NSA' : 'SA')) : (lte ? 'LTE' : null);

	return mode ? { mode: mode, lte: lte, nr: nr } : null;
};

// how far the system clock may be from the network's time before NITZ steps
// it (modem option nitz_time; deps.uc set_clock). Generous on purpose: NITZ
// is second-granular at best and some networks send it late, while a clock
// that is minutes off is wrong rather than drifting.
export const NITZ_TOLERANCE_S = 120;

// hand a network time to the daemon's clock policy, unless this modem's
// config switched it off (`option nitz_time '0'`)
export function nitz_apply(self, deps, epoch, tz_min)
{
	if (deps?.set_clock && self.config?.nitz_time !== false)
		deps.set_clock(epoch, tz_min, 'NITZ', { tolerance: NITZ_TOLERANCE_S });
};

// convert a QMI NAS Network-Time "Universal Time" struct (already UTC) to a Unix
// epoch, or null if absent/implausible. QMI months are 1-based (as timegm()
// expects). Guards against a modem pushing a zeroed NITZ frame before it has a
// real network time.
export function nitz_epoch(ut)
{
	if (ut?.year == null || ut.year < 2000 || ut.year > 2200 ||
	    ut.month == null || ut.month < 1 || ut.month > 12)
		return null;

	return timegm({
		year: ut.year, mon: ut.month, mday: ut.day ?? 1,
		hour: ut.hour ?? 0, min: ut.minute ?? 0, sec: ut.second ?? 0,
	});
};

// parse a Fibocom T700 +CTZV NITZ URC line into { epoch, tz_offset_min } —
// the NCM backend's equivalent of the QMI NETWORK_TIME_IND feed. The payload
// is `+CTZV: "yy/MM/dd,hh:mm:ss±qq"` with the timezone in QUARTER HOURS
// (+32 = +8h), like the QMI timezone_offset field. null on any implausible
// frame (the modem can push a zeroed NITZ before it has real network time).
export function nitz_ctzv(line)
{
	let m = match(line, /^\+CTZV:\s*"([0-9]{2})\/([0-9]{2})\/([0-9]{2}),([0-9]{2}):([0-9]{2}):([0-9]{2})([+-][0-9]+)"/);

	if (!m)
		return null;

	let epoch = nitz_epoch({
		year: 2000 + +m[1], month: +m[2], day: +m[3],
		hour: +m[4], minute: +m[5], second: +m[6],
	});

	return (epoch != null) ? { epoch: epoch, tz_offset_min: +m[7] * 15 } : null;
};

// derive a coarse mode from NAS radio interfaces (last-resort fallback; can't
// see NSA — an NSA anchor reports LTE only here). radio_ifs: 8=LTE, 12=5GNR.
// Backend-neutral URC handling. NITZ and the +CGEV PDN notifications are not
// NCM-specific — a QMI or MBIM modem with an AT port emits them just the same,
// and until now nothing consumed them there (open_at passed on_urc: null unless
// the backend defined one, which only NCM did).
//
// Returns a handler; a backend that needs more composes on top rather than
// re-implementing these two.
export function urc_common(self, o)
{
	let log = o.log;
	let deps = o.deps ?? {};

	return (line) => {
		// A temperature that arrives OUTSIDE its command. The EG18 answers
		// AT+QTEMP with a bare OK and prints "+QTEMP: \"xo_therm_buf\",\"32\"" a
		// moment later, so the reading lands in a window where no command is
		// running (ddimension/wwand#12, picocom transcript). Other Quectels
		// answer inline and never reach here — same command, same parser, two
		// firmware behaviours.
		if (match(line, /^\+QTEMP:/)) {
			let c = atcmd.parse_qtemp([ line ]);

			if (c != null) {
				self.temperature = { celsius: c, source: 'at' };
				log('debug', sprintf('temperature %d C (late +QTEMP)', c));
			}
		}

		// a USSD answer or a network-initiated USSD (27.007 +CUSD), for the
		// AT transport of ussd.uc
		if (match(line, /^\+CUSD:/))
			self._ussd_note?.('at', line);

		// a new SMS or a Cell Broadcast page (27.005 +CMTI, +CMT and +CBM —
		// the last two arrive with their PDU, atcmd.uc emit_urc), for sms_rx.uc
		if (match(line, /^\+(CMTI|CMT|CBM):/))
			self._sms_note?.('at', line);

		// NITZ (network identity/time, pushed at attach): recorded always,
		// applied to the clock per nitz_apply
		let tz = nitz_ctzv(line);

		if (tz) {
			self.network_time = { epoch: tz.epoch, tz_offset_min: tz.tz_offset_min };
			log('info', sprintf('network time (NITZ): %d utc, tz %+d min', tz.epoch, tz.tz_offset_min));
			nitz_apply(self, deps, tz.epoch, tz.tz_offset_min);
		}

		// +CGEV PDN events are the modem's own session notifications: DEACT pokes
		// the affected context's liveness probe (the probe's result decides, not
		// the URC), ACT pokes a settings re-read (the network may have reassigned
		// IPs on re-activation). Suppressed during an eSIM op, which drives its
		// own long-running AT sequence.
		let m = match(line, /^\+CGEV:.*\bPDN (ACT|DEACT)\s*(\d*)/);

		if (m && !self._esim_op) {
			let cid = +m[2];
			let is_deact = (m[1] == 'DEACT');

			for (let c in (self.contexts ?? []))
				if (!cid || c.cid == cid)
					is_deact ? c.liveness_poke?.() : c.settings_poke?.();
		}
	};
};

export function dsd_from_radio(radio_ifs)
{
	let lte = false, nr = false;

	for (let r in (radio_ifs ?? []))
		if (r == 8) lte = true;
		else if (r == 12) nr = true;

	let mode = nr ? (lte ? 'NSA' : 'SA') : (lte ? 'LTE' : null);

	return mode ? { mode: mode, lte: lte, nr: nr } : null;
};

// the 14 identifying IMEI digits (TAC+serial), dropping the check digit and any
// IMEISV software-version so IMEI (15) and IMEISV (16) forms compare equal.
function imei_key(s)
{
	return substr(replace(sprintf('%s', s ?? ''), /[^0-9]/g, ''), 0, 14);
}

// every modem state any backend may enter — the single source of truth for
// the names (the per-backend step chains use different subsets). set_state
// warns (does not refuse) on a name missing here: a typo'd state string
// would otherwise silently "work" while every consumer matching on it misses.
export const MODEM_STATES = {
	ABSENT: true,          // control device not present (waiting for hotplug)
	INIT_TRANSPORT: true,
	INIT_SERVICES: true,
	SET_OPMODE: true,      // QMI only
	SIM_UNLOCK: true,
	SIM_BLOCKED: true,     // terminal until reload (PIN/PUK)
	CONFIGURE_NET: true,   // QMI only
	CONFIGURING: true,     // QMI (deferred-settings apply) and NCM (attach cfg)
	INIT_DATAPATH: true,
	ATTACHING: true,       // MBIM packet-service attach
	REGISTERING: true,
	READY: true,
};

// timing defaults shared by all backends; each spreads its extras on top.
export const TIMING_BASE = {
	settle: 2000,          // settle after operating-mode changes
	reg_timeout: 240000,   // registration guard
	backoff_min: 5000,     // retry backoff after failures
	backoff_max: 30000,
	refresh_end: 10000,    // an announced card re-initialisation not ended by
	                       // then is applied by hand (sim.refresh_fallback)
	refresh_apply: 2000,   // card power-on -> unlock, as the eSIM bridge does
};

// match a configured wwand_sim list against a card identity: ICCID first
// (authoritative — needed for PIN overrides; trailing-F padding tolerated),
// then IMSI (option imsi, or an IMSI mistakenly put into the iccid field).
export function match_sim_override(sims, iccid, imsi)
{
	sims = sims ?? [];

	let norm = (x) => replace(lc(x ?? ''), /f+$/, '');

	if (iccid) {
		let want = norm(iccid);

		for (let s in sims)
			if (s.iccid && norm(s.iccid) == want)
				return s;
	}

	if (imsi)
		for (let s in sims)
			if ((s.imsi ?? '') == imsi || (s.iccid ?? '') == imsi)
				return s;

	return null;
};

// post-open identity gate: always emits 'identity'; when config pinned `imei`
// and the modem is a DIFFERENT device, emits 'identity_mismatch' and returns
// false (caller must halt bring-up — wrong modem = wrong SIM/PIN/APN).
export function check_identity(self, o)
{
	let got = self.info?.imei;
	let want = self.config?.imei;

	if (got != null && got != '')
		o.emit('identity', { imei: got, serial: self.config?.serial, model: self.info?.model });

	if (!want || got == null || got == '' || imei_key(want) == imei_key(got)) {
		// a different modem behind the same id starts with its own outage
		// counters, not the previous one's (recovery.uc note_identity) — and
		// only one this id accepts: a wrong modem refused below must not wipe
		// the outage of the right one. The 14-digit key, as compared above:
		// an IMEI and an IMEISV of one modem are one modem.
		if (got != null && got != '')
			self.recovery?.note_identity?.(imei_key(got));

		return true;
	}

	o.log('err', sprintf('identity mismatch: configured IMEI %s, modem reports %s — not binding this modem',
		want, got));
	self.identity_mismatch = { expected: want, found: got };
	o.emit('identity_mismatch', self.identity_mismatch);

	return false;
};

// scaffolding(self, o): install the protocol-neutral modem plumbing shared by
// all three state machines — state transitions, context attach/notify, recovery
// passthroughs. Sets self.set_state / attach_context / note_connect_success /
// trip_zero_rx, and returns { emit, notify_contexts } the state machine uses.
//   o.deps  — deps.on_event fans events out
//   o.rec   — recovery instance
export function scaffolding(self, o)
{
	// every backend gets the shared URC handling; one that needs more composes
	// on top by wrapping self.at_on_urc (see modem_ncm)
	self.at_on_urc = urc_common(self, o);

	let deps = o.deps;
	let log = o.log;
	let rec = o.rec;

	// surface parse-time dead-option notes ('pin' vs 'pincode' & co) on every
	// backend — the QMI live validation (config_check) re-adds them after its
	// reset; MBIM/NCM have no validate pass, this seed is their only source
	if (length(self.config?.config_notes ?? []) && self.config_warnings == null)
		self.config_warnings = map(self.config.config_notes, (n) => ({
			check: 'config', severity: 'warn', message: n,
			expected: null, actual: null,
		}));

	// carry the last registration problem across a re-init: the failure retry
	// recreates the modem object, which would wipe the reject cause. Marked
	// stale — any fresh detail (inline capture / telemetry) overwrites it, a
	// clean registration clears it.
	if (self.reg_detail == null && o.rec?.last_reg_detail != null)
		self.reg_detail = { ...o.rec.last_reg_detail, stale: true };

	// ...and the same for the EPS attach detail, for the same reason and with
	// the same tell. Without it the attach cause is written at the moment of
	// the failure and destroyed by the teardown that follows it, so the only
	// place it ever appeared was the log line — status and the LuCI page saw
	// null every time they looked (measured on a GL-X3000 with a deliberately
	// wrong APN: the timeout logged the attach state and `attach_info` in the
	// status was null seconds later, 2026-09-20).
	if (self.attach_info == null && o.rec?.last_attach_info != null)
		self.attach_info = { ...o.rec.last_attach_info, stale: true };

	let emit = (event, data) => {
		if (deps.on_event)
			deps.on_event(self, event, data);
	};

	// for the feature modules outside the backends (ussd.uc), which report
	// what the network sent the same way a backend reports its own events
	self._emit = emit;

	let notify_contexts = (event, data) => {
		for (let ctx in self.contexts)
			ctx.modem_event(event, data);
	};

	self.set_state = function(state, data) {
		if (self.state == state)
			return;

		// warn-only registry check (see MODEM_STATES)
		if (!MODEM_STATES[state])
			log('warn', sprintf('set_state: unknown modem state %J (typo?)', state));

		log('info', sprintf('state %s -> %s', self.state, state));
		self.state = state;

		// a new bring-up (hotplug, a manual restart) re-decides the config
		// error; leaving the note would report a failure the attempt may cure
		if (state != 'ABSENT' && self.config_error) {
			if (self.control_note == self.config_error)
				self.control_note = null;

			self.config_error = null;
		}
		emit('state', { state: state, ...(data ?? {}) });
	};

	self.attach_context = function(ctx) {
		let before = attach_owner(self.contexts, self.attach_numbered);

		push(self.contexts, ctx);

		// The init chain reached its attach step before any interface was
		// bound (no context to take the APN from), so the attach profile was
		// left as it was. Program it now, from the first context to bind —
		// otherwise the modem stays attached with whatever profile 1 held
		// until its next init, and an APN set in the config does nothing.
		if (self._attach_pending && type(self.reapply_sim) == 'function') {
			self._attach_pending = false;
			self.reapply_sim();
		}
		// ...and AGAIN when a later interface takes the attach profile over
		// (attach_owner): the first to bind is only provisional — an `auto 0`
		// interface on profile 2 binding before the one on profile 1 would
		// otherwise keep the attach APN for good. reapply_sim writes only what
		// differs.
		else if (before && before !== attach_owner(self.contexts, self.attach_numbered) &&
		         type(self.reapply_sim) == 'function')
			self.reapply_sim();

		if (self.state == 'READY')
			ctx.modem_event('ready');
	};

	// counterpart for reload teardown: without it a replaced context stays in
	// self.contexts forever — retained closures AND still receiving events
	self.detach_context = function(ctx) {
		self.contexts = filter(self.contexts, (c) => c != ctx);
	};

	// admin control-protocol switch (QMI <-> MBIM) — identical across all
	// three backends: on success the modem resets and re-enumerates, so drop
	// clients/timers immediately; discovery rebuilds the modem afterwards.
	self.switch_protocol = function(target, cb) {
		protoswitch.switch_protocol(self, target, (err, res) => {
			if (!err && res.resetting) {
				emit('protocol_switch', { target: target });
				notify_contexts('lost');
				self.teardown();
				self.set_state('ABSENT');
			}

			cb(err, res);
		});
	};

	self.protocol_switch_supported = function() {
		return protoswitch.supported(self.info?.model);
	};

	// terminal SIM block: one emitter for the set_state/emit/notify triple that
	// every backend repeated (payload passes through untouched — QMI hands the
	// full err object incl. `blocked`, MBIM/NCM hand { reason, retries })
	let sim_block = (data) => {
		self.set_state('SIM_BLOCKED', data);
		emit('sim_blocked', data);
		notify_contexts('sim_blocked', data);
	};

	// re-match the per-SIM override for the (possibly new) card and announce
	// it — the shared tail of every backend's reapply_sim. Identity is passed
	// explicitly: QMI deliberately matches the RAW re-read values (a failed
	// read must not keep matching the old card), MBIM/NCM pass self.info.*.
	let resolve_active_sim = (iccid, imsi) => {
		self.active_sim = match_sim_override(self.config?.sims, iccid, imsi);
		log('notice', sprintf('sim reapply: iccid %s imsi %s%s',
			iccid ?? '?', imsi ?? '?',
			self.active_sim ? ' (matched a configured wwand_sim)' : ''));
		emit('sim_refresh', { iccid: self.info.iccid, imsi: self.info.imsi });
	};

	// READY epilogue shared by the backends. The 'registered' emit can run a
	// SYNCHRONOUS config reload that tears this very instance down (HW-hit on
	// the Cudy LT300: autosetup phase 2 writes uci and reloads) — `after`
	// (telemetry/LOC start) runs only when the modem survived the emit.
	let enter_ready = (after) => {
		self.set_state('READY');
		emit('registered', self.reg);
		notify_contexts('ready');

		// best-effort and fire-and-forget: GNSS is not part of being connected,
		// and a modem that will not start it must not hold up the interface
		start_gnss(self, log);

		if (self.state == 'READY' && after)
			after();
	};

	self.note_connect_success = function() {
		rec.on_connect_success();
	};

	// zero-rx watchdog tripped on a context of this modem: inbound bytes have
	// not moved for the configured window while QMI still reports the bearer
	// CONNECTED. `why` names the watchdog in the log: 'zero-rx' (the default, a
	// context's rx counter) or 'tx stall' (the daemon's transmit-queue watch).
	// Both are the same verdict — the data path is dead while the modem claims
	// it is not — and get the same recovery.
	//
	// THE MODEM'S OWN RESET FIRST, the board's hardware only as the fallback —
	// the order hwops.modem_reset keeps, for its reason: a reset-line pulse or
	// a power cut stops the modem mid-write, and its EFS/NV is what such a cut
	// can corrupt (ddimension/openwrt-repo#4). Going straight to the board
	// skipped a reset that works: on a tx stall the control channel still
	// answers (the trip itself checks that its error streak did not grow), so
	// the modem can act on it (evidence: ddimension/wwand#76). The board steps
	// in when the reset is refused, or when the modem acknowledged it and is
	// still on the bus `reset_fallback` seconds later (default 30), which a real
	// reboot is not. The gentler retry / opmode-cycle rungs do nothing for a
	// dead data path, so neither is tried.
	//
	// Branch on can_repower(), not on usb_repower()'s bare bool, which cannot
	// tell "no mechanism" from "refused" apart (ddimension/wwand#59).
	self.trip_zero_rx = function(why) {
		why ??= 'zero-rx';

		let can_repower = rec.can_repower();
		let soft = type(self.reset) == 'function';

		// No reset of its own on this backend: the board is all there is.
		// usb_repower() keeps its own evidence rule for that call.
		if (!soft) {
			if (can_repower)
				rec.usb_repower();
			else
				log('warn', sprintf('%s: no modem reset on this backend and no repower mechanism — not resetting', why));

			return;
		}

		// usb_repower()'s evidence rule holds for the reset too: never a modem
		// that has never answered us. Log each skip so a field capture shows why
		// a stall did or did not reset.
		if (!self.counters.proto_ok) {
			log('warn', sprintf('%s: this control channel has never answered — not resetting', why));
			return;
		}

		// Where the reset is all there is, it does not cut across an in-flight
		// reattach, a parked (low-power) radio, or a modem being torn down. A
		// board that can repower is not held back by them: the watch trips once
		// per stall (context_common tx_stall_watch, `tripped`), so a skip here
		// would leave that stall with no recovery at all.
		if (!can_repower && (self._reattaching || self.lowpower_parked || self.detached)) {
			log('info', sprintf('%s: a reattach / low-power park / detach is in flight — not resetting', why));
			return;
		}

		// A modem carries more than one context and two can trip on the same
		// tick; a per-modem latch keeps that to a single reset, held until the
		// reset is settled (failed, or the fallback window closed), so the
		// modem is not reset twice.
		if (self._zero_rx_resetting)
			return;
		self._zero_rx_resetting = true;

		// cancel_zero_rx_fallback() moves this on, so a reset that answers
		// after a stop() cannot arm a fallback for a modem the daemon dropped
		let gen = self._zero_rx_gen = (self._zero_rx_gen ?? 0) + 1;

		// the daemon counts the ABSENT transitions of this modem object
		// (daemon.uc on_modem_event): one more than now = it left the bus
		let absent0 = self._absent_count ?? 0;

		log('err', sprintf('%s: resetting the modem', why));
		self.reset((err) => {
			if (self._zero_rx_gen != gen)
				return;

			// a modem a firmware reset strands (hwops.firmware_reset_strands)
			// got a radio cycle, or a refusal: it stays on the bus either way,
			// and a board repower would reboot its firmware all the same
			if (self.reset_strands) {
				self._zero_rx_resetting = false;
				return;
			}

			if (err) {
				self._zero_rx_resetting = false;

				// unsupported_on_backend (NCM without AT, MBIM without
				// passthrough or AT) or a refused reset
				if (rec.can_repower()) {
					log('warn', sprintf('%s: modem reset failed (%J) — repowering', why, err));
					rec.usb_repower();
				}
				else
					log('warn', sprintf('%s: modem reset failed: %J', why, err));

				return;
			}

			if (!rec.can_repower()) {
				self._zero_rx_resetting = false;
				return;
			}

			let s = +(self.config?.reset_fallback ?? 0);
			let wait = (s > 0) ? s * 1000 : (self.timing?.reset_fallback_ms ?? 30000);

			self._zero_rx_fallback = uloop.timer(wait, () => {
				self._zero_rx_fallback = null;
				self._zero_rx_resetting = false;

				if ((self._absent_count ?? 0) > absent0 || self.state == 'ABSENT')
					return;

				log('err', sprintf('%s: still on the bus %d s after the modem reset — repowering', why, wait / 1000));
				rec.usb_repower();
			});
		});
	};

	// A pending fallback must not power-cycle hardware for a modem object the
	// daemon has dropped, or from a daemon on its way out (daemon.uc
	// stop_local, whose loop runs on for the plugins' hand-back).
	self.cancel_zero_rx_fallback = function() {
		self._zero_rx_gen = (self._zero_rx_gen ?? 0) + 1;
		self._zero_rx_fallback?.cancel?.();
		self._zero_rx_fallback = null;
		self._zero_rx_resetting = false;
	};

	// administrative teardown (daemon shutdown / reload / modem removed)
	self.stop = function() {
		self.cancel_zero_rx_fallback();
		self.teardown();
		self.set_state('ABSENT');
	};

	// control transport reported the device vanished (on_gone): notify contexts,
	// tear down, go ABSENT and announce removal so the daemon detaches. (NCM never
	// calls this — removal arrives as a net hotplug — but keeps the contract uniform.)
	self._device_gone = function() {
		log('warn', 'device disappeared');
		notify_contexts('lost');
		self.teardown();
		self.set_state('ABSENT');
		emit('removed', {});
	};

	// THE PDNS END BEFORE THE ATTACH DOES. Anything that takes this modem off
	// the network — a reattach's radio cycle, the ladder's opmode cycle, a
	// detach — stops every CONNECTED session first (WDS STOP_NETWORK, MBIM
	// deactivate, CGACT=0) and only then runs `fn(done)`. The other order
	// leaves the network to drop the bearers implicitly with the detach, the
	// modem to learn of it from the call-end that follows, and the daemon to
	// redial into the radio-off window — each such dial fails, counts toward
	// the recovery ladder and is one more call allocation on the modem.
	//
	// `_reattaching` holds the daemon's own reconnect off while it runs
	// (daemon.uc on_context_event, case 'down'). `reason` is the stopped
	// contexts' down reason ('reattach', or 'admin' for an operator's detach).
	// With `handback` the stopped contexts are announced afterwards
	// ('sessions_released' → the daemon's reconnect, which waits for READY);
	// a detach passes false and leaves them to the attach's re-registration.
	//
	// cb(err, res, released, failed): fn's own result; `released` the contexts
	// stopped, `failed` [{ context, step: 'down' }]. A snapshot taken once — a
	// context back up meanwhile is not stopped again.
	self.with_sessions_released = function(reason, fn, cb, handback) {
		let todo = filter(self.contexts ?? [], (c) => c.state == 'CONNECTED');
		let released = [], failed = [];
		let next;   // forward-declared (self-referencing arrow)

		self._reattaching = true;

		next = () => {
			if (length(todo)) {
				let c = shift(todo);

				return c.down((err) => {
					if (err)
						push(failed, { context: c.name ?? '?', step: 'down' });
					else
						push(released, c);

					next();
				}, reason);
			}

			if (length(released))
				log('notice', sprintf('%d PDN session(s) stopped before the detach', length(released)));

			fn((err, res) => {
				self._reattaching = false;

				if (handback !== false && length(released))
					emit('sessions_released', { contexts: released });

				cb?.(err, res, released, failed);
			});
		};

		next();
	};

	return { emit: emit, notify_contexts: notify_contexts, sim_block: sim_block,
	         enter_ready: enter_ready, resolve_active_sim: resolve_active_sim };
};

// install "record a failed connection cycle" for modems with no live DMS to
// cycle (MBIM, NCM): bump the recovery counter and run only the reboot/usb_repower
// rungs. QMI installs its own richer version that also cycles opmode / resets.
// handlers (optional): { opmode_cycle: (done) => …, modem_reset: (done) => … }
// — backend implementations for the two soft recovery rungs. Without them the
// rungs are no-ops and the ladder silently skips from plain retries to board
// repower; every backend that has the primitives should pass them.
export function note_connect_failure_light(self, rec, handlers)
{
	self.note_connect_failure = function(done) {
		done = done ?? ((a) => null);

		let action = rec.on_attempt();

		if (action == 'reboot')
			rec.reboot('connection attempt limit reached');
		else if (action == 'usb_repower')
			rec.usb_repower();
		else if (action == 'opmode_cycle' && handlers?.opmode_cycle)
			// the sessions end before the radio goes off (with_sessions_released)
			return self.with_sessions_released('reattach',
				(cycled) => handlers.opmode_cycle(() => cycled()),
				() => done(action));
		else if (action == 'modem_reset' && handlers?.modem_reset)
			return handlers.modem_reset(() => done(action));

		done(action);
	};
};

// make_fail(self, o): shared "a bring-up step failed" handler. Runs the modem's
// note_connect_failure, then on the resulting ladder action emits 'error', tears
// down, and either stops (reboot pending) or schedules a capped-backoff retry of
// self.start(). Returns fail(stage, err). (The daemon ignores the 'error' event;
// it is test/observability only.)
//   o.timing          — { backoff_min, backoff_max }
//   o.set_retry_timer — (timer) => …  store where teardown cancels it
// shared modem-factory preamble (identical in all three backends): recovery
// instance wired to the board repower hook, persisted counters loaded, and the
// counters/recovery/log_fn fields attached to self. Returns the rec instance.
export function make_recovery(self, opts, log, proto)
{
	let rec = recovery_mod.create({
		id: opts.id,
		// persisted with the counters: a protocol change invalidates `proven`
		protocol: opts.protocol,
		failreboot: (opts.config ?? {}).failreboot,
		recovery_steps: (opts.config ?? {}).recovery_steps,
		proto_error_limit: (opts.config ?? {}).proto_error_limit,
		unarmed_reset_after: (opts.config ?? {}).unarmed_reset_after,
		now: opts.recovery?.now,
		fx: opts.recovery?.fx ?? netlink.default_fx((l, m) => log(l, m)),
		state_dir: opts.recovery?.state_dir,
		reboot_delay: opts.recovery?.reboot_delay,
		// board-provided modem repower (power-cycle or reset-gpio pulse)
		repower: opts.recovery?.repower,
		// ...and whether that repower would actually act (the daemon knows the
		// real GPIOs; the repower closure above is handed over even when it no-ops)
		can_repower: opts.recovery?.can_repower,
		// ...and which of the two it would be: a named RESET line, or null
		reset_line: opts.recovery?.reset_line,
		log: (l, m) => log(l, m),
	});

	rec.load();

	// Tell the ladder which control protocol this modem run settled on. It
	// withdraws the permission to touch hardware whenever that changes, because
	// "the modem answered once" was proved with the PREVIOUS choice and says
	// nothing about the new one. Without this a corrected misdetection would
	// inherit the arming from the wrong protocol.
	rec.note_protocol(proto ?? opts.protocol ?? null);

	self.counters = rec.counters;
	self.recovery = rec;
	self.log_fn = log;

	return rec;
};

// A 3-DIGIT MNC IS NOT KNOWABLE FROM THE NUMBER. 310/030 and 310/30 are
// different operators and both are the integer 30, so every writer that has
// only the number has to be TOLD the width — QMI carries it in its own TLV
// (libqmi 1.38: Set System Selection Preference input 0x1A, Set Preferred
// Networks 0x11) and AT+COPS states it by how many digits it writes.
//
// `digits` wins when given; otherwise a string that still HAS three digits
// settles it, and so does any value of 100 or more. Everything else stays two,
// which is what shipped.
export function mnc_width(mnc, digits)
{
	if (+digits == 3 || +digits == 2)
		return +digits;

	if (type(mnc) == 'string' && length(replace(mnc, /[^0-9]/g, '')) == 3)
		return 3;

	return (+mnc >= 100) ? 3 : 2;
};

// zero-pad an MNC to that width. NOT sprintf('%0*d'): ucode's sprintf does not
// implement the `*` width — it emits the directive verbatim and shifts the
// remaining arguments along (measured on the host interpreter, 2026-09-19; the
// same limitation is noted in wwandctl_fmt.uc:49).
export function mnc_text(mnc, width)
{
	let out = sprintf('%d', +mnc);

	while (length(out) < width)
		out = '0' + out;

	return out;
};

export function make_fail(self, o)
{
	return (stage, err) => {
		// A CANCELLATION IS NOT A FAILURE. Destroying the clients on teardown
		// delivers a synchronous `cancelled` to everything in flight, and the
		// init chain's callbacks do not all filter it — so a modem that was
		// deliberately stopped used to walk its own failure ladder, bump the
		// PERSISTED attempt counter and arm `uloop.timer(backoff, self.start)`
		// below, resurrecting itself. Over enough cycles a ghost can climb to a
		// board power-cycle or a reboot.
		//
		// A generation check does NOT belong here, tempting as it looks:
		// make_fail is built once per modem, so it cannot know the generation
		// the bring-up started with, and reading self._gen when the callback
		// arrives compares a value with itself. NCM has no generation counter
		// at all, and this helper is shared with it. The cancellation is the
		// signal.
		if (err?.error == 'cancelled')
			return o.log('debug', sprintf('%s: cancelled with the session, not a failure', stage));

		// NOR IS A CONFIGURATION ERROR. A step that marks its error `config`
		// has refused a combination no retry can change (a vendor driver
		// already in QMAP and an interface with no `mux_id`): counting it as an
		// attempt walked the recovery ladder through a modem reset and a board
		// power-cycle to a reboot of the router, none of which touches the
		// config (evidence: ddimension/wwand#66). Stop, say why, and wait: an
		// edit that cures it changes the modem's signature, and apply_config
		// then restarts the modem (daemon.uc modem_sig).
		if (err?.config) {
			o.log('err', sprintf('failed in %s: %J — a configuration error: no retry and no recovery until the configuration changes',
				stage, err));

			self.config_error = sprintf('configuration error in %s: %s', stage, err.error);
			self.control_note = self.config_error;

			o.emit('error', {
				stage: stage, err: err,
				attempts: self.counters.attempts, action: 'config',
			});

			self.teardown();
			self.set_state('ABSENT', { config_error: err.error });
			return;
		}

		o.log('err', sprintf('failed in %s: %J', stage, err));

		// keep the last fresh registration problem on the persistent recovery
		// record: the retry recreates the modem object, which would otherwise
		// wipe the reject cause the user needs to see (scaffolding re-seeds it)
		if (o.rec && self.reg_detail && !self.reg_detail.stale)
			o.rec.last_reg_detail = self.reg_detail;

		if (o.rec && self.attach_info && !self.attach_info.stale)
			o.rec.last_attach_info = self.attach_info;

		self.note_connect_failure((action) => {
			o.emit('error', {
				stage: stage, err: err,
				attempts: self.counters.attempts, action: action,
			});

			self.teardown();

			if (action == 'reboot') {
				self.set_state('ABSENT');
				return;   // no retry, reboot is pending
			}

			// NOT FROM INSIDE A TEARDOWN. The ladder's done() can be paid out
			// by a teardown retiring the continuations it owes, and a retry
			// armed there is armed AFTER that teardown's cancel pass — so it
			// survives and restarts a modem the operator just stopped. The
			// backend raises a depth counter around its teardown for exactly
			// this question (modem.uc); a backend that does not set one reads 0
			// and behaves as before.
			if ((self._teardown_depth ?? 0) > 0)
				return o.log('debug', sprintf('%s: failed during teardown — no retry armed', stage));

			let backoff = min(o.timing.backoff_min * self.counters.attempts,
			                  o.timing.backoff_max);

			self.set_state('ABSENT', { retry_in: backoff });
			o.set_retry_timer(uloop.timer(backoff, () => self.start()));
		});
	};
};

// watch_driver(o): the adaptive "fast telemetry" cadence shared by the QMI and
// MBIM state machines. While a consumer polls (modem_signal/modem_cells over
// ubus), runs o.refresh at most once per min_interval, NON-OVERLAPPING (next
// cycle scheduled only after the previous finishes, so it stretches under load),
// and decays back to idle `decay` ms after the last poll.
//   o.alive   () => bool   — control channel up
//   o.ready   () => bool   — self.state == 'READY'
//   o.refresh (done) => …  — run one refresh cycle; call done() EXACTLY ONCE when
//                            it finishes or bails. done() reschedules iff still
//                            watched and alive, else goes idle (a bail with
//                            !alive() stops the loop).
//   o.min_interval?  ms (default 1000) — never poll faster than this
//   o.decay?         ms (default 6000) — idle-out delay after the last watch()
// Returns { watch(), stop() }.
export function watch_driver(o)
{
	let min_interval = o.min_interval ?? 1000;
	let decay = o.decay ?? 6000;

	let decay_timer = null, fast_timer = null;
	let active = false, running = false;

	// mutually-referencing arrows -> forward-declare (ucode TDZ trap)
	let tick, finish;

	finish = () => {
		if (active && o.alive())
			fast_timer = uloop.timer(min_interval, tick);
		else
			running = false;
	};

	tick = () => {
		fast_timer = null;

		if (!active || !o.ready() || !o.alive()) {
			running = false;
			return;
		}

		running = true;
		o.refresh(finish);
	};

	return {
		watch: function() {
			active = true;

			if (decay_timer)
				decay_timer.cancel();

			decay_timer = uloop.timer(decay, () => {
				active = false;
				decay_timer = null;
			});

			// kick an immediate refresh so the first poll already returns fresh data
			if (!running && o.ready() && o.alive())
				tick();
		},

		stop: function() {
			if (decay_timer) { decay_timer.cancel(); decay_timer = null; }
			if (fast_timer)  { fast_timer.cancel();  fast_timer = null; }
			active = running = false;
		},
	};
};

// telemetry_at(self): the AT engine a telemetry poll runs over — the dedicated
// 'at2' channel when the modem has one, else the control channel (self.at).
// Both are opened up front by open_at(); this only selects between them.
//
// NEVER returns null: a torn-down modem (close_at ran — teardown/reload can happen
// synchronously under an emit while a poll callback is still in flight) gets a stub
// engine whose send() fails immediately, so the many unguarded
// `telemetry_at(self).send(...)` call sites degrade to an AT error instead of
// crashing on `null.send` (HW-hit: autosetup phase-2 reload on the Cudy LT300 tore
// the modem down inside the 'registered' emit; the READY hook then ran on the corpse).
// How many bare ERRORs in a row retire a telemetry command.
//
// Not one. AT+CHIPTEMP was latched off on its FIRST error and the modem then
// reported no temperature for the rest of the session, because the command form
// was wrong rather than the command absent (ddimension/wwand#12). A modem also
// answers a plain ERROR while it is busy. Three consecutive refusals with no
// success in between is firmware, not weather.
const AT_RETIRE_AFTER = 3;

// How many timeouts of ONE command retire it — counted only while the port
// answers other commands in between (telemetry_at). More than the ERROR count:
// a timeout costs a whole probe wait each time, but it is also the weaker
// evidence, so it takes longer to convince.
const AT_RETIRE_SILENT_AFTER = 5;

// How many timed-out telemetry COMMANDS with nothing answering in between give
// a SEPARATE telemetry side channel (at2) up altogether. The per-command retire
// above cannot fire when the channel answers nothing at all — its guard needs
// some OTHER command to answer in between — so an at2 whose read path has wedged
// (HW-seen on an RG520N-EB over an MHI DUN AT port, ddimension/wwand#60, 2026-10-18: every AT times out while the
// QMI data path stays fine) is polled forever, every command timing out on every
// tick. When at2 proves wholly dead we close JUST it and fall telemetry back to
// the control channel; a modem whose telemetry already shares the control engine
// has nothing to give up (closing it would strand the modem on NCM). ~5 poll
// cycles; larger than the per-command count because closing a port is heavier.
const AT_PORT_DEAD_AFTER = 20;

// Has this AT channel given up on every one of these commands? The question a
// telemetry family asks about its OWN signal source before deciding whether the
// serving-cell read is authoritative: a modem that refuses AT+QSINR? has no
// per-branch SINR, so the value in the QENG line is the only one there is.
export function at_retired(self, ...cmds)
{
	for (let c in cmds)
		if (!(self._at_retired?.[c]))
			return false;

	return length(cmds) > 0;
};

// The telemetry AT channel, with a memory of what this firmware refuses.
//
// The polling loops ask 21 different vendor commands, most of them specific to
// one manufacturer's AT set, and a modem that does not implement one answers
// ERROR every time it is asked. atcmd logs every error at warn — deliberately,
// so a silent line-drop cannot hide a failure — so an unimplemented command
// polled on the fast loop writes a warn line per second, forever. A Quectel
// EC200A on a RUT200 produced four of them per second (AT+QRSRP?, AT+QRSRQ?,
// AT+QSINR?, AT+QCAINFO) and drowned the log (ddimension/wwand#19, 2026-09-11).
//
// A per-manufacturer gate cannot fix this and the same report proves it: the
// EC200A IS a Quectel, and AT+QENG="servingcell" — gated on exactly that
// manufacturer — works on it. The Q-command set is not one set; it varies by
// module, and a model table would never be finished. So ask the modem, once,
// and believe its answer.
//
// A BARE `ERROR` retires a command. `+CME ERROR: <n>` never does: it is a
// runtime condition (SIM not ready, no network) that says nothing about whether
// the firmware knows the command. atcmd already separates the three
// (atcmd.uc:1154 vs :1155 vs :1099).
//
// A TIMEOUT retires one only when the PORT IS PROVABLY ALIVE. On its own a
// timeout means the port is wedged or the modem busy — then every command goes
// silent, and retiring on that would silence telemetry that works. But a
// command that times out while the same port answers the others is a command
// this firmware path never answers: an RG520N-EB behind an MHI DUN bridge
// echoed AT+QENG="servingcell" and never replied, 0 of 40+ per boot, while
// AT+CSQ and AT+QCAINFO answered on the same port (ddimension/wwand#56). So
// a timeout counts only if some OTHER command got an answer since this one
// last timed out (`_at_alive`, bumped on every answer), and
// AT_RETIRE_SILENT_AFTER of those retire it. A port that answers nothing
// counts nothing.
//
// The memory is cleared with the AT channel (close_at), so a re-open after a
// protocol switch or a re-enumeration asks again from scratch.
export function telemetry_at(self)
{
	let at = self.at_telemetry;

	if (!at)
		return {
			send: (cmd, cb) => { if (cb) cb('closed', null); },
			run_sequence: (cmds, cb) => { if (cb) cb(); },
			close: () => null,
		};

	return {
		// o: passed through to atcmd.send (timeout, probe)
		send: (cmd, cb, o) => {
			if (self._at_retired?.[cmd])
				return cb ? cb({ error: 'unsupported',
				                 detail: sprintf('retired after %s', self._at_retired[cmd] === true ? 'repeated ERROR' : self._at_retired[cmd]) }, null) : null;

			at.send(cmd, (err, res) => {
				let silent = (err?.error == 'timeout');

				// the port answered (anything but silence or a closed port)
				if (!silent && err?.error != 'closed') {
					self._at_alive = (self._at_alive ?? 0) + 1;
					// the side channel answered -> it is not wholly dead
					self._at_dead = 0;
				}

				if (silent) {
					// PORT-LEVEL give-up, of a SEPARATE telemetry side channel
					// (at2) only. Count consecutive timed-out telemetry COMMANDS
					// (any answer above clears _at_dead); once at2 is wholly dead
					// close JUST it and fall telemetry back to the control engine.
					// Where telemetry already runs on the control engine
					// (at_telemetry == at) there is nothing to give up — closing
					// it would strand the modem on NCM — so the count does
					// nothing there. (ddimension/wwand#60)
					self._at_dead = (self._at_dead ?? 0) + 1;
					if (self._at_dead >= AT_PORT_DEAD_AFTER &&
					    self.at_telemetry && self.at_telemetry != self.at) {
						self._at_log?.('notice', sprintf('at2 answered nothing in %d consecutive telemetry commands — closing it; telemetry falls back to the control path, re-probed on the next modem init',
							AT_PORT_DEAD_AFTER));
						// switch over FIRST: abort() completes what was queued
						// on at2, and a callback that sends its next telemetry
						// command must already reach the control engine
						let dead = self.at_telemetry;

						self.at_telemetry = self.at;
						self._at_dead = 0;

						if (dead.abort)
							dead.abort();
						else
							dead.close();
						return cb ? cb({ error: 'closed' }, null) : null;
					}

					let seen = self._at_silent?.[cmd];

					self._at_silent ??= {};

					// counted only when the port answered something else
					// since this command last went silent
					if (seen == null || seen.alive != (self._at_alive ?? 0)) {
						let n = (seen?.n ?? 0) + 1;

						self._at_silent[cmd] = { n: n, alive: self._at_alive ?? 0 };

						if (n >= AT_RETIRE_SILENT_AFTER) {
							self._at_retired ??= {};
							// the cause, for the error a caller gets from now on
							self._at_retired[cmd] = 'repeated timeouts on a port that answers';
							self._at_log?.('notice', sprintf('%s went unanswered %d times while the port answered everything else — not asking again (re-probed on the next modem init)',
								cmd, AT_RETIRE_SILENT_AFTER));
						}
					}
				}
				else if (self._at_silent)
					// an answer of any kind ends the streak, as for ERROR
					delete self._at_silent[cmd];

				if (err?.error == 'ERROR') {
					self._at_errors ??= {};
					self._at_errors[cmd] = (self._at_errors[cmd] ?? 0) + 1;

					if (self._at_errors[cmd] >= AT_RETIRE_AFTER) {
						self._at_retired ??= {};
						self._at_retired[cmd] = true;
						self._at_log?.('notice', sprintf('%s refused %d times — this firmware does not implement it; not asking again (re-probed on the next modem init)',
							cmd, AT_RETIRE_AFTER));
					}
				}
				else if (self._at_errors)
					// ANY other outcome breaks the streak, not just success.
					// Counting a bare ERROR either side of a `+CME ERROR` or a
					// timeout as "consecutive" would retire on evidence that is
					// not about the firmware at all — those two say the modem is
					// busy or the port is wedged, i.e. exactly the conditions
					// under which a working command answers badly.
					delete self._at_errors[cmd];

				if (cb)
					cb(err, res);
			}, o);
		},
		run_sequence: (cmds, cb) => at.run_sequence(cmds, cb),
		close: () => at.close(),
	};
};

// reset_stack_at(self, at_opts, log): emergency modem stack reset over a raw
// AT write (AT+CFUN=1,1) — the escape hatch for a wedged QMI side
// (ClientIdsExhausted). Deliberately bypasses the daemon's atcmd engines:
// they are not opened yet at alloc time (this runs in the ALLOCATE_CID
// error path), and the failure path tears the modem object down right after,
// so the reset must be on the wire by the time the error propagates. Opens
// the AT transport directly, writes, closes — no probe, no queue, no answer
// expected (the modem resets itself regardless; HW-verified on the Huawei
// E182E, 2026-08-31: CFUN re-enumerates the device and the table comes back
// fresh).
// `why` names the reason in the log. Returns true when the write went out.
export function reset_stack_at(self, at_opts, log, why)
{
	why ??= 'client table exhausted';

	let fxi = at_opts?.fx;

	if (!fxi) {
		log('warn', 'modem reset (CFUN) impossible — no sysfs/at accessor');
		return false;
	}

	let ch = atcmd.find_at_channels(fxi, self.device, self.config?.tty);

	if (!ch.primary) {
		log('warn', 'modem reset (CFUN) impossible — no AT port');
		return false;
	}

	let open_transport = at_opts?.open_transport ?? atcmd.open_transport;
	let tr = open_transport(ch.primary, 115200, (level, msg) => log(level, msg));

	if (!tr) {
		log('warn', sprintf('modem reset (CFUN) impossible — AT port %s will not open', ch.primary));
		return false;
	}

	tr.write('AT+CFUN=1,1\r');
	tr.close();
	log('notice', sprintf('modem reset (CFUN) sent — %s', why));
	return true;
};

// THE MODEM RESET WHEN THE CONTROL CHANNEL IS THE THING THAT HANGS. QMI's
// reset is a DMS request, MBIM's goes over the QMI passthrough — both need the
// very channel that stopped answering. An EG25-G hung its QMI side three times
// in one afternoon while its AT port answered normally (EG25GGBR07A08M2G,
// 2026-10-01: CTL SYNC and GET_VERSION_INFO time out on every bring-up, ATI /
// +CPIN / +COPS fine); the ladder's opmode cycle and modem reset were no-ops
// for want of a DMS client, a Pi has no reset GPIO, and the only rung left
// was rebooting the router. AT+CFUN=1,1 resets the modem from the side that
// still works. Through the open AT engine when there is one (the answer is
// read and the queue respected), else a raw one-shot write on the port
// (reset_stack_at) — during a failed bring-up the engine is not open yet.
// NOT through AT-over-MBIM (`at_over_mbim`): that engine rides the MBIM
// channel, which is the one that hangs, so it is no way out.
// cb(sent: bool), exactly once. Sent = the modem answered, or the request
// timed out after it was written (a modem that resets drops the answer). An
// engine closed under the request never calls back at all (atcmd.close drops
// its queue), so a timer of our own answers false for it — otherwise the
// ladder's done() and an admin reset's ubus reply would wait forever.
export function at_reset(self, at_opts, log, why, cb)
{
	cb ??= (sent) => null;

	if (self.at && !self.at_over_mbim) {
		// guard forward-declared: `once` names it, and ucode resolves a name
		// declared after the closure as an undeclared global, which throws
		// under 'use strict' on the first answer
		let answered = false, guard;
		let once = (v) => {
			if (answered)
				return;

			answered = true;
			guard?.cancel();
			cb(v);
		};
		guard = uloop.timer(10000, () => once(false));

		log('warn', sprintf('modem reset over AT (AT+CFUN=1,1) — %s', why));
		self.at.send('AT+CFUN=1,1', (err) => once(!err || err.error == 'timeout'), { timeout: 8000 });
		return;
	}

	cb(reset_stack_at(self, at_opts, log, why));
};

// +CSQ: <rssi>,<ber> — rssi 0..31 coded (99 = unknown) -> dBm. The shared CSQ
// floor read for signal fallback paths (NCM baseline, and the QMI backend's
// fallback when the modem has no working QMI signal message).
export function parse_csq(lines)
{
	for (let l in (lines ?? [])) {
		let m = match(l, /\+CSQ:\s*([0-9]+),/);

		if (m) {
			let raw = +m[1];

			return { rssi_raw: raw, rssi: (raw != 99) ? (-113 + 2 * raw) : null };
		}
	}

	return null;
};

// merge a CSQ RSSI floor into self.signal without clobbering per-RAT metrics
export function sig_csq_floor(self, s)
{
	let base = { ...(self.signal ?? {}) };

	if (s) {
		base.rssi_raw = s.rssi_raw;

		if (base.lte == null && base.nr5g == null)
			base.rssi = s.rssi;
	}

	self.signal = base;
};

// the ONLY source of NR5G neighbour cells — QMI Get Cell Location Info carries
// none (only the NR serving cell), so ALL backends read them over the shared AT
// side channel (AT+QENG="neighbourcell", Quectel/ASR). Best-effort: gated on an
// active NR serving cell; silently skipped when the modem has no usable AT.
// Stores self.cells.nr5g_neigh (or null).
export function fetch_nr_neighbours(self, cb)
{
	cb = cb ?? (() => null);

	let at = telemetry_at(self);

	if (!self.cells?.nr5g_cell) {
		if (self.cells)
			self.cells.nr5g_neigh = null;
		return cb();
	}

	// QENG is Quectel/ASR — don't send it to a modem that can't answer it
	if (!qeng_ok(self))
		return cb();

	// no-AT modem surfaces as a send error here, clearing the neighbour list
	at.send('AT+QENG="neighbourcell"', (err, res) => {
		if (self.cells) {
			let n = err ? null : atcmd.parse_qeng_neighbourcell(res?.lines).nr;
			self.cells.nr5g_neigh = length(n ?? []) ? n : null;
		}
		cb();
	});
};

// The LTE reselection layers over AT (AT+QENG="neighbourcell", Quectel/ASR):
// the serving layer's idle parameters and every inter-frequency layer the
// network lists, measured or not. QMI Get Cell Location Info carries the same
// (lte_intra / lte_inter) but only while the modem is IDLE — connected it
// reports the priorities as 0 and no layer at all (RG502Q-EA, ue_idle 0,
// 2026-11-21) — so this is the source cell_layers() falls back on.
// Stores self.cells.at_layers (or null). Best-effort, like fetch_nr_neighbours.
const LAYERS_EVERY_S = 10;

// merge_layers(fresh, prev, now): the AT read, with the idle parameters
// carried over from `prev` while the serving layer stays the same. Connected,
// the RG502Q-EA prints '-' for all of them (`"neighbourcell intra","LTE",
// 6300,334,-10,-62,-35,-,-,-,-,-,-`, 2026-11-21) and lists no other layer;
// they are what the cell broadcasts, so the last idle reading of the same
// EARFCN is still the network's setting. `params_at` / `freqs_at`: when the
// carried values were read (monotonic s), shown as their age.
export function merge_layers(fresh, prev, now)
{
	if (!fresh?.serving)
		return fresh;

	let out = { serving: { ...fresh.serving }, freqs: fresh.freqs ?? [] };
	let same = (prev?.serving?.earfcn != null && prev.serving.earfcn == fresh.serving.earfcn);

	if (fresh.serving.resel_priority != null)
		out.serving.params_at = now;
	else if (same && prev.serving.resel_priority != null)
		for (let k in [ 'resel_priority', 's_non_intra_search', 'thresh_serving_low', 's_intra_search', 'params_at' ])
			out.serving[k] = prev.serving[k];

	if (length(out.freqs))
		out.freqs_at = now;
	else if (same && length(prev.freqs ?? [])) {
		out.freqs = prev.freqs;
		out.freqs_at = prev.freqs_at;
	}

	return out;
};

export function fetch_lte_layers(self, cb)
{
	cb = cb ?? (() => null);

	// the parameters change with the cell, not by the second; the fast loop
	// runs every second while LuCI polls, so one read per LAYERS_EVERY_S
	let now = clock(true)[0];

	if (!self.cells || !qeng_ok(self))
		return cb();

	if (self._layers_at != null && now - self._layers_at < LAYERS_EVERY_S) {
		self.cells.at_layers ??= self._layers_last;
		return cb();
	}

	self._layers_at = now;

	telemetry_at(self).send('AT+QENG="neighbourcell"', (err, res) => {
		if (self.cells) {
			let l = err ? null : atcmd.parse_qeng_neighbourcell(res?.lines).layers;
			l = (l?.serving || length(l?.freqs ?? [])) ? merge_layers(l, self._layers_last, now) : null;
			self.cells.at_layers = self._layers_last = l;
		}
		cb();
	});
};

// cell_layers(cells, reg_plmn, nr5g): where the modem camps and why — the
// serving LTE layer and the other frequencies the network lists, with band,
// downlink MHz, the network's reselection priority and thresholds, and the
// cells seen on each. null without an LTE serving cell.
//
// Source: QMI lte_intra/lte_inter while the modem is idle (they carry the
// parameters then), otherwise the AT read (fetch_lte_layers). Values as the
// modem reports them (thresholds and s_*_search in its own units; rsrp/rsrq/
// srxlev converted to dB here).
//
// `shared`: the serving cell's own PLMN differs from the registered one — a
// cell another operator hosts (RAN sharing). It carries the host's settings,
// its anchor flags and layer priorities included: the NR7101 on Telekom sat on
// such a B20 cell (cell PLMN 262/02, registered 262/01, 2026-11-21).
// `anchor`: the cell advertises EN-DC (status nr5g.nsa_available).
export function cell_layers(cells, reg_plmn, nr5g)
{
	let li = cells?.lte_intra;
	let earfcn = li?.earfcn ?? cells?.serving?.lte?.earfcn;

	if (earfcn == null)
		return null;

	let db = (v) => (v != null) ? v / 10.0 : null;
	let band = (e) => {
		let d = (e != null) ? arfcn_bands.lte_band(e) : null;
		return { band: d?.band != null ? band_number(d.band) : null, dl_mhz: d?.mhz };
	};
	let qmi_idle = (li?.ue_idle == 1) &&
		((li?.resel_priority ?? 0) > 0 || length(cells?.lte_inter?.freqs ?? []) > 0);
	let at = cells?.at_layers;
	let source = qmi_idle ? 'qmi' : (at ? 'at' : null);
	let srv_cell = filter(li?.cells ?? [], (c) => c.pci == li?.serving_cell_id)[0];

	let serving = {
		earfcn: earfcn, ...band(earfcn), pci: li?.serving_cell_id ?? cells?.serving?.lte?.pci,
		cell_plmn: li?.plmn, rsrp: db(srv_cell?.rsrp), srxlev: db(srv_cell?.srxlev),
		anchor: nr5g?.nsa_available ?? null,
	};
	serving.shared = (serving.cell_plmn != null && reg_plmn != null &&
	                  replace(serving.cell_plmn, '/', '') != replace(reg_plmn, '/', ''));

	let p = qmi_idle ? li : at?.serving;

	if (p) {
		serving.resel_priority = p.resel_priority;
		serving.s_non_intra_search = p.s_non_intra_search;
		serving.thresh_serving_low = p.thresh_serving_low;
		serving.s_intra_search = p.s_intra_search;
	}

	// the age of carried-over idle values (merge_layers), null when fresh/QMI
	let now = clock(true)[0];
	let age = (t) => (t != null) ? now - t : null;
	serving.params_age_s = qmi_idle ? 0 : age(at?.serving?.params_at);

	let src_freqs = qmi_idle ? (cells?.lte_inter?.freqs ?? []) : (at?.freqs ?? []);
	let freqs = map(src_freqs, (f) => ({
		earfcn: f.earfcn, ...band(f.earfcn),
		resel_priority: f.resel_priority,
		thresh_x_low: f.thresh_x_low ?? f.thresh_low,
		thresh_x_high: f.thresh_x_high ?? f.thresh_high,
		cells: map(f.cells ?? [], (c) => ({ pci: c.pci, rsrp: db(c.rsrp), rsrq: db(c.rsrq) })),
	}));

	return { source: source, serving: serving, freqs: freqs,
		freqs_age_s: qmi_idle ? 0 : age(at?.freqs_at) };
};

// manufacturers whose AT firmware answers AT+QNWINFO (the active access-tech
// query). Extensible: add a vendor here once its QNWINFO/analogue is verified.
const QNWINFO_VENDORS = /quectel/;

// collect_caps(self, cb): build self.caps — a best-effort summary of which RATs
// the modem supports, for status display. The Quectel AT+QCFG="iotopmode" query
// (which cellular-IoT modes it searches) runs ONCE and is cached; the summary
// The RAT slugs (codec/schema/rat.uc) the modem says it supports, or null
// when it has said nothing: the native MBIM DEVICE_CAPS data-class bitmask
// first (no passthrough/AT needed), else the QMI DMS device-capabilities
// radio_ifs list (DMS 5GNR=10, not the NAS 12). Read at init, so usable
// before registration — unlike caps.rats, which also folds in observed RATs.
export function mode_rats(self)
{
	if (self.info?.mbim_data_class != null)
		return ratmod.families_from_mbim(self.info.mbim_data_class,
			self.info.mbim_custom_data_class);

	let cap_ifs = self.info?.capabilities?.radio_ifs;

	if (type(cap_ifs) != 'array')
		return null;

	let out = [];

	for (let r in cap_ifs) {
		let o = ratmod.from_dms_radio_if(r);

		if (o && index(out, o.rat) < 0)
			push(out, o.rat);
	}

	return out;
};

// is then rebuilt each call so newly-observed RATs fold in. Combined with a
// model-string hint (RedCap/NTN). Stores self.caps = { rats, iot_modes, ntn }.
// Defined before probe_iot_rat, which calls it (ucode does not hoist exports).
export function collect_caps(self, cb)
{
	cb = cb ?? (() => null);

	// authoritative supported-RAT families for caps.rats on a 5G modem currently
	// camped on LTE (mode_rats above)
	let mode_caps = mode_rats(self);

	let build = () => {
		self.caps = ratmod.caps_from({
			model:     self.info?.model,
			iot_modes: self._iot_modes,
			observed:  keys(self._rats_seen ?? {}),
			modes:     mode_caps,
		});
		cb();
	};

	if (self._caps_done)
		return build();

	self._caps_done = true;

	let mfr = lc(sprintf('%s', self.info?.manufacturer ?? ''));

	if (!match(mfr, QNWINFO_VENDORS))
		return build();

	telemetry_at(self).send('AT+QCFG="iotopmode"', (err, res) => {
		self._iot_modes = err ? null : atcmd.parse_qcfg_iotopmode(res?.lines);
		build();
	}, { probe: true });   // only the IoT-capable modules have it
};

// coarse current RAT from the always-present NAS radio_ifs (highest-tech wins):
// the steady-state fallback for rat_label when neither DSD (no such service on
// older/simple QMI modems, e.g. Huawei E392) nor QNWINFO (non-Quectel) named the
// mode. Mirrors format_telemetry's radio_ifs-derived `tech`, so status `rat`
// stays consistent with the telemetry log line instead of showing null on a
// registered modem. NR5G(12) > LTE(8) > TD-SCDMA(9)/UMTS(5) > EVDO(2) > GSM(4)/
// CDMA(1). Returns a canonical rat object or null.
const RADIO_IF_RANK = { '12': 6, '8': 5, '9': 4, '5': 4, '2': 3, '4': 2, '1': 1 };
export function rat_from_radio_ifs(radio_ifs)
{
	let best = null, best_rank = -1;

	for (let r in (radio_ifs ?? [])) {
		let rank = RADIO_IF_RANK[sprintf('%d', r)] ?? 0;
		if (rank > best_rank) { best_rank = rank; best = r; }
	}

	return best != null ? ratmod.from_qmi_radio_if(best) : null;
};

// probe_iot_rat(self, cb): identify the active radio-access technology to the
// fine IoT granularity that QMI/MBIM structured data cannot express — NB-IoT,
// LTE-M (Cat-M1/eMTC), RedCap, the 5G NSA/SA split — over the shared AT side
// channel (AT+QNWINFO, Quectel). Stores self.rat_fine (a canonical rat.uc
// object { rat, mode, ntn, src }) or null. Best-effort and vendor-gated: a
// non-Quectel or no-AT modem leaves self.rat_fine null and sends nothing.
export function probe_iot_rat(self, cb)
{
	cb = cb ?? (() => null);

	let mfr = lc(sprintf('%s', self.info?.manufacturer ?? ''));

	// record the identified RAT (label for status, slug into the observed set)
	// and refresh the capability summary, then finish. `fine` is the AT-QNWINFO
	// result (NB-IoT/RedCap detail) when available; otherwise fall back to the
	// backend-neutral current RAT from the resolved dsd_status (native MBIM /
	// QMI-passthrough serving), so the RAT shows even with a dead AT port.
	let finish = (fine) => {
		// combine the coarse structured base (dsd_status: LTE/NSA/SA) with the
		// fine AT source (QNWINFO: IoT/RedCap + NSA/SA). ratmod.merge scores them
		// so a finer source wins — but ALSO so a fresh DSD "5G-NSA" is not masked
		// by a QNWINFO that only reported the LTE anchor (the old `fine ?? base`
		// let a coarser QNWINFO always win). fine==null -> base; base==null -> fine.
		// The DSD mode is populated only by the fast/watched loop; when it is
		// absent (steady state, or a modem with no DSD service like the E392),
		// fall back to the coarse RAT from the always-present NAS radio_ifs so a
		// registered modem never reports rat=null while its telemetry logs LTE.
		let base = ratmod.from_dsd_mode(self.dsd_status?.mode)
		           ?? rat_from_radio_ifs(self.reg?.radio_ifs);
		self.rat_fine = ratmod.merge(base, fine);
		self.rat_label = self.rat_fine ? ratmod.label(self.rat_fine) : null;

		if (self.rat_fine?.rat) {
			self._rats_seen = self._rats_seen ?? {};
			self._rats_seen[self.rat_fine.rat] = true;
		}

		collect_caps(self, cb);
	};

	// AT+QNWINFO is the fine (IoT-aware) source, but only for the vendors that
	// implement it AND with a live AT port — otherwise the native dsd fallback
	// above carries the base RAT.
	if (!match(mfr, QNWINFO_VENDORS))
		return finish(null);

	telemetry_at(self).send('AT+QNWINFO', (err, res) => {
		let info = err ? null : atcmd.parse_qnwinfo(res?.lines);
		finish(info ? { rat: info.rat, mode: info.mode, ntn: false, src: 'qnwinfo' } : null);
	});
};

// collect_temperature(self, cb): read the modem die/board temperature over the
// shared AT side channel and store self.temperature = { celsius, source:'at' }.
// The command + parser are picked per manufacturer (QModem-derived): Quectel
// AT+QTEMP, MeiG AT+TEMP, Huawei AT^CHIPTEMP?, SIMCom AT+CPMUTEMP. Slow-loop only
// (temperature drifts slowly). Best-effort: an unknown vendor or a no-AT modem
// (e.g. EG06 in MBIM mode) skips silently and keeps the last-known value.
export function collect_temperature(self, cb)
{
	cb = cb ?? (() => null);

	// latched off: this modem's AT temperature command failed once — an
	// unsupported command (old Huawei E392: no AT^CHIPTEMP) or a dead AT port
	// (EG06 in MBIM mode). Don't re-send a command we know fails every slow tick.
	if (self._temp_unavail)
		return cb();

	let mfr = lc(self.info?.manufacturer ?? '');
	let cmd, parse;

	if (index(mfr, 'quectel') >= 0)     { cmd = 'AT+QTEMP';    parse = atcmd.parse_qtemp; }
	else if (index(mfr, 'meig') >= 0)   { cmd = 'AT+TEMP';     parse = atcmd.parse_meig_temp; }
	// the READ form, with the '?'. Bare AT^CHIPTEMP is rejected, and a reject
	// latches _temp_unavail, so the modem reported no temperature ever again
	// for the rest of the session (ddimension/wwand#12, demonstrated on the
	// reporter's device: `at^chiptemp?` -> "^CHIPTEMP: 389,389,65535,28,19").
	else if (index(mfr, 'huawei') >= 0) { cmd = 'AT^CHIPTEMP?'; parse = atcmd.parse_chiptemp; }
	else if (index(mfr, 'simcom') >= 0) { cmd = 'AT+CPMUTEMP'; parse = atcmd.parse_cpmutemp; }
	// FM350/T700 (MediaTek): AT+ETHERMAL? (field-verified — the FM350 REJECTS
	// the 3ginfo-lite NL952 command AT+MTSM=1)
	else if (index(mfr, 'fibocom') >= 0) { cmd = 'AT+ETHERMAL?'; parse = atcmd.parse_ethermal; }
	// Foxconn T99W175: it names itself after the chipset — "QUALCOMM" over
	// AT+GMI (MBIM, PCIe) and "QUALCOMM INCORPORATED" in QMI DMS (USB), so the
	// match is on Qualcomm (ddimension/wwand#70, #52). Another Qualcomm-named
	// modem that has no AT^TEMP? rejects it once and the latch below stops it.
	else if (index(mfr, 'qualcomm') >= 0) { cmd = 'AT^TEMP?'; parse = atcmd.parse_tsens; }
	else {
		self._temp_unavail = true;   // no known temperature command for this vendor
		return cb();
	}

	telemetry_at(self).send(cmd, (err, res) => {
		if (err)
			self._temp_unavail = true;   // AT error / timeout / unsupported -> latch off
		else {
			let c = parse(res?.lines);

			// A successful command that parsed to nothing must NOT blank a
			// known value: on the EG18 the reading arrives just after the OK
			// and reaches us through the URC path instead, so clearing here
			// would erase it again on every slow tick.
			if (c != null)
				self.temperature = { celsius: c, source: 'at' };
		}
		cb();
	});
};

// tear down both AT engines opened by open_at (control + distinct telemetry
// channel). Idempotent.
export function close_at(self)
{
	if (self.at_telemetry && self.at_telemetry != self.at)
		self.at_telemetry.close();

	if (self.at)
		self.at.close();

	self.at = null;
	self.at_telemetry = null;
	self.at_tty = null;
	self.at_telemetry_tty = null;
	// the diag node is never opened, but it is resolved next to the AT ports
	// and must not survive a re-enumeration that renumbers the ttys
	self.diag_tty = null;

	// a new AT channel is re-probed from scratch. What telemetry_at() retired
	// was a fact about the firmware behind the OLD channel, and the reason to
	// re-open one is usually that something about the modem changed (protocol
	// switch, re-enumeration after a reset) — exactly when a stale "this
	// command does not exist" would silence telemetry that now works.
	self._at_retired = null;
	self._at_errors = null;
	self._at_silent = null;
	self._at_alive = 0;
	self._at_dead = 0;
};

// The vendor AT command for `option nr5g_mode`, with the config warning when
// there is none. Returns the run_sequence steps, [] when unset or unknown.
function nr5g_at_commands(self)
{
	let nr5g = atcmd.nr5g_mode_commands(self.info, self.config);

	self.config_warnings = filter(self.config_warnings ?? [], (w) => w.check != 'nr5g_mode');

	if (self.config.nr5g_mode && !length(nr5g))
		push(self.config_warnings, { check: 'nr5g_mode', severity: 'warn',
			message: sprintf('nr5g_mode "%s" is not applied: no QMI setting and no known AT command for this modem (Foxconn T99W175, Quectel RG50xQ/RM5xxQ)',
				self.config.nr5g_mode),
			expected: self.config.nr5g_mode, actual: null });

	return nr5g;
}

// The init commands every AT channel runs once it answers: model quirks,
// the configured `at_init` list, the steps optional packages add
// (`self.at_init_extra`, set by the daemon from plugins.uc at_init — e.g.
// wwand-rsim allowing a modem to lend its card), then SIM detection and the
// 5G NR mode. Cell locks are not in it: they are read before they are
// written, in the modem's own dialect (cell_lock.sync, from run_at_init). An `nr5g_mode` this modem has no known
// command for is a config warning, not a guess (atcmd nr5g_mode_commands).
export function init_commands(self)
{
	let extra = [];

	try { extra = self.at_init_extra?.(self.info) ?? []; }
	catch (e) { extra = []; }

	// a QMI or MBIM modem applies the mode itself, QMI first (apply_nr5g_mode),
	// so its AT list leaves the vendor command out
	let nr5g = self._nr5g_deferred ? [] : nr5g_at_commands(self);

	return [
		...atcmd.model_init_commands(self.info?.model),
		...(self.config.at_init ?? []),
		...extra,
		...atcmd.sim_detect_commands(self.info, self.config),
		...nr5g,
	];
};

// ...and after them: a setting that was changed and only takes effect on a
// modem reset (atcmd run_sequence) is reported to the daemon, which decides
// on that reset (at_init_changed), then the bring-up goes on.
export function init_done(self, o)
{
	return (changed) => {
		if (length(changed ?? []))
			self.at_init_changed?.(changed);

		o.next();
	};
};

// An AT channel that answers: its init list (init_commands), then the cell
// locks, then o.next(). The locks come after the list because they read and
// write through `engine`, and a read may only go out once the list's quirks
// (echo off, verbose errors) are in. A QMI modem (it has validate_config)
// syncs its locks in config_check.validate instead, which rebuilds
// config_warnings and also runs for a QMI modem with no AT port at all.
export function run_at_init(self, engine, log, o)
{
	let locks = () => {
		if (type(self.validate_config) == 'function')
			return o.next();

		let add = (check, severity, message, expected, actual) => {
			self.config_warnings = filter(self.config_warnings ?? [], (w) => w.check != check);
			push(self.config_warnings, { check: check, severity: severity,
				message: message, expected: expected, actual: actual });
		};

		self.config_warnings = filter(self.config_warnings ?? [],
			(w) => !(w.check in [ 'lock_4g', 'lock_5g', 'lock_persist' ]));
		cell_lock.sync(self, log, add, () => o.next());
	};

	let cmds = init_commands(self);

	if (!length(cmds))
		return locks();

	engine.run_sequence(cmds, init_done(self, { next: locks }));
};

// apply_nr5g_mode(self, nas, log, cb): `option nr5g_mode` on a modem with a
// NAS client (QMI, or the MBIM passthrough; null without one). QMI FIRST: the
// system selection preference carries nr5g_disable_mode (SET 0x2E / GET 0x2B,
// codec/schema/nas.uc), which is the setting the vendor AT commands front —
// Quectel's nr5g_disable_mode reads back through it on two modems — and it
// needs no knowledge of the model. Read before write, and the write goes out
// WITHOUT change_duration, unlike every other SSP write here: the RG502Q-EA
// refuses 0x2E next to a duration TLV (either value) with MissingArgument,
// and takes it alone — and the value written alone is still there after a
// modem reset (AT+CFUN=1,1; HW-measured 2026-11-13). A modem whose reply has
// no 0x2B, or that refuses the
// write, gets the vendor AT command instead, when there is one and an AT
// channel is open (the backends open AT before their modes step). cb() always
// comes, once; nothing here fails the bring-up.
export function apply_nr5g_mode(self, nas, log, cb)
{
	let want = nasmod.NR5G_DISABLE[self.config.nr5g_mode ?? ''];

	self.config_warnings = filter(self.config_warnings ?? [], (w) => w.check != 'nr5g_mode');

	if (want == null)
		return cb();

	let via_at = () => {
		let cmds = nr5g_at_commands(self);

		if (!length(cmds))
			return cb();

		if (!self.at?.run_sequence) {
			push(self.config_warnings, { check: 'nr5g_mode', severity: 'warn',
				message: sprintf('nr5g_mode "%s" is not applied: no QMI setting and no AT channel', self.config.nr5g_mode),
				expected: self.config.nr5g_mode, actual: null });
			log('warn', sprintf('nr5g_mode "%s" not applied: no QMI setting and no AT channel', self.config.nr5g_mode));
			return cb();
		}

		self._nr5g_via = 'at';
		self.at.run_sequence(cmds, init_done(self, { next: cb }));
	};

	if (!nas)
		return via_at();

	nas.request('GET_SYSTEM_SELECTION_PREFERENCE', {}, (gerr, cur) => {
		// the session went away under the read: not an answer about the
		// modem, and its AT channel is closed too — via_at would warn that
		// the setting cannot be applied on a modem that takes it
		if (gerr?.error == 'cancelled')
			return;

		if (gerr || cur?.nr5g_disable_mode == null)
			return via_at();

		self._nr5g_via = 'qmi';

		if (cur.nr5g_disable_mode == want) {
			log('info', sprintf('5G NR mode "%s" already set', self.config.nr5g_mode));
			return cb();
		}

		nas.request('SET_SYSTEM_SELECTION_PREFERENCE', { nr5g_disable_mode: want }, (serr) => {
			if (serr) {
				log('warn', sprintf('5G NR mode "%s" refused over QMI (%J), trying AT', self.config.nr5g_mode, serr));
				return via_at();
			}

			log('notice', sprintf('5G NR mode "%s" set (QMI, was %d)', self.config.nr5g_mode, cur.nr5g_disable_mode));
			cb();
		}, { no_recovery: true });
	}, { no_recovery: true });
};

// Why a 5G-capable modem sits on LTE, from what the modem itself reports:
//   nsa_available    the LTE cell offers a 5G NSA anchor (System Info 0x4E)
//   dcnr_restricted  the network restricts dual connectivity (0x4F)
//   endc_enabled     EN-DC is on in the modem (GET_ENDC_CONFIG)
//   disabled         'none' | 'sa' | 'nsa' — the SSP nr5g_disable_mode
//                    (apply_nr5g_mode; `option nr5g_mode` or a factory value)
// Each is null when the modem does not report it. All from libqmi 1.38
// messages except `disabled` (codec/schema/nas.uc, HW-measured).
const NR5G_DISABLED_NAMES = [ 'none', 'sa', 'nsa' ];

// nr5g_blocker(st, dsd, modes): the one thing that keeps an LTE link off 5G
// NSA although the cell offers it, as a sentence, or null. Null while 5G is
// up, while the cell offers no anchor (nothing to explain), and when the
// configured modes leave 5G out — that is the operator's choice. Pure.
export function nr5g_blocker(st, dsd, modes)
{
	if (!st?.nsa_available || dsd?.nr)
		return null;

	// 'all' names no technology and includes NR (qmi_backend.parse_modes)
	if (modes && modes != 'all' && !match(modes, /nr5g/))
		return null;

	if (st.disabled == 'nsa')
		return 'the cell offers 5G NSA, but NSA is switched off in the modem (nr5g_disable_mode, see option nr5g_mode)';

	if (st.endc_enabled === false)
		return 'the cell offers 5G NSA, but EN-DC is off in the modem';

	if (st.dcnr_restricted)
		return 'the cell offers 5G NSA, but the network restricts dual connectivity (DCNR) for this subscription';

	return null;
};

// collect_nr5g(self, nas, log, cb): refresh self.nr5g_state (shape above) on
// the slow tick. Three optional reads; a modem that reports none of the four
// facts is not asked again WHILE IT STAYS ON THE SAME data-system mode (an
// LTE-only stack never leaves LTE, so it is never re-polled), but a mode
// change — LTE -> NSA/SA, or the RAT the modem camps on — can bring the facts
// back, so the retirement is lifted on a mode change instead of lasting the
// object's life.
// The blocker is logged when it changes. cb() always, once.
export function collect_nr5g(self, nas, log, cb)
{
	if (!nas)
		return cb();

	// retired on a mode where the modem reported no NR facts; re-poll once
	// its data-system mode changes (telemetry keeps self.dsd_status.mode).
	if (self._nr5g_state_none) {
		if (self.dsd_status?.mode == self._nr5g_none_mode)
			return cb();
		self._nr5g_state_none = false;
	}

	let st = { nsa_available: null, dcnr_restricted: null, endc_enabled: null, disabled: null };
	let gone = (e) => (e?.error == 'cancelled');
	// a definitive "nothing here": answered, or refused as unknown (71
	// InvalidQmiCommand, 94 NotSupported) — not a timeout, which may pass
	let settled = (e) => !e || (e?.error == 'qmi' && (e.code == 71 || e.code == 94));

	nas.request('GET_SYSTEM_INFO', {}, (e1, si) => {
		if (gone(e1))
			return cb();

		if (!e1) {
			if (si?.nr5g_available != null) st.nsa_available = !!si.nr5g_available;
			if (si?.dcnr_restricted != null) st.dcnr_restricted = !!si.dcnr_restricted;
		}

		nas.request('GET_ENDC_CONFIG', {}, (e2, ec) => {
			if (gone(e2))
				return cb();

			if (!e2 && ec?.enabled != null)
				st.endc_enabled = !!ec.enabled;

			nas.request('GET_SYSTEM_SELECTION_PREFERENCE', {}, (e3, ssp) => {
				if (gone(e3))
					return cb();

				if (!e3 && ssp?.nr5g_disable_mode != null)
					st.disabled = NR5G_DISABLED_NAMES[ssp.nr5g_disable_mode] ?? sprintf('%d', ssp.nr5g_disable_mode);

				if (length(filter(values(st), (v) => v != null)) == 0) {
					// only when all three settled: a timeout on one of them
					// must not retire the others. Remember the mode it was
					// retired on so a later mode change re-polls (see the
					// guard at the top).
					if (settled(e1) && settled(e2) && settled(e3)) {
						self._nr5g_state_none = true;
						self._nr5g_none_mode = self.dsd_status?.mode;
					}
					self.nr5g_state = null;
					return cb();
				}

				self.nr5g_state = st;

				let why = nr5g_blocker(st, self.dsd_status, self.config?.modes);

				if (why != self._nr5g_blocker) {
					if (why)
						log('notice', sprintf('5G: %s', why));
					else if (self._nr5g_blocker)
						log('info', '5G: no longer held off');
					self._nr5g_blocker = why;
				}

				cb();
			}, { no_recovery: true });
		}, { no_recovery: true });
	}, { no_recovery: true });
};

// best-effort AT side-channel bring-up: discover + open the AT tty, run
// model-init + configured at_init + cell-lock commands, then o.next(). Always
// non-fatal (no usable AT port -> next() with self.at unset).
//   o = { at_opts?, log, drain_interval?, set_drain_timer, next, reopen_next?,
//         base_override? — explicit sysfs USB-device base for tty discovery
//         (NCM: the datapath netdev's USB parent; there is no cdc-wdm anchor) }
// atcmd_mbim lives in wwand-mbim, because it needs that package's MBIM client
// and codec. An MHI box is exactly the case where it is wanted and may be
// absent: such a modem installs wwand-qmi + wwand-mhi, and nothing there pulls
// wwand-mbim in. A bare require() would then throw out of open_at.
//
// Same shape as daemon.uc's lazy_backend(): try once, remember the failure,
// report the capability as absent rather than crashing.
let _at_mbim = null, _at_mbim_failed = false;

let load_at_mbim = () => {
	if (_at_mbim_failed)
		return null;

	if (_at_mbim == null) {
		try {
			_at_mbim = require('wwand.atcmd_mbim_lazy');
		}
		catch (e) {
			_at_mbim_failed = true;
			_at_mbim = null;
		}
	}

	return _at_mbim;
};

// shared tail: wire the engine on an AT-over-MBIM transport, whichever way it
// was obtained, and run the same init commands the tty path runs. There is
// deliberately no second (telemetry) channel — the pipe is request/response
// and one is all the modem offers, so telemetry shares the control engine
// exactly as it does on a single-port tty modem.
//
// The QDU AT pipe is a VENDOR extension: plenty of MBIM modems do not
// implement CID 8 and answer every command with an MBIM error. So the engine
// is only kept if a bare `AT` comes back — otherwise this is indistinguishable
// from having no AT at all, and pretending otherwise would turn one silent
// absence into a failure on every command wwand ever sends.
function finish_mbim_at(self, o, tr, path, log)
{
	// the retirement notice in telemetry_at() has no logger of its own
	self._at_log = (level, msg) => log(level, sprintf('at: %s', msg));

	let engine = atcmd.create(tr, {
		log: (level, msg) => log(level, sprintf('at: %s', msg)),
		on_urc: (line) => {
			log('debug', sprintf('urc[at]: %s', line));
			self.at_on_urc?.(line, 'at');
		},
		on_answer: o.on_answer,
	});

	engine.send('AT', (err) => {
		if (err) {
			log('info', sprintf('no AT over MBIM on %s (%J) — continuing without AT',
				path, err));
			engine.close();
			return o.next();
		}

		self.at = engine;
		self.at_tty = path;
		self.at_telemetry = engine;
		self.at_over_mbim = true;
		log('notice', sprintf('AT over MBIM ready on %s', path));

		run_at_init(self, engine, log, o);
	}, { timeout: 5000 });
}

// AT over MBIM: the fallback when a modem exposes no AT tty at all (PCIe/MHI
// without a DUN channel). Opens the MBIM sibling of the control port purely as
// an AT pipe and wires the same engine the tty path builds — callers above see
// no difference. Non-fatal throughout: no sibling, disabled by config, or a
// failed open all end in o.next() with self.at unset, exactly like "no AT port".
//
// There is deliberately NO second (telemetry) channel here: the pipe is
// request/response and one is all the modem offers. telemetry_at() therefore
// shares the control engine, which is the same thing a single-port tty modem does.
function open_at_over_mbim(self, o, fxi, log)
{
	if (self.config?.at_mbim == '0' || self.config?.at_mbim === false) {
		log('info', 'no AT port found (AT over MBIM disabled by config)');
		return o.next();
	}

	// When MBIM is what DRIVES this modem, the AT pipe rides the client the
	// backend already owns. Opening a second one on the same node is not an
	// option: MBIM_OPEN resets the function and would drop a live data
	// session. (HW: a GL-X3000 runs an RM520N this way, connected for days.)
	// injectable like open_transport/open_mbim_at: the module is always present
	// in a source tree, so absence can only be exercised through a seam
	let load = o.at_opts?.load_at_mbim ?? load_at_mbim;

	if (self.mbim) {
		let mod = load();

		if (!mod) {
			log('info', 'no AT port found (AT over MBIM needs the wwand-mbim package)');
			return o.next();
		}

		return mod.attach(self.mbim, self.device, { log: log }, (tr) => tr
			? finish_mbim_at(self, o, tr, self.device, log)
			: o.next());
	}

	// Otherwise the modem is driven by some other backend and its MBIM channel
	// is idle — that is the PCIe/MHI case, where the control ports are separate
	// nodes of one wwan device.
	let sibling = o.at_opts?.mbim_at_device ??
		discovery.wwan_sibling_port(self.device, 'mbim', o.at_opts?.discovery_fx);

	if (!sibling) {
		log('info', 'no AT port found');
		return o.next();
	}

	let opener = o.at_opts?.open_mbim_at ?? ((path, oo, cb) => {
		// via the plain-script shim: require() cannot load an ES module,
		// and importing it at top level would drag the MBIM codec into the
		// backend-neutral base package.
		let mod = load();

		return mod ? mod.open(path, oo, cb) : cb(null);
	});

	log('info', sprintf('no AT tty — trying AT over MBIM on %s', sibling));

	opener(sibling, { log: log }, (tr) => tr
		? finish_mbim_at(self, o, tr, sibling, log)
		: o.next());
}

// forward-declared: open_at dispatches to it, and ucode closures capture only
// already-declared variables (module-level functions are not hoisted)
let open_at_tty;

// The cdc-wdm control node of an AT-driven NCM modem can BE the AT channel:
// huawei_cdc_ncm registers its wdm as the embedded AT port alongside the NCM
// datapath (kernel drivers/net/usb/huawei_cdc_ncm.c), and the modem's serial
// siblings may be PCUI/diag ports that never answer AT (field-observed on an
// E3372H). Gated on the AT-driver table — AT must never be poked into a
// QMI/MBIM control channel. One channel only: telemetry shares the engine.
function open_at_over_wdm(self, o, fxi, log, next)
{
	let dev = self.device;

	if (dev == null || !match(dev, /^\/dev\/cdc-wdm[0-9]+$/) ||
	    !discovery.is_at_driver(discovery.driver_of(dev, fxi)))
		return next();

	log('info', sprintf('no AT tty — trying the cdc-wdm control channel %s', dev));

	let open_transport = o.at_opts?.open_transport ?? atcmd.open_transport;
	let tr = open_transport(dev, 115200, (level, msg) => log(level, msg));

	if (!tr) {
		log('warn', sprintf('cannot open AT channel %s', dev));
		return next();
	}

	self._at_log = (level, msg) => log(level, sprintf('at: %s', msg));

	self.at = atcmd.create(tr, {
		log: (level, msg) => log(level, sprintf('at: %s', msg)),
		on_urc: (line) => {
			log('debug', sprintf('urc[at]: %s', line));
			self.at_on_urc?.(line, 'at');
		},
		// Same hook as the tty path. A huawei_cdc_ncm modem carries its AT on
		// the cdc-wdm, so this IS its control channel — omitting the hook left
		// exactly those modems unproven until a context reached "up", although
		// AT had been answering since init.
		on_answer: o.on_answer,
	});
	self.at_tty = dev;
	self.at_telemetry = self.at;
	self.at_telemetry_tty = dev;

	// the same liveness probe as the tty path: only silence disqualifies
	self.at.send('AT', (perr) => {
		if (perr?.error != 'timeout' && perr?.error != 'closed') {
			log('notice', sprintf('AT channel: %s (cdc-wdm)', dev));

			run_at_init(self, self.at, log, o);
			return;
		}

		log('warn', sprintf('cdc-wdm AT channel %s opens but does not answer (%s)',
			dev, perr.error));
		self.at.close();
		self.at = null;
		self.at_tty = null;
		self.at_telemetry = null;
		next();
	}, { timeout: o.at_opts?.probe_timeout ?? 10000 });
}

// The modem's Qualcomm diagnostic (DM/DIAG) node, RESOLVED AND NEVER OPENED —
// exactly like the NMEA port above it. wwand has no DM decoder; the node is
// published as `diag_port` in `ubus call wwand status` so the optional
// wwand-qlog plugin (`wwandctl qlog`) can hand it to Quectel QLog's -p.
//
// Order: explicit `option diag_port` > the generated USB role table ('qcdm')
// > the vendor pcie_mhi node (/dev/mhi_DIAG) > the mainline kernel-wwan node
// (/dev/wwanNqcdmM). The last one is reported even though QLog 1.5.8 refuses
// it (see atcmd.find_mhi_diag) — knowing the port exists and why it cannot be
// used is worth more than reporting nothing.
export function resolve_diag_port(self, fxi, ch)
{
	let explicit = self.config?.diag_port;

	if (length(explicit ?? ''))
		return explicit;

	return ch?.qcdm ?? atcmd.find_mhi_diag(fxi) ??
	       discovery.wwan_port_by_type(self.device, 'QCDM', fxi);
};

export function open_at(self, o)
{
	let log = o.log;

	if (self.at)
		return (o.reopen_next ?? o.next)();

	// set below when a real port opened but did not answer (at_late_retry)
	self._at_mute_port = null;

	let fxi = o.at_opts?.fx ?? netlink.default_fx((level, msg) => log(level, msg));

	// huawei_cdc_ncm: the cdc-wdm IS the embedded AT channel (the driver
	// registers it as such — huawei_cdc_ncm.c); the serial siblings are
	// PCUI/diag ports and the firmware ignores the NCM dial (^NDISDUP)
	// everywhere else. HW-observed on the E3372H, 2026-08-30: the tty
	// answered generic AT, but a dial over it left ^NDISSTATQRY at 0 while
	// the same dial over the wdm connected. Prefer the wdm — an explicit
	// `option tty` still wins, and a wdm that stays silent falls back to
	// the normal tty search. (The readlink guard keeps driver_of out of
	// test fakes that never had to answer sysfs driver lookups.)
	let dev = self.device;

	if (dev != null && match(dev, /^\/dev\/cdc-wdm[0-9]+$/) &&
	    self.config?.tty == null && fxi.readlink != null &&
	    discovery.driver_of(dev, fxi) == 'huawei_cdc_ncm')
		return open_at_over_wdm(self, o, fxi, log, () => {
			let ch = atcmd.find_at_channels(fxi, self.device, self.config.tty, o.base_override);
			self.diag_tty = resolve_diag_port(self, fxi, ch);
			open_at_tty(self, o, fxi, log, ch);
		});

	let ch = atcmd.find_at_channels(fxi, self.device, self.config.tty, o.base_override);

	// resolved here, not inside open_at_tty: a modem with no AT tty at all
	// (PCIe/MHI without a DUN channel) still has a diag node, and open_at_tty
	// returns early in that case.
	self.diag_tty = resolve_diag_port(self, fxi, ch);

	open_at_tty(self, o, fxi, log, ch);
};

open_at_tty = function(self, o, fxi, log, ch, tried)
{
	let tty = ch.primary;

	tried ??= [];

	// No tty is not necessarily no AT. An AT-driven NCM modem's control
	// cdc-wdm can be the AT channel itself (huawei_cdc_ncm); otherwise a
	// PCIe/MHI modem usually has no DUN channel and therefore no /dev/wwanNat0
	// — but its MBIM channel is a separate node on the same wwan device, and
	// Quectel carries an AT pipe there (atcmd_mbim.uc). Reach for those only
	// when there is no real port: a tty is a full-duplex channel that also
	// delivers URCs, which a request/response pipe cannot. `option at_mbim
	// '0'` opts out.
	if (!tty)
		return open_at_over_wdm(self, o, fxi, log, () => open_at_over_mbim(self, o, fxi, log));

	let open_transport = o.at_opts?.open_transport ?? atcmd.open_transport;
	let tr = open_transport(tty, 115200, (level, msg) => log(level, msg));

	if (!tr) {
		// A port that will not open is as good as absent — another process may
		// hold it, or it may have vanished between discovery and here. It is
		// skipped like a mute one and the search goes on: going straight to the
		// MBIM pipe left a working tty further down untried — a T99W175 in USB
		// mode offered ttyUSB0 (mute) and ttyUSB1 (would not open) and answered
		// on ttyUSB2 (evidence: ddimension/wwand#52, 2026-10-11).
		log('warn', sprintf('cannot open AT port %s — trying the next channel', tty));
		push(tried, tty);

		let nch = atcmd.find_at_channels(fxi, self.device, self.config.tty,
		                                 o.base_override, tried);

		if (nch.primary)
			return open_at_tty(self, o, fxi, log, nch, tried);

		return open_at_over_wdm(self, o, fxi, log, () => open_at_over_mbim(self, o, fxi, log));
	}

	// on_urc is LATE-BOUND on purpose: a backend may install or wrap its handler
	// after the port is open, and the lazily opened telemetry channel below must
	// reach the same one. urc_prefixes likewise — the vendor recipe that extends
	// the set is only known after identify, which runs after this.
	//
	// The channel is passed along and logged here — ONE site for all backends,
	// and the only place that still knows which port a line came off. Modems
	// that mirror their URCs onto both AT interfaces (MeiG SLM770A) otherwise
	// produce two identical, unattributable log lines per event.
	let dispatch_urc = (ch) => (line) => {
		log('debug', sprintf('urc[%s]: %s', ch, line));
		self.at_on_urc?.(line, ch);
	};

	self._at_log = (level, msg) => log(level, sprintf('at: %s', msg));

	// A LATE try (at_late_retry, recognisable by its `alive`) runs beside
	// live telemetry and ubus calls, so its engine is NOT published as
	// self.at until the probe below has an answer: visible earlier, it let
	// them queue commands behind the probe, and closing it on a timeout drops
	// that queue without a single callback (atcmd close) — a telemetry round
	// waiting on one stays "running" for good. A bring-up publishes at once,
	// as it always did: its own steps queue behind the probe by design (the
	// NCM chain sends its first commands right after start()).
	let late = (o.alive != null);
	let candidate = atcmd.create(tr, {
		log: (level, msg) => log(level, sprintf('at: %s', msg)),
		on_urc: dispatch_urc('at'),
		// only the CONTROL engine, and only where the caller asks for it: on an
		// NCM modem AT *is* the control protocol, so a port that answers is the
		// evidence the recovery gate wants. On QMI/MBIM the AT port is a side
		// channel and says nothing about the protocol we drive the modem with —
		// which is why this is passed down rather than wired in here.
		on_answer: o.on_answer,
	});

	if (!late) {
		self.at = candidate;
		self.at_tty = tty;
	}

	// A port that OPENS is not necessarily a port that answers. On a PCIe/MHI
	// modem the DUN channel can accept writes and then go silent: seen on an
	// RM520N-GL after an AT+CFUN=1,1, and it stayed silent across a wwand
	// restart and a reboot before coming back on a later one — flaky, not
	// permanently dead, which is worse, because nothing distinguishes the two
	// from here. Throughout, the same AT processor kept answering over MBIM.
	// Without this check wwand settles on the mute channel with a working one
	// right beside it, and every AT-backed feature times out.
	//
	// Only silence disqualifies a port. A modem that answers ERROR (or a CME
	// error) to a bare AT has answered, and stays the control channel.
	let at_ready = () => {
		// a late try whose modem object went away meanwhile publishes nothing
		if (o.alive && !o.alive()) {
			candidate.close();
			return;
		}

		self.at = candidate;
		self.at_tty = tty;

		// dedicated telemetry channel ('at2'): telemetry polls run over a separate
		// engine so they don't serialize behind control/dial commands. It is opened
		// EAGERLY, together with the control channel, because the port is a URC
		// source first and a poll channel second.
		//
		// Opening it lazily on the first telemetry poll would save an fd on
		// QMI/MBIM that rarely touch AT. But an unopened port does not merely go
		// unparsed: nothing holds the fd, so whatever the modem pushes there is
		// gone. On NCM the first poll only runs at state READY, which would leave
		// the entire SIM and registration phase unwatched on the very port some
		// modems report it on (MeiG SLM770A: ^SIMST, ^SRVST, ^MODE). So a second
		// AT port is read for URCs exactly like the primary one.
		//
		// Falls back to the control channel when there is no distinct second port,
		// or when opening it fails — telemetry then shares the control engine as
		// before.
		self.at_telemetry = self.at;
		self.at_telemetry_tty = tty;

		// The NMEA port (role 'gps' in the generated port table). wwand NEVER
		// opens it — same rule as at2_external, and for the same reason: it
		// belongs to gpsd. It is REPORTED, not linked: wwand writes nothing into
		// /dev, so whoever wants the port asks the daemon for it (`gps` in
		// `ubus call wwand status`) and points gpsd there. The name is re-read on
		// every bring-up, so a modem that re-enumerates onto another ttyUSB
		// answers with the new one.
		if (ch.gps) {
			self.gps_tty = ch.gps;
			log('notice', sprintf('NMEA port %s available (wwand does not open it; see `gps_port` in ubus status)',
				ch.gps));
		}

		// config `at2_external`: the secondary AT port is reserved for EXTERNAL
		// tools (gpsd, user scripts, ...) — wwand must never open it. Telemetry
		// stays on the control channel; log which tty is being left alone.
		if (self.config?.at2_external && ch.telemetry && ch.telemetry != tty) {
			log('notice', sprintf('secondary AT port %s released for external use (at2_external)', ch.telemetry));
			self.at2_released = ch.telemetry;
			ch = { ...ch, telemetry: null };
		}

		if (ch.telemetry && ch.telemetry != tty) {
			let tr2 = open_transport(ch.telemetry, 115200, (level, msg) => log(level, msg));

			if (tr2) {
				// the telemetry channel carries URCs too — on many modems it is THE
				// port they arrive on. It used to get no handler at all, so every
				// URC landing there was dropped.
				//
				// urc_prefixes is seeded from the control engine and COPIED there;
				// the vendor recipe, known only after identify, is merged into BOTH
				// engines by the backend (modem_ncm), not propagated between them.
				self.at_telemetry = atcmd.create(tr2, {
					log: (level, msg) => log(level, sprintf('at2: %s', msg)),
					on_urc: dispatch_urc('at2'),
					urc_prefixes: self.at.urc_prefixes,
				});
				self.at_telemetry_tty = ch.telemetry;
				log('notice', sprintf('AT telemetry channel: %s', ch.telemetry));
			}
			else {
				log('warn', sprintf('cannot open AT telemetry channel %s (using control channel)', ch.telemetry));
			}
		}


		// M9200B: periodically drain stale serial output (empty_serial_buffers quirk)
		if (index(self.info?.revision ?? '', 'M9200B') >= 0) {
			let interval = o.drain_interval ?? 60000;
			let tick;

			tick = () => {
				self.at.drain();
				o.set_drain_timer(uloop.timer(interval, tick));
			};

			o.set_drain_timer(uloop.timer(interval, tick));
			log('notice', 'M9200B detected, enabling serial drain');
		}

		// model quirks + configured at_init list, then the cell locks
		run_at_init(self, self.at, log, o);
	};

	candidate.send('AT', (perr) => {
		if (perr?.error != 'timeout' && perr?.error != 'closed') {
			log('notice', sprintf('AT port: %s', tty));
			return at_ready();
		}

		log('warn', sprintf('AT port %s opens but does not answer (%s) — trying the next channel',
			tty, perr.error));
		self._at_mute_port ??= tty;
		candidate.close();

		if (!late) {
			self.at = null;
			self.at_tty = null;
			self.at_telemetry = null;
		}

		// "the next channel" used to mean only the cdc-wdm and MBIM fallbacks,
		// so on a modem with several ttys and no port-table entry the search
		// ended at the first one. Ask discovery again, telling it what has just
		// been disproven: a mute port is the one thing a sysfs walk cannot know
		// in advance. Each port is tried at most once (`tried` only grows), so
		// this terminates; the cost of an unlucky modem is one probe timeout
		// per port before the wdm/MBIM fallbacks are reached.
		push(tried, tty);

		let nch = atcmd.find_at_channels(fxi, self.device, self.config.tty,
		                                 o.base_override, tried);

		if (nch.primary)
			return open_at_tty(self, o, fxi, log, nch, tried);

		open_at_over_wdm(self, o, fxi, log, () => open_at_over_mbim(self, o, fxi, log));
	}, { timeout: o.at_opts?.probe_timeout ?? 10000 });
};

// A PORT THAT WAS ONLY NOT READY YET. A modem's AT port can open and stay
// silent for a while after a cold boot, longer than the bring-up probe waits;
// the bring-up then carries on without AT, and nothing asked again until the
// modem object was rebuilt by a reset — so the port worked after every modem
// reset and never after a power-on. Seen on a Zyxel NR7101's RG502Q-EA
// (RG502QEAACR13A02M4G_ZYXEL): /dev/ttyUSB2 silent for the 10 s probe after
// power-on, answering at once after a GPIO reset (evidence:
// ddimension/wwand#47). For backends where AT is optional (QMI, MBIM), ask
// again later, a few times, on the same modem object. `o` is what the
// bring-up passed to open_at, with its own `next` — called after a late
// success, never on failure. The tries end with the modem object (_gen).
const AT_LATE_RETRY_S = [ 30, 60, 120 ];

export function at_late_retry(self, o)
{
	if (self.at || !self._at_mute_port)
		return;

	let gen = self._gen;
	let log = o.log;
	let waits = o.at_opts?.late_retry_s ?? AT_LATE_RETRY_S;   // seconds; tests shorten it
	let i = 0;
	let again;

	log('info', sprintf('AT port %s did not answer during bring-up — asking again in %d s',
		self._at_mute_port, waits[0]));

	again = () => {
		if (self._gen != gen || self.at)
			return;

		let port = self._at_mute_port;

		open_at(self, { ...o, alive: () => self._gen == gen, next: () => {
			if (self._gen != gen)
				return;

			if (self.at) {
				log('notice', sprintf('AT port %s answers now (try %d after bring-up)', self.at_tty ?? port, i));
				return o.next?.();
			}

			if (i < length(waits))
				uloop.timer(waits[i++] * 1000, again);
			else
				log('warn', sprintf('AT port %s never answered — no AT side channel until the modem is reset', port ?? '?'));
		} });
	};

	uloop.timer(waits[i++] * 1000, again);
};

// A decoded QMI signal reply carries the TLVs as they sit on the wire, and ONE
// of them is not in the unit its name suggests: WCDMA Ec/Io is a raw gint16 in
// units of -0.5 dB, which libqmi renders as (-0.5)*raw before printing it
// (qmicli-nas.c:460-462, libqmi 1.38.0) — a raw 20 means -10.0 dB, and the sign
// flips too. The AT path already reports real dB (atcmd_parse.uc:542), so a raw
// value left in place makes one documented key mean two different things
// depending on which path answered, with nothing at the consumer able to tell.
//
// THIS LIVES HERE BECAUSE THERE ARE THREE DOORS, not one: the solicited
// GET_SIGNAL_INFO (telemetry_qmi), the SIGNAL_INFO_IND indication (modem.uc)
// and the same request over the QMI-over-MBIM passthrough (telemetry_mbim).
// Normalising only the first one was worse than normalising none: indications
// arrive between refreshes, so the value would have alternated between -10 and
// 20 for the same measurement. Every assignment of a raw QMI signal reply to
// self.signal goes through here.
//
// Returns a shallow copy of the wcdma sub-object rather than mutating it in
// place, so re-normalising an already-normalised reply is impossible by
// construction: the caller stores what we return and the decoder's buffer is
// left alone.
// Widths of every field in NAS SIGNAL_INFO (codec/schema/nas.uc SIGNAL_INFO_F),
// because the not-available sentinel is per width: i8 is -128, i16 is -32768.
// Getting this wrong is silent in both directions — a real -128 dBm dropped, or
// a sentinel kept and plotted.
const SIGNAL_WIDTH = {
	gsm_rssi: 'i8',
	wcdma:    { rssi: 'i8', ecio: 'i16' },
	lte:      { rssi: 'i8', rsrq: 'i8', rsrp: 'i16', snr: 'i16' },
	nr5g:     { rsrp: 'i16', snr: 'i16' },
	nr5g_rsrq: 'i16',
};

// normalise_qmi_signal(sdata): the single funnel every QMI signal reading passes
// through on its way to `modem.signal` — and therefore to ubus, LuCI, wwandctl
// and the collectd feed.
//
// It strips the "not available" sentinels. A modem reports them for every metric
// it is not currently measuring, and they used to reach the bus unchanged:
// HW-seen on an RG650E (2026-09-12) parked on LTE, whose ubus signal carried
// nr5g.rsrp = -32768, nr5g.snr = -32768 and nr5g_rsrq = -32768. Each consumer
// then has to know the sentinel AND the field's width to defend itself, and only
// one of them did (wwandctl_fmt) — so the fix belongs here, once. ABSENT means
// unavailable: the key is dropped rather than nulled, and a sub-object left with
// nothing in it goes too, so `if (sig.nr5g)` cannot open an empty 5G panel.
export function normalise_qmi_signal(sdata) {
	if (sdata == null)
		return sdata;

	let out = {};

	for (let k, v in sdata) {
		let w = SIGNAL_WIDTH[k];

		// a field with no width entry is not a signal metric (ok/_result/…)
		if (w == null) {
			out[k] = v;
			continue;
		}

		if (type(w) == 'string') {
			if (!tlv.is_unavailable(v, w))
				out[k] = v;

			continue;
		}

		let sub = {};

		for (let f, fv in (v ?? {}))
			if (!tlv.is_unavailable(fv, w[f]))
				sub[f] = fv;

		if (length(sub))
			out[k] = sub;
	}

	// ecio is reported in -0.5 dB units
	if (out.wcdma?.ecio != null)
		out.wcdma = { ...out.wcdma, ecio: -0.5 * out.wcdma.ecio };

	return out;
};
// Sanity window per field, in the cell list's 0.1 dB units. A value outside it
// is REFUSED BY POLICY -- it is implausible for a serving LTE cell, so the
// latched number it would replace is at least of the right order. It is not a
// claim that such a value proves a bad decode.
const SERVING_WINDOW = {
	rsrp: [ -1400, -300 ],   // -140 .. -30 dBm
	rsrq: [  -400,    0 ],   //  -40 ..   0 dB
	rssi: [ -1300, -100 ],   // -130 .. -10 dBm
};

// How long a serving-cell measurement is still evidence about NOW. A FIXED
// ceiling, deliberately: it answers "how long is this reading still about the
// radio" and not "how often do we poll", so raising stats_interval past it does
// not let stale numbers live longer. Past it the signal TLV, latched or not, is
// the only thing left to show. The poll path is unaffected either way -- it
// overlays in the same breath as it takes the measurement.
const SERVING_MEAS_TTL = 150;

// The serving cell's entry in the NAS intra-frequency neighbour list, or null.
// `serving_cell_id` is the PCI the modem is camped on, and the list carries one
// row per PCI it can hear -- including that one. (Get Cell Location Info,
// Intrafrequency LTE Info v2, TLV 0x13; libqmi 1.38 qmi-service-nas.json.)
export function serving_lte_cell(cells) {
	let li = cells?.lte_intra;
	let pci = li?.serving_cell_id;

	if (pci == null || !length(li?.cells))
		return null;

	for (let c in li.cells)
		if (c?.pci == pci)
			return c;

	return null;
};

// Stamp a serving-cell row with the moment it was read. MUST be called on the
// result as it came OFF THE WIRE: telemetry_qmi's store_cells may afterwards
// replace the row list with a held one up to NEIGH_HOLD (30 s) old, which
// exists to stop the UI neighbour list flickering and must not reach a signal
// reading.
export function serving_meas(cells, now) {
	let cell = serving_lte_cell(cells);

	return cell ? { cell, ts: now ?? time() } : null;
};

// GET_SIGNAL_INFO's LTE rssi/rsrq are LATCHED on some firmware -- they stand
// still for hours while the radio moves. Measured on the RG502Q-EA (NR7101,
// firmware RG502QEAACR13A04M4G_ZYXEL, 2026-09-21): across ~10 minutes the
// 0x14 TLV held rssi -35 and rsrq -14 unchanged while the cell measurement
// fetched in the same poll cycle moved -33.3..-31.1 and -11.6..-10.2, and
// AT+QENG agreed with the cell measurement. The latched pair sits OUTSIDE the
// live range, so it is an old sample and not a filtered one. `snr` in that
// same TLV updates normally, which is what made the latch visible -- firmware
// can cache fields individually even though they share one wire TLV.
//
// So the serving cell's own measurement wins where we have a recent one. It
// costs no extra request: refresh_fast already issues GET_CELL_LOCATION_INFO
// right after GET_SIGNAL_INFO, and it carries 0.1 dB instead of whole dB.
//
// WHAT THIS DOES NOT PROMISE. There is no timestamp on the signal TLV, so
// "fresher than what it replaces" is not checkable and is not claimed. What is
// guaranteed: the measurement was read off the wire (never the held neighbour
// set), it is at most SERVING_MEAS_TTL old, and the caller only pairs it with a
// signal object it actually refreshed. `snr` is never touched -- it is the one
// field of the four that was moving.
//
// It NEVER fabricates an `lte` block: a modem that reports no LTE signal is
// reporting something, and a cell list is not a substitute for it.
export function overlay_serving_signal(sig, meas, now) {
	if (sig?.lte == null || meas?.cell == null)
		return sig;

	// an unstamped row is refused rather than trusted forever — the age cap
	// below is stated as a guarantee, so it has to hold for every input
	if (meas.ts == null || ((now ?? time()) - meas.ts) > SERVING_MEAS_TTL)
		return sig;

	let lte = { ...sig.lte }, touched = false;

	for (let f, win in SERVING_WINDOW) {
		let v = meas.cell[f];

		// clean_cell_metrics has already turned the -32768 sentinel into null
		// for everything stored by telemetry_qmi; the width check keeps this
		// helper safe for a caller that hands it an uncleaned row.
		if (v == null || tlv.is_unavailable(v, 'i16') || v < win[0] || v > win[1])
			continue;

		lte[f] = v / 10.0;
		touched = true;
	}

	return touched ? { ...sig, lte } : sig;
};

// format_telemetry(o): the single telemetry log line for EVERY backend, defensive
// about per-backend shape differences so all produce the same style of line:
//   - tech:  numeric NAS radio_ifs (QMI) -> else string reg.mode/reg.tech (NCM);
//   - plmn:  {mcc,mnc,description} (QMI) -> else {id,description} (MBIM);
//   - cells: QMI/NCM lte_intra + nr5g_cell (0.1-unit rsrp/rsrq);
//   - signal: per-tech sig.lte/sig.nr5g (QMI/NCM) -> else flat sig.rsrp/rssi
//            (native MBIM). rsrp/rssi are dBm; snr is 0.1 dB.
export function format_telemetry(o)
{
	let reg = o.reg ?? {}, cells = o.cells, sig = o.signal;
	let rd = o.reg_detail, cfg = o.config ?? {};
	let parts = [], techs = [];

	// a fine RAT identified over AT (QNWINFO/QENG/AcT) that names an IoT / RedCap
	// / NTN variant wins: QMI/MBIM radio interfaces cannot represent these, so it
	// replaces the coarse radio-interface derivation for the tech label.
	let iot = (o.rat_fine != null && ratmod.is_iot(o.rat_fine.rat)) ? o.rat_fine : null;

	if (iot)
		push(techs, ratmod.label(iot));

	for (let r in (iot ? [] : (reg.radio_ifs ?? []))) {
		if (r == nasmod.RADIO_IF_LTE) push(techs, 'LTE');
		else if (r == nasmod.RADIO_IF_5GNR) push(techs, 'NR5G');
		else if (r == nasmod.RADIO_IF_UMTS) push(techs, 'UMTS');
		else if (r == nasmod.RADIO_IF_GSM) push(techs, 'GSM');
		else push(techs, sprintf('rat%d', r));
	}

	// no numeric radio_ifs (MBIM/NCM): tech is a string on reg.mode/reg.tech
	// or on the DSD status (LTE/NSA/SA)
	if (!iot && !length(techs) && (reg.mode != null || reg.tech != null))
		push(techs, uc(sprintf('%s', reg.mode ?? reg.tech)));

	if (!iot && !length(techs) && o.dsd_status?.mode != null)
		push(techs, uc(sprintf('%s', o.dsd_status.mode)));

	// NSA: LTE-registered while the NR anchor shows in the 5G cell/signal info
	let nr_anchor = !iot && (cells?.nr5g_cell != null ||
		(sig?.nr5g?.rsrp != null && !tlv.is_unavailable(sig.nr5g.rsrp, 'i16')));
	let has_lte = index(techs, 'LTE') >= 0;
	let has_nr = index(techs, 'NR5G') >= 0;

	if (has_lte && !has_nr && nr_anchor)
		push(techs, 'NR5G');

	push(parts, sprintf('tech=%s%s', length(techs) ? join('+', techs) : 'none',
		(has_lte && (has_nr || nr_anchor)) ? '(NSA)' : ''));

	if (reg.plmn) {
		let desc = reg.plmn.description ? sprintf(' (%s)', trim(reg.plmn.description)) : '';

		if (reg.plmn.mcc != null)
			push(parts, sprintf('plmn=%d/%02d%s', reg.plmn.mcc, reg.plmn.mnc, desc));
		else if (reg.plmn.id != null) {
			// a numeric provider id (MBIM) is the concatenated MCCMNC — split it
			// to the same mcc/mnc form the QMI backend prints
			let m = match(sprintf('%s', reg.plmn.id), /^([0-9]{3})([0-9]{2,3})$/);
			push(parts, m ? sprintf('plmn=%s/%s%s', m[1], m[2], desc)
			              : sprintf('plmn=%s%s', reg.plmn.id, desc));
		}
		else if (reg.plmn.description)
			push(parts, sprintf('plmn=%s', trim(reg.plmn.description)));
	}

	if (reg.roaming != null)
		push(parts, sprintf('roaming=%s', reg.roaming ? 'yes' : 'no'));

	// A missing metric is OMITTED, not printed as 0.0. `null / 10.0` is 0 in
	// ucode, so an unavailable reading used to be published as a perfect one —
	// which is how a decoder that correctly refuses a value (the MBIM unknown
	// markers, ddimension/wwand#30) would surface as "rsrp 0.0" rather than as
	// silence.
	let m = (label, v) => (v != null) ? sprintf(' %s %.1f', label, v / 10.0) : '';

	let lte = cells?.lte_intra;

	if (lte) {
		let serving = null;

		for (let c in (lte.cells ?? []))
			if (c.pci == lte.serving_cell_id)
				serving = c;

		// band (+ channel bandwidth) from the serving detail — vendor AT/CA-info
		// where available, else EARFCN-derived (fill_serving_band)
		let sl = cells?.serving?.lte;
		let band = (sl?.band != null) ? sprintf(' band %s', sl.band) : '';
		let bw = (sl?.bandwidth_mhz != null) ? sprintf(' bw %gMHz', sl.bandwidth_mhz) : '';

		push(parts, sprintf('lte=[plmn %s tac %d gci %d earfcn %d pci %d%s%s%s neigh %d]',
			lte.plmn, lte.tac, lte.global_cell_id, lte.earfcn, lte.serving_cell_id, band, bw,
			serving ? (m('rsrp', serving.rsrp) + m('rsrq', serving.rsrq)) : '',
			length(lte.cells ?? [])));
	}

	let nr = cells?.nr5g_cell;

	if (nr) {
		let sn = cells?.serving?.nr;
		let band = (sn?.band != null) ? sprintf(' band %s', sn.band) : '';

		push(parts, sprintf('nr5g=[plmn %s tac %d pci %d arfcn %d%s%s%s%s]',
			nr.plmn, nr.tac, nr.pci, cells?.nr5g_arfcn ?? 0, band,
			m('rsrp', nr.rsrp), m('rsrq', nr.rsrq), m('snr', nr.snr)));
	}

	// signal: i16 metrics report -32768 when absent (filter per field). rsrp/rssi
	// are dBm; snr is 0.1 dB (spec[1] -> scale by ten). A dBm field is whole as
	// it comes off the signal TLV but carries one decimal once
	// overlay_serving_signal has put the serving cell's own measurement there,
	// so it is printed to whatever precision it actually has rather than
	// truncated by %d.
	let dec = (v) => (v == int(v)) ? sprintf('%d', v) : sprintf('%.1f', v);
	let sig_part = (label, fields) => {
		let out = [];

		for (let name, spec in fields)
			if (spec[0] != null && !tlv.is_unavailable(spec[0], 'i16'))
				push(out, sprintf('%s %s', name,
					spec[1] ? sprintf('%.1f', spec[0] / 10.0) : dec(spec[0])));

		if (length(out))
			push(parts, sprintf('%s=[%s]', label, join(' ', out)));
	};

	if (sig?.lte)
		sig_part('sig_lte', { rssi: [ sig.lte.rssi, false ],
			rsrp: [ sig.lte.rsrp, false ], snr: [ sig.lte.snr, true ] });
	else if (sig != null && (sig.rsrp != null || sig.rssi != null))
		// native-MBIM flat signal (a single coded/dBm reading, no per-tech split)
		sig_part('sig', { rssi: [ sig.rssi, false ], rsrp: [ sig.rsrp, false ] });

	if (sig?.nr5g)
		sig_part('sig_nr5g', { rsrp: [ sig.nr5g.rsrp, false ], snr: [ sig.nr5g.snr, true ] });

	if (o.temperature?.celsius != null)
		push(parts, sprintf('temp=%dC', o.temperature.celsius));

	if (length(cfg.lock_4g ?? []))
		push(parts, sprintf('lock_4g=%s', join(',', cfg.lock_4g)));

	if (cfg.lock_5g)
		push(parts, sprintf('lock_5g=%s', cfg.lock_5g));

	// an AT+CEER text is the modem's last error, not a reject (regdetail.uc)
	if (rd?.reject_from_ceer && rd?.reject_cause == null)
		push(parts, sprintf('last_error=%s', rd.reject_text));
	else if (rd?.reject_text != null || rd?.reject_cause != null)
		push(parts, sprintf('reject=%s', rd.reject_text ?? sprintf('%d', rd.reject_cause)));

	if (rd?.limited)
		push(parts, 'limited_service');

	return join(' ', parts);
};

// Who else holds the modem's control node open. cdc-wdm delivers each
// response to ONE reader: a second process with the node open — the classic
// is a hung `uqmi -d /dev/cdc-wdm0 …` run by hand, uqmi without `-t` having
// no timeout of its own — silently reads the answers out from under wwand,
// and the symptom is every request timing out ("control SYNC unanswered",
// then the DMS/NAS/WDS allocations) with nothing in the log naming a cause.
// netifd's own qmi.sh bounds every uqmi call (`-t 1000`, and a commented
// "timeout 3s for first call to avoid hanging uqmi"), so the holder is
// almost always a diagnostic someone left behind, not the stock proto
// script. Field-observed 2026-12-13 on a 25.12.6 install: one hung uqmi
// from an operator probe kept the modem cycling ABSENT↔INIT_SERVICES for
// an hour with no hint; killing it by pid connected the modem on the next
// retry. /proc says who holds the node — this asks it, at the moment the
// transport goes quiet, because nothing else in the symptom does.
//
// Returns [{ pid, cmd }] — other processes with `path` open, this process
// excluded (its own fd holds the node by design). `sys` (tests) overrides
// the /proc accessors, as the rsim plugin does for its command runners.
export function device_holders(path, sys)
{
	if (!path)
		return [];

	let rdlink = sys?.readlink ?? fs.readlink;
	let glob = sys?.glob ?? ((p) => fs.glob(p) ?? []);
	let rdfile = sys?.readfile ?? fs.readfile;

	// /proc/self resolves to the pid of the process asking — ours
	let self = +(rdlink('/proc/self') ?? 0);
	let out = [];

	for (let fd in glob('/proc/[0-9]*/fd/*')) {
		let pid = +(match(fd, /^\/proc\/([0-9]+)\//)?.[1] ?? 0);

		if (!pid || pid == self)
			continue;

		if (rdlink(fd) != path)
			continue;

		push(out, {
			pid: pid,
			// NUL-separated, with a trailing NUL: the empty tail would join
			// into a trailing space, so the empties drop out first
			cmd: join(' ', filter(split(rdfile(sprintf('/proc/%d/cmdline', pid)) ?? '', '\x00'), length)),
		});
	}

	return out;
};
