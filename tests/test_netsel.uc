// wwand tests — protocol-neutral NAS settings + network selection (Phase D).
//
// Drives a real QMI modem through the daemon over the mock hub (no ubusd) and
// exercises the with_nas() routing behind modem_get_settings / modem_set_settings
// and the new modem_scan / modem_set_network_selection methods. The whole path
// runs over the real qmux/tlv codec, so a wrong TLV id or a broken with_nas
// accessor shows up here.

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as uloop from 'uloop';
import * as mockhub from './lib/mockhub.uc';
import * as fakefx from './lib/fakefx.uc';
import * as config from 'wwand/config.uc';
import * as daemon_mod from 'wwand/daemon.uc';
import * as netsel_ops from 'wwand/netsel_ops.uc';
import * as modem_common from 'wwand/modem_common.uc';
import * as config_check from 'wwand/config_check.uc';
import * as carrier_cfg from 'wwand/carrier_config.uc';
import * as nasmod from 'wwand/codec/schema/nas.uc';

uloop.init();

const TIMING = {
	sync_retry: 1, settle: 1, sim_settle: 1, card_poll: 1,
	reg_timeout: 500, backoff_min: 40, backoff_max: 60,
};

function handlers()
{
	return {
		GET_VERSION_INFO: { services: [
			{ service: 1, major: 1, minor: 60 },
			{ service: 2, major: 1, minor: 14 },
			{ service: 3, major: 1, minor: 25 },
		] },
		GET_MODEL: { model: 'RG502Q-EA' },
		GET_REVISION: { revision: 'R11' },
		GET_IDS: { imei: '860000000000001' },
		SET_OPERATING_MODE: {},
		GET_OPERATING_MODE: { mode: 0 },   // online (FCC verify pass-through)
		GET_PIN_STATUS: { pin1: { status: 3, verify_retries: 3, unblock_retries: 10 } },
		GET_MANUFACTURER: { manufacturer: 'Quectel' },
		GET_CAPABILITIES: { capabilities: { max_tx_rate: 262144, max_rx_rate: 4194304,
			data_service_cap: 1, sim_cap: 2, radio_ifs: [ 8 ] } },
		GET_MSISDN: { msisdn: '4915112345678' },
		GET_IMSI: { imsi: '262011234567890' },
		GET_ICCID: { iccid: '89490200001022832490' },
		REGISTER_INDICATIONS: {},
		SET_EVENT_REPORT: {},
		REFRESH_REGISTER_ALL: {},
		GET_SIGNAL_INFO: {},
		GET_CELL_LOCATION_INFO: {},
		GET_SERVING_SYSTEM: {
			serving_system: { registration: 1, cs_attach: 1, ps_attach: 1,
			                  selected_network: 1, radio_ifs: [ 8 ] },
			current_plmn: { mcc: 262, mnc: 1, description: 'Testnet' },
		},
		// network_selection present (0 = automatic) so selection_mode is derived
		// DMS Get Band Capabilities (dms.uc): LTE 3/8/20 and n78, as a list
		GET_BAND_CAPABILITIES: { lte_band_capability: 0x80084,
			ext_lte_band_capability: [ 20, 3, 8 ], nr5g_band_capability: [ 78 ] },
		GET_SYSTEM_SELECTION_PREFERENCE: {
			mode_preference: 0x18, roaming_preference: 0xFF,
			lte_band_preference: 524420, usage_preference: 1,
			network_selection: 0, acquisition_order: [ 8, 5 ],
		},
		SET_SYSTEM_SELECTION_PREFERENCE: {},
		// the modem init asks WDS for the attach profile (qmi_backend
		// attach_index): without an answer mockhub dies, or the modem never
		// reaches READY and run() below is never reached at all
		GET_PROFILE_LIST: { profiles: [] },
		// visible operators: home (current serving), a plain available one, and a
		// forbidden one — covers the three status buckets. The status bytes also
		// pin HOME (0x04) and PREFERRED (0x40) apart: they are different bits in
		// QmiNasNetworkStatus, and reading home AS preferred is the bug this
		// fixture was written around until 2026-09-12 — 0x0C was labelled
		// "preferred" here and the code agreed with the label, so both were wrong
		// together and the suite stayed green.
		NETWORK_SCAN: {
			network_information: [
				{ mcc: 262, mnc: 1, network_status: 0x01, description: 'Testnet' },
				{ mcc: 262, mnc: 2, network_status: 0x4C, description: 'Other' },   // home(0x04)+roaming(0x08)+preferred(0x40)
				{ mcc: 262, mnc: 3, network_status: 0x10, description: 'Nope' },
				{ mcc: 262, mnc: 4, network_status: 0x04, description: 'HomeOnly' }, // home, NOT preferred
			],
			// the separate RAT list: Testnet is on both LTE and UMTS (two entries
			// for one PLMN), Other on 5G, Nope has none reported
			radio_access_technology: [
				{ mcc: 262, mnc: 1, radio_interface: 8 },   // LTE
				{ mcc: 262, mnc: 1, radio_interface: 5 },   // UMTS
				{ mcc: 262, mnc: 2, radio_interface: 12 },  // NR5G
			],
		},
	};
}

let mock = mockhub.create({ handlers: handlers() });

let daemon = daemon_mod.create({
	timing: TIMING,
	deps: {
		transport_open: mock.transport_open,
		log: (level, msg) => null,
		datapath_fx: fakefx.create(),
		resolve_modem_device: (cfg) => cfg.device,
		resolve_netdev: (cfg, device) => 'wwan0',
	},
});

daemon.apply_config(config.parse({
	network: { m0: { '.type': 'wwand_modem', device: '/dev/mock0' } },
}));

// hold_max is re-read live on reload (not only at daemon start). main.reload
// derives it from globals.hold_max and calls set_hold_max_ms — kept separate
// from apply_config so it applies even when the modem/context signature is
// unchanged, and so a create-time timing override is never clobbered by the
// config default. status() exposes the effective value.
eq(daemon.status().globals.hold_max_ms, 90000, 'hold_max: default 90s at start');

daemon.set_hold_max_ms((config.parse({
	network: { g: { '.type': 'wwand_globals', hold_max: 30 } },
}).globals.hold_max ?? 90) * 1000);
eq(daemon.status().globals.hold_max_ms, 30000, 'hold_max: live-updated from a reloaded globals.hold_max');

daemon.set_hold_max_ms((config.parse({
	network: { g: { '.type': 'wwand_globals', hold_max: 45 } },
}).globals.hold_max ?? 90) * 1000);
eq(daemon.status().globals.hold_max_ms, 45000, 'hold_max: updates again on a later reload');

// a non-positive / invalid value is ignored (config.parse warns + keeps prior)
daemon.set_hold_max_ms(0);
eq(daemon.status().globals.hold_max_ms, 45000, 'hold_max: non-positive value ignored');

let guard = uloop.timer(5000, () => { ok(false, 'test_netsel timed out'); uloop.end(); });

// forward-declared: wait_ready (a let arrow) references run (also a let arrow) —
// ucode captures only already-declared vars, so declare both up front
let run, wait_ready, ticks = 0;

