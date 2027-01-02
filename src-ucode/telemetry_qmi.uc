// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — QMI telemetry subsystem, kept out of the modem.uc closure so the
// polling surface can be read and tested on its own.
//
// install(self, o) attaches the telemetry surface to a QMI modem object:
//   self.watch()                 fast-loop trigger (daemon calls it on every
//                                modem_signal/modem_cells query)
//   self._start_telemetry()      the slow periodic cell/log tick
//   self._log_telemetry()        one telemetry log line + 'telemetry' emit
//   self._fetch_ca_info(cb)      CA carriers (QMI GET_LTE_CPHY_CA_INFO or the
//                                vendor AT read, cached via backend.choose;
//                                then the NR leg from RF band info)
//   self._arm_data_mode_ind()    live DSD data-system change indication
//   self._determine_data_mode(cb) NSA/SA/LTE mode (DSD -> QENG -> radio_ifs)
// and returns { stop } for modem.teardown. o = { log, emit }. All timers and
// the adaptive watch driver are owned here; state lands on the usual modem
// fields (self.signal / self.cells / self.dsd_status) so status/ubus and the
// MBIM/NCM siblings stay shape-identical.

'use strict';

import * as uloop from 'uloop';
import { once as timer_once } from 'wwand.timer';
import * as tlv from 'wwand.codec.tlv';
import * as backend from 'wwand.backend';
import * as qmi_backend from 'wwand.qmi_backend';
import * as modem_common from 'wwand.modem_common';
import * as atcmd from 'wwand.atcmd';
// read_ca_at: vendor-aware AT carrier-aggregation read (QCAINFO / Fibocom
// GTCAINFO), shared with telemetry_mbim — all telemetry_*.uc ship in base wwand.
import * as tel_vendor from 'wwand.telemetry_ncm';


// The slow tick's cell-location query, when the modem stops answering it.
// A modem can go quiet on this one request while the connection carries on —
// an EG12-EA timed out on it every tick after a WAN restart, one warning a
// minute (evidence: ddimension/wwand#72). The read is optional, so after
// CELL_TIMEOUTS timeouts in a row the tick sits out a growing number of
// rounds (1, 2, 4, 8, then CELL_SKIP_MAX — about 16 min at the 60 s default)
// and only re-asks then; the first answer resets it. Not retired for good:
// the cell list is what LuCI shows, and nothing says the quiet spell is
// permanent.
//
// st = { timeouts, skip } (per modem, owned by the caller); err = the
// request's error or null. Mutates st and returns the line to log as
// [level, text], or null for none. A non-timeout error is warned every time
// and ends the streak: a modem that rejects the message has answered, and
// that is a different fault with its own warning.
const CELL_TIMEOUTS = 3;
const CELL_SKIP_MAX = 15;

export function cell_query_backoff(st, err)
{
	if (!err) {
		let was = st.timeouts;

		st.timeouts = 0;
		st.skip = 0;

		return (was >= CELL_TIMEOUTS)
			? [ 'info', 'telemetry: cell location query answers again' ]
			: null;
	}

	if (err.error != 'timeout') {
		st.timeouts = 0;
		st.skip = 0;

		return [ 'warn', sprintf('telemetry: cell location query failed: %J', err) ];
	}

	let n = ++st.timeouts;

	if (n < CELL_TIMEOUTS)
		return [ 'warn', sprintf('telemetry: cell location query failed: %J', err) ];

	// bound the exponent before shifting: a modem that never answers again
	// would push it past the integer width after some 17 hours
	let e = n - CELL_TIMEOUTS;

	st.skip = (e >= 4) ? CELL_SKIP_MAX : (1 << e);

	return [ (n == CELL_TIMEOUTS) ? 'warn' : 'debug',
		sprintf('telemetry: cell location query timed out %d times in a row, next try in %d rounds',
			n, st.skip + 1) ];
};

