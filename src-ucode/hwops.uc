// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — hardware reset/repower daemon ops, kept apart from daemon.uc.
// install() attaches the ubus-facing methods onto the daemon `self` (same
// pattern as netsel_ops.uc); modem/context state stays on self.

'use strict';

import * as uloop from 'uloop';
import { once as timer_once } from 'wwand.timer';
import * as fs from 'fs';
import * as carrier from 'wwand.carrier_config';
import * as disc from 'wwand.discovery';

// A PCI modem left without a driver (discovery.pci_unbound_modems: its probe
// failed on a card that had not booted yet) gets a remove and a rescan once
// it has been seen so for PCI_REPROBE_GRACE seconds — time for its boot, and
// for a board helper that does the same at boot (the HP EliteBook's unlock
// package) — and again after each pause of PCI_REPROBE_BACKOFF, then never.
//
// THIS IS NOT THE FIRMWARE-RESET CASE ABOVE. There the driver stays bound
// (mtk_t7xx in t7xx_mode `reset`) and a rescan rarely helped; an unbound
// function is the narrow case a rescan does fix, and only it is touched.
const PCI_REPROBE_GRACE = 10;
const PCI_REPROBE_BACKOFF = [ 10, 30, 90 ];

// AN MHI MODEM HELD IN ITS BOOTLOADER NEEDS A SOC RESET FIRST, AND NO HOST.
//
// mhi-pci-generic powers up only a device in PBL or mission mode, never in
// SBL (MHI_POWER_UP_CAPABLE, drivers/bus/mhi/host/internal.h:77, 6.18.55), so
// a modem that reached SBL before its probe — after an ACPI _RST, which the
// PCI core tries first where the firmware has one — is refused ("SECONDARY
// BOOTLOADER is not a valid EE for power on", probe -5), and it STAYS in SBL:
// a remove and rescan, a driver bind minutes later, a warm reboot all find it
// there. What brought it back: the MHI SoC reset request (bit 0 at 0xb0,
// internal.h:15-16) written while NO driver was bound, and a probe 60 s
// later, which found it in mission mode. The same reset with the failed
// controller still bound ended in SBL again (T99W175 on the HP EliteBook,
// three runs, 2026-12-04). A function that does not answer like an MHI
// register block (all ones: a card that has not booted yet, the case above;
// or another kind of modem) gets the plain remove and rescan.
const MHIVER = 0x08;            // drivers/bus/mhi/common.h:15, 6.18.55
const BHIOFF = 0x28;
const MHI_SOC_RESET_REQ = 0xb0;
const MHI_SOC_BOOT_WAIT = 60;

// ...and the same modem while mhi-pci-generic STILL HOLDS it. A PCI reset
// (the kernel's own recovery ends in one, pci_generic.c:1299, 6.18.55; so does
// `echo 1 > reset`) keeps the driver bound when the power-up after it is
// refused, so the function never shows up as unbound. Its execution
// environment says it: BHI_EXECENV (BHI + 0x28, common.h:52) reads SBL (1;
// enum mhi_ee_type, mhi.h:125) for good. A booting modem passes through SBL
// too, so only one seen there for MHI_SBL_STUCK seconds in a row is released
// (unbound), which hands it to the path above.
const BHI_EXECENV = 0x28;
const MHI_EE_SBL = 1;
const MHI_SBL_STUCK = 30;
const MHI_DRIVER = 'mhi-pci-generic';
// the longest the re-probe holds the daemon's vanish escalation off: the SBL
// wait, the SoC reset's boot and three tries with their pauses, with room
const PCI_RECOVERING_MAX = 600;