run = () => {
	let modem = daemon.modems.m0.modem;

	// with_nas hands out the modem's live NAS client (the QMI backend accessor)
	let seen = false;
	modem.with_nas((nas) => { seen = true; eq(nas, modem.nas, 'with_nas yields the live NAS client'); });
	ok(seen, 'with_nas invoked its callback');

	// (1) get_settings routes through with_nas and augments with selection mode
	// + registered PLMN
	daemon.modem_get_settings('m0', (err, s) => {
		eq(err, null, 'get_settings: no error');
		eq(s.mode_preference, 0x18, 'get_settings: mode pref via with_nas');
		eq(s.lte_bands, [ 3, 8, 20 ], 'get_settings: band list decoded');
		eq(s.selection_mode, 'auto', 'get_settings: selection mode derived');
		eq(s.rat_order, [ 'lte', 'umts' ], 'get_settings: acquisition order by name, over the wire');
		eq(s.band_caps, { lte: [ 3, 8, 20 ], nr5g: [ 78 ] },
			'get_settings: the supported bands (DMS band capabilities), sorted');
		eq(s.registered_plmn, { mcc: 262, mnc: 1, name: 'Testnet' },
			'get_settings: registered plmn (protocol-neutral)');

		// (2) scan returns the parsed operator list with status buckets
		daemon.modem_scan('m0', (serr, sc) => {
			eq(serr, null, 'scan: no error');
			// `mnc_digits` comes from the scan's own TLV 0x12 where the modem
			// sends one, else from the number; the mock sends none here, so
			// every 2-digit MNC reads as 2. 310/030 gets its own case below.
			eq(sc.operators, [
				{ mcc: 262, mnc: 1, mnc_digits: 2, plmn: '262/01', name: 'Testnet', status: 'current',
				  roaming: false, home: false, preferred: false, rats: [ 'LTE', 'UMTS' ] },
				{ mcc: 262, mnc: 2, mnc_digits: 2, plmn: '262/02', name: 'Other', status: 'available',
				  roaming: true, home: true, preferred: true, rats: [ 'NR5G' ] },
				{ mcc: 262, mnc: 3, mnc_digits: 2, plmn: '262/03', name: 'Nope', status: 'forbidden',
				  roaming: false, home: false, preferred: false, rats: [] },
				{ mcc: 262, mnc: 4, mnc_digits: 2, plmn: '262/04', name: 'HomeOnly', status: 'available',
				  roaming: false, home: true, preferred: false, rats: [] },
			], 'scan: operators + per-PLMN RAT list from NAS network scan (0x11 TLV)');

			// (3) manual selection issues the right NAS request
			daemon.modem_set_network_selection('m0', 'manual', 262, 3, (merr, mres) => {
				eq(merr, null, 'set_network_selection manual: no error');
				eq(mres, { mode: 'manual', mcc: 262, mnc: 3 }, 'set_network_selection manual: result');

				let sel = mock.calls_for('SET_SYSTEM_SELECTION_PREFERENCE');
				let last = sel[length(sel) - 1].args;
				eq(last.network_selection, { mode: 1, mcc: 262, mnc: 3 },
					'set_network_selection manual: NAS network_selection TLV');
				eq(last.change_duration, 1, 'set_network_selection manual: permanent');
				// (4) auto selection while the modem already runs auto (the mock's
				// GET_SYSTEM_SELECTION_PREFERENCE says network_selection 0): the
				// idempotency guard must SKIP the set — no radio disturbance —
				// and flag the result `unchanged`
				daemon.modem_set_network_selection('m0', 'auto', 0, 0, (aerr, ares) => {
					eq(aerr, null, 'set_network_selection auto: no error');
					eq(ares, { mode: 'auto', unchanged: true },
						'set_network_selection auto: unchanged (idempotency guard)');

					let sel2 = mock.calls_for('SET_SYSTEM_SELECTION_PREFERENCE');
					eq(sel2[length(sel2) - 1].args.network_selection.mode, 1,
						'set_network_selection auto: SET skipped, last request still the manual one');

					// (5) invalid mode is rejected before touching the modem
					daemon.modem_set_network_selection('m0', 'bogus', 0, 0, (ierr) => {
						eq(ierr.error, 'invalid_mode', 'set_network_selection: bad mode rejected');

						// (6) set_settings still routes through with_nas and reaches
						// the modem (band list -> mask, permanent duration)
						daemon.modem_set_settings('m0',
							{ usage_preference: 2, lte_bands: [ 1, 3, 8 ] }, (werr, wres) => {
							eq(werr, null, 'set_settings: no error');

							let sset = mock.calls_for('SET_SYSTEM_SELECTION_PREFERENCE');
							let wl = sset[length(sset) - 1].args;
							eq(wl.usage_preference, 2, 'set_settings: value reached modem via with_nas');
							eq(wl.lte_band_preference, 133, 'set_settings: band list -> mask');
							eq(wl.change_duration, 1, 'set_settings: permanent duration');

							// (6b) a value the modem already has (mock GET says
							// mode_preference 0x18) is dropped by the idempotency
							// guard -> nothing left to set, result `unchanged`
							daemon.modem_set_settings('m0',
								{ mode_preference: 0x18 }, (uerr, ures) => {
								eq(uerr, null, 'set_settings unchanged: no error');
								eq(ures, { applied: [], unchanged: true },
									'set_settings unchanged: guard skipped the set');

								let sset2 = mock.calls_for('SET_SYSTEM_SELECTION_PREFERENCE');
								eq(length(sset2), length(sset),
									'set_settings unchanged: no new SET reached the modem');
								eq(wl.ext_lte_band, null,
									'set_settings: legacy-only modem gets no extended LTE band TLV');

							// (6c) firmware shaping: a modem that reports an extended
							// LTE band mask must get ONLY the extended TLV (0x24) —
							// a Quectel RG502Q rejects the legacy (0x15) + extended
							// pair with INVALID_ARGUMENT (48).
							mock.handlers.GET_SYSTEM_SELECTION_PREFERENCE = {
								mode_preference: 0x18, roaming_preference: 0xFF,
								lte_band_preference: 524420, usage_preference: 1,
								network_selection: 0,
								ext_lte_band: { mask_low: 524420, mask_mid_low: 0,
								                mask_mid_high: 0, mask_high: 0 },
							};

							daemon.modem_set_settings('m0', { lte_bands: [ 1, 3, 8 ] }, (eerr, eres) => {
								eq(eerr, null, 'set_settings ext: no error');
								eq(eres.applied, [ 'ext_lte_band' ],
									'set_settings ext: only the extended TLV reported applied');

								let esets = mock.calls_for('SET_SYSTEM_SELECTION_PREFERENCE');
								let el = esets[length(esets) - 1].args;
								eq(el.ext_lte_band, { mask_low: 133, mask_mid_low: 0,
								                      mask_mid_high: 0, mask_high: 0 },
									'set_settings ext: band list -> extended mask');
								eq(el.lte_band_preference, null,
									'set_settings ext: legacy LTE band TLV NOT sent alongside');

								// (6d) an NR5G band TLV needs a mode preference in the
								// same request (RG502Q answers MISSING_ARGUMENT (17)
								// without one). The idempotency guard strips the
								// unchanged mode_preference, so the current value is
								// re-added — without counting as "applied".
								daemon.modem_set_settings('m0', { nr5g_sa_bands: [ 1, 3 ] }, (nerr, nres) => {
									eq(nerr, null, 'set_settings nr: no error');
									eq(nres.applied, [ 'nr5g_sa_band' ],
										'set_settings nr: only the band counts as applied');

									let nsets = mock.calls_for('SET_SYSTEM_SELECTION_PREFERENCE');
									let nl = nsets[length(nsets) - 1].args;
									eq(nl.nr5g_sa_band.m0, 5, 'set_settings nr: band list -> mask');
									eq(nl.mode_preference, 0x18,
										'set_settings nr: current mode preference carried alongside the NR band TLV');

									// (6e) the OTHER firmware flavour: a modem that
									// reports an extended mask but refuses it in SET.
									// Which of the two TLVs a firmware takes cannot be
									// probed up front, so one retry with the other one
									// rescues it instead of surfacing a bare "qmi".
									mock.handlers.SET_SYSTEM_SELECTION_PREFERENCE = (a) =>
										(a.ext_lte_band != null) ? { __error: 48 } : {};

									daemon.modem_set_settings('m0', { lte_bands: [ 1, 3 ] }, (rerr, rres) => {
										eq(rerr, null, 'set_settings retry: rejection did not reach the caller');
										eq(rres.applied, [ 'lte_band_preference' ],
											'set_settings retry: fell back to the legacy TLV');

										let rsets = mock.calls_for('SET_SYSTEM_SELECTION_PREFERENCE');
										ok(rsets[length(rsets) - 2].args.ext_lte_band != null,
											'set_settings retry: first attempt carried the extended TLV');

										let rl = rsets[length(rsets) - 1].args;
										eq(rl.lte_band_preference, 5, 'set_settings retry: retry carried the legacy mask');
										eq(rl.ext_lte_band, null, 'set_settings retry: retry dropped the extended TLV');

										// a second failure is NOT retried again — it is the
										// caller's error
										mock.handlers.SET_SYSTEM_SELECTION_PREFERENCE = { __error: 48 };

										daemon.modem_set_settings('m0', { lte_bands: [ 1, 5 ] }, (ferr) => {
											eq(ferr.error, 'qmi', 'set_settings retry: exhausted retry surfaces the error');
											eq(ferr.detail.code, 48, 'set_settings retry: original qmi code preserved');

											mock.handlers.SET_SYSTEM_SELECTION_PREFERENCE = {};

							// (7) no_such_modem guard preserved
							daemon.modem_scan('nope', (gerr) => {
								eq(gerr.error, 'no_such_modem', 'scan: unknown modem guarded');

								// (8) async job: start returns immediately,
								// status polling delivers the result
								daemon.modem_scan_start('m0', (xerr, xres) => {
									eq(xerr, null, 'scan_start: no error');
									eq(xres.running, true, 'scan_start: job running');

									let tries = 0;
									let poll;
									poll = () => uloop.timer(20, () => {
										daemon.modem_scan_status('m0', (perr, st) => {
											eq(perr, null, 'scan_status: no error');

											if (st.running && tries++ < 100)
												return poll();

											eq(st.running, false, 'scan_status: job finished');
											eq(st.operators, [
												{ mcc: 262, mnc: 1, mnc_digits: 2, plmn: '262/01', name: 'Testnet', status: 'current',
												  roaming: false, home: false, preferred: false, rats: [ 'LTE', 'UMTS' ] },
												{ mcc: 262, mnc: 2, mnc_digits: 2, plmn: '262/02', name: 'Other', status: 'available',
												  roaming: true, home: true, preferred: true, rats: [ 'NR5G' ] },
												{ mcc: 262, mnc: 3, mnc_digits: 2, plmn: '262/03', name: 'Nope', status: 'forbidden',
												  roaming: false, home: false, preferred: false, rats: [] },
												{ mcc: 262, mnc: 4, mnc_digits: 2, plmn: '262/04', name: 'HomeOnly', status: 'available',
												  roaming: false, home: true, preferred: false, rats: [] },
											], 'scan_status: operators delivered async');

											guard.cancel();
											// (9) reattach: QMI-native path issues the DMS
											// opmode bounce (low_power = 1), the network
											// re-registration trigger
											daemon.modem_reattach('m0', () => {});
											let opc = mock.calls_for('SET_OPERATING_MODE');
											ok(length(opc) && opc[length(opc) - 1].args.mode == 1,
												'reattach: QMI opmode low_power (bounce) issued');

											// A 3-DIGIT MNC IS NOT KNOWABLE FROM THE NUMBER. 310/030 and 310/30 are
											// different operators and both arrive as the integer 30, so without TLV
											// 0x1A the modem writes whichever its own default assumes — and reads it
											// back the same way, so nothing downstream can tell either. libqmi 1.38,
											// Set System Selection Preference input 0x1A, format guint8. Last in the
											// chain because every step above reads "the last SET". Found by a full
											// review, 2026-09-19.
											daemon.modem_set_network_selection('m0', 'manual', 310, 30, (perr) => {
												eq(perr, null, 'pcs: 310/030 selection accepted');

												let s3 = mock.calls_for('SET_SYSTEM_SELECTION_PREFERENCE');
												let l3 = s3[length(s3) - 1].args;

												eq(l3.network_selection, { mode: 1, mcc: 310, mnc: 30 },
													'pcs: the PLMN TLV is unchanged...');
												eq(l3.mnc_pcs_digit, 1,
													'pcs: ...and TLV 0x1A says the MNC carries its third digit');

												// AND A SCAN LISTS THE WIDTH IT SAW. 310/030 and 310/30 arrive
			// identically in the scan's TLV 0x10, so TLV 0x12 is the only
			// thing that tells them apart — without it a UI choosing an
			// entry from the list could not round-trip the one with the
			// leading zero. Found by a full review, 2026-09-19.
			mock.handlers.NETWORK_SCAN = {
				network_information: [
					{ mcc: 310, mnc: 30, network_status: 0x01, description: 'Leading' },
					{ mcc: 310, mnc: 260, network_status: 0x01, description: 'Plain' },
				],
				radio_access_technology: [],
				mnc_pcs_digit: [
					{ mcc: 310, mnc: 30, includes_pcs_digit: 1 },
					{ mcc: 310, mnc: 260, includes_pcs_digit: 1 },
				],
				scan_result: 0,
			};

			daemon.modem_scan('m0', (zerr, zsc) => {
				eq(zerr, null, 'pcs scan: no error');
				eq(zsc.operators[0].mnc_digits, 3,
					'pcs scan: TLV 0x12 marks 310/030 as a 3-digit MNC');
				eq(zsc.operators[0].plmn, '310/030',
					'pcs scan: ...and it renders with its leading zero');
				eq(zsc.operators[1].plmn, '310/260',
					'pcs scan: a plain 3-digit MNC is unaffected');

				// one entry per PLMN: TLV 0x10 lists a network once per RAT
				mock.handlers.NETWORK_SCAN = {
					network_information: [
						{ mcc: 222, mnc: 88, network_status: 0x02, description: 'I WIND' },
						{ mcc: 222, mnc: 1, network_status: 0x01, description: 'TIM' },
						{ mcc: 222, mnc: 88, network_status: 0x02, description: 'I WIND' },
						{ mcc: 222, mnc: 1, network_status: 0x02, description: 'TIM' },
					],
					radio_access_technology: [
						{ mcc: 222, mnc: 88, radio_interface: 5 },
						{ mcc: 222, mnc: 1, radio_interface: 8 },
						{ mcc: 222, mnc: 88, radio_interface: 8 },
						{ mcc: 222, mnc: 1, radio_interface: 4 },
					],
					scan_result: 0,
				};

				daemon.modem_scan('m0', (derr, dsc) => {
					eq(derr, null, 'dedup scan: no error');
					eq(map(dsc.operators, (o) => o.plmn), [ '222/88', '222/01' ],
						'dedup scan: one entry per PLMN, in first-seen order');
					eq(dsc.operators[0].rats, [ 'UMTS', 'LTE' ],
						'dedup scan: the RATs of all its entries');
					eq(dsc.operators[1].status, 'current',
						'dedup scan: current on one RAT is current');
				});
			});

			// a 2-digit MNC says so too, rather than leaving the modem to guess
												daemon.modem_set_network_selection('m0', 'manual', 262, 3, (qerr) => {
													eq(qerr, null, 'pcs: 262/03 selection accepted');

													let s4 = mock.calls_for('SET_SYSTEM_SELECTION_PREFERENCE');
													eq(s4[length(s4) - 1].args.mnc_pcs_digit, 0,
														'pcs: a 2-digit MNC sets the flag to 0');

													// and an MNC of 100 or more settles its own width
													daemon.modem_set_network_selection('m0', 'manual', 302, 220, (rerr) => {
														eq(rerr, null, 'pcs: 302/220 selection accepted');

														let s5 = mock.calls_for('SET_SYSTEM_SELECTION_PREFERENCE');
														eq(s5[length(s5) - 1].args.mnc_pcs_digit, 1,
															'pcs: an MNC >= 100 needs no telling');

														// THE WIDTH IS PART OF THE IDEMPOTENCY COMPARISON. Matching
														// numerically made a serving 310/30 equal to a requested
														// 310/030, so the guard skipped the very write that would have
														// corrected it and reported `unchanged` — the fix above could
														// never fire on the box that needed it. The serving cell carries
														// no width of its own, so a 3-digit request is never treated as
														// already applied. Raised by Codex review, 2026-09-19.
														daemon.modems.m0.modem.cells = { serving: { lte: { mcc: 310, mnc: 30 } } };
														mock.handlers.GET_SYSTEM_SELECTION_PREFERENCE = {
															mode_preference: 0x18, roaming_preference: 0xFF,
															lte_band_preference: 133, usage_preference: 1,
															network_selection: 1,
														};

														daemon.modem_set_network_selection('m0', 'manual', 310, 30, (gerr, gres) => {
															eq(gerr, null, 'guard: 310/30 against a serving 310/30');
															eq(gres.unchanged, true,
																'guard: the same 2-digit PLMN is still skipped');

															daemon.modem_set_network_selection('m0', 'manual', 310, 30,
																(herr, hres) => {
																	eq(herr, null, 'guard: 310/030 against a serving 310/30');
																	eq(hres.unchanged, null,
																		'guard: a 3-digit request is NOT the serving 2-digit PLMN');

																	uloop.end();
																}, 3);
														});
													});
												});
											}, 3);
										});
									});
									poll();
								});
							});
										});   // (6e-b) retry exhausted
									});       // (6e) one-shot retry to the other TLV
								});   // (6d) NR band + mode preference
								});   // (6c) extended LTE band TLV only
								});   // (6b) idempotency guard
						});
					});
				});
			});
		});
	});
};

