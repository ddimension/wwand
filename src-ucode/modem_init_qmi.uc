// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — QMI modem bring-up chain, kept apart from modem.uc so the linear
// init flow reads top to bottom without the lifecycle around it.
//
// install(self, o) wires the linear init flow
//   sync -> services/clients -> AT port -> esim quirk -> batched init reset
//   -> datapath -> opmode -> sim slot -> sim unlock -> identity -> confnet
//   -> validate -> attach profile -> register
// and returns { begin } (the start() entry). o = { log, emit, notify_contexts,
// fail, dp, at_opts, tm, rec } — `tm` is modem.uc's shared one-shot timer holder,
// `fail` the recovery-aware failure path. All state stays on `self`; the
// self-attached methods the chain calls are installed by modem.uc before start().

'use strict';

import * as uloop from 'uloop';
import * as sim from 'wwand.sim';
import * as backend from 'wwand.backend';
import * as qmi_backend from 'wwand.qmi_backend';
import * as modem_common from 'wwand.modem_common';
import * as modem_quirks from 'wwand.modem_quirks';
import * as config_check from 'wwand.config_check';
import * as atcmd from 'wwand.atcmd';
import * as datapath_qmi from 'wwand.modem_datapath_qmi';
import * as nasmod from 'wwand.codec.schema.nas';
import * as dmsmod from 'wwand.codec.schema.dms';
import * as uimmod from 'wwand.codec.schema.uim';
import * as wdsmod from 'wwand.codec.schema.wds';
import * as dsdmod from 'wwand.codec.schema.dsd';

const SYNC_TRIES = 10;
const MODES_TRIES = 3;

// QMI_PROTOCOL_ERROR_INVALID_TRANSITION (qmi-errors.h:287, libqmi 1.38.0)
const QMI_ERR_INVALID_TRANSITION = 60;

// the status line of a modem that cannot leave offline; cleared when it does
const STUCK_OFFLINE_NOTE = 'modem stuck offline: its reset does not happen — it needs a power cycle';

// A board repower that did not cure it would otherwise repeat with every
// re-enumeration, which is a fresh modem object each time: the bound lives
// per modem id, at one repower per this window.
const STUCK_REPOWER_EVERY = 600;
let stuck_repowered = {};