// HOW A MODEM COMES BACK FROM ITS OWN REBOOT DEPENDS ON ITS BUS.
//
// A USB modem leaves the bus and enumerates again by itself; nothing to do.
// A PCIe modem never leaves the bus, so its kernel driver has to notice the
// reboot and bring the function back — and mtk_t7xx (Fibocom FM350-GL) does
// that through ACPI, its FLDR path calling `_RST` and its PLDR path
// `MRST._RST` (t7xx_modem_ops.c:195-210, 6.18.55), which a desktop board with
// an M.2 adapter may not have. There the driver logs "_RST method not found"
// and stays in t7xx_mode `reset` for good, every MBIM write failing with
// ENODEV (HW-seen after AT+CFUN=1,1). Any reboot of the modem takes that
// path — it raises the RGU interrupt, whose handler calls the ACPI reset
// (t7xx_rgu_isr_thread -> t7xx_reset_device_via_pmic, t7xx_modem_ops.c:220-237,
// 6.18.55) — so a reset-line pulse ends the same way.
//
// NOTHING IN SOFTWARE BRINGS IT BACK RELIABLY. A PCI remove + rescan worked in
// two of six measured tries (a single one at 60 s after the reboot; one at
// 108 s after an earlier one at 10 s) and failed at 8+50 s, 71+113 s, 170 s and
// 176 s with "read poll timeout -110" or the driver stuck in `reset`; a bus
// reset and a driver rebind failed too, and the modem was lost until the box
// was power-cycled (ASRock J3455M, FM350-GL 81600.0000.00.29.23.06_GC,
// 2026-11-30). So the reboot is AVOIDED rather than repaired: such a modem's
// backend answers a reset with a radio cycle (modem_mbim.uc self.reset), and
// no reset line is pulsed for it.
//
// No `acpi` in reset_method means the PCI core found no device `_RST`; it
// cannot show `MRST._RST`. The check stays on the safe side of that: a board
// whose PLDR path would have worked loses only the full reset.
//
// Returns why a firmware reset would strand the modem, or null.
export function firmware_reset_strands(bus)
{
	if (bus?.bus == 'pci' && bus.driver == 'mtk_t7xx' &&
	    index(bus.reset_method ?? [], 'acpi') < 0)
		return sprintf('mtk_t7xx on PCI %s has no ACPI _RST to bring the modem back from a firmware reset', bus.bdf ?? '?');

	return null;
};


