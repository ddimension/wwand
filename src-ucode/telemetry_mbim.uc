// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — MBIM telemetry (signal / cells / CA / data-mode / registration
// detail + the slow log loop and the fast watch loop).
//
// Kept out of the modem_mbim.uc closure so the polling surface reads and tests
// on its own, mirroring telemetry_qmi.uc: install(self, { log, emit }) attaches the
// _refresh_* methods, watch and _start_telemetry to the modem object and
// returns { stop } for teardown.
//
// Every capability picks its transport per modem via backend.choose(). For the
// live telemetry (signal / cells / data-mode / reg-detail) the QMI-over-MBIM
// passthrough is preferred, then native MBIM (MS Basic Connect Extensions),
// then AT: the passthrough reuses the battle-tested QMI decode and — HW-shown
// on the EG06 — yields far richer data (RSRP/SNR, full serving + neighbour
// cells) than this modem's native MBIM (rssi-only signal, sparse cells). Native
// MBIM is the fallback for modems without a working passthrough. Capabilities
// that don't depend on the live transport are native-first regardless:
// caps.rats from MBIM DEVICE_CAPS, the current RAT from dsd_status — so they
// work even with no passthrough and a dead AT port (see modem_common).

'use strict';

import * as uloop from 'uloop';
import { once as timer_once } from 'wwand.timer';
import * as tlv from 'wwand.codec.tlv';
import * as backend from 'wwand.backend';
import * as qmi_backend from 'wwand.qmi_backend';
import * as mbim_backend from 'wwand.mbim_backend';
import * as modem_common from 'wwand.modem_common';
import * as atcmd from 'wwand.atcmd';
// read_ca_at (vendor-aware AT carrier-aggregation read) + the Fibocom parsers
// live beside the NCM telemetry; all three telemetry_*.uc ship in base wwand,
// so this is not a cross-backend package dependency.
import * as tel_vendor from 'wwand.telemetry_ncm';
import * as bc from 'wwand.codec.mbim_schema.basic_connect';