// poll until the modem reaches READY, then run the checks
wait_ready = () => {
	if (daemon.modems.m0?.modem?.state == 'READY')
		return run();

	// said, not left to the guard: a modem that never got READY skipped every
	// check in run() while the suite still reported green
	if (++ticks > 300) {
		ok(false, 'test_netsel: the mock modem never reached READY');
		guard.cancel();
		return uloop.end();
	}

	uloop.timer(5, wait_ready);
};

// a fake modem with the real modem_common.with_sessions_released on it;
// `on_event` sees what the daemon would
let with_release = (m, on_event) => {
	m.config = m.config ?? {};
	m.contexts = m.contexts ?? [];
	modem_common.scaffolding(m, { deps: { on_event: (mm, ev, d) => on_event?.(ev, d) },
	                              log: () => null, rec: null });
	return m;
};

// --- AT-path reattach bounces connected contexts (T700 field finding) -------
// A standalone netsel_ops install with a fake AT engine + fake contexts:
// COPS deregister -> automatic, then every CONNECTED context is bounced
// (down+up); IDLE contexts are left alone.
{
	let sent = [];
	let events = [];
	let at = { send: (cmd, cb) => { push(sent, cmd); push(events, cmd);
		cb(null, { lines: (cmd == 'AT+CEREG?') ? [ '+CEREG: 0,1' ] : [] }); } };
	let mkctx = (state) => {
		let c = { state: state };

		c.down = (cb) => { push(events, c.state + ':down'); c.state = 'IDLE'; cb(); };
		c.up = (cb) => { push(events, c.state + ':up'); c.state = 'CONNECTED'; cb(); };
		return c;
	};
	let entry = { modem: with_release({ at: at, contexts: [ mkctx('CONNECTED'), mkctx('IDLE') ], reattach: null }) };
	let fake = {};

	netsel_ops.install(fake, {
		log: () => null,
		check_modem: (ref, cb) => (ref == 'm1') ? entry : (cb({ error: 'no_such_modem' }), null),
		reg_plmn: () => null,
	});

	fake.modem_reattach('m1', (err, res) => {
		eq(err, null, 'at-reattach: no error');
		ok(sent[0] == 'AT+COPS=2' && sent[1] == 'AT+COPS=0',
			'at-reattach: COPS deregister -> automatic');
		eq(events, [ 'CONNECTED:down', 'AT+COPS=2', 'AT+COPS=0', 'AT+CEREG?', 'IDLE:up' ],
			'at-reattach: stopped BEFORE the deregister, re-dialled only once registered again');
		eq(res.contexts_bounced, 1, 'at-reattach: bounce count');
		eq(length(res.contexts_failed ?? []), 0, 'at-reattach: no failed contexts');
		eq(entry.modem._reattaching, false, 'at-reattach: reattaching flag cleared');

		// error path: a failing up() is reported, not swallowed (the daemon's
		// error machinery must not be the only place that notices)
		let sent2 = [];
		let at2 = { send: (cmd, cb) => { push(sent2, cmd);
			cb(null, { lines: (cmd == 'AT+CEREG?') ? [ '+CEREG: 2,5' ] : [] }); } };
		let mkctx2 = (state) => {
			let c = { state: state, name: 'sim' };

			c.down = (cb) => { c.state = 'IDLE'; cb(); };
			c.up = (cb) => { c.state = 'CONNECTED'; cb({ error: 'at' }); };
			return c;
		};
		let entry2 = { modem: with_release({ at: at2, contexts: [ mkctx2('CONNECTED') ], reattach: null }) };
		let fake2 = {};

		netsel_ops.install(fake2, {
			log: () => null,
			check_modem: (ref, cb) => (ref == 'm1') ? entry2 : (cb({ error: 'no_such_modem' }), null),
			reg_plmn: () => null,
		});

		fake2.modem_reattach('m1', (e2, r2) => {
			eq(e2, null, 'at-reattach err path: op still ok');
			eq(length(r2.contexts_failed ?? []), 1, 'at-reattach: failed context reported');
			eq(r2.contexts_failed?.[0]?.step, 'up', 'at-reattach: failed step is up');
			eq(entry2.modem._reattaching, false, 'at-reattach: flag cleared on failure too');
		});
	});
}

// --- leaving manual selection re-registers once (ddimension/wwand#4) -------
// AT+COPS=0 alone left an NCM modem on the PLMN picked by hand. Manual ->
// automatic therefore runs as a reattach (COPS=2 -> COPS=0, sessions stopped
// first, all under _reattaching); automatic -> automatic stays a no-op, a
// manual write never re-registers, and a running reattach answers busy.
{
	let run = (cops_mode, mode, cb, opt) => {
		let sent = [];
		let events = [];
		let at = { send: (cmd, scb) => { push(sent, cmd); push(events, cmd);
			if (opt?.fail == cmd)
				return scb({ error: 'cme', code: 30 });
			let lines = (cmd == 'AT+COPS?') ? [ sprintf('+COPS: %d,2,"22288",7', cops_mode) ]
			          : (cmd == 'AT+CEREG?') ? [ '+CEREG: 0,1' ] : [];
			scb(null, { lines: lines }); } };
		let c = { state: 'CONNECTED' };

		c.down = (dcb) => { push(events, 'down'); c.state = 'IDLE'; dcb(); };
		c.up = (ucb) => { push(events, 'up'); c.state = 'CONNECTED'; ucb(); };

		let entry = { modem: with_release({ at: at, contexts: [ c ], reattach: null,
		                                   with_nas: (f) => f(null),
		                                   info: { model: opt?.model } }) };
		let fake = {};

		if (opt?.busy)
			entry.modem._reattaching = true;

		netsel_ops.install(fake, {
			log: () => null,
			check_modem: (ref, ecb) => (ref == 'm1') ? entry : (ecb({ error: 'no_such_modem' }), null),
			reg_plmn: () => null,
		});
		fake.modem_set_network_selection('m1', mode, 222, 1,
			(err, res) => cb(err, res, sent, events, entry.modem));
	};

	run(1, 'auto', (err, res, sent, events, m) => {
		eq(err, null, 'leave-manual: no error');
		eq(events, [ 'AT+COPS=3,2', 'AT+COPS?', 'down', 'AT+COPS=2', 'AT+COPS=0', 'AT+CEREG?', 'up' ],
			'leave-manual: no COPS=0 before the sessions stop, then one deregister -> automatic');
		eq(res.reattach, { ok: true, contexts_failed: 0 }, 'leave-manual: reattach reported');
		eq(m._reattaching, false, 'leave-manual: reattaching flag cleared');
	});
	run(4, 'auto', (err, res, sent) => {
		eq(err, null, 'leave-manual mode 4: no error');
		eq(res.reattach?.ok, true, 'leave-manual: COPS mode 4 (manual/automatic) counts as manual');
		ok(index(sent, 'AT+COPS=2') >= 0, 'leave-manual mode 4: deregister sent');
	});
	run(1, 'auto', (err, res) => {
		eq(err?.error, 'at', 'leave-manual: a failed COPS=0 is the error of the call (selection not written)');
		eq(res, null, 'leave-manual: no result on that error');
	}, { fail: 'AT+COPS=0' });
	run(1, 'auto', (err, res, sent) => {
		eq(err, { error: 'busy' }, 'leave-manual: a running reattach answers busy');
		eq(sent, [], 'leave-manual busy: nothing sent');
	}, { busy: true });
	run(1, 'auto', (err, res, sent) => {
		eq(err, null, 'leave-manual deferred: no error');
		eq(sent, [ 'AT+COPS=3,2', 'AT+COPS?', 'AT+COPS=0' ],
			'leave-manual deferred (MeiG): COPS=0 written, no reattach — the modem reset applies it');
		eq(res, { mode: 'auto', deferred: true, apply: 'modem_reset' }, 'leave-manual deferred: result');
	}, { model: 'SLM770A' });
	run(0, 'auto', (err, res, sent) => {
		eq(res, { mode: 'auto', unchanged: true }, 'leave-manual: auto -> auto untouched');
		eq(index(sent, 'AT+COPS=2'), -1, 'leave-manual: auto -> auto no reattach');
	});
	run(0, 'manual', (err, res, sent) => {
		eq(err, null, 'leave-manual: manual write ok');
		eq(res.reattach, null, 'leave-manual: a manual write never re-registers');
		eq(index(sent, 'AT+COPS=2'), -1, 'leave-manual: manual write sends no deregister');
	});
}