export function install(self, o)
{
	let log = o.log, emit = o.emit, notify_contexts = o.notify_contexts;
	let sim_block = o.sim_block;
	let fail = o.fail, dp = o.dp, at_opts = o.at_opts, tm = o.tm, rec = o.rec;

	// shared wwand_sim matcher (modem_common — parity across all backends)
	let match_sim_override = (iccid, imsi) =>
		modem_common.match_sim_override(self.config?.sims, iccid, imsi);

	let step_sync, step_services, step_at, step_esim_quirk, step_apply_init_reset, step_datapath, step_opmode, verify_online, online_reached, leave_refused_mode, reset_out_of_offline, step_simslot, step_sim, step_identity, step_confnet, step_confnet_apply, step_confnet_modes, step_validate, step_attach_profile, step_register;

	// DMS model was junk and the USB descriptor filled in (generic "HUAWEI Mobile"
	// style): ATI usually knows the real model — upgrade identity off the critical
	// path once the AT channel is open.
	let _ati_info = () => {
		if (!self._model_generic || !self.at)
			return;

		self.at.send('ATI', (err, res) => {
			let inf = err ? null : atcmd.parse_ati(res?.lines);

			if (!inf?.model)
				return;

			self._model_generic = false;
			self.info.model = inf.model;
			self.info.manufacturer = inf.manufacturer ?? self.info.manufacturer;
			self.info.revision = inf.revision ?? self.info.revision;
			log('notice', sprintf('identity from ATI: %s %s (rev %s)',
				self.info.manufacturer ?? '?', self.info.model, self.info.revision ?? '?'));
		}, { timeout: 8000 });
	};

	step_sync = (tries) => {
		// the transport can vanish between scheduling and firing: a hotplug remove
		// tears the modem down (teardown() nulls self.ctl + cancels timers), but an
		// already-expired sync-retry timer can still run this callback in the same
		// uloop iteration. Bail if the control client is gone — the modem stays
		// ABSENT and the re-add path restarts init with a fresh self.ctl.
		if (!self.ctl)
			return;

		self.set_state('INIT_TRANSPORT');

		// deferred init resets: NV-changing steps push a reason here; ONE reset is
		// applied at the end of the AT config phase (not mid-init several times)
		self._init_resets = [];

		// a reset the daemon asked for before this init (daemon.uc
		// _left_qmap): taken at the first collection point, before the
		// datapath, once
		if (self._pending_init_reset) {
			push(self._init_resets, self._pending_init_reset);
			self._pending_init_reset = null;
			self._owes_init_reset = true;
		}

		self.ctl.request('SYNC', {}, (err) => {
			if (err) {
				if (tries < SYNC_TRIES) {
					tm.retry = uloop.timer(self.timing.sync_retry,
						() => step_sync(tries + 1));
					return;
				}

				// SYNC is best-effort, like libqmi treats it: a session reset
				// the modem may simply not implement. Old stacks answer no
				// SYNC at all (HW-observed on the 2011-era E182E) while
				// GET_VERSION_INFO works fine — the service query right
				// after this is the real bring-up gate, and a dead modem
				// still fails there.
				log('warn', sprintf('control SYNC unanswered (%s) — continuing, the version query is the real gate',
					err?.error ?? 'error'));

				// A competing reader is the one cause this message cannot
				// itself name: cdc-wdm hands each response to one reader,
				// and another process with the node open (a hung uqmi run
				// without -t is the classic) takes them silently. Only a
				// timeout says so — a modem that merely does not implement
				// SYNC (the E182E above) answers other requests fine and
				// the scan below finds nobody. modem_common.device_holders.
				if (err?.error == 'timeout')
					for (let h in modem_common.device_holders(self.device))
						log('warn', sprintf('%s: pid %d (%s) also holds the device open — it takes the modem\'s answers; kill it and the next retry connects',
							self.device, h.pid, h.cmd));

				return step_services();
			}

			step_services();
		}, { timeout: 3000, no_recovery: true });
	};

	step_services = () => {
		self.set_state('INIT_SERVICES');
		// reset before asking: a re-init must not answer has_service from
		// the previous session's table while this request is in flight
		self.services = {};
		self.services_unknown = false;
		self._services_absent = {};

		self.ctl.request('GET_VERSION_INFO', {}, (err, data) => {

			// A timeout is not a refusal. Some firmware never answers this
			// request while every service works (RG502Q-EA
			// RG502QEAACR13A03M4G_ZYXEL, ddimension/wwand#82; quectel-CM never
			// sends it). Go on with the table marked unknown: the DMS/NAS/WDS
			// allocations below remain the bring-up gate, so a dead modem
			// still fails there, and each optional service is tried rather
			// than assumed absent (modem.uc has_service). A refused request
			// (an error answer) still fails the init.
			if (err?.error == 'timeout') {
				log('warn', 'GET_VERSION_INFO unanswered — continuing without the service list, optional services are probed by allocation');
				self.services_unknown = true;
				data = { services: [] };
			}
			else if (err)
				return fail('version_info', err);

			let names = [];

			for (let svc in (data.services ?? [])) {
				self.services[sprintf('%d', svc.service)] = { major: svc.major, minor: svc.minor };
				push(names, sprintf('%d(%d.%d)', svc.service, svc.major, svc.minor));
			}

			log('info', sprintf('services: %s', join(' ', names)));

			self.alloc(dmsmod.default, (e1, dms) => {
				if (e1)
					return fail('alloc_dms', e1);

				self.dms = dms;
				self._install_dms_handlers();

				self.alloc(nasmod.default, (e2, nas) => {
					if (e2)
						return fail('alloc_nas', e2);

					self.nas = nas;
					self._install_nas_handlers();

					let after_uim = () => {
						self.alloc(wdsmod.default, (e4, wds) => {
							if (e4)
								return fail('alloc_wds', e4);

							self.wds_cfg = wds;
							self._install_wds_handlers();

							// DSD (Data System Determination): optional, gives the
							// clean LTE / 5G-NSA / 5G-SA status; absent on older modems.
							// TMD (Thermal Mitigation Device): optional, tells us
							// when the modem throttles ITSELF. Brought up after
							// DSD so a modem lacking either still proceeds.
							let after_dsd = () => self._install_thermal(
								() => self._install_pdc(
									() => self._apply_cat_mode(
										() => self._read_info(step_at))));

							if (self.has_service(dsdmod.default.service)) {
								self.alloc(dsdmod.default, (e5, dsd) => {
									self.dsd = e5 ? null : dsd;
									if (self.dsd)
										self._arm_data_mode_ind();
									after_dsd();
								});
							}
							else {
								self.dsd = null;
								after_dsd();
							}
						});
					};

					// WMS (SMS) is NOT allocated here — brought up lazily on the
					// first SMS op via _ensure_wms (wms schema off the heap until used).
					if (self.has_service(uimmod.default.service)) {
						self.alloc(uimmod.default, (e3, uim) => {
							if (e3) {
								log('warn', 'uim allocation failed, using dms fallback');
								self.uim = null;
							}
							else {
								self.uim = uim;
								self._install_uim_refresh();
							}

							after_uim();
						});
					}
					else {
						after_uim();
					}
				});
			});
		}, { timeout: self.timing.version_info, no_recovery: true });
	};

	// AT side channel: best-effort, failures never block bring-up
	step_at = () => modem_common.open_at(self, {
		at_opts: at_opts,
		log: log,
		drain_interval: self.timing.at_drain,
		set_drain_timer: (t) => { tm.at_drain = t; },
		next: () => {
			_ati_info();
			// a port that was mute is asked again later; AT is optional here,
			// so the bring-up does not wait for it (ddimension/wwand#47)
			modem_common.at_late_retry(self, {
				at_opts: at_opts, log: log, drain_interval: self.timing.at_drain,
				set_drain_timer: (t) => { tm.at_drain = t; },
				next: () => _ati_info(),
			});
			step_esim_quirk();
		},
		// preserved: when AT is already open (defensive re-entry), skip straight
		// to the datapath rather than re-running the eSIM quirk
		reopen_next: step_datapath,
	});

	// eSIM host-access quirk: free the eUICC's ISD-R from the modem's internal LPA
	// so host-side ES10 APDUs (CCHO/CGLA) work. Disabling lpa_enable takes effect
	// only after a reset, so we flag the reset (batched by step_apply_init_reset)
	// and only when we actually changed the value (NV, so at most once per modem).
	// Network is unaffected (the active profile keeps working with the LPA off).
	step_esim_quirk = () => {
		let q = atcmd.esim_quirks(self.info.model);

		if (!q.lpa_disable_for_host || !self.at)
			return step_apply_init_reset(step_datapath);

		self.at.send('AT+QESIM="lpa_enable"', (err, res) => {
			let enabled = false;

			for (let l in (res?.lines ?? []))
				if (match(l, /"lpa_enable", *1/))
					enabled = true;

			if (err || !enabled)
				return step_apply_init_reset(step_datapath);   // already disabled / unsupported

			self.at.send('AT+QESIM="lpa_enable",0', () => {
				push(self._init_resets, 'esim: free the ISD-R from the internal LPA');
				step_apply_init_reset(step_datapath);
			});
		}, { timeout: 8000 });
	};

	// apply a single reset if any AT-config step requested one. The reset
	// re-enumerates the modem; discovery re-inits it (nothing left to change, so
	// no reset that pass) and init proceeds normally. Do NOT continue init here
	// when resetting — this instance is being torn down.
	// `next` is where init resumes when NO reset is due (or one is refused). It
	// is a parameter because there are TWO collection points and they are seven
	// steps apart: the eSIM LPA quirk pushes before the datapath, and a deferred
	// system-selection pushes from step_confnet_apply. Called once, after the
	// quirk, the second push had no consumer left and the reset it asked for was
	// never issued — on a MeiG SLM7xx the configured modes/PLMN were accepted
	// and silently never applied, and the NV-vs-live idempotency guard at :747
	// then reported them as already set on every later boot, so it stayed
	// invisible.
	//
	// Firing as EARLY as the pushed reasons allow is deliberate: the reset
	// re-enumerates the modem and discovery re-inits it, so every step after
	// the reset point is work thrown away.
	step_apply_init_reset = (next) => {
		if (!length(self._init_resets ?? []))
			return next();

		let reasons = self._init_resets;
		let gen = self._gen;
		let resumed = false;

		// consumed: a later collection point gathers its own reasons
		self._init_resets = [];

		log('notice', sprintf('applying deferred init reset (%s)',
			join('; ', reasons)));

		// the daemon's debt (on_init_reset_taken) is settled only HERE, when
		// the reset is actually issued — an instance that goes ABSENT between
		// taking the reason and this point leaves it for the next one (HW:
		// the first instance after a datapath rename never reached SYNC)
		if (self._owes_init_reset) {
			self._owes_init_reset = false;

			if (self.on_init_reset_taken)
				self.on_init_reset_taken();
		}

		// THE RESET DID NOT TAKE — say so, and keep going.
		//
		// Reaching here means the settings this reset existed to apply are
		// still not applied, and NOTHING WILL ASK AGAIN: the NV values were
		// written, so next boot the eSIM quirk reads lpa_enable already 0 and
		// the idempotency guard at :747 reads the modes back as already set.
		// Neither enqueues a reset, and the modem keeps running on the old
		// live values indefinitely. So the debt is carried on `self` (past
		// validate_config, which clears config_warnings) and surfaced as a
		// warning the operator can act on with the `modem_reset` ubus method.
		//
		// The generation guard is not decoration: teardown cancels `tm` ONCE
		// and then destroys the clients, which delivers `cancelled` to the AT
		// command in flight — so this callback can arrive AFTER the modem is
		// gone, and next() would drive the init chain over a dead instance.
		// Same trap as modem.uc:197.
		let resume = (why) => {
			if (resumed || self._gen != gen)
				return;

			resumed = true;

			if (tm.init_reset) {
				tm.init_reset.cancel();
				tm.init_reset = null;
			}

			log('warn', sprintf('deferred init reset %s — %s stays unapplied until the modem is reset',
				why, join('; ', reasons)));

			// Deliberately NOT cleared on a later init pass. The object is
			// created once per device attach (daemon.uc:3961), so a modem that
			// really did reset comes back as a NEW instance with no debt — and
			// a re-init of THIS instance means it did not, so the debt still
			// holds. Deduplicated because a re-init re-derives the same reason
			// and the list would otherwise grow one entry per pass, with the
			// warning repeated as often.
			self._reset_unapplied ??= [];

			for (let r in reasons)
				if (index(self._reset_unapplied, r) < 0)
					push(self._reset_unapplied, r);

			next();
		};

		// A SUCCESSFUL reset takes the modem off the bus and discovery re-inits
		// it, so there is deliberately no continuation on that path — this
		// instance is being torn down. But an ACK is not a reboot: a modem that
		// answers OK and stays put leaves init parked in INIT_SERVICES with
		// nothing pending, and because fail() never ran the recovery ladder
		// never engages either.
		tm.init_reset = uloop.timer(self.timing.init_reset ?? 30000,
			() => resume('was acknowledged but the modem stayed on the bus'));

		if (self.at)
			return self.at.send('AT+CFUN=1,1',
				(err) => err ? resume(sprintf('refused: %J', err)) : null,
				{ timeout: 5000 });

		if (self.dms)
			return self._opmode_set('offline', () =>
				self._opmode_set('reset',
					(err) => err ? resume(sprintf('refused: %J', err)) : null));

		resume('has no AT port and no DMS client to issue it');
	};

	// datapath bring-up (modem_datapath_qmi.uc)
	step_datapath = () => datapath_qmi.setup(self, dp, { log: log, fail: fail }, step_opmode);

	step_opmode = () => {
		self.set_state('SET_OPMODE');

		// before enabling the radio: debug-dump the current NAS preferred-network
		// list + SIM/network state (the actual restore runs at CONFIGURE_NET,
		// after SIM unlock, so a per-SIM configured list can resolve).
		sim.log_preradio(self, log, () => {
			// A plugin holds the radio off (its card is lent, or it waits for
			// a remote SIM): low power instead of online, as the plugin's park.
			// Switched on and registered only then, the modem registered with
			// its own card first — at boot every time, within 2 s, while the
			// remote SIM needs 3 (HW-seen on 245, RG650E, 2026-09-28). The
			// SIM and UIM Remote work with the radio off; the daemon's tick
			// wakes it once the hold is gone, and REGISTERING waits for that.
			let hold = self.radio_hold?.();

			if (hold) {
				log('notice', sprintf('radio stays off at init — %s', hold));
				self._plugin_held = true;

				// The FCC check below is skipped with the radio: an RF-locked
				// modem shows its lock only after a set-online, so the wake
				// runs it (modem.uc set_opmode, `_fcc_due`).
				self._fcc_due = true;

				return self.set_opmode('low_power', (err) => {
					// A REFUSED PARK IS NOT AN INIT FAILURE. fail() here walked
					// the recovery ladder — opmode cycles and resets that end
					// online, the very registration the hold is there to
					// prevent — over a modem whose only fault was declining
					// one mode. It continues held instead: REGISTERING waits
					// while held, the daemon's registered handler parks again
					// if it registers after all, and its interfaces are
					// refused (radio_held). No `offline` fallback: libqmi
					// describes it as RF off and "partially shutdown"
					// (qmi-enums-dms.h, QmiDmsOperatingMode, libqmi 1.38.0),
					// and the way back from it is a reset (the tree's own
					// modem reset is offline -> reset, modem_mbim.uc reset) —
					// the wake would have to reset the modem.
					if (err)
						log('warn', sprintf('radio stays off at init: low power refused (%J) — continuing held; its interfaces are refused until the hold ends',
							err));

					tm.settle = uloop.timer(self.timing.settle, step_simslot);
				});
			}

			self._opmode_set('online', (err) => {
				// (set_opmode already treats "no effect / already online" as success)
				if (err?.error == 'qmi' && err.code == QMI_ERR_INVALID_TRANSITION)
					return leave_refused_mode(err);

				if (err)
					return fail('opmode', err);

				online_reached();
			});
		});
	};

	online_reached = () => {
		// Online by the init's own hand, so no park is in force any more:
		// this object outlives a failed init (make_fail restarts the same
		// instance), and a flag left from a park at an earlier pass made
		// REGISTERING wait forever and the next registration loss read as
		// "radio parked" — swallowed.
		self.lowpower_parked = false;
		self._plugin_held = false;
		self._fcc_due = false;

		if (self.control_note == STUCK_OFFLINE_NOTE)
			self.control_note = null;

		verify_online(0);
	};

	// ONLINE REFUSED AS AN INVALID TRANSITION is a statement about the mode
	// the modem is in, not a fault: QMI DMS allows only certain transitions,
	// and the way online goes through another mode. fail() here walked the
	// recovery ladder, whose opmode cycle and reset start with the same
	// refused writes, up to a reboot of the router.
	leave_refused_mode = (err) => {
		let gen = self._gen;

		self.dms.request('GET_OPERATING_MODE', {}, (gerr, d) => {
			if (self._gen != gen)
				return;

			let mode = gerr ? null : d?.mode;

			if (mode == dmsmod.OPMODE_OFFLINE)
				return reset_out_of_offline(gen);

			// low power IS the step before online; nothing to go through
			if (mode == null || mode == dmsmod.OPMODE_LOW_POWER)
				return fail('opmode', err);

			log('notice', sprintf('modem refuses online from %s — going through low power',
				dmsmod.OPMODE_NAMES[sprintf('%d', mode)] ?? sprintf('opmode %d', mode)));

			self._opmode_set('low_power', (lerr) => {
				if (self._gen != gen)
					return;

				if (lerr)
					return fail('opmode', lerr);

				self._opmode_set('online', (oerr) => {
					if (self._gen != gen)
						return;

					oerr ? fail('opmode', oerr) : online_reached();
				});
			});
		}, { no_recovery: true });
	};

	// Offline leaves only by a reset: an EG25-G (EG25GGBR07A08M2G) in offline
	// answered INVALID_TRANSITION to online, low power, persistent low power
	// and factory test alike, and AT+CFUN=0/1/4 with CME ERROR 4 (HW-observed,
	// RPi4, 2026-11-07). The same modem ACKED the reset and did not perform
	// it, any number of times, while a reboot of the Pi did not cut its USB
	// power — so a modem that stays put after the reset is not retried up the
	// ladder: without board power nothing there reaches it, and the reboot at
	// its end restarts the router for nothing. It is said, and the reset is
	// retried at a slow pace in case the firmware takes it later.
	reset_out_of_offline = (gen) => {
		let retry = self.timing.stuck_offline_retry ?? 600000;

		let stuck = (why) => {
			let now = time(), board = rec?.can_repower(), repowered = false;

			if (board && now - (stuck_repowered[self.id] ?? 0) >= STUCK_REPOWER_EVERY) {
				stuck_repowered[self.id] = now;
				log('err', sprintf('modem stuck offline: %s — repowering it', why));

				repowered = rec.usb_repower();
			}

			// A repower that worked takes the modem off the bus and the
			// teardown cancels the retry below. It is armed all the same: a
			// board that reports success without cutting the modem's power (a
			// wrong reset_gpio, a rail that feeds something else) would
			// otherwise leave this init parked here with no timer at all.
			if (!repowered) {
				self.control_note = STUCK_OFFLINE_NOTE;
				log('err', sprintf('modem stuck offline: %s, %s — it needs a power cycle; retrying the reset in %d s',
					why, board ? sprintf('and the board repowers it at most every %d s', STUCK_REPOWER_EVERY)
					           : 'and nothing here can cut its power', retry / 1000));
			}

			tm.retry = uloop.timer(retry, () => {
				tm.retry = null;

				if (self._gen == gen)
					reset_out_of_offline(gen);
			});
		};

		log('warn', 'modem is offline, which it leaves only by a reset — resetting it');

		self._opmode_set('reset', (rerr) => {
			if (self._gen != gen)
				return;

			if (rerr)
				return stuck(sprintf('the reset was refused (%J)', rerr));

			// A real reset takes the modem off the bus, and the teardown
			// cancels this timer. Still here: read the mode before calling it
			// stuck — a modem that came back online without re-enumerating
			// simply continues.
			tm.init_reset = uloop.timer(self.timing.init_reset ?? 30000, () => {
				tm.init_reset = null;

				self.dms.request('GET_OPERATING_MODE', {}, (gerr, d) => {
					if (self._gen != gen)
						return;

					if (!gerr && d?.mode != null && d.mode != dmsmod.OPMODE_OFFLINE)
						return step_opmode();

					stuck('the reset was acknowledged and the modem stayed on the bus');
				}, { no_recovery: true });
			});
		});
	};

	// FCC RF unlock: laptop-SKU modems (Lenovo/Dell/HP Quectel EM1xx, Foxconn
	// SDX55/SDX62, DW5821e-class) accept set-online but STAY in (persistent)
	// low power until an FCC authentication message. Config `option fcc_auth`:
	//   unset/'auto'  try 'dms' then 'foxconn' when the modem stays low-power
	//   'off'         never try
	//   'dms' | 'foxconn[:<magic>]' | 'foxconn2:<string>:<number>'  explicit
	// Modems without the lock answer GET_OPERATING_MODE with online on the
	// first pass and never see an FCC message.
	let fcc_variants = () => {
		let o = self.config.fcc_auth;

		if (o == null || o == '' || o == 'auto')
			return [ [ 'dms', null ], [ 'foxconn', 0 ] ];

		if (o == 'off' || o == '0' || o == 'none')
			return [];

		let p = split(sprintf('%s', o), ':');

		if (p[0] == 'foxconn')
			return [ [ 'foxconn', (p[1] != null && p[1] != '') ? +p[1] : 0 ] ];

		if (p[0] == 'foxconn2')
			return [ [ 'foxconn2', { string: p[1] ?? '', number: +(p[2] ?? 0) } ] ];

		if (p[0] == 'dms')
			return [ [ 'dms', null ] ];

		log('warn', sprintf('unknown fcc_auth value %J — treating as auto', o));
		return [ [ 'dms', null ], [ 'foxconn', 0 ] ];
	};

	// `then` (default: settle, then the SIM steps) runs once the modem is
	// online or the FCC variants are used up — the wake of a radio held at
	// init passes its own (fcc_verify below).
	verify_online = (fcc_idx, then) => {
		then ??= () => tm.settle = uloop.timer(self.timing.settle, step_simslot);

		self.dms.request('GET_OPERATING_MODE', {}, (err, d) => {
			let mode = err ? null : d?.mode;

			// unsupported query or already online -> settle and continue
			// (settle after mode change; old dialer: sleep 2)
			if (mode == null || mode == dmsmod.OPMODE_ONLINE)
				return then();

			let locked = (mode == dmsmod.OPMODE_LOW_POWER ||
			              mode == dmsmod.OPMODE_PERSISTENT_LOW_POWER ||
			              mode == dmsmod.OPMODE_MODE_ONLY_LOW_POWER);

			let variants = fcc_variants();

			if (!locked || fcc_idx >= length(variants)) {
				log('warn', sprintf('modem stays in %s after set-online%s — continuing',
					dmsmod.OPMODE_NAMES[sprintf('%d', mode)] ?? sprintf('opmode %d', mode),
					(locked && length(variants)) ? ' (FCC authentication did not release it)' : ''));
				return then();
			}

			let variant = variants[fcc_idx][0], magic = variants[fcc_idx][1];

			log('notice', sprintf('RF locked (%s) — trying FCC authentication (%s)',
				dmsmod.OPMODE_NAMES[sprintf('%d', mode)] ?? sprintf('opmode %d', mode), variant));

			qmi_backend.fcc_auth(self.dms, variant, magic, (ferr) => {
				if (ferr) {
					log('info', sprintf('FCC authentication (%s) not accepted: %J', variant, ferr));
					return verify_online(fcc_idx + 1, then);
				}

				log('notice', sprintf('FCC authentication accepted (%s) — going online', variant));
				self._opmode_set('online', () => verify_online(fcc_idx + 1, then));
			});
		}, { no_recovery: true });
	};

	// assert the configured physical SIM slot (option sim_slot, 0 = leave
	// as-is) before touching the SIM — a switch re-initializes the SIM stack
	step_simslot = () => {
		// -1: a bound card to look for, its slot known once the list is read
		let want = sim.boot_slot(self, null).slot;

		if (!want || !self.uim)
			return step_sim();

		sim.slot_status(self, (err, slots) => {
			// AND AN INFERRED ROW IS NOT A SLOT MAP. sim.slot_status answers
			// with one addressable card when the modem cannot enumerate, which
			// is right for the status page and wrong here: acting on it would
			// send a slot switch to a modem whose slot support we have just
			// established does not answer. Same outcome as the error branch
			// above.
			if (err || !sim.enumerated(slots)) {
				log('info', (want > 0)
					? sprintf('sim_slot %d configured but slot status unsupported, continuing', want)
					: 'an interface is bound to a card, but slot status is unsupported — continuing on the active one');
				return step_sim();
			}

			let pick = sim.boot_slot(self, slots);

			want = pick.slot;

			if (!(want > 0))
				return step_sim();

			let cur = filter(slots, (s) => s.active)[0];

			if (cur?.physical == want)
				return step_sim();

			log('notice', sprintf('switching to SIM slot %d (active: slot %d) — %s',
				want, cur?.physical ?? 0, pick.why));

			sim.switch_slot(self, want, (serr) => {
				if (serr)
					log('warn', sprintf('sim slot switch failed: %J', serr));

				// slot changed -> a different eUICC may be present (the CA backend
				// is a modem capability, not card-bound, so it is not reset here)
				backend.reset(self, '_esim_be', '_apdu_be');
				tm.settle = uloop.timer(self.timing.sim_settle, step_sim);
			});
		});
	};

	// match the per-SIM override (config wwand_sim) BEFORE unlock so its pincode is
	// used. The MF-level ICCID is readable on a locked card; the extra read only
	// runs when overrides are configured.
	let resolve_active_sim = (next) => {
		self.active_sim = null;

		let sims = self.config?.sims;

		if (!sims || !length(sims))
			return next();

		sim.read_iccid(self, (iccid) => {
			if (iccid) {
				self.active_sim = match_sim_override(iccid, null);

				if (self.active_sim)
					log('notice', sprintf('SIM %s matched a configured wwand_sim (per-SIM pin/apn)', iccid));
			}

			next();
		});
	};

	// Resume the init chain at the SIM step, for a modem that stopped in
	// SIM_BLOCKED because there was no card, or none that answered — and now
	// there is one: a remote SIM offered after the init ran (wwand-rsim, a
	// modem with an empty local slot), a card inserted later. The clients are
	// still there, so this is the SIM step and what follows, not a restart.
	// A PIN/PUK block stays terminal: a new card is not what it waits for.
	self.retry_sim = function() {
		let why = self.sim_block?.reason;

		if (self.state != 'SIM_BLOCKED' || (why != 'no_sim' && why != 'card_error'))
			return false;

		log('notice', sprintf('a card arrived after the SIM step stopped (%s) — resuming from there', why));
		// the "no usable card" marker suppresses EF reads (sim.uc unlock_uim);
		// it described the card that was not there
		self._no_card = false;
		step_sim();
		return true;
	};

	step_sim = () => {
		self.set_state('SIM_UNLOCK');
		resolve_active_sim(() => sim.unlock(self, (err, status) => {
			if (err?.blocked) {
				// an EMPTY slot has no card to identify: reading EF-ICCID and
				// EF-IMSI off it just yields two UIM errors and a `sim blocked:
				// imsi ?, iccid ?` that names neither the card nor the reason.
				// Say what is actually wrong instead. (BPi-R4 bring-up with no
				// SIM inserted — the log read like a fault.)
				if (err.reason == 'no_sim') {
					log('err', 'no SIM card present');
					sim_block(err);
					return;
				}

				// card present but unusable — name the modem's own reason
				// rather than reading EFs off a card that answers nothing.
				if (err.reason == 'card_error') {
					// With a reader card active the local slots report
					// card_error — their view of a card that is not there
					// (HW-observed RG502Q-EA, 2026-11-14): the reader session
					// IS the card, so adopt its identity and continue.
					if (self.reader_card) {
						log('notice', 'sim: UIM reports card_error but a reader card is active — adopting reader identity');
						return step_identity();
					}

					log('err', sprintf('SIM card not responding: %s%s',
						err.card_error ?? 'unknown',
						err.card_error_code == 3
							? ' — check the card is the right way round and fully seated'
							: ''));
					sim_block(err);
					return;
				}

				// identify the card before going terminal so the log says *which*
				// SIM tripped the PIN guard. EF-IMSI is PIN-protected (may read null
				// on a locked card); the MF-level ICCID is readable regardless.
				sim.read_identity(self, (id) => {
					self.info.imsi = id.imsi;
					self.info.iccid = id.iccid;
					self.info.msisdn = id.msisdn;

					log('err', sprintf('sim blocked: imsi %s, iccid %s',
						id.imsi ?? '?', id.iccid ?? '?'));

					sim_block(err);
				});
				return; // terminal until reload
			}

			if (err)
				return fail('sim', err);

			log('notice', sprintf('sim: %s%s', status.status,
				(status.pin1_state != null)
					? sprintf(' (pin1 state %d, %d retries left)', status.pin1_state, status.pin1_retries)
					: ''));

			// remember the PIN-lock state for status() / LuCI. QMI UIM pin1_state:
			// 1/2 = enabled (not-/verified), 3 = disabled, 4/5 = (perm-)blocked.
			if (status.pin1_state != null)
				self.pin1 = {
					state: status.pin1_state,
					retries: status.pin1_retries,
					enabled: (status.pin1_state == 1 || status.pin1_state == 2),
				};

			step_identity();
		}));
	};

	// card identity, logged like the old proto handler did after unlock
	step_identity = () => {
		sim.read_identity(self, (id) => {
			self.info.imsi = id.imsi;
			self.info.iccid = id.iccid;
			self.info.msisdn = id.msisdn;

			log('notice', sprintf('imsi %s, iccid %s, msisdn %s',
				id.imsi ?? '?', id.iccid ?? '?', id.msisdn ?? '?'));

			// late per-SIM match: the pre-unlock matcher only saw the ICCID. Now the
			// IMSI is readable, accept an explicit `option imsi` (or an IMSI put in
			// the iccid field) so the carrier bundle still applies. Runs BEFORE
			// step_attach_profile so the LTE attach APN honors it too. PIN overrides
			// still need `option iccid` (the PIN was consumed before this point).
			if (!self.active_sim && id.imsi) {
				self.active_sim = match_sim_override(null, id.imsi);

				if (self.active_sim)
					log('notice', sprintf(
						'SIM imsi %s matched a configured wwand_sim (per-SIM apn/credentials; PIN overrides need option iccid)',
						id.imsi));
			}

			step_confnet();
		});
	};

	step_confnet = () => {
		self.set_state('CONFIGURE_NET');

		// now that the SIM is unlocked (before registration): a second debug dump
		// WITH the SIM/network identity (the pre-radio one at SET_OPMODE runs
		// before SIM unlock), then restore the configured preferred-PLMN list
		// (per-SIM wins over per-modem). Best-effort; failures logged, init proceeds.
		sim.log_preradio(self, log, () => sim.restore_preferred_plmn(self, log, () => step_confnet_apply()));
	};

	// `option nr5g_mode` first (QMI, else AT — modem_common.apply_nr5g_mode),
	// then the modes, RAT order and PLMN in one SSP write
	step_confnet_apply = () => modem_common.apply_nr5g_mode(self, self.nas, log, step_confnet_modes);

	step_confnet_modes = () => {
		let mask = qmi_backend.parse_modes(self.config.modes);
		let order = nasmod.rat_order_ids(self.config.rat_order);
		let sel = null;

		// `option mnc '030'` and `option mnc '30'` are different operators and
		// both become the integer 30 — so the width the config string carries
		// has to travel with it (libqmi 1.38, Set System Selection Preference
		// input 0x1A). Without it a configured 3-digit MNC was ambiguous on
		// every single init, not just on a manual ubus call.
		let sel_width = 2;

		if (self.config.mcc && self.config.mnc) {
			sel_width = modem_common.mnc_width(self.config.mnc);
			sel = {
				mode: nasmod.NETWORK_SELECTION_MANUAL,
				mcc: +self.config.mcc,
				mnc: +self.config.mnc,
			};
		}

		// preserved: never reset modes/PLMN to defaults when unset
		if (mask == null && order == null && !sel)
			return step_apply_init_reset(step_validate);

		let args = {};

		if (mask != null)
			args.mode_preference = mask;

		if (order != null)
			args.acquisition_order = order;

		if (sel) {
			args.network_selection = sel;
			args.mnc_pcs_digit = (sel_width == 3) ? 1 : 0;
		}

		let attempt;

		attempt = (tries) => {
			self.nas.request('SET_SYSTEM_SELECTION_PREFERENCE', args, (err) => {
				if (err) {
					if (tries < MODES_TRIES)
						return attempt(tries + 1);

					log('warn', sprintf('failed to set system selection: %J', err));
					emit('modes_failed', { err: err });
				} else if (self._init_resets && modem_quirks.for_model(self.info?.model).settings_deferred) {
					// batched: push a reason, step_apply_init_reset issues ONE
					// reset at the end so the deferred values actually apply
					push(self._init_resets, 'system selection preference');
				} else if (args.acquisition_order != null) {
					// checked against the read validate makes next (config_check
					// rat_order_learn) — not on a deferred firmware above, which
					// holds the old order until its reset
					self._rat_order_sent = args.acquisition_order;
				}

				step_apply_init_reset(step_validate);
			});
		};

		// idempotency guard: read the live preference and drop whatever matches —
		// the boot path must not bounce the radio for values NV already carries.
		// The manual-PLMN target is not readable here (the GET carries only the
		// selection TYPE, and registration is not up yet at CONFIGURE_NET), so a
		// configured manual selection is conservatively (re-)applied.
		self.nas.request('GET_SYSTEM_SELECTION_PREFERENCE', {}, (gerr, cur) => {
			if (!gerr && cur) {
				if (args.mode_preference != null && cur.mode_preference == args.mode_preference) {
					log('info', sprintf('network modes "%s" already set — skipping', self.config.modes));
					delete args.mode_preference;
				}

				if (args.acquisition_order != null &&
				    nasmod.rat_order_holds(cur.acquisition_order, args.acquisition_order)) {
					log('info', sprintf('RAT order "%s" already set — skipping', self.config.rat_order));
					delete args.acquisition_order;
				}
				else if (args.acquisition_order != null && type(cur.acquisition_order) == 'array' &&
				         !nasmod.rat_order_writable(cur.acquisition_order)) {
					// reported by validate (config_check rat_order_warnings)
					log('warn', sprintf('RAT order "%s" not written: the modem\'s order %J has slots QMI cannot name',
						self.config.rat_order, nasmod.rat_order_names(cur.acquisition_order)));
					delete args.acquisition_order;
				}
				else if (args.acquisition_order != null && config_check.rat_order_kept(self)) {
					// the firmware drops a written order (config_check
					// rat_order_learn); validate reports it
					delete args.acquisition_order;
				}
			}

			if (!length(keys(args)))
				return step_apply_init_reset(step_validate);

			// permanent, as the settings editor writes the same values
			// (netsel_ops): left out, the firmware picks the duration, and
			// libqmi 1.38 documents no default — on one that keeps it only
			// until the power cycle, the modem starts without wwand on
			// whatever it held before (QmiNasChangeDuration, qmi-enums-nas.h)
			args.change_duration = 1;

			if (args.mode_preference != null)
				log('notice', sprintf('setting network modes "%s" (mask 0x%02x)', self.config.modes, args.mode_preference));

			if (args.acquisition_order != null)
				log('notice', sprintf('setting RAT order "%s" (modem had %s)', self.config.rat_order,
					join(',', nasmod.rat_order_names(cur?.acquisition_order)) || '?'));

			if (args.network_selection)
				log('notice', sprintf('setting manual PLMN %d/%02d', sel.mcc, sel.mnc));

			attempt(1);
		});
	};

	// runtime config validation: confirm the LIVE modem reflects config + per-model
	// quirks, recording mismatches in self.config_warnings (ubus + log). Non-fatal;
	// complements config.uc's static parse-time warnings.
	step_validate = () => self.validate_config(() => step_attach_profile());

	// program the LTE attach profile BEFORE registration so the autonomous
	// attach uses the right APN + IP family. On a change, cycle the radio so an
	// in-flight attach with the stale profile re-runs. See context.uc
	// ensure_attach_profile / the EMM #33 IPv4-only-attach finding.
	//
	// Which profile that is, the modem says (its LTE attach PDN list,
	// qmi_backend.attach_index) — read first, because the attach owner is the
	// interface that dials THAT profile.
	let attach_profile_go;

	step_attach_profile = () => {
		if (!self.wds_cfg)
			return attach_profile_go();

		qmi_backend.attach_index(self.wds_cfg, (ix, known, cancelled) => {
			if (cancelled)
				return;

			if (self.attach_index != ix)
				log(known ? 'info' : 'debug', sprintf('attach profile: %d (%s)', ix,
					known ? 'the modem\'s LTE attach PDN list' : 'no attach list from this firmware — 1'));

			self.attach_index = ix;
			attach_profile_go();
		});
	};

	attach_profile_go = () => {
		let ctx = modem_common.attach_owner(self.contexts);

		// no interface bound yet: the first one to bind programs it
		// (modem_common attach_context) — said, because a skipped attach is
		// otherwise invisible in the log
		if (!ctx) {
			log('notice', 'attach profile: no interface bound yet — programmed when the first one binds');
			self._attach_pending = true;
			return step_register();
		}

		if (!ctx.ensure_attach_profile || !self.dms)
			return step_register();

		ctx.ensure_attach_profile(self.attach_index ?? 1, (changed) => {
			if (!changed)
				return step_register();

			// parked (a plugin's hold at init): the attach runs with the new
			// profile when the radio is woken — a cycle ending online here
			// would register behind the park's back
			if (self.lowpower_parked || self._plugin_held)
				return step_register();

			log('notice', 'attach profile changed, cycling radio to re-attach');
			self._opmode_set('low_power', () => {
				tm.settle = uloop.timer(self.timing.settle, () => {
					self._opmode_set('online', () => {
						tm.settle = uloop.timer(self.timing.settle, step_register);
					});
				});
			});
		});
	};

	step_register = () => {
		self.set_state('REGISTERING');
		self.reg_detail = null;

		// last_reject is NOT cleared here: a reject that costs a registered
		// modem its registration arrives before the serving-system change
		// that runs this step, and it is the cause to show while the modem
		// searches. It ends with the next registration or the teardown.
		self._arm_nas_event_report();
		self._arm_nas_indications();
		self._arm_wds_indications();

		self.nas.request('REGISTER_INDICATIONS', {
			serving_system_events: 1,
			signal_info: 1,
			network_time: 1,
		}, (err) => {
			// A teardown destroys the NAS client and reports `cancelled` here
			// SYNCHRONOUSLY. Everything below arms fresh timers — after
			// teardown's timer-cancellation pass has already run — and issues
			// GET_SERVING_SYSTEM on the dying client. A cancellation is not a
			// modem that "lacks this message".
			if (err?.error == 'cancelled')
				return;

			// some modems lack this; fall back to the initial query result
			if (err)
				log('warn', sprintf('register indications failed: %J', err));

			// early probe: surface a reject cause / limited service within seconds
			// (an attach reject e.g. #33 shows up almost immediately once the modem
			// camps) instead of only at the full 240s timeout. Parked in tm so
			// teardown cancels it.
			tm.probe = uloop.timer(self.timing.regdetail_probe ?? 12000, () => {
				tm.probe = null;

				if (self.state != 'REGISTERING')
					return;

				self.collect_regdetail((d) => {
					if (self.state == 'REGISTERING' && d &&
					    (d.reject_text != null || d.reject_cause != null))
						log('warn', (d.reject_from_ceer && d.reject_cause == null)
							? sprintf('not registered yet; the modem\'s last error report (AT+CEER): %s%s', d.reject_text,
								d.limited ? ' [limited service]' : '')
							: sprintf('registration rejected: %s%s',
								d.reject_text ?? sprintf('reject cause %d', d.reject_cause),
								d.limited ? ' [limited service]' : ''));
				});
			});

			let reg_timeout;

			reg_timeout = () => {
				if (self.state != 'REGISTERING')
					return;

				// parked on purpose (a plugin's hold at init): not registered
				// because the radio is off, not a fault — failing here would
				// walk the recovery ladder over a modem doing as told. Waits
				// on: the timer re-arms, so a woken modem still times out.
				// Held but not parked (the modem refused low power) waits
				// too: a registration is not wanted, and the ladder's cycles
				// end online.
				if (self.lowpower_parked || self._plugin_held) {
					tm.reg = uloop.timer(self.timing.reg_timeout, reg_timeout);
					return;
				}

				// surface WHY we're still not registered before failing — EMM
				// reject cause / limited service (see reg #33 attach finding)
				self.collect_regdetail((d) => {
					if (d && (d.reject_text != null || d.reject_cause != null))
						log('warn', sprintf('not registered: %s%s',
							d.reject_text ?? sprintf('reject cause %d', d.reject_cause),
							d.limited ? ' [limited service]' : ''));

					fail('registration_timeout', { reg: self.reg, detail: d });
				});
			};

			tm.reg = uloop.timer(self.timing.reg_timeout, reg_timeout);

			self.nas.request('GET_SERVING_SYSTEM', {}, (e2, d2) => {
				if (!e2)
					self._update_serving(d2);
			});
		}, { no_recovery: true });
	};

	// register() is re-entered by _update_serving when registration is lost
	// while READY (transient dereg -> back to the REGISTERING wait)
	// fcc_verify(cb): the init's set-online check and FCC unlock, for a
	// radio switched online later (the wake of a hold at init); cb() when
	// done, whatever the outcome — the init continues on a lock it could
	// not release as well, with a warning.
	return { begin: () => step_sync(0), register: () => step_register(),
	         fcc_verify: (cb) => verify_online(0, cb) };
};