export function install(self, o)
{
	let log = o.log, emit = o.emit;
	let telemetry_timer = null;
	let telem_watch;

	// periodic telemetry: cell environment, signal, operator — the compact
	// per-interval log line replaces what the old proto handler logged during
	// setup, and the collected data feeds future lock automation
	// Fast "watch" mode: while a consumer (the LuCI status page) actively
	// polls modem_signal/modem_cells, refresh signal + cell info at most once
	// per second, non-overlapping so the cadence stretches automatically when
	// the modem is busy (load-adaptive). Reverts to the slow telemetry timer a
	// few seconds after polling stops. Signal also keeps arriving via the NAS
	// SIGNAL_INFO indication subscription between refreshes.
	const NEIGH_HOLD = 30;             // s: hold last-seen neighbours over drops

	// store a fresh GET_CELL_LOCATION_INFO result. The modem reports the intra-
	// frequency neighbour list only intermittently (a measurement cycle), so a
	// bare serving-cell-only result would make the UI neighbour list flicker in
	// and out — hold the last-seen neighbours for NEIGH_HOLD seconds instead.
	let store_cells = (data) => {
		modem_common.clean_cell_metrics(data);   // -32768 sentinels -> null before anyone reads them

		// The serving row AS IT CAME OFF THE WIRE, stamped now — captured
		// BEFORE the carry-over below, which may replace li.cells with a set up
		// to NEIGH_HOLD seconds old. That hold keeps the UI neighbour list from
		// flickering; a signal reading must not inherit its age.
		self._serving_meas = modem_common.serving_meas(data);

		let li = data?.lte_intra;

		if (li) {
			if (length(li.cells ?? []) > 1)
				self._neigh = { cells: li.cells, scid: li.serving_cell_id, ts: time() };
			else if (self._neigh && self._neigh.scid == li.serving_cell_id &&
			         (time() - self._neigh.ts) < NEIGH_HOLD)
				li.cells = self._neigh.cells;   // carry the recent set over
		}

		// carry the AT-derived serving detail (LTE/NR band + bandwidth) forward —
		// NAS cell-location has no band; a fresh QENG read overwrites it later
		modem_common.preserve_serving(data, self.cells);

		self.cells = data;
	};

	// forward-declared: refresh_fast calls it from the signal-fallback path
	let strength_signal;

	// the cycle finishes or bails (channel gone) — the shared watch_driver uses
	// done() to schedule the next cycle non-overlapping. The adaptive cadence /
	// decay / teardown all live in modem_common.watch_driver now.
	let refresh_fast = (done) => {
		// did THIS cycle actually read the signal? On a failure self.signal
		// keeps its last-known value, and overlaying a fresh cell measurement
		// onto that would pair a current rsrp with an old snr.
		let sig_fresh = false;

		self.nas.request('GET_SIGNAL_INFO', {}, (serr, sdata) => {
			// keep last-known on an empty/invalid answer instead of blanking it
			if (!serr && tlv.has_payload(sdata)) {
				self.signal = modem_common.normalise_qmi_signal(sdata);
				sig_fresh = true;
			}
			// A cancellation is the client being destroyed, not a modem that
			// rejects the message. Falling through would submit the fallback on
			// the client mid-destruction — and that one's failure submits an AT
			// command after it.
			else if (serr?.error == 'cancelled')
				return done();
			else if (serr)
				// NAS 1.0 fallback: old stacks reject GET_SIGNAL_INFO
				// ("Invalid QMI command") but answer GET_SIGNAL_STRENGTH
				// (0x0020, the 1.0-era message — HW-observed on the E182E).
				// Fire-and-forget; on failure the CSQ floor read supplies the
				// rssi baseline. All three are OPTIONAL reads — they must not
				// feed the recovery counter on a modem that rejects them by
				// design.
				self.nas.request('GET_SIGNAL_STRENGTH', {}, (s2err, s2data) => {
					if (!s2err && tlv.has_payload(s2data)) {
						let s = strength_signal(s2data);

						if (s) {
							let merged = { ...(self.signal ?? {}), ...s };

							// ONLY an LTE-bearing answer may authorise an LTE
							// overlay. strength_signal can return gsm_rssi or
							// wcdma alone (see it below), and the shallow merge
							// then carries the PREVIOUS cycle's lte block
							// through untouched — overlaying that would pair a
							// current rsrp with an old snr, the exact mixture
							// sig_fresh exists to prevent.
							if (s.lte != null) {
								// this branch and the cell callback race; both
								// overlay, so either order ends the same way
								merged = modem_common.overlay_serving_signal(
									merged, self._serving_meas);
								sig_fresh = true;
							}

							self.signal = merged;
						}
						else
							// answered, but no entry we can map (e.g. a
							// GSM-only stack whose rssi row is not LTE) —
							// the CSQ floor still fills the generic rssi
							modem_common.telemetry_at(self).send('AT+CSQ', (aerr, ares) =>
								modem_common.sig_csq_floor(self,
									aerr ? null : modem_common.parse_csq(ares?.lines)));
					}
					else if (s2err)
						modem_common.telemetry_at(self).send('AT+CSQ', (aerr, ares) =>
							modem_common.sig_csq_floor(self,
								aerr ? null : modem_common.parse_csq(ares?.lines)));
				}, { no_recovery: true });

			if (!self.nas)
				return done();

			self.nas.request('GET_CELL_LOCATION_INFO', {}, (cerr, cdata) => {
				if (!cerr && tlv.has_payload(cdata)) {
					store_cells(cdata);

					// the serving cell's own measurement outranks the signal
					// TLV, which is latched on some firmware — see
					// modem_common.overlay_serving_signal
					if (sig_fresh)
						self.signal = modem_common.overlay_serving_signal(
							self.signal, self._serving_meas);
				}

				let after = () => {
					// emit with cells when there are any, or with a per-RAT
					// signal alone when the modem has no cell environment at all
					// (old stacks) — the signal is what a watcher can still show
					if (self.cells || self.signal?.lte != null || self.signal?.nr5g != null)
						emit('telemetry', { cells: self.cells, signal: self.signal, reg: self.reg });

					done();
				};

				// per-carrier CA info, then the data-system mode (NSA/SA/LTE) —
				// both only while watched (LuCI open). Extracted into named
				// methods to keep this poll pyramid shallow. A modem without a
				// cell environment (old stacks reject the location query
				// permanently) skips the cell-derived steps but still resolves
				// the data-system mode from the NAS radio_ifs fallback.
				if (!self.cells)
					return self.reg ? self._determine_data_mode(after) : after();

				self._fetch_ca_info(() => self._determine_data_mode(() => {
					// vendor-neutral serving band/bandwidth from the CA-info PCC —
					// after data-mode so a Quectel AT+QENG serving (exact) wins;
					// fills for every other modem that has no QENG.
					modem_common.serving_from_ca(self);
					// EARFCN/NR-ARFCN -> band gap-fill (only fills when a vendor
					// source left band unset; QENG/CA-info always win).
					modem_common.fill_serving_band(self);
					modem_common.fetch_nr_neighbours(self,
						() => modem_common.fetch_lte_layers(self, after));
				}));
			}, { no_recovery: true });
		}, { no_recovery: true });
	};

	// GET_SIGNAL_STRENGTH (NAS 0x0020) entries -> the SIGNAL_INFO shape,
	// so status renders identically. The RSSI u8 is the NEGATIVE dBm value
	// (128 = -128 dBm, the no-signal floor — qmicli-verified on the E182E).
	// RSRQ/SNR/RSRP are signed dBm/0.1 dB like the modern message carries.
	// Non-LTE rows map onto the gsm_rssi / wcdma fields so a 2G/3G-camped
	// modem (the E182E on GSM) still reports its signal.
	strength_signal = (sdata) => {
		let lte = null, gsm = null, wcdma = null;

		for (let e in (sdata?.rssi_list ?? [])) {
			if (e.radio_if == 8)
				lte = { rssi: (e.rssi != null && e.rssi <= 128) ? -e.rssi : null,
				        rsrq: null, rsrp: null, snr: null };
			else if (e.radio_if == 4)
				gsm = (e.rssi != null && e.rssi <= 128) ? -e.rssi : null;
			else if (e.radio_if == 5)
				wcdma = { rssi: (e.rssi != null && e.rssi <= 128) ? -e.rssi : null,
				          ecio: null };
		}

		if (sdata?.rsrq?.radio_if == 8) {
			lte ??= { rssi: null, rsrq: null, rsrp: null, snr: null };
			lte.rsrq = sdata.rsrq.rsrq;
		}

		if (sdata?.lte_snr != null) {
			lte ??= { rssi: null, rsrq: null, rsrp: null, snr: null };
			lte.snr = sdata.lte_snr;
		}

		if (sdata?.lte_rsrp != null) {
			lte ??= { rssi: null, rsrq: null, rsrp: null, snr: null };
			lte.rsrp = sdata.lte_rsrp;
		}

		let out = {};

		if (lte) out.lte = lte;
		if (gsm != null) out.gsm_rssi = gsm;
		if (wcdma) out.wcdma = wcdma;

		return length(keys(out)) ? out : null;
	};

	telem_watch = modem_common.watch_driver({
		alive:   () => self.nas != null,
		ready:   () => self.state == 'READY',
		refresh: refresh_fast,
	});

	// carrier-aggregation carriers for the status page: prefer QMI
	// GET_LTE_CPHY_CA_INFO, fall back to AT+QCAINFO, cache the choice per modem
	// (RG650E answers the QMI one with INFO_UNAVAILABLE, so it settles on AT).
	// Stores self.cells.ca and calls cb().
	// Whatever the ladder picked, RF band info then adds the primary carrier
	// of a leg the list lacks (qmi_backend.ca_with_rf) — the NR leg above all.
	// It is a step after the choice, not a rung of it: counted as a CA answer
	// it would retire the RG650E's AT QCAINFO, which lists the LTE SCCs that
	// RF band info cannot.
	let fetch_ca = (cb) => {
		let store = (ca) => {
			if (!self.nas) {
				if (self.cells) self.cells.ca = ca ?? [];
				return cb();
			}

			qmi_backend.get_rf_bands(self.nas, (rf) => {
				if (self.cells) self.cells.ca = qmi_backend.ca_with_rf(ca, rf);
				cb();
			});
		};

		backend.choose(self, '_ca_be', [
			{ name: 'qmi', probe: (ok) => self.nas
				? qmi_backend.get_ca(self.nas, (ca) => ok(ca != null))
				: ok(false) },
			// Probe the actual CA read, vendor-aware: QCAINFO is Quectel-specific,
			// and a Fibocom in QMI mode (whose QMI CPHY CA is unavailable) answers
			// it with ERROR. read_ca_at asks such a modem the Fibocom way
			// (AT+GTCAINFO?), so the probe reflects what the transport can really
			// serve rather than just the port's existence (shared with
			// telemetry_mbim; 2026-10-30).
			{ name: 'at', probe: (ok) => self.at
				? tel_vendor.read_ca_at(self, (e) => ok(!e))
				: ok(false) },
		], (be) => {
			if (be == 'qmi')
				return qmi_backend.get_ca(self.nas, (ca) => store(ca ?? []));
			if (be == 'at')
				return tel_vendor.read_ca_at(self, (e, ca) => store(ca ?? []));
			store([]);
		}, { reprobe: true, log: log, what: 'carrier aggregation' });
	};

	// ONE READ AT A TIME. The telemetry tick and a carrier-aggregation
	// indication (modem.uc _ca_changed) both come here, and two reads in
	// flight answer in any order: the tick's, started before an SCell change,
	// could land after the indication's and put the old list back. A call
	// that finds a read running asks for one more after it and returns.
	self._fetch_ca_info = function(cb) {
		if (self._ca_busy) {
			self._ca_again = true;
			return cb();
		}

		self._ca_busy = true;
		fetch_ca(() => {
			self._ca_busy = false;

			if (!self._ca_again)
				return cb();

			self._ca_again = false;
			self._fetch_ca_info(cb);
		});
	};

	// settle the data-system mode (NSA/SA/LTE): refresh the QENG serving detail
	// (Quectel AT states NSA/SA directly + NR band/bandwidth/signal), then pick
	// the mode source — prefer DSD (native, precise), else that QENG NR line,
	// else the coarse NAS radio_ifs. Cached per modem; stores self.dsd_status.
	// Register for the DSD data-system change indication so LTE ↔ 5G-NSA ↔ 5G-SA
	// transitions update self.dsd_status live instead of only at the next
	// telemetry poll. Only meaningful when DSD is the active mode source (it is
	// whenever self.dsd exists — see the _dsd_be probe order below). Failure to
	// register is non-fatal: the poll in _determine_data_mode still runs.
	self._arm_data_mode_ind = function() {
		if (!self.dsd || self._dsd_ind_armed)
			return;
		self._dsd_ind_armed = true;

		self.dsd.on('SYSTEM_STATUS_IND', (data) => {
			let m = qmi_backend.data_mode_from_systems(data?.available_systems);
			if (m == null)
				return;
			m.source = 'dsd';
			let was = self.dsd_status?.mode;
			self.dsd_status = m;
			// DEBUG, not info. The DSD indication fires on every transition and
			// an NSA carrier really does swap its NR leg in and out constantly
			// — LTE/NSA alternating every few seconds, around two lines a
			// minute, reported from the field (openwrt/packages#30185,
			// 2026-09-19). The modem is behaving correctly and there is nothing
			// for an operator to do about it, so it does not belong in the
			// default log; the periodic telemetry line and `status` carry the
			// current mode for anyone who wants it.
			if (m.mode != was)
				log('debug', sprintf('data-system changed: %s', m.mode ?? 'none'));
		});

		self.dsd.request('SYSTEM_STATUS_CHANGE', { register: 1 }, (e) => {
			if (e)
				log('debug', 'dsd system-status indication register failed (poll still active)');
		}, { no_recovery: true });
	};

	self._determine_data_mode = function(cb) {
		let set_mode = () => {
			backend.choose(self, '_dsd_be', [
				{ name: 'dsd', probe: (ok) => self.dsd
					? qmi_backend.get_data_mode(self.dsd, (m) => ok(m != null))
					: ok(false) },
				{ name: 'at',  probe: (ok) => ok(self.cells?.serving?.lte != null ||
				                                  self.cells?.serving?.nr != null) },
				{ name: 'nas', probe: (ok) => ok(!!self.reg?.radio_ifs) },
			], (be) => {
				let tag = (s) => { if (s) s.source = be; return s; };

				if (be == 'dsd')
					return qmi_backend.get_data_mode(self.dsd, (m) => {
						self.dsd_status = tag(m);
						cb();
					});
				if (be == 'at')
					self.dsd_status = tag(modem_common.dsd_from_serving(self.cells?.serving));
				else if (be == 'nas')
					self.dsd_status = tag(modem_common.dsd_from_radio(self.reg?.radio_ifs));
				cb();
			}, { reprobe: true, log: log, what: 'data mode' });
		};

		if (!self.at || !self.cells || !modem_common.qeng_ok(self))
			return set_mode();

		// Route through telemetry_at (not raw self.at.send) so a modem whose AT
		// channel never answers QENG retires it — after repeated ERRORs, or
		// after repeated timeouts while the port answers the other commands
		// (modem_common.uc telemetry_at says when a timeout counts) — instead
		// of being re-asked on every tick forever. Every other telemetry
		// command here (AT+CSQ, AT+QCAINFO) already does. On a modem that
		// answers, nothing changes; on one that does not, the serving cell
		// keeps whatever the QMI GET_CELL_LOCATION_INFO read put there (only the
		// AT-only band field goes stale, as it does on any band-less transport).
		modem_common.telemetry_at(self).send('AT+QENG="servingcell"', (e, r) => {
			if (!e && self.cells)
				self.cells.serving = atcmd.parse_qeng_servingcell(r?.lines);
			set_mode();
		});
	};

	// called by the daemon whenever modem_signal / modem_cells is queried
	self.watch = () => telem_watch.watch();

	self._start_telemetry = function() {
		if (telemetry_timer)
			return;

		let interval = +(self.config.stats_interval ?? 60) * 1000;

		if (interval <= 0)
			return;

		// first sample soon after registration (the old handler dumped the
		// cell neighbourhood right at connect time), then at the interval
		let first = min(interval, 5000);

		let tick;
		let cell_st = { timeouts: 0, skip: 0 };

		tick = () => {
			// modem may have been torn down while a request was in flight
			if (!self.nas)
				return;

			let rest = (err, data) => {
				if (!err)
					store_cells(data);

				// a modem whose QMI signal message never answers (old stacks)
				// still gets an rssi floor per tick — the slow loop is the one
				// place status updates even when nobody watches
				if (self.signal?.lte == null && self.signal?.nr5g == null)
					modem_common.telemetry_at(self).send('AT+CSQ', (aerr, ares) =>
						modem_common.sig_csq_floor(self,
							aerr ? null : modem_common.parse_csq(ares?.lines)));

				// modem temperature + active access-tech (IoT/RedCap) over the AT
				// side channel (best-effort, slow loop) — then log the full
				// telemetry line and reschedule
				// ...and why 5G is held off, if it is (modem_common collect_nr5g)
				modem_common.collect_nr5g(self, self.nas, log, () =>
				  modem_common.collect_temperature(self, () =>
				    modem_common.probe_iot_rat(self, () => {
					if (!err)
						self._log_telemetry();

					if (self.nas)
						telemetry_timer = timer_once(interval, tick);
				})));
			};

			// sitting out a round still reads the rest (signal floor,
			// temperature, IoT RAT) — only the query that stopped answering
			// is skipped; no telemetry line, as on any failed read
			if (cell_st.skip > 0) {
				cell_st.skip--;
				return rest({ error: 'skipped' }, null);
			}

			self.nas.request('GET_CELL_LOCATION_INFO', {}, (err, data) => {
				// The client is being destroyed. Everything below submits more
				// work — an AT CSQ floor read, a temperature read, an IoT-RAT
				// probe — and then re-arms this timer, all on the way down.
				// Nothing here is worth doing for a modem that is going away.
				if (err?.error == 'cancelled')
					return;

				let line = cell_query_backoff(cell_st, err);

				if (line)
					log(line[0], line[1]);

				rest(err, data);
			}, { no_recovery: true });
		};

		telemetry_timer = timer_once(first, tick);
	};

	self._log_telemetry = function() {
		log('debug', sprintf('telemetry: %s', modem_common.format_telemetry(self)));
		emit('telemetry', { cells: self.cells, signal: self.signal, reg: self.reg });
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