// --- backend reattach: PDNs stopped first, radio cycled, daemon reconnects --
// The QMI/MBIM reattach takes the radio off. A live session under it is cut
// by the detach instead of ended by its own stop, so the sessions go first;
// the daemon's reconnect is held off for the whole cycle and gets the stopped
// contexts back at the end (a direct up() would dial before re-registration).
{
	let events = [];
	let mkctx = (state, name) => {
		let c = { state: state, name: name };

		c.down = (cb, reason) => { push(events, name + ':down:' + reason); c.state = 'IDLE'; cb(); };
		c.up = (cb) => { push(events, name + ':up'); cb(); };
		return c;
	};
	let live = mkctx('CONNECTED', 'a'), idle = mkctx('IDLE', 'b');
	let m = with_release({ contexts: [ live, idle ] }, (ev, d) => push(events, ev + ':' + length(d.contexts)));
	m.reattach = (cb) => {
		push(events, sprintf('radio_cycle:flag=%J', m._reattaching));
		cb(null, { ok: true, action: 'reattach', via: 'qmi' });
	};
	let entry = { modem: m };
	let fake = {
	};

	netsel_ops.install(fake, {
		log: () => null,
		check_modem: (ref, cb) => (ref == 'm1') ? entry : (cb({ error: 'no_such_modem' }), null),
		reg_plmn: () => null,
	});

	fake.modem_reattach('m1', (err, res) => {
		eq(err, null, 'backend-reattach: no error');
		eq(events, [ 'a:down:reattach', 'radio_cycle:flag=true', 'sessions_released:1' ],
			'backend-reattach: stop the PDN, cycle the radio with the daemon held off, then hand it back');
		eq(res.contexts_released, 1, 'backend-reattach: released count');
		eq(res.via, 'qmi', 'backend-reattach: backend result passed through');
		eq(m._reattaching, false, 'backend-reattach: flag cleared');
	});

	// a second request while one runs is answered busy, not stacked
	m._reattaching = true;
	fake.modem_reattach('m1', (err, res) =>
		eq(res?.busy, true, 'backend-reattach: busy while one runs'));
	m._reattaching = false;
}

// --- QMI: leaving manual writes the preference inside the reattach ---------
// The SET between the stopped sessions and the radio cycle, with the daemon
// held off; a refused SET is the call's error and no radio cycle follows.
{
	let mk = (set_err) => {
		let events = [];
		let c = { state: 'CONNECTED', name: 'a' };

		c.down = (cb) => { push(events, 'down'); c.state = 'IDLE'; cb(); };
		c.up = (cb) => cb();

		let m = with_release({ contexts: [ c ] }, (ev) => push(events, ev));
		let nas = { request: (msg, args, cb) => {
			push(events, sprintf('%s:flag=%J', msg, m._reattaching));
			if (msg == 'GET_SYSTEM_SELECTION_PREFERENCE')
				return cb(null, { network_selection: 1 });
			cb(set_err);
		} };

		m.with_nas = (f) => f(nas);
		m.reattach = (cb) => { push(events, 'radio_cycle'); cb(null, { ok: true, via: 'qmi' }); };

		let fake = {};

		netsel_ops.install(fake, {
			log: () => null,
			check_modem: (ref, cb) => (ref == 'm1') ? { modem: m } : (cb({ error: 'no_such_modem' }), null),
			reg_plmn: () => null,
		});
		return { fake: fake, events: events, m: m };
	};

	let t = mk(null);

	t.fake.modem_set_network_selection('m1', 'auto', 0, 0, (err, res) => {
		eq(err, null, 'qmi leave-manual: no error');
		eq(t.events, [ 'GET_SYSTEM_SELECTION_PREFERENCE:flag=null', 'down',
		               'SET_SYSTEM_SELECTION_PREFERENCE:flag=true', 'radio_cycle', 'sessions_released' ],
			'qmi leave-manual: sessions stopped, preference written under the reattach, then the radio cycle');
		eq(res, { mode: 'auto', reattach: { ok: true, contexts_failed: 0 } }, 'qmi leave-manual: result');
		eq(t.m._reattaching, false, 'qmi leave-manual: flag cleared');
	});

	let t2 = mk({ error: 'qmi_error', code: 'InvalidArgument' });

	t2.fake.modem_set_network_selection('m1', 'auto', 0, 0, (err, res) => {
		eq(err?.error, 'qmi', 'qmi leave-manual: a refused SET is the error of the call');
		eq(index(t2.events, 'radio_cycle'), -1, 'qmi leave-manual: no radio cycle after a refused SET');
		eq(t2.m._reattaching, false, 'qmi leave-manual: flag cleared on failure');
	});

	let t3 = mk(null);

	t3.m.reattach = (cb) => cb({ error: 'qmi', detail: 'opmode' });
	t3.fake.modem_set_network_selection('m1', 'auto', 0, 0, (err, res) => {
		eq(err, null, 'qmi leave-manual: radio cycle failing after the write is no call error');
		eq(res?.reattach, { ok: false, error: 'qmi' }, 'qmi leave-manual: ... it is reported in reattach');
	});
}

// --- operator detach / attach ----------------------------------------------
// detach: the PDN goes down with reason 'admin' BEFORE the PS detach, the
// modem is marked detached first (the registration loss it causes must
// already read as intended), and nothing is handed back. attach: PS attach,
// the mark cleared, a lost registration re-announced, interfaces reconnect.
{
	let events = [];
	let live = { state: 'CONNECTED', name: 'a' };
	live.down = (cb, reason) => { push(events, 'a:down:' + reason); live.state = 'IDLE'; cb(); };
	let m = with_release({ contexts: [ live ] }, (ev, d) => push(events, ev));
	m.ps_attach = (on, cb) => {
		push(events, sprintf('ps:%s:detached=%J', on ? 'attach' : 'detach', m.detached));
		cb(null, { ok: true, via: 'qmi' });
	};
	live.modem = m;
	let ctxs = { wan: { ctx: live, wanted: true } };
	let fake = {
		contexts: ctxs,
		_enter_reconnecting: (name) => push(events, 'reconnect:' + name),
		_give_up: (name, why) => { push(events, 'give_up:' + name); ctxs[name].wanted = false; },
		rearm_giveups: (mm) => push(events, 'rearm'),
	};

	netsel_ops.install(fake, {
		log: () => null,
		check_modem: (ref, cb) => (ref == 'm1') ? { modem: m } : (cb({ error: 'no_such_modem' }), null),
		reg_plmn: () => null,
	});

	fake.modem_detach('m1', (err, res) => {
		eq(err, null, 'detach: no error');
		eq(events, [ 'a:down:admin', 'ps:detach:detached=true', 'give_up:wan' ],
			'detach: session ended (admin) first, then the PS detach, then the interface goes down');
		eq([ m.detached, m._reattaching, res.contexts_released ], [ true, false, 1 ],
			'detach: modem stays detached, hold cleared, one session stopped');
	});

	events = [];
	fake.contexts.wan.wanted = false;   // as the detach's give-up left it
	fake.modem_attach('m1', (err, res) => {
		eq(err, null, 'attach: no error');
		eq(events, [ 'ps:attach:detached=false', 'rearm' ],
			'attach: PS attach, then the given-up interfaces are re-armed');
		eq([ m.detached, res.action ], [ false, 'attach' ], 'attach: mark cleared');
	});

	// ...but not while the detach cost the registration: the attach answers
	// before the modem registers again, and the `registered` re-arms instead
	events = [];
	m._reg_released = true;
	m.detached = true;
	fake.modem_attach('m1', (err) => {
		eq(events, [ 'ps:attach:detached=false' ], 'attach after a lost registration: no kick into the search');
		eq(m._wake_pending, true, 'attach after a lost registration: the return gets announced');
	});
	m._reg_released = false;
	m._wake_pending = false;

	// a failing detach leaves the modem attached and its interfaces reconnecting
	events = [];
	live.state = 'CONNECTED';
	fake.contexts.wan.wanted = true;
	m.ps_attach = (on, cb) => cb({ error: 'qmi', detail: { code: 3 } });
	fake.modem_detach('m1', (err) => {
		eq(err?.error, 'qmi', 'detach failure: reported');
		eq([ m.detached, index(events, 'reconnect:wan') >= 0 ], [ false, true ],
			'detach failure: not marked detached, the session is redialled');
	});

	// the attach clears `detached` BEFORE its answer (a registration that
	// returns first must not read as the intended loss) and holds the modem
	// busy meanwhile; a second operation is refused, not interleaved
	let held = null;
	m.ps_attach = (on, cb) => { held = cb; };
	m.detached = true;
	m._reg_released = false;
	fake.modem_attach('m1', () => null);
	eq([ m.detached, m._reattaching ], [ false, true ],
		'attach: not detached while the answer is pending, and busy');
	let busy = [];
	fake.modem_attach('m1', (e) => push(busy, e?.error));
	fake.modem_detach('m1', (e) => push(busy, e?.error));
	fake.modem_reattach('m1', (e, r) => push(busy, r?.busy ? 'busy' : e?.error));
	eq(busy, [ 'busy', 'busy', 'busy' ], 'attach: concurrent attach/detach/reattach refused');
	held({ error: 'qmi', detail: { code: 3 } });
	eq([ m.detached, m._reattaching ], [ true, false ],
		'attach failure: the modem is detached again and no longer busy');

	// NCM: no backend detach — AT+CGATT on the AT channel
	let sent = [];
	let nm = with_release({ contexts: [], at: { send: (c, cb) => { push(sent, c);
		cb(null, { lines: (c == 'AT+CEREG?') ? [ '+CEREG: 0,1' ] : [] }); } } });
	let fake2 = {};
	netsel_ops.install(fake2, {
		log: () => null,
		check_modem: (ref, cb) => { return { modem: nm }; },
		reg_plmn: () => null,
	});
	fake2.modem_detach('n', () => null);
	fake2.modem_attach('n', () => null);
	eq(sent, [ 'AT+CGATT=0', 'AT+CGATT=1', 'AT+CEREG?' ],
		'detach/attach: AT fallback is CGATT, the attach answered once registered');
}