export function install(self, o)
{
	let log = o.log, emit = o.emit;
	let telemetry_timer = null;
	let telem_watch;

	// Report each refresh to the backend cache so a transport that STOPS working
	// is demoted and the ladder re-probes (backend.outcome). Without this the
	// passthrough could die mid-session and every reading below would freeze on
	// its last value for as long as the modem stayed up (ddimension/wwand#30).
	let outcome = (key, ok) => {
		if (backend.outcome(self, key, ok))
			log('notice', sprintf('%s: transport stopped answering — re-probing the ladder', key));
	};

	// The passthrough stack for a rung already chosen as 'qmi'. Not self.pt
	// directly: modem_mbim drops a stack that stopped answering and rebuilds it
	// (_ensure_pt), so between two ticks it can be gone, or on its way back — and
	// a cached rung dereferencing a null self.pt throws inside uloop, which ends
	// the daemon. Asking _ensure_pt costs nothing while the stack is there and is
	// what starts the rebuild when it is not; `fail` is the rung's own "no answer".
	let with_pt = (fail, use) => self._ensure_pt((up) => up ? use(self.pt) : fail());

	// signal: prefer the QMI passthrough (GET_SIGNAL_INFO — reuses the battle-
	// tested QMI decode), then native MBIMEx v2 Signal State as a fallback for
	// modems without the passthrough. (The native MS-ext buffer decode is not yet
	// validated against real-HW buffers — on the EG06 it returned only rssi with
	// null rsrp/rsrq/snr and misaligned cells, while the passthrough is correct.)
	// Stores self.signal (QMI GET_SIGNAL_INFO shape).
	self._refresh_signal = function(cb) {
		cb = cb ?? (() => null);

		backend.choose(self, '_sig_be', [
			{ name: 'qmi', probe: (ok) => self._ensure_pt((up) => up
				? self.pt.nas.request('GET_SIGNAL_INFO', {},
					(e, d) => ok(!e && tlv.has_payload(d)), { no_recovery: true })
				: ok(false)) },
			{ name: 'mbim', probe: (ok) => self.mbim
				? mbim_backend.get_signal(self.mbim, (s) => ok(s != null), self.reg?.data_class)
				: ok(false) },
		], (be) => {
			if (be == 'mbim')
				return mbim_backend.get_signal(self.mbim, (s, blank) => {
					// once per change, not per tick: which RATs Signal State
					// answers with placeholders. Shown as "no reading" rather
					// than -157 dBm, and the log is what tells a reader that
					// the modem, not wwand, left the value out (#30).
					// A query that failed has no `blank` and says nothing about
					// the readings: counting it as "measurements again" would
					// log a flap on every intermittent failure.
					if (blank != null) {
						let bl = join(',', blank);

						if (bl != (self._sig_blank ?? ''))
							log('notice', (bl != '')
								? sprintf('signal: MBIM Signal State reports no measurement for %s (all-zero indexes) — shown as no reading', bl)
								: 'signal: MBIM Signal State reports measurements again');
						self._sig_blank = bl;
					}

					outcome('_sig_be', s != null);
					if (s) self.signal = s;
					cb();
				}, self.reg?.data_class);

			if (be == 'qmi')
				return with_pt(() => { outcome('_sig_be', false); cb(); }, (pt) => pt.nas.request('GET_SIGNAL_INFO', {}, (e, d) => {
					// the passthrough is the same QMI reply over another
					// transport — it needs the same unit conversion
					let got = (!e && tlv.has_payload(d));

					outcome('_sig_be', got);
					if (got)
						self.signal = modem_common.normalise_qmi_signal(d);
					cb();
				}, { no_recovery: true }));

			cb();
		}, { reprobe: true, log: log, what: 'signal' });
	};

	// The serving cell over AT, in the modem's own dialect: (err, serving) with
	// serving in the parse_qeng_servingcell shape, or null when the answer named
	// no cell (a Huawei on GSM answers ^MONSC with a GSM line). ASKING ONE
	// VENDOR'S COMMAND OF ANOTHER IS A TRANSPORT FAILURE ON EVERY TICK: an
	// ME906s answers AT+QENG with ERROR, the ladder demoted the AT rung, the
	// port-only probe picked it again, and "re-probing the ladder" was logged
	// every 2-3 s (2026-11-18). A blank manufacturer still gets QENG, as before;
	// a named vendor with no known read gets 'unsupported' and no AT rung.
	// The third argument is true when the answer says the modem is on another
	// RAT — a ^MONSC GSM/WCDMA line — so the last LTE cell is no longer true;
	// an empty or unparsable OK says nothing and keeps it.
	let at_serving = (cb) => {
		let mfr = lc(sprintf('%s', self.info?.manufacturer ?? ''));

		if (match(mfr, /huawei/))
			return modem_common.telemetry_at(self).send('AT^MONSC', (e, r) => {
				let sc = e ? null : atcmd.parse_monsc(r?.lines);
				let other = !e && !sc &&
					length(filter(r?.lines ?? [], (l) => match(l, /^\^MONSC:\s*(GSM|WCDMA|UMTS|TD-SCDMA)\b/)));
				cb(e, sc ? tel_vendor.sc_to_serving(sc) : null, !!other);
			});

		if (mfr == '' || modem_common.qeng_ok(self))
			return modem_common.telemetry_at(self).send('AT+QENG="servingcell"', (e, r) =>
				cb(e, e ? null : atcmd.parse_qeng_servingcell(r?.lines)));

		cb({ error: 'unsupported', detail: 'no AT serving-cell read for this vendor' }, null);
	};

	// cells: passthrough NAS cell-location info (decoded + scrubbed exactly as the
	// QMI backend — richest serving + neighbour detail), else native MBIM Base
	// Stations Info, else a best-effort AT serving cell (at_serving). Stores self.cells,
	// preserving any carrier-aggregation set.
	self._refresh_cells = function(cb) {
		cb = cb ?? (() => null);

		let ca = self.cells?.ca;
		// `answered` separates "the transport replied" from "the reply had cells
		// in it". They are the same question for the binary transports, and NOT
		// the same for AT: an OK whose QENG body is empty or momentarily
		// unparsable is an answer, and counting it as a transport failure would
		// send the ladder back to probe the dead ones.
		let store = (c, answered, gone) => {
			outcome('_cells_be', answered ?? (c != null));

			if (gone)
				self.cells = null;

			if (c) {
				if (ca != null)
					c.ca = ca;
				// carry the AT-QENG serving detail (LTE/NR band + bandwidth)
				// forward: MBIM's fast loop refreshes cells but not the serving
				// detail, so without this the band flickers out during 1 s polling
				modem_common.preserve_serving(c, self.cells);
				self.cells = c;
			}
			cb();
		};

		backend.choose(self, '_cells_be', [
			{ name: 'qmi', probe: (ok) => self._ensure_pt((up) => up
				? self.pt.nas.request('GET_CELL_LOCATION_INFO', {},
					(e, d) => ok(!e && tlv.has_payload(d)), { no_recovery: true })
				: ok(false)) },
			{ name: 'mbim', probe: (ok) => self.mbim
				? mbim_backend.get_cells(self.mbim, (c) => ok(c != null))
				: ok(false) },
			// the probe is the read itself, as on the CA ladder below: a port
			// that exists says nothing about whether this vendor's read works
			{ name: 'at', probe: (ok) => self.at
				? at_serving((e) => ok(!e))
				: ok(false) },
		], (be) => {
			if (be == 'mbim')
				return mbim_backend.get_cells(self.mbim, (c) => store(c));

			if (be == 'qmi')
				return with_pt(() => store(null), (pt) => pt.nas.request('GET_CELL_LOCATION_INFO', {}, (e, d) =>
					store((!e && tlv.has_payload(d)) ? modem_common.clean_cell_metrics(d) : null),
					{ no_recovery: true }));

			if (be == 'at')
				return at_serving((e, serving, gone) => store(serving ? { serving: serving } : null, !e, gone));

			cb();
		}, { reprobe: true, log: log, what: 'cells' });
	};

	// carrier aggregation: passthrough NAS GET_LTE_CPHY_CA_INFO, else the vendor
	// AT read (no native MBIM CA CID), then RF band info for the NR leg. Stores self.cells.ca. Mirrors the CA fetch in
	// telemetry_qmi.uc.
	self._refresh_ca = function(cb) {
		cb = cb ?? (() => null);

		if (!self.cells)   // nowhere to hang CA yet
			return cb();

		// then RF band info over the passthrough adds the primary carrier of a
		// leg the list lacks — a step after the choice, not a rung of it (see
		// telemetry_qmi.uc _fetch_ca_info for why)
		let store = (ca) => with_pt(() => {
			if (self.cells) self.cells.ca = ca ?? [];
			cb();
		}, (pt) => qmi_backend.get_rf_bands(pt.nas, (rf) => {
			if (self.cells) self.cells.ca = qmi_backend.ca_with_rf(ca, rf);
			cb();
		}));

		backend.choose(self, '_ca_be', [
			{ name: 'qmi', probe: (ok) => self._ensure_pt((up) => up
				? qmi_backend.get_ca(self.pt.nas, (ca) => ok(ca != null))
				: ok(false)) },
			// Probe the actual CA read, not just the port's existence: there is
			// no native MBIM CA CID, so the AT command IS the backend — and it
			// is vendor-specific (QCAINFO is Quectel; a Fibocom FM350 answers
			// that with a bare ERROR, QCAINFO's modem-level "unsupported"). A
			// port-only probe (`!!self.at`) would pick 'at', the dispatch would
			// ERROR, outcome() would read that as a transport stall, and the
			// ladder would demote and re-pick 'at' every tick — endless CA log
			// spam on the FM350 (2026-10-30). read_ca_at asks the Fibocom way
			// (AT+GTCAINFO?), so the probe succeeds and the dispatch returns
			// real aggregation rows — the same reader the NCM Fibocom path uses.
			{ name: 'at', probe: (ok) => self.at
				? tel_vendor.read_ca_at(self, (e) => ok(!e))
				: ok(false) },
		], (be) => {
			// an EMPTY list is a real answer here (no aggregation right now);
			// only a null/error says the transport did not answer at all.
			if (be == 'qmi')
				return with_pt(() => { outcome('_ca_be', false); store([]); }, (pt) => qmi_backend.get_ca(pt.nas, (ca) => {
					outcome('_ca_be', ca != null);
					store(ca ?? []);
				}));

			if (be == 'at')
				return tel_vendor.read_ca_at(self, (e, ca) => {
					outcome('_ca_be', !e);
					store(ca ?? []);
				});

			store([]);
		}, { reprobe: true, log: log, what: 'carrier aggregation' });
	};

	// data-system mode (LTE/NSA/SA): passthrough DSD, else the native MBIM
	// register-state class mask, else the AT QENG serving detail. Stores
	// self.dsd_status.
	self._refresh_data_mode = function(cb) {
		cb = cb ?? (() => null);

		backend.choose(self, '_dsd_be', [
			{ name: 'qmi', probe: (ok) => self._ensure_pt((up) => (up && self.pt.dsd)
				? qmi_backend.get_data_mode(self.pt.dsd, (m) => ok(m != null))
				: ok(false)) },
			{ name: 'mbim', probe: (ok) => self.mbim
				? mbim_backend.get_data_mode(self.mbim, (m) => ok(m != null))
				: ok(false) },
			{ name: 'at', probe: (ok) => ok(self.cells?.serving?.lte != null ||
			                                self.cells?.serving?.nr != null) },
		], (be) => {
			let tag = (s) => { if (s) s.source = be; return s; };

			// KEEP THE LAST KNOWN MODE on a failed read. Storing the null here is
			// what turned a dead passthrough into `tech=none` in the telemetry
			// line while the modem was registered and carrying traffic.
			if (be == 'mbim')
				return mbim_backend.get_data_mode(self.mbim, (m) => {
					outcome('_dsd_be', m != null);
					if (m) self.dsd_status = tag(m);
					cb();
				});

			if (be == 'qmi')
				return with_pt(() => { outcome('_dsd_be', false); cb(); }, (pt) => pt.dsd
					? qmi_backend.get_data_mode(pt.dsd, (m) => {
						outcome('_dsd_be', m != null);
						if (m) self.dsd_status = tag(m);
						cb();
					})
					: (outcome('_dsd_be', false), cb()));

			if (be == 'at')
				self.dsd_status = tag(modem_common.dsd_from_serving(self.cells?.serving));

			cb();
		}, { reprobe: true, log: log, what: 'data mode' });
	};

	// registration detail (reject cause / limited service): passthrough NAS
	// system-info, else the native MBIM register state. Stores self.reg_detail.
	self._refresh_reg_detail = function(cb) {
		cb = cb ?? (() => null);

		backend.choose(self, '_regd_be', [
			{ name: 'qmi', probe: (ok) => self._ensure_pt((up) => up
				? qmi_backend.get_reg_detail(self.pt.nas, (d) => ok(d != null))
				: ok(false)) },
			{ name: 'mbim', probe: (ok) => self.mbim
				? mbim_backend.get_reg_detail(self.mbim, (d) => ok(d != null))
				: ok(false) },
		], (be) => {
			if (be == 'mbim')
				return mbim_backend.get_reg_detail(self.mbim, (d) => {
					outcome('_regd_be', d != null);
					if (d) self.reg_detail = d;
					cb();
				});

			if (be == 'qmi')
				return with_pt(() => { outcome('_regd_be', false); cb(); }, (pt) => qmi_backend.get_reg_detail(pt.nas, (d) => {
					outcome('_regd_be', d != null);
					if (d) self.reg_detail = d;
					cb();
				}));

			cb();
		}, { reprobe: true, log: log, what: 'registration detail' });
	};

	// serving-cell band/bandwidth over AT +QENG. Neither the native MBIM cell
	// info nor the QMI-passthrough GET_CELL_LOCATION_INFO carries the LTE/NR band,
	// so read it separately over AT — UNCONDITIONALLY, not only when AT happens to
	// win the cells/data-mode choose (on a modem with a working passthrough the
	// AT branch there never runs, so serving.band was never populated). Slow-loop
	// only; preserve_serving() then carries it across the band-less 1 s cell
	// refreshes. Latches off on a dead AT port (EG06) via telemetry_at. Stores
	// self.cells.serving.
	self._refresh_serving = function(cb) {
		cb = cb ?? (() => null);

		if (!self.at || !self.cells || !modem_common.qeng_ok(self))
			return cb();

		modem_common.telemetry_at(self).send('AT+QENG="servingcell"', (e, r) => {
			if (!e && self.cells) {
				let s = atcmd.parse_qeng_servingcell(r?.lines);
				if (s && (s.lte || s.nr))
					self.cells.serving = s;
			}
			cb();
		});
	};

	let emit_telemetry = () => emit('telemetry', { signal: self.signal, cells: self.cells, reg: self.reg });

	let log_telemetry = () => {
		log('debug', sprintf('telemetry: %s', modem_common.format_telemetry(self)));
	};

	// Fast "watch" loop: while a consumer polls modem_signal/modem_cells, refresh
	// the LuCI-visible data (signal + cells + CA) at most once a second,
	// non-overlapping so the cadence stretches when the modem is busy. Reverts to
	// the slow telemetry timer after polling stops. The adaptive cadence lives in
	// modem_common.watch_driver (shared with the QMI backend); this is just the
	// MBIM refresh body. done() is called exactly once per cycle (finish or bail).
	let refresh_fast = (done) => {
		self._refresh_signal(() => {
			if (!self.mbim)
				return done();

			self._refresh_cells(() => self._refresh_ca(() => {
				// vendor-neutral serving band/bandwidth from the CA-info PCC (over
				// the passthrough) — works on any MBIM modem, not just Quectel-AT
				modem_common.serving_from_ca(self);
				// EARFCN/NR-ARFCN -> band for band-less transports (native MBIM on
				// Intel/MediaTek: no QENG, no CA-info) — only fills when unset, so
				// the CA-info band above always wins.
				modem_common.fill_serving_band(self);
				modem_common.fetch_nr_neighbours(self, () => modem_common.fetch_lte_layers(self, () => {
					emit_telemetry();
					done();
				}));
			}));
		});
	};

	telem_watch = modem_common.watch_driver({
		alive:   () => self.mbim != null,
		ready:   () => self.state == 'READY',
		refresh: refresh_fast,
	});

	// called by the daemon whenever modem_signal / modem_cells is queried
	self.watch = () => telem_watch.watch();

	// Slow telemetry loop (the stats interval): the baseline v1 SIGNAL_STATE
	// query (kept working for modems without V2 / passthrough) plus the richer
	// signal, data-system mode, registration detail and cells — so the periodic
	// telemetry log line is as complete as QMI's (the passthrough serves cells
	// via NAS GET_CELL_LOCATION_INFO just like the QMI backend).
	self._start_telemetry = function() {
		if (telemetry_timer)
			return;

		let interval = +(self.config.stats_interval ?? 60) * 1000;

		if (interval <= 0)
			return;

		let tick;

		tick = () => {
			if (!self.mbim)
				return;

			// v1 RSSI floor first, then let the rich per-RAT refresh overwrite it
			self.mbim.command(bc, 'SIGNAL_STATE', 'query', {}, (err, data) => {
				if (!err && !self.signal?.lte && !self.signal?.nr5g) {
					let dbm = (data.rssi != null && data.rssi != 99)
						? (-113 + 2 * data.rssi) : null;
					self.signal = { rssi_raw: data.rssi, rssi: dbm };
				}

				// THE SERVING CELL COMES BEFORE THE DATA MODE, because the
				// data-mode ladder's last rung probes `self.cells.serving` —
				// and `backend.choose` caches a 'none' verdict PERMANENTLY.
				// Asked first, on the very first tick, every rung declines
				// (passthrough dead, native MBIM has no usable class, serving
				// not read yet) and the modem is marked as having no data-mode
				// backend for the rest of its life, while QENG would have
				// answered a moment later in this same tick.
				self._refresh_signal(() => self._refresh_cells(() => self._refresh_serving(() => self._refresh_data_mode(() => self._refresh_reg_detail(() =>
					// modem temperature + fine access-tech/caps (IoT/RedCap)
					// over the AT side channel (best-effort, slow loop —
					// QMI/NCM parity; status `rat`/`caps` stayed null on MBIM
					// without this). Where AT is dead (EG06) both latch off
					// after the first timeout, so no per-tick re-tries.
					// why 5G is held off, over a passthrough that is already up
					// (opening one only for this is not worth it)
					modem_common.collect_nr5g(self, self.pt?.nas, log, () =>
					  modem_common.collect_temperature(self, () =>
					    modem_common.probe_iot_rat(self, () => {
						if (!self.mbim)
							return;

						log_telemetry();
						emit_telemetry();
						telemetry_timer = timer_once(interval, tick);
					}))))))));
			});
		};

		telemetry_timer = timer_once(min(interval, 5000), tick);
	};

	return {
		stop: () => {
			if (telemetry_timer) {
				telemetry_timer.cancel();
				telemetry_timer = null;
			}
			telem_watch.stop();
		},
	};
};