export function install(self, o)
{
	let log = o.log;

	// effects of the PCI re-probe, injectable for the tests
	let pfx = o.pci_fx ?? {
		unbound: () => disc.pci_unbound_modems(),
		bound: (bdf) => fs.readlink(sprintf('/sys/bus/pci/devices/%s/driver', bdf)) != null,
		write: (p, v) => fs.writefile(p, v) != null,
		timer: (ms, fn) => timer_once(ms, fn),
		now: () => time(),
		// one 32-bit register in BAR0's first page (wwand_io pci_bar0_u32):
		// read, or written and read back; null when it cannot be accessed
		// (also on a wwand_io.so that predates the function)
		// the functions mhi-pci-generic holds
		mhi_bound: () => map(fs.glob(sprintf('/sys/bus/pci/drivers/%s/[0-9a-f]*:*', MHI_DRIVER)) ?? [],
			(p) => fs.basename(p)),
		bar0: (bdf, off, val) => {
			let io = require('wwand_io');

			if (type(io?.pci_bar0_u32) != 'function')
				return null;

			return (val == null) ? io.pci_bar0_u32(bdf, off) : io.pci_bar0_u32(bdf, off, val);
		},
	};
	let reprobe = {};      // bdf -> { first, tries, next, gave_up, pending, soc }

	// the re-probe's own timers (a remove, a rescan), kept so a daemon that
	// stops does not touch the bus afterwards (cancel_reset_fallbacks)
	let pci_timers = [];
	let arm = (ms, fn) => {
		let t;
		t = pfx.timer(ms, () => {
			pci_timers = filter(pci_timers, (x) => x !== t);
			fn();
		});

		if (t != null)
			push(pci_timers, t);
	};

	// BAR0 answers like an MHI register block: MHI major version 1, and a BHI
	// offset inside the first page (0x100 on the T99W175). A card that reads
	// all ones, or a modem of another kind, does not.
	let is_mhi = (bdf) => {
		let ver = pfx.bar0?.(bdf, MHIVER);
		let bhi = pfx.bar0?.(bdf, BHIOFF);

		// ...with room for BHI_EXECENV inside that page
		return ver != null && (ver & 0xff00ffff) == 0x01000000 &&
			bhi != null && bhi > 0 && bhi + BHI_EXECENV + 4 <= 0x1000 && !(bhi & 3);
	};

	let sbl_since = {};     // bdf -> first tick seen bound and in SBL

	// the execution environment of an MHI function, null when it does not
	// answer like one
	// (read-only registers the driver polls itself, mhi_get_exec_env)
	let mhi_ee = (bdf) => {
		if (!is_mhi(bdf))
			return null;

		let bhi = pfx.bar0(bdf, BHIOFF);

		return (bhi != null) ? pfx.bar0(bdf, bhi + BHI_EXECENV) : null;
	};

	// the SoC reset request; false when the register could not be written
	let soc_reset = (bdf) => pfx.bar0(bdf, MHI_SOC_RESET_REQ, 1) != null;

	let rescan_later = (st, bdf, secs) => {
		st.pending = true;
		arm(secs * 1000, () => {
			if (!pfx.write(sprintf('/sys/bus/pci/devices/%s/remove', bdf), '1')) {
				st.pending = false;
				return;
			}

			arm(1000, () => {
				st.pending = false;
				pfx.write('/sys/bus/pci/rescan', '1');
			});
		});
	};

	// see MHI_SBL_STUCK: a bound function held in SBL is unbound, gets the SoC
	// reset at once and its remove and rescan once it has booted. Done here
	// rather than left to the unbound list below, which filters by class and
	// might not list it; if the probe fails again it is listed there and
	// continues with its next try.
	let release_stuck = (now) => {
		let bound = {};

		for (let bdf in pfx.mhi_bound?.() ?? []) {
			bound[bdf] = true;

			if (mhi_ee(bdf) != MHI_EE_SBL) {
				delete sbl_since[bdf];
				continue;
			}

			sbl_since[bdf] ??= now;

			if (now - sbl_since[bdf] < MHI_SBL_STUCK)
				continue;

			delete sbl_since[bdf];
			log('warn', sprintf('PCI modem %s is held in its secondary bootloader for %d s and %s refuses it there: releasing it for a SoC reset',
				bdf, MHI_SBL_STUCK, MHI_DRIVER));

			if (!pfx.write(sprintf('/sys/bus/pci/drivers/%s/unbind', MHI_DRIVER), bdf)) {
				log('warn', sprintf('PCI modem %s: unbind failed', bdf));
				continue;
			}

			let st = reprobe[bdf] = { first: now, tries: 1, next: now + MHI_SOC_BOOT_WAIT + PCI_REPROBE_BACKOFF[0] };

			if (!soc_reset(bdf)) {
				log('warn', sprintf('PCI modem %s: the SoC reset could not be written; removing it and scanning the bus again', bdf));
				rescan_later(st, bdf, 1);
				continue;
			}

			log('warn', sprintf('PCI modem %s: SoC reset requested, re-probe in %d s', bdf, MHI_SOC_BOOT_WAIT));
			rescan_later(st, bdf, MHI_SOC_BOOT_WAIT);
		}

		for (let bdf in keys(sbl_since))
			if (!bound[bdf])
				delete sbl_since[bdf];
	};

	// A PCI function this re-probe is working on, so the daemon's own
	// escalation for a vanished modem (a board power cycle) waits for it: on
	// the HP EliteBook that cycle leaves an SBL-held modem off the bus for good
	// (2026-12-04), where the SoC reset brings it back. False once given up.
	// Bounded by PCI_RECOVERING_MAX from the first sight, whatever the state
	// says: a function that never reappears in either list must not hold
	// that escalation off for good.
	self.pci_recovering = function(bdf) {
		let st = reprobe[bdf ?? ''];
		let since = st?.first ?? sbl_since[bdf ?? ''];

		return since != null && !st?.gave_up && pfx.now() - since < PCI_RECOVERING_MAX;
	};

	// called from the daemon's 10 s tick (daemon.uc); see PCI_REPROBE_GRACE
	self.pci_reprobe_tick = function() {
		let now = pfx.now();
		let seen = {};

		release_stuck(now);

		for (let d in pfx.unbound() ?? []) {
			seen[d.bdf] = true;

			let st = reprobe[d.bdf];

			if (!st) {
				st = reprobe[d.bdf] = { first: now, tries: 0, next: now + PCI_REPROBE_GRACE };
				log('info', sprintf('PCI modem %s (%s) has no driver', d.bdf, d.id));
			}

			if (now < st.next)
				continue;

			if (st.tries >= length(PCI_REPROBE_BACKOFF)) {
				if (!st.gave_up) {
					st.gave_up = true;
					log('warn', sprintf('PCI modem %s (%s) still has no driver after %d re-probes; leaving it (an unsupported device id, or a card that needs a power cycle)',
						d.bdf, d.id, st.tries));
				}

				continue;
			}

			// an MHI modem: the SoC reset first, with no driver bound, and the
			// re-probe once it has booted (see MHI_SOC_BOOT_WAIT)
			if (!st.soc && is_mhi(d.bdf)) {
				st.soc = true;

				if (soc_reset(d.bdf)) {
					st.next = now + MHI_SOC_BOOT_WAIT;
					log('warn', sprintf('PCI modem %s (%s) answers as an MHI device without a driver: SoC reset requested, re-probe in %d s',
						d.bdf, d.id, MHI_SOC_BOOT_WAIT));
					continue;
				}

				log('warn', sprintf('PCI modem %s: the SoC reset could not be written; re-probing without it', d.bdf));
			}

			st.soc = false;
			st.next = now + PCI_REPROBE_BACKOFF[st.tries];
			st.tries++;
			log('warn', sprintf('PCI modem %s (%s) has no driver (its probe failed): removing it and scanning the bus again (%d of %d)',
				d.bdf, d.id, st.tries, length(PCI_REPROBE_BACKOFF)));

			if (!pfx.write(sprintf('/sys/bus/pci/devices/%s/remove', d.bdf), '1')) {
				log('warn', sprintf('PCI modem %s: remove failed', d.bdf));
				continue;
			}

			// a second for the removal to settle before the scan
			st.pending = true;
			arm(1000, () => {
				st.pending = false;
				pfx.write('/sys/bus/pci/rescan', '1');
			});
		}

		// Off the list. Forgotten only once it HAS its driver: between our
		// remove and the rescan it is off the bus, and so is a card the rescan
		// did not find again; forgetting either would give it a fresh grace
		// and three more tries every time it came back, without end.
		for (let bdf in keys(reprobe))
			if (!seen[bdf] && !reprobe[bdf].pending && pfx.bound(bdf)) {
				if (reprobe[bdf].tries)
					log('info', sprintf('PCI modem %s has its driver now', bdf));

				delete reprobe[bdf];
			}
	};
	let check_modem = o.check_modem;
	let board = o.board;
	let board_gpio_ok = o.board_gpio_ok;

	// pending reset-line fallbacks, by modem: a daemon that stops (also the
	// non-destructive stop_local, which leaves the modem objects running)
	// must not pulse hardware a second later, and a newer modem_reset
	// replaces an older request's fallback rather than adding a second one
	let fallback_timers = {};

	self.cancel_reset_fallbacks = function() {
		for (let ref, t in fallback_timers)
			t?.cancel?.();

		fallback_timers = {};

		// ...and a pending PCI remove or rescan, likewise
		for (let t in pci_timers)
			t?.cancel?.();

		pci_timers = [];
	};

	// How long a soft reset gets to take the modem off the bus before the line
	// is pulsed: per modem `reset_fallback` (seconds), else 30 s. A rebooting
	// USB modem leaves the bus within seconds; the one measured here came
	// back after ~10 s (MikroTik board, reset line; daemon.uc, the comment
	// on the usb_repower rung). Defined BEFORE modem_reset: ucode resolves a
	// closure's lexical references at definition time.
	let fallback_ms = (entry) => {
		let s = +(entry.cfg?.reset_fallback ?? 0);

		return ((s > 0) ? s * 1000 : (o.reset_fallback_ms ?? 30000));
	};

	// Generic modem reset: the modem's OWN reset first (QMI DMS offline->reset,
	// MBIM passthrough-DMS/AT, NCM AT+CFUN=1,1), and the reset line (per-modem
	// `reset_gpio` or the board default) only as the fallback.
	//
	// WHY THAT ORDER. A pulse of the reset line cuts the modem off mid-write:
	// it gets no chance to flush its file system, and a modem's EFS/NV is
	// exactly what such a cut can corrupt (ddimension/openwrt-repo#4). Its own
	// reset is the graceful one. The line stays as the fallback for the case it
	// exists for — a modem whose control channel no longer acts on a reset:
	// pulsed at once when the soft reset is refused, and after `reset_fallback`
	// (default 30 s) when the modem acknowledged it but never dropped off the
	// bus, which a real reboot does. The recovery ladder's own hardware rung is
	// separate and unchanged (daemon usb_repower): it is reached because the
	// soft path has already failed.
	self.modem_reset = function(ref, cb) {
		fallback_timers[ref]?.cancel?.();
		delete fallback_timers[ref];

		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		let rg = entry.cfg?.reset_gpio ??
			(board_gpio_ok() ? board?.profile?.reset_gpio : null);
		let off = entry.cfg?.repower_time ? +entry.cfg.repower_time * 1000 : null;
		// NO LINE for a modem a firmware reset strands (firmware_reset_strands):
		// a pulse reboots the firmware just as AT+CFUN=1,1 does, and the modem
		// is lost until the box is power-cycled. Its backend answers the reset
		// with a radio cycle instead, and a refused one stays refused.
		let line = (rg && board && !firmware_reset_strands(entry.bus)) ? rg : null;

		let pulse = (why) => {
			log('warn', sprintf('modem %s: modem reset by GPIO %s pulse (%s)', ref, line, why));
			return board.reset_pulse(line, off);
		};

		let m = entry.modem;

		if (type(m?.reset) != 'function') {
			if (line && pulse('no soft reset on this backend'))
				return cb(null, { ok: true, resetting: true, action: 'gpio', gpio: line });

			return cb({ error: 'unsupported_on_backend' });
		}

		let absent0 = m._absent_count ?? 0;

		log('warn', sprintf('modem %s: admin-requested modem reset (backend)', ref));

		m.reset((err, res) => {
			if (err) {
				// refused or unanswered: the line is what is left
				if (line && pulse(sprintf('soft reset failed: %J', err)))
					return cb(null, { ok: true, resetting: true, action: 'gpio', gpio: line });

				return cb(err);
			}

			if (line) {
				let wait = fallback_ms(entry);
				// two statements, never `(o.timer ?? uloop.timer)(…)`: a called
				// parenthesized `??` with a member expression on the right
				// overwrites a neighbouring local — `wait` read back as NaN
				// below (docs/gotchas.md)
				let arm = o.timer ?? uloop.timer;

				fallback_timers[ref] = arm(wait, () => {
					delete fallback_timers[ref];

					let now = self.modems?.[ref];

					// rebooted: the modem object was replaced (hotplug), or it
					// went ABSENT since the reset was asked for
					if (now?.modem !== m || (m._absent_count ?? 0) > absent0)
						return;

					pulse(sprintf('no reboot within %d s of the soft reset', wait / 1000));
				});

				return cb(null, { ...res, action: 'backend', fallback_gpio: line,
					fallback_in: wait / 1000 });
			}

			cb(null, { action: 'backend', ...res });
		});
	};


	// The router is about to power down: tell every modem that has a way to
	// hear it (MBIM MS Host Shutdown, modem_mbim.host_shutdown), all at once,
	// and answer when they have or after `host_shutdown_ms` (default 1.5 s) —
	// a shutdown must never wait on a modem that does not answer. Called by
	// the init script's shutdown(), not by a stop: a wwand restart is not a
	// power-down, and the modem should not be told it is.
	// cb(null, { modems: { <ref>: { notified, error? } } })
	self.host_shutdown = function(cb) {
		let refs = filter(keys(self.modems ?? {}),
			(r) => type(self.modems[r]?.modem?.host_shutdown) == 'function');
		let out = {}, left = length(refs), done = false, timer = null;

		let finish = () => {
			if (done)
				return;

			done = true;
			timer?.cancel?.();

			for (let r in refs)
				out[r] = out[r] ?? { notified: false, error: 'timeout' };

			cb(null, { modems: out });
		};

		if (!left)
			return finish();

		let arm = o.timer ?? uloop.timer;

		timer = arm(o.host_shutdown_ms ?? 1500, finish);

		for (let r in refs) {
			let ref = r;

			self.modems[ref].modem.host_shutdown((err, res) => {
				// after the bound the answer has gone out; a late one changes nothing
				if (done)
					return;

				out[ref] = res ?? { notified: false, error: err?.error ?? 'failed' };

				if (res?.notified)
					log('notice', sprintf('modem %s: told the modem the host is shutting down', ref));

				if (--left == 0)
					finish();
			});
		}
	};

	// One text command over the modem's Intel USB Profile service: the USB
	// composition of Intel-lineage modems (Fibocom FM350 and the XMM line).
	// The commands are undocumented, so wwand passes the text through and
	// returns the answer — and, because a command here can change what the
	// modem presents on its next start, logs what was sent. Plain printable
	// ASCII up to 256 characters: an AT-like command, nothing that could
	// smuggle a control character into the modem's parser.
	// cb(err, { response })
	self.modem_usb_profile = function(ref, command, cb) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		if (type(command) != 'string' || !length(command) || length(command) > 256 ||
		    match(command, /[^\x20-\x7e]/))
			return cb({ error: 'invalid_command', detail: 'printable ASCII, 1 to 256 characters' });

		if (type(entry.modem?.usb_profile) != 'function')
			return cb({ error: 'unsupported_on_backend' });

		log('notice', sprintf('modem %s: USB profile command %J', ref, command));

		entry.modem.usb_profile(command, (err, text) =>
			err ? cb(err) : cb(null, { response: text }));
	};

	// Carrier configuration (MBN) over QMI PDC: what the modem runs, what else
	// it has, and selecting one. `op` = 'list' | 'get' | 'set' | 'auto'.
	//
	// A selection only takes effect after a modem reset, and the reply says so
	// rather than implying the radio changed underneath the caller — PDC reports
	// it as `pending` until then.
	self.modem_carrier_config = function(ref, op, id, cb) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		// A QUECTEL PICKS ITS OWN MBN AT BOOT while its AutoSel is on — by the
		// SIM, over whatever was selected (an RG500Q-EA came back on
		// ROW_Commercial after every reboot, ddimension/wwand#96). So a manual
		// `set` switches AutoSel off, or the choice would not survive the reset
		// it needs; `auto` switches it back on. Other vendors have no such
		// switch that wwand knows: nothing is sent there. k(note, state): note =
		// null or what went wrong, state = 'on' | 'off' | null; a failed switch
		// leaves the PDC selection standing.
		let quectel = !!match(entry.modem?.info?.manufacturer ?? '', /quectel/i);
		let autosel = (on, k) => {
			if (!quectel || !entry.modem?.at)
				return k(quectel ? 'no AT port to switch the modem\'s automatic MBN selection' : null, null);

			entry.modem.at.send(sprintf('AT+QMBNCFG="AutoSel",%d', on ? 1 : 0), (err) =>
				k(err ? sprintf('AT+QMBNCFG="AutoSel",%d failed: %s', on ? 1 : 0, err.error ?? err) : null,
				  err ? null : (on ? 'on' : 'off')),
				{ timeout: 5000 });
		};

		// AutoSel is the firmware's, not PDC's: no PDC service needed
		if (op == 'auto') {
			if (!quectel)
				return cb({ error: 'unsupported', detail: 'automatic MBN selection is a Quectel firmware switch (AT+QMBNCFG="AutoSel")' });

			return autosel(true, (note, state) => note
				? cb({ error: 'at', detail: note })
				: cb(null, { autosel: state, apply: 'modem_reset', note: 'the modem picks its MBN by the SIM from the next reset on' }));
		}

		// NO PDC IS NOT THE SAME AS NO ANSWER. MBIMEx v3 has a carrier
		// configuration of its own (MODEM_CONFIGURATION, ext cid 16), which
		// modem_mbim reads at init and keeps — reachable on a modem with no QMI
		// PDC service at all, which is exactly the case a PDC-only check
		// refuses outright.
		//
		// READ ONLY, and it says so: MBIM has a status and a name and no way to
		// SELECT a configuration. A `set` here is genuinely unavailable, and
		// answering it with the read would be worse than refusing.
		if (!entry.modem?.pdc) {
			let mc = entry.modem?.modem_config;

			if (mc != null && (op == 'get' || op == 'list')) {
				let one = { id: mc.name ?? '(unnamed)', description: mc.name ?? null,
				            status: mc.status, status_text: mc.status_text };

				return cb(null, (op == 'list')
					? { configs: [ one ], source: 'mbim', read_only: true }
					: { active: mc.name ?? null, status: mc.status,
					    status_text: mc.status_text, source: 'mbim', read_only: true });
			}

			return cb({ error: 'no_pdc',
			            detail: (mc != null && op == 'set')
			                ? 'this modem reports its carrier configuration over MBIM, which can read it but not select one — selecting needs the QMI PDC service'
			                : 'this modem has no QMI PDC service (carrier config unavailable)' });
		}

		if (op == 'list')
			return carrier.list(entry.modem, (err, l) =>
				err ? cb({ error: 'pdc', detail: err }) : cb(null, { configs: l }));

		if (op == 'get')
			return carrier.selected(entry.modem, (err, sel) =>
				err ? cb({ error: 'pdc', detail: err }) : cb(null, sel));

		if (op == 'set') {
			if (!id || id == '')
				return cb({ error: 'no_config_id' });

			return carrier.select(entry.modem, id, (err, r) => {
				if (err)
					return cb({ error: 'pdc', detail: err });

				autosel(false, (note, state) => {
					if (state)
						r.autosel = state;
					if (note)
						r.autosel_note = note;
					cb(null, r);
				});
			});
		}

		cb({ error: 'invalid_op', op: op });
	};

	// manual hardware repower (ubus modem_repower): reset-GPIO pulse when one
	// applies, else board power-cycle — both gated for multi-modem boxes.
	//
	// Deliberately NOT routed through recovery.usb_repower(), which refuses to
	// act on a modem that has never answered in the selected protocol. That rule
	// is about wwand escalating on its own evidence; a human pressing the button
	// is evidence of a different kind, and a modem that never answered is
	// exactly the one they are most likely to be trying to revive. Keep this
	// path direct — routing it through the primitive to "share the code" would
	// silently take the button away in the case it is for.
	// WHAT a repower would do, without doing it. Extracted so the status page
	// can show the operator which of the two hardware actions their box would
	// actually take — and extracted rather than reimplemented there, because a
	// second copy of this precedence is a second answer that drifts from the
	// first. repower_modem() below is its only other caller.
	self.repower_plan = function(ref) {
		if (!board)
			return { action: 'none', error: 'no_board_profile' };

		if (ref && !self.modems[ref])
			return { action: 'none', error: 'no_such_modem', ref: ref };

		let cfg = ref ? self.modems[ref].cfg : null;

		if (!cfg)
			for (let n, e in self.modems) { cfg = e.cfg; break; }

		// board defaults only when they unambiguously target this modem (see
		// board_gpio_ok): per-modem reset_gpio is the multi-modem path.
		let rg = cfg?.reset_gpio ?? (board_gpio_ok() ? board.profile?.reset_gpio : null);

		if (rg)
			return { action: 'reset_gpio', gpio: rg,
			         source: cfg?.reset_gpio ? 'modem' : 'board',
			         off_ms: cfg?.repower_time ? +cfg.repower_time * 1000 : null };

		if (!board_gpio_ok())
			return { action: 'none', error: 'multi_modem_needs_reset_gpio' };

		// `has_power` is REPORTED, not gated on. The old path simply called
		// power_cycle() and reported no_power_control when the call came back
		// false, and turning that into a precondition changed behaviour: a
		// board object without the flag (the test's, and any profile that does
		// not set it) stopped power-cycling at all. A plan describes the
		// intent; whether the pins are there is the board's answer to give.
		return { action: 'power_cycle', has_power: !!board.has_power,
		         off_ms: cfg?.repower_time ? +cfg.repower_time * 1000 : null };
	};

	self.repower_modem = function(ref) {
		let plan = self.repower_plan(ref);

		// the error SHAPE is preserved: the old path returned { error } alone
		// for the errors that carry no reference, and a consumer testing the
		// response shape would see a new `ref: null` member otherwise
		if (plan.error && plan.action == 'none')
			return plan.ref != null
				? { error: plan.error, ref: plan.ref }
				: { error: plan.error };

		let rg = (plan.action == 'reset_gpio') ? plan.gpio : null;
		let off = plan.off_ms;

		// say who pulsed: the recovery ladder logs its own line and modem_reset
		// logs 'admin-requested', but this path used to log nothing at all, so
		// an operator-triggered pulse was indistinguishable in the log from one
		// the ladder fired — which is exactly what has to be told apart when
		// two pulses overlap.
		if (rg) {
			log('warn', sprintf('modem %s: admin-requested repower (GPIO %s pulse)', ref ?? '-', rg));

			return board.reset_pulse(rg, off) ?
				{ ok: true, action: 'reset', gpio: rg } : { error: 'reset_gpio_unavailable' };
		}

		log('warn', sprintf('modem %s: admin-requested repower (board power cycle)', ref ?? '-'));

		return board.power_cycle(off) ?
			{ ok: true, action: 'power_cycle' } : { error: 'no_power_control' };
	};
};