// --- wait_registered: an ABSOLUTE deadline --------------------------------
// every poll round costs its query timeouts too; counting only the 2 s pauses
// let the "60 s" wait run for minutes. A clock and timer the test drives: each
// query "takes" 5 s, the modem never registers, the attach answers within the
// bound with registered=false.
{
	let now = 0, queries = 0;
	let nm = with_release({ contexts: [], at: { send: (c, cb) => {
		if (c != 'AT+CGATT=1') { queries++; now += 5000; }
		cb(null, { lines: [ '+CEREG: 0,2' ] });
	} } });
	let fake3 = {};
	netsel_ops.install(fake3, {
		log: () => null,
		check_modem: (ref, cb) => { return { modem: nm }; },
		reg_plmn: () => null,
		timer: (ms, fn) => { now += ms; fn(); },
		now_ms: () => now,
	});
	let got = null;
	fake3.modem_attach('n', (e, r) => { got = r; });
	ok(got != null && got.registered === false && now <= 60000 + 12000,
		sprintf('wait_registered: gives up at the deadline (%d ms, %d queries)', now, queries));
}

// --- an empty band list is "no band" to QMI, not "all bands" (#4) ----------
// The firmware takes a zero mask as written and the RAT is gone: a ZTE MF286D
// sat on UMTS/GSM with LTE enabled after every LTE band was unticked. So a set
// that would empty a mask the modem holds is refused, and one the modem does
// not hold (NR on an LTE module, which LuCI still sends empty) is dropped.
{
	let cur = { mode_preference: 0x18, usage_preference: 1, lte_band_preference: 133 };
	let gerr = null, sets = 0, last = null;
	let nas = { request: (name, args, cb) => {
		if (name == 'GET_SYSTEM_SELECTION_PREFERENCE')
			return cb(gerr, gerr ? null : cur);

		sets++;
		last = args;
		cb(null, {});
	} };
	let fake = {};

	netsel_ops.install(fake, {
		log: () => null,
		check_modem: (ref, cb) => { return { modem: { info: {}, with_nas: (f) => f(nas) } }; },
		reg_plmn: () => null,
	});

	let res = null;
	let set = (s) => { res = null; fake.modem_set_settings('m', s, (e, r) => { res = [ e, r ]; }); };

	set({ lte_bands: [] });
	eq([ res?.[0]?.error, res?.[0]?.key ], [ 'invalid_setting', 'lte_bands' ],
		'empty bands: an empty LTE list on a modem with LTE bands is refused, by name');

	set({ nr5g_sa_bands: [], nr5g_nsa_bands: [] });
	eq(res, [ null, { applied: [], unchanged: true } ],
		'empty bands: empty NR lists on a modem without NR masks change nothing');

	set({ usage_preference: 2, nr5g_sa_bands: [], nr5g_nsa_bands: [] });
	eq(res?.[1]?.applied, [ 'usage_preference' ],
		'empty bands: ...and do not stop the rest of the set');

	cur.ext_lte_band = { mask_low: 133, mask_mid_low: 0, mask_mid_high: 0, mask_high: 0 };
	cur.nr5g_sa_band = { m0: 5, m1: 0, m2: 0, m3: 0, m4: 0, m5: 0, m6: 0, m7: 0 };
	cur.mode_preference = 0x58;   // LTE + NR
	set({ nr5g_sa_bands: [] });
	eq(res?.[0]?.key, 'nr5g_sa_bands', 'empty bands: an empty SA list on a modem with SA bands is refused');
	cur.mode_preference = 0x18;

	set({ lte_bands: [ 3 ] });
	eq([ res?.[0], last?.ext_lte_band?.mask_low, last?.lte_band_preference ], [ null, 4, null ],
		'empty bands: a list with a band still goes out, as the one extended mask');

	// turning LTE off in the same set may empty its list: dropped, not zeroed,
	// so the bands are there when LTE comes back
	last = null;
	set({ mode_preference: 0x08, lte_bands: [] });
	eq([ res?.[0], last?.mode_preference, last?.ext_lte_band, last?.lte_band_preference ],
		[ null, 0x08, null, null ], 'empty bands: with LTE turned off, the empty LTE list is dropped');

	// ... and so may a RAT the modem already runs without (NR off at 0x18)
	set({ nr5g_sa_bands: [] });
	eq(res?.[0], null, 'empty bands: an SA list emptied while NR is off is no error');

	// a firmware with one combined NR mask (TLV 0x28) is guarded the same way
	cur.mode_preference = 0x58;
	cur.nr5g_band = cur.nr5g_sa_band;
	delete cur.nr5g_sa_band;
	set({ nr5g_sa_bands: [], nr5g_nsa_bands: [] });
	eq(res?.[0]?.key, 'nr5g_sa_bands', 'empty bands: the combined NR mask is not emptied either');
	cur.mode_preference = 0x18;
	delete cur.nr5g_band;

	cur.lte_band_preference = 0;
	cur.ext_lte_band = { mask_low: 0, mask_mid_low: 0, mask_mid_high: 0, mask_high: 0 };
	let before = sets;
	set({ lte_bands: [] });
	eq([ res?.[0], res?.[1]?.unchanged, sets ], [ null, true, before ],
		'empty bands: a modem already without LTE bands is not refused for the same value');

	gerr = { error: 'qmi', code: 1 };
	set({ lte_bands: [] });
	eq(res?.[0]?.key, 'lte_bands', 'empty bands: without a readback an empty list is refused');
}

// --- a refused band set does not take the RAT reset with it (#55) ----------
// One SET carries everything; a firmware that refuses the band masks (qmi code
// 3 on an SG500M2-X) used to drop mode/usage/roaming beside them, silently.
// The non-band keys go once more on their own, and the answer says so.
{
	let sets = [];
	let nas = { request: (name, args, cb) => {
		if (name == 'GET_SYSTEM_SELECTION_PREFERENCE')
			return cb(null, { mode_preference: 0x10, usage_preference: 1, roaming_preference: 1,
			                  lte_band_preference: 4 });

		push(sets, sort(filter(keys(args), (k) => k != 'change_duration')));

		// any band key: refused
		if (args.lte_band_preference != null || args.ext_lte_band != null ||
		    args.nr5g_sa_band != null || args.nr5g_nsa_band != null)
			return cb({ error: 'qmi', code: 3 });

		cb(null, {});
	} };
	let fake = {};

	netsel_ops.install(fake, {
		log: () => null,
		check_modem: (ref, cb) => { return { modem: { info: {}, with_nas: (f) => f(nas) } }; },
		reg_plmn: () => null,
	});

	let res = null;

	fake.modem_set_settings('m', { mode_preference: 0x18, usage_preference: 2,
	                               roaming_preference: 255, lte_bands: [ 1, 3 ] }, (e, r) => { res = [ e, r ]; });
	eq(res?.[0], null, 'band refusal: not an error when the rest was applied');
	eq([ res?.[1]?.partial, res?.[1]?.refused, sort(res?.[1]?.applied ?? []) ],
		[ true, [ 'lte_bands' ], [ 'mode_preference', 'roaming_preference', 'usage_preference' ] ],
		'band refusal: mode/usage/roaming applied on their own, the bands named as refused');
	eq(sets[length(sets) - 1], [ 'mode_preference', 'roaming_preference', 'usage_preference' ],
		'band refusal: the last SET carries no band key');
}

wait_ready();
uloop.run();
daemon.shutdown();

// --- the scan ladder's bottom rung: native MBIM ------------------------------
//
// MBIM has had a scan of its own all along (VISIBLE_PROVIDERS) and wwand never
// called it, so an MBIM modem whose QMI passthrough refuses a NAS scan and has
// no AT port answered `unsupported_on_backend` for an operation its own
// protocol implements.
//
// Duck-typed on purpose: the MBIM schemas ship in wwand-mbim and netsel_ops is
// in the base package, so the modem offers the method and nobody else does.
(function() {
	let asked = 0;
	let mk = (native, at) => {
		let fake = {
			modem: { create: (o) => {
				let m = { id: o.id, state: 'READY', config: o.config, protocol: 'mbim',
				          at: at ?? null, with_nas: (cb) => cb(null),
				          start: () => null, stop: () => null };

				if (native)
					m.native_scan = (cb, timeout) => { asked++; return native(cb, timeout); };

				return m;
			} },
			context: { create: (o) => ({ state: 'IDLE', down: (cb) => cb ? cb() : null }) },
		};
		let d = daemon_mod.create({ timing: { hold_max_ms: 1000, failed_min_gap: 1 },
			deps: { log: () => null, load_qmi: () => fake, load_mbim: () => fake } });

		d.apply_config(config.parse({ network: {
			m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'mbim' },
			a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
		} }));

		return d;
	};

	// no NAS, no AT, no native scan -> the honest error, as before
	mk(null).modem_scan('m0', (err, res) => {
		eq(err?.error, 'unsupported_on_backend',
			'scan ladder: nothing to ask with is still reported as such');
	});

	// ...and with the native one, the operators come back through it
	let ops = [ { mcc: 262, mnc: 1, mnc_digits: 2, description: 'Telekom.de',
	              home: true, registered: true, forbidden: false } ];

	mk((cb, timeout) => {
		ok(timeout > 0, 'scan ladder: the native scan is given the scan timeout');
		cb(null, ops);
	}).modem_scan('m0', (err, res) => {
		eq(err, null, 'scan ladder: the native MBIM scan answers');
		eq(res.operators, ops, 'scan ladder: ...and its operators are what comes back');
	});

	eq(asked, 1, 'scan ladder: the native scan was reached exactly once');

	// a native scan that FAILS is reported as a scan failure, not as
	// "unsupported" — the modem was asked and said no
	mk((cb) => cb({ error: 'mbim', status: 9 }, null)).modem_scan('m0', (err) => {
		eq(err?.error, 'mbim', 'scan ladder: a refused native scan reports the refusal');
	});

	// MBIM Busy is the modem saying it does not scan while connected (an
	// FM350-GL, at once): named, so the UI can say it in words
	mk((cb) => cb({ error: 'mbim', status: 1 }, null)).modem_scan('m0', (err) => {
		eq(err?.error, 'scan_busy', 'scan ladder: MBIM Busy is scan_busy');
	});
	mk((cb) => cb({ error: 'timeout' }, null)).modem_scan('m0', (err) => {
		eq(err?.error, 'scan_timeout', 'scan ladder: a native scan out of time is scan_timeout');
	});

	// AT comes first. Out of time, it has had its minutes: no second scan
	asked = 0;
	// (the daemon's own bring-up probes ride the same port: refused here)
	let at_timeout = { send: (cmd, cb, o) => {
		if (cmd != 'AT+COPS=?')
			return cb({ error: 'ERROR' }, null);

		eq(o?.timeout, 300000, 'scan ladder: AT+COPS=? gets 300 s');
		cb({ error: 'timeout' }, null);
	} };
	mk((cb) => cb(null, ops), at_timeout).modem_scan('m0', (err) => {
		eq(err?.error, 'scan_timeout', 'scan ladder: an AT scan out of time is scan_timeout');
	});
	eq(asked, 0, 'scan ladder: ...and the MBIM scan is not started after it');

	// refused at once, the modem's own MBIM scan is worth asking
	let at_refused = { send: (cmd, cb) => cb({ error: 'ERROR' }, null) };
	mk((cb) => cb(null, ops), at_refused).modem_scan('m0', (err, res) => {
		eq([ err, res?.operators, res?.at_error ], [ null, ops, { error: 'ERROR' } ],
			'scan ladder: an AT refusal falls to the MBIM scan, which answers');
	});
	eq(asked, 1, 'scan ladder: ...asked once');
})();

// --- and the same bottom rung for network SELECTION --------------------------
//
// MBIM's REGISTER_STATE set takes a provider id and an action. The WIDTH is the
// statement: a 3-digit MNC written two digits wide names a different operator,
// and a provider id carries no flag to say which was meant.
(function() {
	let asked = [];
	let mk = (native) => {
		let fake = {
			modem: { create: (o) => {
				let m = { id: o.id, state: 'READY', config: o.config, protocol: 'mbim',
				          at: null, with_nas: (cb) => cb(null), info: {},
				          start: () => null, stop: () => null };

				if (native)
					m.native_register = (plmn, cb) => { push(asked, plmn); return native(plmn, cb); };

				return m;
			} },
			context: { create: (o) => ({ state: 'IDLE', down: (cb) => cb ? cb() : null }) },
		};
		let d = daemon_mod.create({ timing: { hold_max_ms: 1000, failed_min_gap: 1 },
			deps: { log: () => null, load_qmi: () => fake, load_mbim: () => fake } });

		d.apply_config(config.parse({ network: {
			m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'mbim' },
			a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
		} }));

		return d;
	};

	let ok_native = (plmn, cb) => cb(null);

	mk(ok_native).modem_set_network_selection('m0', 'manual', 262, 3, (err, res) => {
		eq(err, null, 'netsel ladder: the native MBIM register answers');
		eq(res.mode, 'manual', 'netsel ladder: ...with the mode it was asked for');
	});
	eq(asked[0], { mcc: 262, mnc: 3, width: 2 },
		'netsel ladder: the plmn reaches the backend with its width');

	asked = [];
	mk(ok_native).modem_set_network_selection('m0', 'auto', null, null, (err, res) => {
		eq(err, null, 'netsel ladder: automatic too');
		eq(res.mode, 'auto', 'netsel ladder: ...and says so');
	});
	eq(asked[0], null, 'netsel ladder: automatic passes no plmn at all');

	// a refusal is reported as one, not as "unsupported"
	asked = [];
	mk((plmn, cb) => cb({ error: 'mbim', status: 9 }))
		.modem_set_network_selection('m0', 'auto', null, null, (err) => {
			eq(err?.error, 'mbim', 'netsel ladder: a refused register reports the refusal');
		});

	// and with no native path at all the honest error survives
	mk(null).modem_set_network_selection('m0', 'auto', null, null, (err) => {
		eq(err?.error, 'unsupported_on_backend',
			'netsel ladder: nothing to ask with is still reported as such');
	});
})();

// --- carrier configuration: no PDC is not the same as no answer -------------
//
// MBIMEx v3 has a carrier configuration of its own (MODEM_CONFIGURATION), which
// modem_mbim reads at init and keeps — reachable on a modem with no QMI PDC
// service at all, which is exactly the case this used to refuse outright.
//
// READ ONLY, and it has to say so: MBIM has a status and a name and no way to
// SELECT a configuration, so answering a `set` with the read would be worse
// than refusing it.
(function() {
	let mk = (mc, pdc) => {
		let fake = {
			modem: { create: (o) => ({ id: o.id, state: 'READY', config: o.config,
			                           protocol: 'mbim', modem_config: mc, pdc: pdc,
			                           start: () => null, stop: () => null }) },
			context: { create: (o) => ({ state: 'IDLE', down: (cb) => cb ? cb() : null }) },
		};
		let d = daemon_mod.create({ timing: { hold_max_ms: 1000, failed_min_gap: 1 },
			deps: { log: () => null, load_qmi: () => fake, load_mbim: () => fake } });

		d.apply_config(config.parse({ network: {
			m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'mbim' },
			a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
		} }));

		return d;
	};

	let mc = { status: 1, status_text: 'activated', name: 'ROW_Generic_3GPP' };

	mk(mc, null).modem_carrier_config('m0', 'get', '', (err, res) => {
		eq(err, null, 'carrier: an MBIM modem with no PDC still answers a get');
		eq(res.active, 'ROW_Generic_3GPP', 'carrier: ...with the configuration name');
		eq(res.status_text, 'activated', 'carrier: ...and its status');
		eq(res.source, 'mbim', 'carrier: the answer names where it came from');
		eq(res.read_only, true, 'carrier: ...and that it cannot be changed here');
	});

	mk(mc, null).modem_carrier_config('m0', 'list', '', (err, res) => {
		eq(err, null, 'carrier: list answers too');
		eq(length(res.configs), 1, 'carrier: MBIM knows of exactly the active one');
	});

	// a SET is genuinely unavailable, and the refusal says why rather than
	// repeating the generic "no PDC"
	mk(mc, null).modem_carrier_config('m0', 'set', 'x', (err) => {
		eq(err?.error, 'no_pdc', 'carrier: selecting still needs PDC');
		ok(index(err?.detail ?? '', 'can read it but not select') > 0,
			'carrier: ...and the refusal says why, not just that');
	});

	// and a modem with neither is refused as before
	mk(null, null).modem_carrier_config('m0', 'get', '', (err) => {
		eq(err?.error, 'no_pdc', 'carrier: no PDC and no MBIM configuration -> refused');
		ok(index(err?.detail ?? '', 'no QMI PDC service') >= 0,
			'carrier: ...with the original reason');
	});
})();

// --- carrier config on a Quectel: the choice survives the reset (#96) --------
// While the firmware's AutoSel is on, a Quectel picks its own MBN by the SIM at
// every boot, over the selected one (an RG500Q-EA was back on ROW_Commercial
// after each reboot). A manual `set` switches it off; `auto` switches it on.
(function() {
	// only the MBN commands: the daemon's own eUICC probe uses the port too
	let sent = [];
	let mk = (manufacturer, at_ok) => {
		let handlers = {};
		let pdc = {
			on: (name, fn) => { handlers[name] = fn; },
			request: (name, args, cb) => { cb(null, {}); handlers[name + '_IND']?.({ token: args.token, result: 0 }); },
		};
		let at = { send: (cmd, cb) => { if (index(cmd, 'QMBNCFG') >= 0) push(sent, cmd); cb(at_ok ? null : { error: 'ERROR' }, at_ok ? { lines: [ 'OK' ] } : null); } };
		let fake = {
			modem: { create: (o) => {
				let m = { id: o.id, state: 'READY', config: o.config, protocol: 'qmi', pdc: pdc, at: at,
				          info: { manufacturer: manufacturer, model: 'RG500Q-EA' },
				          start: () => null, stop: () => null };
				carrier_cfg.install(m);
				return m;
			} },
			context: { create: (o) => ({ state: 'IDLE', down: (cb) => cb ? cb() : null }) },
		};
		let d = daemon_mod.create({ timing: { hold_max_ms: 1000, failed_min_gap: 1 },
			deps: { log: () => null, load_qmi: () => fake } });

		d.apply_config(config.parse({ network: {
			m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		} }));
		return d;
	};
	let got;

	sent = [];
	mk('Quectel', true).modem_carrier_config('m0', 'set', '0a0b', (err, res) => { got = err ?? res; });
	eq([ got.selected, got.autosel, sent ], [ '0a0b', 'off', [ 'AT+QMBNCFG="AutoSel",0' ] ],
		'carrier set on a Quectel: selected, and the firmware\'s own MBN choice switched off');

	sent = [];
	mk('Quectel', false).modem_carrier_config('m0', 'set', '0a0b', (err, res) => { got = err ?? res; });
	eq([ got.selected, got.autosel, index(got.autosel_note ?? '', 'failed') > 0 ], [ '0a0b', null, true ],
		'carrier set: a refused AutoSel is said, the PDC selection stands');

	sent = [];
	mk('Sierra Wireless', true).modem_carrier_config('m0', 'set', '0a0b', (err, res) => { got = err ?? res; });
	eq([ got.selected, got.autosel, sent ], [ '0a0b', null, [] ], 'carrier set on another vendor: no AT sent');

	sent = [];
	mk('Quectel', true).modem_carrier_config('m0', 'auto', '', (err, res) => { got = err ?? res; });
	eq([ got.autosel, got.apply, sent ], [ 'on', 'modem_reset', [ 'AT+QMBNCFG="AutoSel",1' ] ], 'carrier auto: AutoSel back on');
	mk('Sierra Wireless', true).modem_carrier_config('m0', 'auto', '', (err, res) => { got = err ?? res; });
	eq(got.error, 'unsupported', 'carrier auto: refused where there is no such switch');
})();

// --- a band/RAT change ends in a reattach (ddimension/wwand#62) ---------------
// Written alone, a band change left an EG12-EA detached in limited service with
// no registration to re-arm the interface. The order must be: the sessions stop,
// the preference is written while the daemon is held off, the radio cycles, and
// the sessions go back to the daemon.
(function() {
	let mk = (o) => {
		let ev = [];
		let cur = { mode_preference: 0x18, roaming_preference: 0xFF, usage_preference: 1,
		            lte_band_preference: 133, network_selection: 0, acquisition_order: [ 8, 5 ] };
		let mkctx = (st) => {
			let c = { state: st, name: 'c' + st };
			c.down = (cb, reason) => { push(ev, 'down:' + reason); c.state = 'IDLE'; cb(); };
			return c;
		};
		let m = with_release({ contexts: [ mkctx('CONNECTED'), mkctx('IDLE') ],
			info: { model: o?.model ?? 'EG12-EA' } }, (e, d) => push(ev, 'event:' + e));

		m.with_nas = (fn) => fn({ request: (name, args, cb) => {
			if (name == 'GET_SYSTEM_SELECTION_PREFERENCE')
				return cb(null, cur);
			push(ev, sprintf('set:%s:%s', join(',', sort(filter(keys(args), (k) => k != 'change_duration'))),
				m._reattaching ? 'held' : 'free'));
			cb(o?.set_err ?? null, {});
		} });
		m.reattach = (cb) => { push(ev, 'reattach'); cb(o?.reattach_err ?? null, { ok: true }); };

		let ops = {};
		netsel_ops.install(ops, { log: () => null,
			check_modem: (ref, cb) => ({ modem: m }), reg_plmn: () => null });
		return { ops: ops, m: m, ev: ev };
	};

	let t = mk();
	t.ops.modem_set_settings('m0', { lte_bands: [ 1, 3 ] }, (err, res) => {
		eq(err, null, 'band change: no error');
		eq(t.ev, [ 'down:reattach', 'set:lte_band_preference:held', 'reattach', 'event:sessions_released' ],
			'band change: sessions stop, the band is written with the daemon held off, the radio cycles, the sessions go back');
		eq([ res.reattached, res.contexts_released, res.applied ], [ true, 1, [ 'lte_band_preference' ] ],
			'band change: the result says it re-attached, and how many sessions it handed back');
		eq(t.m._reattaching, false, 'band change: the hold is lifted');
	});

	t = mk();
	t.ops.modem_set_settings('m0', { usage_preference: 2 }, (err, res) => {
		eq(t.ev, [ 'set:usage_preference:free' ], 'usage only: no session stopped, no radio cycle — it moves no cell');
		eq(res.reattached, null, 'usage only: ...and none claimed');
	});

	t = mk();
	t.ops.modem_set_settings('m0', { mode_preference: 0x18 }, (err, res) => {
		eq([ err, res ], [ null, { applied: [], unchanged: true } ], 'unchanged RAT: nothing written');
		eq(t.ev, [], 'unchanged RAT: ...and nothing stopped or cycled');
	});

	t = mk({ set_err: { error: 'qmi', code: 48 } });
	t.ops.modem_set_settings('m0', { mode_preference: 0x08 }, (err) => {
		eq(err?.error, 'qmi', 'refused: the error reaches the caller');
		eq(t.ev, [ 'down:reattach', 'set:mode_preference:held', 'event:sessions_released' ],
			'refused: no radio cycle for nothing changed, the sessions still go back');
		eq(t.m._reattaching, false, 'refused: the hold is lifted');
	});

	t = mk({ reattach_err: { error: 'qmi' } });
	t.ops.modem_set_settings('m0', { lte_bands: [ 3 ] }, (err, res) => {
		eq([ err, res?.reattached ], [ null, false ], 'reattach failed: the band change itself stands, the result says the cycle did not');
		ok(index(t.ev, 'event:sessions_released') >= 0, 'reattach failed: the sessions still go back');
	});

	t = mk();
	t.m.detached = true;
	t.ops.modem_set_settings('m0', { lte_bands: [ 3 ] }, () => {
		eq(t.ev, [ 'set:lte_band_preference:free' ], 'detached: written only — a radio cycle would undo the operator\'s detach');
	});

	// a modem that reports only the legacy LTE mask (BG96): the same band list
	// is `unchanged` — the extended TLV must not go out on its own
	t = mk();
	t.ops.modem_set_settings('m0', { lte_bands: [ 1, 3, 8 ] }, (err, res) => {
		eq([ err, res ], [ null, { applied: [], unchanged: true } ],
			'legacy-only modem: an unchanged band list is unchanged, not a lone extended TLV');
		eq(t.ev, [], 'legacy-only modem: ...nothing written, nothing cycled');
	});

	t = mk();
	t.m._reattaching = true;
	t.ops.modem_set_settings('m0', { lte_bands: [ 3 ] }, (err) => {
		eq([ err?.error, t.ev, t.m._reattaching ], [ 'busy', [], true ],
			'busy: a band change inside a running radio cycle is refused, nothing written, the hold left alone');
	});
	t.ops.modem_set_settings('m0', { usage_preference: 2 }, (err) => {
		eq([ err, t.ev ], [ null, [ 'set:usage_preference:held' ] ], 'busy: a usage-only change still goes through');
	});

	// the acquisition order (#75): by name in, radio interfaces out, and a
	// change re-attaches like a RAT change — the order is read at a search
	t = mk();
	t.ops.modem_set_settings('m0', { rat_order: [ 'nr5g', 'lte' ] }, (err, res) => {
		eq([ err, res.applied, res.reattached ], [ null, [ 'acquisition_order' ], true ],
			'rat order: written and re-attached');
		eq(t.ev, [ 'down:reattach', 'set:acquisition_order:held', 'reattach', 'event:sessions_released' ],
			'rat order: the same sequence as a band change');
	});

	// a firmware that acknowledges the order and keeps its own (EG06-E over
	// MBIM): the result says so instead of claiming the change
	t = mk({ set_err: null });
	t.m.with_nas = ((orig) => (fn) => orig((n) => fn({ request: (name, args, cb) =>
		(name == 'GET_SYSTEM_SELECTION_PREFERENCE')
			? cb(null, { mode_preference: 0x18, acquisition_order: [ 8, 5 ] })
			: n.request(name, args, cb) })))(t.m.with_nas);
	t.ops.modem_set_settings('m0', { rat_order: [ 'umts', 'lte' ] }, (err, res) => {
		eq([ err, res.applied, res.not_applied ], [ null, [ 'acquisition_order' ], [ 'rat_order' ] ],
			'rat order: accepted and not applied is reported as such');
	});

	// ...and remembered: a T99W175 on F0.0.0.3 keeps its own order whatever it
	// is given, and every further try re-attached every session for the same
	// answer (HP EliteBook, 2026-12-06)
	eq(t.m.rat_order_fixed, { tried: [ 'umts', 'lte' ], kept: [ 'lte', 'umts' ], firmware: null },
		'rat order kept: the modem remembers what it was given, what it kept, and on which firmware');
	ok(length(filter(t.m.config_warnings ?? [], (w) => w.check == 'rat_order')) == 0 ||
	   length(filter(t.m.config_warnings, (w) => index(w.message, 'set option rat_order') >= 0)) == 0,
		'rat order kept: no warning tells the user to set option rat_order any more');
	splice(t.ev, 0);
	t.ops.modem_set_settings('m0', { rat_order: [ 'nr5g', 'lte' ] }, (err) => {
		eq([ err?.error, err?.key, t.ev ], [ 'unsupported_setting', 'rat_order', [] ],
			'rat order kept: a second order is refused at once, no session stopped, nothing written');
		ok(index(err?.detail ?? '', 'keeps its own') >= 0, 'rat order kept: ...and the refusal says why');
	});
	t.ops.modem_set_settings('m0', { rat_order: [ 'lte', 'umts' ] }, (err, res) => {
		eq([ err, res?.unchanged ], [ null, true ], 'rat order kept: the order it holds is still unchanged, not refused');
	});
	t.ops.modem_get_settings('m0', (err, d) => {
		eq([ d?.rat_order_writable, d?.rat_order_fixed?.kept ], [ false, [ 'lte', 'umts' ] ],
			'rat order kept: the settings read says it is not writable, and why');
	});
	// another firmware on the same modem object: asked afresh
	t.m.info.revision = 'F0.1.0.0.9';
	t.ops.modem_get_settings('m0', (err, d) => {
		eq([ d?.rat_order_writable, d?.rat_order_fixed, t.m.rat_order_fixed ], [ true, null, null ],
			'rat order kept: forgotten once the modem reports another firmware revision');
	});

	// the NR bands of a firmware with only the combined mask (TLV 0x28,
	// T99W175 F0.0.0.3): one list stands for SA and NSA alike — the mask
	// that modem answered with (HP EliteBook, 2026-12-06)
	t = mk();
	t.m.with_nas = ((orig) => (fn) => orig((n) => fn({ request: (name, args, cb) =>
		(name == 'GET_SYSTEM_SELECTION_PREFERENCE')
			? cb(null, { mode_preference: 0x58, acquisition_order: [ 5, 8 ],
			             nr5g_band: { m0: 0x1a0090808d7, m1: 0x7042, m2: 0, m3: 0, m4: 0x1a, m5: 0, m6: 0, m7: 0 } })
			: n.request(name, args, cb) })))(t.m.with_nas);
	t.ops.modem_get_settings('m0', (err, d) => {
		eq([ d?.nr5g_sa_bands, d?.nr5g_nsa_bands == d?.nr5g_sa_bands || sprintf('%J', d?.nr5g_nsa_bands) == sprintf('%J', d?.nr5g_sa_bands), d?.nr5g_bands_combined ],
		   [ [ 1, 2, 3, 5, 7, 8, 12, 20, 25, 28, 38, 40, 41, 66, 71, 77, 78, 79, 258, 260, 261 ], true, true ],
			'nr bands: the combined mask (0x28) stands for SA and NSA, flagged');
	});
	// ...and a set goes out in that firmware's own TLV (0x2B): it
	// acknowledges 0x2F/0x30 and keeps its mask
	let sent = [];
	t = mk();
	t.m.with_nas = ((orig) => (fn) => orig((n) => fn({ request: (name, args, cb) => {
		if (name == 'GET_SYSTEM_SELECTION_PREFERENCE')
			return cb(null, { mode_preference: 0x58, acquisition_order: [ 5, 8 ],
			                  nr5g_band: { m0: 4, m1: 0, m2: 0, m3: 0, m4: 0, m5: 0, m6: 0, m7: 0 } });
		push(sent, args);
		n.request(name, args, cb);
	} })))(t.m.with_nas);
	t.ops.modem_set_settings('m0', { nr5g_sa_bands: [ 1, 3 ], nr5g_nsa_bands: [ 1, 3 ] }, (err, res) => {
		eq([ err, res?.applied, res?.reattached ], [ null, [ 'nr5g_band' ], true ],
			'nr bands, one list: SA and NSA go out as the combined TLV, and re-attach like any band change');
		eq([ sent[0]?.nr5g_band?.m0, sent[0]?.nr5g_sa_band, sent[0]?.nr5g_nsa_band, sent[0]?.mode_preference ],
		   [ 5, null, null, 0x58 ], 'nr bands, one list: ...not the split TLVs, with the mode preference beside it');
	});
	t.ops.modem_set_settings('m0', { nr5g_sa_bands: [ 3 ] }, (err, res) => {
		eq([ err, res ], [ null, { applied: [], unchanged: true } ], 'nr bands, one list: the list it holds is unchanged');
	});
	splice(t.ev, 0);
	t.ops.modem_set_settings('m0', { nr5g_sa_bands: [ 78 ], nr5g_nsa_bands: [ 3 ] }, (err) => {
		eq([ err?.error, err?.key, t.ev ], [ 'unsupported_setting', 'nr5g_nsa_bands', [] ],
			'nr bands, one list: two different lists are refused before anything is touched');
	});

	t = mk();
	t.m.with_nas = ((orig) => (fn) => orig((n) => fn({ request: (name, args, cb) =>
		(name == 'GET_SYSTEM_SELECTION_PREFERENCE')
			? cb(null, { mode_preference: 0x58, nr5g_sa_band: { m0: 4, m1: 0, m2: 0, m3: 0, m4: 0, m5: 0, m6: 0, m7: 0 },
			             nr5g_band: { m0: 1, m1: 0, m2: 0, m3: 0, m4: 0, m5: 0, m6: 0, m7: 0 } })
			: n.request(name, args, cb) })))(t.m.with_nas);
	t.ops.modem_get_settings('m0', (err, d) => {
		eq([ d?.nr5g_sa_bands, d?.nr5g_nsa_bands, d?.nr5g_bands_combined ], [ [ 3 ], [], null ],
			'nr bands: a firmware with the split TLVs is read from them alone');
	});

	t = mk();
	t.ops.modem_set_settings('m0', { rat_order: 'lte,5g' }, (err) => {
		eq([ err, t.ev ], [ { error: 'invalid_setting', key: 'rat_order' }, [] ],
			'rat order: an unknown RAT is refused before anything is touched');
	});

	t = mk();
	t.ops.modem_set_settings('m0', { acquisition_order: 'lte' }, (err) => {
		eq(err, { error: 'invalid_setting', key: 'acquisition_order' },
			'rat order: the raw key must be a list');
	});

	// a BG96's own order carries its IoT slots as NONE (0): rewriting it would
	// be refused or re-sort them, so it is refused up front, nothing touched
	t = mk();
	t.m.with_nas = ((orig) => (fn) => orig((n) => fn({ request: (name, args, cb) =>
		(name == 'GET_SYSTEM_SELECTION_PREFERENCE')
			? cb(null, { mode_preference: 0x14, acquisition_order: [ 0, 0, 4, 8 ] })
			: n.request(name, args, cb) })))(t.m.with_nas);
	t.ops.modem_set_settings('m0', { rat_order: [ 'lte', 'gsm' ] }, (err) => {
		eq([ err?.error, err?.key, t.ev ], [ 'unsupported_setting', 'rat_order', [] ],
			'rat order: an order with IoT slots is refused, nothing written or cycled');
	});
	t.ops.modem_set_settings('m0', { rat_order: [ 0, 0, 'gsm', 'lte' ] }, (err, res) => {
		eq([ err, res ], [ null, { applied: [], unchanged: true } ],
			'rat order: ...while its own order read back is still unchanged, not refused');
	});

	t = mk({ model: 'SLM770A' });
	t.ops.modem_set_settings('m0', { lte_bands: [ 3 ] }, (err, res) => {
		eq([ t.ev, res.apply ], [ [ 'set:lte_band_preference:free' ], 'modem_reset' ],
			'deferred firmware: no reattach — it applies at the reset it asks for');
	});
})();

// td-scdma left out of the order counts only when the config names it (#4)
{
	let d = { acquisition_order: [ 8, 5, 4 ], mode_preference: nasmod.MODE_BITS.lte | nasmod.MODE_BITS['td-scdma'] };
	eq(config_check.rat_order_warnings({}, d, null, false), [],
		'rat_order: td-scdma in a default mask, not in the order: no warning');
	eq(map(config_check.rat_order_warnings({ modes: 'lte,td-scdma' }, d, null, false), (w) => w.expected), [ 'td-scdma' ],
		'rat_order: ...asked for in modes and left out: warned');
}

// --- the MBIM init's RAT order (config_check.sync_rat_order, #75) -----------
// MBIM has no validate pass and no NAS of its own: the order goes through the
// passthrough NAS, is written only when it differs, and is checked the same
// way the QMI validate pass checks it.
(function() {
	let mk = (o) => {
		let cur = { mode_preference: 0x50, acquisition_order: [ 8, 5 ] };
		let sets = [];
		let m = { config: { rat_order: o?.rat_order }, config_warnings: o?.warnings ?? null };

		m.with_nas = (fn) => fn(o?.no_nas ? null : { request: (name, args, cb) => {
			if (name == 'GET_SYSTEM_SELECTION_PREFERENCE')
				return cb(o?.get_err ?? null, o?.get_err ? null : cur);
			push(sets, args);
			if (!o?.set_err && !o?.keeps)
				cur = { ...cur, ...args };
			cb(o?.set_err ?? null, {});
		} });
		return { m: m, sets: sets };
	};
	let checks = (t) => map(filter(t.m.config_warnings ?? [], (w) => w.check == 'rat_order'), (w) => w.expected);

	let t = mk({ rat_order: 'nr5g,lte' });
	let called = 0;
	config_check.sync_rat_order(t.m, () => null, () => called++);
	eq([ called, t.sets ], [ 1, [ { acquisition_order: [ 12, 8 ], change_duration: 1 } ] ],
		'mbim rat order: a different order is written, alone and permanent');
	eq(checks(t), [], 'mbim rat order: ...and the check finds it in place');

	t = mk({ rat_order: 'lte,umts', warnings: [ { check: 'config' }, { check: 'rat_order', expected: 'old' } ] });
	config_check.sync_rat_order(t.m, () => null, () => null);
	eq([ t.sets, map(t.m.config_warnings, (w) => w.check) ], [ [], [ 'config', 'rat_order' ] ],
		'mbim rat order: the same order is not written; a re-init replaces its own warning, keeps the rest');
	eq(checks(t), [ 'nr5g' ], 'mbim rat order: NR5G allowed and left out of the order is flagged');

	t = mk({});
	config_check.sync_rat_order(t.m, () => null, () => null);
	eq([ t.sets, checks(t) ], [ [], [ 'nr5g' ] ], 'mbim rat order unset: nothing written, the gap still reported');

	t = mk({ rat_order: 'nr5g,lte', no_nas: true });
	config_check.sync_rat_order(t.m, () => null, () => null);
	eq(checks(t), [ 'nr5g,lte' ], 'mbim rat order: no passthrough -> a configured order is reported, not dropped silently');

	t = mk({ no_nas: true });
	config_check.sync_rat_order(t.m, () => null, () => null);
	eq(t.m.config_warnings, [], 'mbim rat order: no passthrough and nothing configured -> nothing to say');

	t = mk({ rat_order: 'lte,gsm' });
	t.m.with_nas = ((orig) => (fn) => orig((n) => fn({ request: (name, args, cb) =>
		(name == 'GET_SYSTEM_SELECTION_PREFERENCE')
			? cb(null, { mode_preference: 0x14, acquisition_order: [ 0, 0, 4, 8 ] })
			: n.request(name, args, cb) })))(t.m.with_nas);
	config_check.sync_rat_order(t.m, () => null, () => null);
	eq(t.sets, [], 'mbim rat order: an order with IoT slots is not written over');
	ok(match(t.m.config_warnings[0]?.message ?? '', /not applied: .* slots QMI cannot name/),
		'mbim rat order: ...and the configured one is reported as not applied');

	// a firmware that accepts the write and keeps its own order: learned
	// from the read-back, said as such, and not written at the next init
	t = mk({ rat_order: 'nr5g,lte', keeps: true });
	called = 0;
	config_check.sync_rat_order(t.m, () => null, () => called++);
	eq([ called, length(t.sets), t.m.rat_order_fixed?.kept ], [ 1, 1, [ 'lte', 'umts' ] ],
		'mbim rat order kept: written once, the read-back shows the firmware kept its own');
	ok(match(t.m.config_warnings[0]?.message ?? '', /keeps its own/) &&
	   t.m.config_warnings[1]?.severity == 'info' && index(t.m.config_warnings[1]?.message ?? '', 'set option rat_order') < 0,
		'mbim rat order kept: the configured order "not applied", the NR gap only information');
	config_check.sync_rat_order(t.m, () => null, () => null);
	eq(length(t.sets), 1, 'mbim rat order kept: the next init does not write it again');

	// the QMI init's write is checked on validate's read; a read that fails
	// disarms it, so a later read is not compared with that old write
	let vm = { config: {}, info: { model: 'EG12-EA' }, config_warnings: [], _rat_order_sent: [ 12, 8 ] };
	let vget = 0;
	vm.with_nas = (fn) => fn({ request: (name, args, cb) => (name == 'GET_SYSTEM_SELECTION_PREFERENCE')
		? ((vget++ == 0) ? cb({ error: 'timeout' }) : cb(null, { mode_preference: 0x18, acquisition_order: [ 8, 5 ] }))
		: cb({ error: 'qmi', code: 71 }) });
	config_check.validate(vm, () => null, () => null);
	eq(vm._rat_order_sent, null, 'qmi validate: a failed read disarms the init\'s write check');
	config_check.validate(vm, () => null, () => null);
	eq(vm.rat_order_fixed, null, 'qmi validate: ...so the next read learns nothing from it');
	vm._rat_order_sent = [ 12, 8 ];
	config_check.validate(vm, () => null, () => null);
	eq(vm.rat_order_fixed?.kept, [ 'lte', 'umts' ], 'qmi validate: a read right after the write that shows the old order is learned');

	// a deferred-apply firmware keeps the old order until its reset: not learned
	t = mk({ rat_order: 'nr5g,lte', keeps: true });
	t.m.info = { model: 'SLM770A' };
	config_check.sync_rat_order(t.m, () => null, () => null);
	eq([ length(t.sets), t.m.rat_order_fixed ], [ 1, null ],
		'mbim rat order, deferred firmware: written, and its unchanged read-back not taken as kept');

	t = mk({ rat_order: 'nr5g,lte', set_err: { error: 'qmi', code: 48 } });
	called = 0;
	config_check.sync_rat_order(t.m, () => null, () => called++);
	eq([ called, checks(t) ], [ 1, [ 'nr5g,lte', 'nr5g' ] ],
		'mbim rat order: a refused write continues the init and reports what the modem still holds');
})();

done('test_netsel');
