// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — AT command engine and AT port discovery.
//
// Replaces comgt/gcom: a serialized command queue over a raw tty with
// line assembly, echo filtering, OK/ERROR/+CME terminators and timeouts.
//
// The engine operates on a transport object { write(data), on_data(cb),
// drain(), close() } — open_transport() provides the real one (native
// wwand_io tty + uloop.handle), tests inject a fake.
//
// Port discovery order (find_tty):
//   1. explicit config override
//   2. board quirk table (integrated modems without usable USB ids)
//   3. atport.uc lookup: USB vid:pid + interface number -> AT role
//      (table generated from ModemManager port-type udev rules)
//   4. old heuristic: first ttyUSB sibling, sorted

'use strict';

import * as uloop from 'uloop';
import { once as timer_once } from 'wwand.timer';
import * as parse from 'wwand.atcmd_parse';

// the port table (225 devices) is the largest single module — loaded lazily
// on first use so daemon startup does not pay for it when no AT port exists
let atport = null;

function atport_table()
{
	atport = atport ?? require('wwand.atport');

	return atport;
}

const DEFAULT_TIMEOUT = 5000;
// how many written commands to remember for echo recognition. Deep enough that
// an echo which arrives a few exchanges late is still recognised, shallow enough
// that the list stays a glance rather than a search.
const ECHO_MEMORY = 16;

// boards whose integrated modem needs a fixed AT port (old
// proto_qmi_find_primary_serial_interface hardcodes)
const BOARD_TTYS = [
	{ prefix: 'zyxel,lte3301', tty: '/dev/ttyUSB2' },
	{ prefix: 'zyxel,nr7101',  tty: '/dev/ttyUSB2' },
];

// devices missing from the generated ModemManager table (atport.uc);
// verified on real hardware
const LOCAL_PORTS = {
	// Quectel RG650E: 0 DIAG, 1 NMEA, 2 AT, 3 AT secondary. The NMEA role was
	// in the comment but not in the table, so nothing could find the port:
	// HW-verified on 2026-08-31 — AT+QGPS=1 answers OK (AT+QGPS? read back 0
	// before, 1 after) and /dev/ttyUSB1 then streams $GPGGA/$GPRMC/$GPVTG/$GPGSA.
	// The DIAG role ('qcdm') was likewise only in the comment. wwand never
	// speaks DM on it; it is resolved so the wwand-qlog add-on can hand the
	// node to Quectel QLog (-p). NOT HW-verified as a capture port — the
	// interface number is the one the composition comment above records.
	'2c7c:0122': { '0': 'qcdm', '1': 'gps', '2': 'at', '3': 'at2' },
	// MeiG SLM770A (ASR): if2 DIAG, if3 AT secondary, if4 AT, if5 NMEA
	// (HW-verified on a Cudy LT300; first-ttyUSB heuristic picks the mute
	// DIAG port). 4d57 = RNDIS composition, 4d58 = ECM.
	// (QLog itself does not accept this USB id — see qlog.uc `usbid_supported`.)
	'2dee:4d57': { '2': 'qcdm', '4': 'at', '3': 'at2' },
	'2dee:4d58': { '2': 'qcdm', '4': 'at', '3': 'at2' },
	// Fibocom FM350-GL (MediaTek T700; RNDIS compositions only — AT+GTUSBMODE
	// 40/41). AT port per the OpenWrt forum dumps + ModemManager udev rules for
	// this module: iface 4 in mode 40 (0e8d:7126), iface 6 in mode 41
	// (0e8d:7127, default). No aux AT port in either composition. Field-verified
	// on a WH3000 Pro (mode 40, iface 4: identity, dial and URCs all flow).
	// Pinned by interface number, so a wrong mapping stays contained (the
	// first-tty heuristic would land on a mute META port).
	'0e8d:7126': { '4': 'at' },
	'0e8d:7127': { '6': 'at' },
	// Quectel EC200A (ECM composition): if4 is the AT port. Reported and
	// field-confirmed on a Teltonika RUT200 (issue #16, 2026-09-10) — the
	// kernel log maps 1-1:1.4 -> ttyUSB2, and that is the port the modem
	// answers on; ttyUSB0 (if2) opens and stays silent, which is what the
	// first-tty heuristic used to settle on. Only the role that was actually
	// observed is pinned: if2/if3 are left untagged rather than guessed.
	'2c7c:6005': { '4': 'at' },
	// Foxconn T99W175 in USB mode (MBIM composition under Qualcomm's generic
	// 05c6:90d5, bound to `option` by hand via new_id): if0 is DIAG (protocol
	// 0x30) and mute on AT, if4 has no bulk endpoints so its ttyUSB never
	// opens, if5 answers AT (lsusb -v and log from ddimension/wwand#52,
	// 2026-10-13). Only the observed role is pinned; a device sharing the
	// generic id with another layout still gets the probing walk.
	'05c6:90d5': { '5': 'at' },
	// ZTE MF286DMODULE (BD_TELIAMF286DV1.0.0B12, the internal modem of the
	// ZTE MF286D router; 19d2:1485). if3 is the AT port, if4 a secondary AT
	// port (AT+ICCID answers there). if2 opens but never answers AT, so the
	// probing walk burns its full timeout on it at every boot before it
	// reaches if3. HW-verified 2026-11-07 on an MF286D (OpenWrt 25.12.6):
	// if3 is the port the walk itself settled on across three boots. Only
	// the observed roles are pinned — if2 stays untagged (mute on AT, DIAG
	// presumed but not proven). if5 is the QMI interface: qmi_wwan binds it
	// and option reserves it (qmi_wwan.c:1329, option.c:1956, 6.18.41).
	'19d2:1485': { '3': 'at', '4': 'at2' },
};

// model-specific init sequences (old proto_qmi_serial_init). Empty today.
//
// NOT `AT+QMBNCFG="AutoSel",1` any more, which the legacy init sent to
// EG06/EM06/RG50xQ at every start: it switched on the firmware's own carrier
// config choice by SIM, so an MBN the user had picked (LuCI, `wwandctl
// carrier set`) was replaced by the firmware's pick at the next boot — an
// RG500Q-EA came back on ROW_Commercial every time (ddimension/wwand#96,
// 2026-11-21). The setting is the modem's; wwand changes it only when asked
// (hwops.uc modem_carrier_config: `set` switches it off, `auto` on).
const MODEL_QUIRKS = [];

export function model_init_commands(model)
{
	for (let q in MODEL_QUIRKS)
		if (match(model ?? '', regexp(q.pattern)))
			return [ ...q.commands ];

	return [];
};

// eSIM host-access quirks. On some Quectel firmwares (RG650E and relatives)
// the QMI logical channel is NOT_SUPPORTED and the modem's own LPA daemon
// holds the ISD-R exclusively, so host-side ES10 APDU access over AT
// (CCHO/CGLA) only works once the internal LPA is disabled
// (AT+QESIM="lpa_enable",0) and the modem is reset once. Verified on the
// RG650E; the CGLA payload must additionally be quoted (see sim.uc).
export function esim_quirks(model)
{
	// verified on the RG650E only. Other Quectel modems may or may not need
	// this (the RG502Q's QMI logical channel was not tested) — extend the
	// pattern once confirmed on hardware rather than resetting them blindly.
	if (match(model ?? '', /^RG65[0-9]/))
		return { lpa_disable_for_host: true };

	return {};
};

// fallback when NAS system-selection-preference keeps failing (old
// proto_qmi_reset_modes_fallback; harmless ERROR on non-Huawei modems)
export function modes_fallback_command(model)
{
	return 'AT^SYSCFGEX="00",3fffffff,1,4,7fffffffffffffff,,';
};

// Quectel cell locking (verified on RG650E): the SET commands of the
// `quectel` entry in cell_lock.uc, which reads first and writes only what
// differs. Config:
//   lock_4g:  list of 'earfcn:pci' -> AT+QNWLOCK="common/4g",<count>,<pairs>
//             The second field is the NUMBER OF CELLS (0 = unlocked), not an
//             enable flag, so one form covers one cell and a list:
//             `AT+QNWLOCK=?` -> "common/4g",(0-10),<freq>,<pci> (RG650E,
//             2026-10-17). "common/4g_ext" is an RG50x extra that the EG12-EA
//             answers with ERROR (ddimension/wwand#58), and the lock sync
//             (cell_lock.uc, dialect quectel) and the telemetry only read
//             "common/4g", where a 4g_ext lock reads 0 — "not applied".
//   lock_5g:  'pci:arfcn:scs:band' (SA only; NSA follows the locked LTE
//             anchor, the modem answers +CME 902 there — treated as benign)
//   lock_persist: also store the lock in modem NV (save_ctrl)
// Quectel SIM hot-plug detection, `option sim_detect` on the modem
// (ddimension/openwrt-repo#3): AT+QSIMDET=<enable>,<insert_level>, both 0/1
// (`AT+QSIMDET=?` -> (0,1),(0,1) on the RG650E and RM520N-GL, 2026-10-10;
// both ship with 1,1). 'high' / 'low' = detection on, a card counting as
// inserted when the tray's detect pin is high / low; 'off' = detection off.
// THE LEVEL IS THE BOARD'S, not a preference: with the wrong one the modem
// takes an inserted card for removed, so it is never guessed — unset leaves
// the modem's value alone. A setting step (read first, written only when it
// differs), so it can run on every start. Quectel only — but skipped only for
// a manufacturer KNOWN to be another one: MBIM and NCM learn it (AT+CGMI) only
// after this init list has run, and gating on it there would make the option
// do nothing on exactly those backends. Whoever sets it knows the modem; a
// non-Quectel answers ERROR and the step logs one warning.
const SIM_DETECT = {
	high: { set: 'AT+QSIMDET=1,1', want: '\\+QSIMDET: *1, *1' },
	low:  { set: 'AT+QSIMDET=1,0', want: '\\+QSIMDET: *1, *0' },
	off:  { set: 'AT+QSIMDET=0,1', want: '\\+QSIMDET: *0,' },
};

export function sim_detect_commands(info, cfg)
{
	let d = SIM_DETECT[cfg?.sim_detect];
	let mfr = lc(sprintf('%s', info?.manufacturer ?? ''));

	if (!d || (mfr != '' && !match(mfr, /quectel/)))
		return [];

	return [ { check: 'AT+QSIMDET?', want: d.want, set: d.set,
	           note: sprintf('SIM detection %s', cfg.sim_detect) } ];
};

// `option nr5g_mode` on the modem: which 5G NR flavours it may use, apart
// from the RAT list in `option modes`. 'nsa' = non-standalone only (EN-DC,
// NR anchored on LTE), 'sa' = standalone only, 'both'. This is the Android
// model (AOSP radio HAL IRadioNetwork, main 1a56e38, 2026-11-12): the
// allowed-RAT bitmap has one NR bit, and NSA and SA are separate switches —
// setNrDualConnectivityState for NSA, setN1ModeEnabled (N1 mode, TS 24.501
// 4.9) for SA. Neither QMI nor MBIM has a standard message for it: libqmi
// 1.38 splits only the NR band lists (SSP TLV 0x2F / 0x30), and the MBIM
// 5G_SA data class bit is not one either — a T99W175 drops it while its own
// switch, not the bit, keeps SA off (ddimension/wwand#75: SA came up only
// after AT^NR5G_MODE went from 1 to 0, F0.1.0.0.9.SC.005, 2026-11-12).
//
// So it is a vendor AT setting, read first and written only when it
// differs. Both dialects number the values the same way, 0 both, 1 NSA
// only, 2 SA only:
//   Foxconn T99W175 (Cinterion MV31-W): AT^NR5G_MODE=<0|1|2>, "^NR5G_MODE:<n>"
//     (MV31-W AT Command Reference Guide, 80762ST11160A Rev 2, 2024-06-11,
//     p. 172; takes effect without a reset);
//   Quectel RG50xQ/RM5xxQ: AT+QNWPREFCFG="nr5g_disable_mode",<0|1|2> where 1
//     disables SA and 2 NSA (5G Network Searching Scheme Introduction V1.0,
//     2021-07-12, p. 18; immediate, saved automatically).
// The dialect comes from the MODEL, never from the vendor alone: each
// command is documented for one family only (the Quectel note lists RG500Q,
// RG501Q-EU, RG502Q-EA, RM500Q, RM502Q, RM505Q-AE, RM510Q-GL), and a refused
// read does not stop the step — run_step writes on a bare ERROR, so an
// unrelated Quectel would get an undocumented persistent write. A modem
// outside both gets no command, and the caller reports the option as not
// applied.
const NR5G_MODE = { both: 0, nsa: 1, sa: 2 };

export function nr5g_dialect(info)
{
	let id = lc(join(' ', map([ info?.manufacturer, info?.model, info?.firmware, info?.revision ],
		(v) => sprintf('%s', v ?? ''))));

	if (match(id, /(^|[^a-z0-9])r[gm]5[0-9][0-9]q/))
		return 'quectel';

	// the T99W175's MBIM firmware string ("T99W175.F0.1.0.0.9.SC.005") is
	// what is known before AT identifies anything; the MV31-W is the same
	// module under Cinterion's name
	if (match(id, /(^|[^a-z0-9])(t99w175|mv31-w)/))
		return 'foxconn';

	return null;
};

export function nr5g_mode_commands(info, cfg)
{
	let n = NR5G_MODE[cfg?.nr5g_mode];
	let d = (n != null) ? nr5g_dialect(info) : null;

	if (d == 'foxconn')
		return [ { check: 'AT^NR5G_MODE?', want: sprintf('\\^NR5G_MODE: *%d[^0-9]*$', n),
		           set: sprintf('AT^NR5G_MODE=%d', n), note: sprintf('5G NR mode %s', cfg.nr5g_mode) } ];

	if (d == 'quectel')
		return [ { check: 'AT+QNWPREFCFG="nr5g_disable_mode"',
		           want: sprintf('\\+QNWPREFCFG: *"nr5g_disable_mode", *%d[^0-9]*$', n),
		           set: sprintf('AT+QNWPREFCFG="nr5g_disable_mode",%d', n),
		           note: sprintf('5G NR mode %s', cfg.nr5g_mode) } ];

	return [];
};

export function cell_lock_commands(cfg)
{
	let cmds = [];
	let l4 = cfg?.lock_4g ?? [];

	if (type(l4) == 'string')
		l4 = [ l4 ];

	let parts = [];

	for (let entry in l4) {
		let m = match(entry, /^([0-9]+):([0-9]+)$/);

		if (m)
			push(parts, sprintf('%s,%s', m[1], m[2]));
	}

	if (length(parts))
		push(cmds, sprintf('AT+QNWLOCK="common/4g",%d,%s',
			length(parts), join(',', parts)));

	let l5 = cfg?.lock_5g;

	if (type(l5) == 'string') {
		let m = match(l5, /^([0-9]+):([0-9]+):([0-9]+):([0-9]+)$/);

		if (m)
			push(cmds, sprintf('AT+QNWLOCK="common/5g",%s,%s,%s,%s',
				m[1], m[2], m[3], m[4]));
	}

	if (length(cmds) && cfg?.lock_persist)
		push(cmds, 'AT+QNWLOCK="save_ctrl",1,1');

	return cmds;
};

// vendor response parsers moved to atcmd_parse.uc — re-exported so the
// existing `atcmd.parse_*` consumers (modem backends, tests) are unchanged
export const parse_qnwlock = parse.parse_qnwlock;
export const parse_qcainfo = parse.parse_qcainfo;
export const parse_qeng_servingcell = parse.parse_qeng_servingcell;
export const parse_qeng_neighbourcell = parse.parse_qeng_neighbourcell;
export const parse_qscan = parse.parse_qscan;
export const parse_qcrsrp = parse.parse_qcrsrp;
export const parse_qrsrp = parse.parse_qrsrp;
export const parse_qrsrq = parse.parse_qrsrq;
export const parse_qsinr = parse.parse_qsinr;
export const branch_best = parse.branch_best;
export const parse_ceer = parse.parse_ceer;
export const parse_cesq = parse.parse_cesq;
export const parse_hcsq = parse.parse_hcsq;
export const parse_monsc = parse.parse_monsc;
export const parse_monnc = parse.parse_monnc;
export const parse_meng_servingcell = parse.parse_meng_servingcell;
export const parse_meng_neighbourcell = parse.parse_meng_neighbourcell;
export const parse_celllock = parse.parse_celllock;
export const parse_ati = parse.parse_ati;
export const parse_cops_read = parse.parse_cops_read;
export const parse_cops_scan = parse.parse_cops_scan;
export const parse_qnwinfo = parse.parse_qnwinfo;
export const parse_qcfg_iotopmode = parse.parse_qcfg_iotopmode;
export const parse_crsm = parse.parse_crsm;
export const parse_cpol = parse.parse_cpol;
export const parse_qtemp = parse.parse_qtemp;
export const parse_chiptemp = parse.parse_chiptemp;
export const parse_cpmutemp = parse.parse_cpmutemp;
export const parse_meig_temp = parse.parse_meig_temp;
export const parse_mtsm = parse.parse_mtsm;
export const parse_ethermal = parse.parse_ethermal;
export const parse_tsens = parse.parse_tsens;

// --- AT port discovery -------------------------------------------------------

const ROLE_PREFERENCE = { at: 3, at2: 2, ppp: 1 };

// PCIe / M.2 modems on the MHI bus (RG500Q-M.2, RM5xx, Foxconn T99W, SDX-class)
// expose NO USB tty siblings — their AT port is an MHI or wwan-subsystem
// character device. Probe those nodes directly (QModem probes /dev/mhi_DUN* and
// /dev/wwan*). Modern kernels expose it via the wwan subsystem (/dev/wwanNatM);
// older MHI stacks as /dev/mhi_<...>_DUN. Returns the first match or null.
//
// `wwandevs` (optional) scopes the search to the AT ports of those wwan devices
// (`[ 'wwan1' ]`): the port of ANOTHER modem is never an answer. Unscoped, the
// first /dev/wwan*at* on the host wins, and on a box with several modems that
// is whichever enumerated first — an X62 (wwan0, has an AT port) next to an
// RM500Q (wwan1, has none) gave the RM500Q the X62's port, and both then
// queued AT on one tty (HW-observed on the J3455, 2026-12-13). The kernel
// names every port "wwan<id><type><n>" after the wwan device it hangs under
// (wwan_core.c:489-496, Linux 6.18.55), so the device name is the scope. An
// empty list means "this modem has no wwan AT port": null, not a guess. The
// vendor mhi_*DUN nodes carry no such link and are not searched when scoped.
export function find_mhi_at(fx, wwandevs)
{
	if (wwandevs != null) {
		for (let w in sort([ ...wwandevs ])) {
			let hits = sort(fx.glob(sprintf('/dev/%sat*', w)) ?? []);

			if (length(hits))
				return hits[0];
		}

		return null;
	}

	for (let pat in [ '/dev/wwan*at*', '/dev/mhi_*DUN*', '/dev/mhi_DUN*' ]) {
		let hits = sort(fx.glob(pat) ?? []);

		if (length(hits))
			return hits[0];
	}

	return null;
};

// The wwan devices a modem's AT port may come from, for find_mhi_at():
//   - a control port that is itself a wwan port (/dev/wwan1mbim0) -> [ 'wwan1' ];
//   - a full sysfs base (/sys/devices/pci…/0000:04:00.0, from a `path` anchor)
//     -> the wwan devices below it, MHI (<pci>/mhiN/wwan/wwanN) or directly
//     under the PCI function (mtk_t7xx); [] when it has none yet;
//   - anything else (a USB cdc-wdm, a vendor /dev/mhi_QMI node, a netdev base)
//     -> null, the unscoped search: those carry no wwan device to scope by,
//     and a single vendor-stack modem relies on it.
function wwan_scope(fx, device, base_override)
{
	let m = match(device ?? '', /^\/dev\/(wwan[0-9]+)[a-z]/);

	if (m)
		return [ m[1] ];

	if (substr(base_override ?? '', 0, 13) != '/sys/devices/')
		return null;

	let out = [];

	for (let p in (fx.glob(sprintf('%s/wwan/wwan*', base_override),
	                       sprintf('%s/*/wwan/wwan*', base_override)) ?? [])) {
		let w = substr(p, rindex(p, '/') + 1);

		if (match(w, /^wwan[0-9]+$/) && index(out, w) < 0)
			push(out, w);
	}

	return out;
};

// The Qualcomm diagnostic (DM/DIAG) character device on a PCIe/MHI modem driven
// by Quectel's out-of-tree `pcie_mhi` driver. wwand never opens it — it is
// resolved so the wwand-qlog add-on can pass it to QLog's -p.
//
// Only the vendor driver's node is probed here. The MAINLINE mhi_wwan_ctrl
// names its diag port /dev/wwan<N>qcdm<M> instead, and QLog 1.5.8 does not
// accept that name: main.c:1180-1226 routes only /dev/mhi*, /dev/sdiag*,
// /dev/ttyUSB*, /dev/ttyACM* and /sys/bus/usb/... — anything else falls through
// to the USB-only scan in usb_linux.c:233 ql_find_quectel_modules(), which finds
// nothing on a PCIe modem and loops "No Quectel Modules found" forever.
// discovery.wwan_port_by_type() resolves the mainline node separately so the CLI
// can say so rather than start a capture that can never work.
export function find_mhi_diag(fx)
{
	for (let pat in [ '/dev/mhi_DIAG*', '/dev/mhi_*DIAG*' ]) {
		let hits = sort(fx.glob(pat) ?? []);

		if (length(hits))
			return hits[0];
	}

	return null;
};

// find_tty(fx, device, tty_override, base_override):
//   device        a cdc-wdm control device ('/dev/cdc-wdmN'); the USB parent is
//                 derived from it. May be null when base_override is supplied.
//   base_override an explicit sysfs USB-device base to enumerate tty siblings
//                 under (used by discovery.uc for NCM/PPP modems, which have no
//                 cdc-wdm to anchor on — the base is the netdev's or usb_path's
//                 USB device dir).
// `skip` (optional): ttys already PROVEN mute — a port that opens but never
// answers AT. Discovery cannot tell those apart from the real control port in
// advance, so the caller probes, and hands back what failed to get the next
// candidate. Without it a modem whose USB id is not in the port table was
// decided by the heuristic alone ("first tty, sorted") and there was no second
// guess: the Quectel EC200A on a Teltonika RUT200 answers on ttyUSB2, wwand
// picked ttyUSB0, and reported "no AT port found" with two untried ports still
// there (issue #16, 2026-09-10).
export function find_tty(fx, device, tty_override, base_override, skip)
{
	let skipped = (t) => {
		for (let s in (skip ?? []))
			if (s == t)
				return true;
		return false;
	};

	// An EXPLICIT port that stays mute is not replaced by a guess: the operator
	// named it, and quietly using a different one would hide the real fault.
	if (tty_override != null && tty_override != '')
		return skipped(tty_override) ? null : tty_override;

	// board quirks first: integrated modems. ONLY WHILE THE PORT EXISTS: the
	// table describes the module the board ships with, and a board carrying a
	// different one has no such node. A Zyxel LTE3301-M209 refitted with a
	// Huawei ME906s in its MBIM configuration (2026-11-18) has one tty,
	// ttyUSB0, and it answers AT; held to the absent ttyUSB2, wwand ran the
	// whole session without an AT port. An absent node is not a mute port, so
	// discovery below takes over; a PRESENT one that stays mute is still not
	// swapped for a guess.
	let board = trim(fx.read('/tmp/sysinfo/board_name') ?? '');

	for (let b in BOARD_TTYS)
		if (substr(board, 0, length(b.prefix)) == b.prefix &&
		    length(fx.glob(sprintf('/sys/class/tty/%s', substr(b.tty, rindex(b.tty, '/') + 1))) ?? []))
			return skipped(b.tty) ? null : b.tty;

	let base = base_override;

	if (base == null) {
		if (device == null)
			return null;   // no cdc-wdm anchor and no explicit base

		let name = substr(device, rindex(device, '/') + 1);
		base = sprintf('/sys/class/usbmisc/%s/device/..', name);
	}

	// enumerate tty siblings below the same USB device
	let tty_paths = fx.glob(sprintf('%s/*/tty*', base)) ?? [];

	// an NCM modem's `device` is a netdev name (no cdc-wdm) — when the usbmisc
	// anchor yields nothing, anchor on the net class instead. This matters for
	// the RETRY path: at first resolve the ttys may not exist yet (runtime
	// new_id bind), and the re-kick must be able to find them from scratch.
	if (!length(tty_paths) && base_override == null && device != null) {
		let name = substr(device, rindex(device, '/') + 1);
		let nbase = sprintf('/sys/class/net/%s/device/..', name);
		let npaths = fx.glob(sprintf('%s/*/tty*', nbase)) ?? [];

		if (length(npaths)) {
			base = nbase;
			tty_paths = npaths;
		}
	}

	let found = [];

	for (let path in tty_paths) {
		let tty = substr(path, rindex(path, '/') + 1);

		if (substr(tty, 0, 3) != 'tty')
			continue;

		let ifdir = substr(path, 0, rindex(path, '/'));
		let ifnum_raw = trim(fx.read(sprintf('%s/bInterfaceNumber', ifdir)) ?? '');

		if (skipped(sprintf('/dev/%s', tty)))
			continue;

		push(found, {
			tty: tty,
			ifnum: length(ifnum_raw) ? hex('0x' + ifnum_raw) : null,
		});
	}

	// no USB tty siblings: on a PCIe/MHI modem the AT port is an MHI/wwan char
	// device instead — probe those before giving up, but only this modem's
	// (find_mhi_at, `wwandevs`)
	if (!length(found)) {
		let mhi = find_mhi_at(fx, wwan_scope(fx, device, base_override));

		return skipped(mhi) ? null : mhi;
	}

	// exact role lookup via USB ids
	let vid = lc(trim(fx.read(sprintf('%s/idVendor', base)) ?? ''));
	let pid = lc(trim(fx.read(sprintf('%s/idProduct', base)) ?? ''));
	let usbid = sprintf('%s:%s', vid, pid);
	let ports = LOCAL_PORTS[usbid] ?? atport_table()[usbid];

	if (ports) {
		let best = null, best_score = 0;

		for (let f in found) {
			let role = (f.ifnum != null) ? ports[sprintf('%d', f.ifnum)] : null;
			let score = ROLE_PREFERENCE[role] ?? 0;

			if (score > best_score) {
				best = f;
				best_score = score;
			}
		}

		if (best)
			return sprintf('/dev/%s', best.tty);
	}

	// heuristic fallback: first tty, sorted (old behavior)
	let names = sort(map(found, (f) => f.tty));

	return sprintf('/dev/%s', names[0]);
};

// find_at_channels: the primary AT port (find_tty) plus a DEDICATED secondary
// AT channel (port role 'at2') when the modem exposes one, plus the NMEA port
// (role 'gps') when the table names one. Running telemetry
// polls on the secondary keeps them from serializing behind dial / cell-lock /
// user (modem_at) commands on the control channel — the AT queue is per-tty.
// Returns { primary, telemetry, gps, qcdm }; telemetry is null when there is no
// distinct second AT port (the caller then reuses the primary). Only an
// explicitly role-tagged 'at2' port is used — never a guessed one, which could
// hang.
//
// `qcdm` is the Qualcomm diagnostic (DM/DIAG) port. Like `gps` it is REPORTED
// and never opened: wwand has no DM decoder, the port exists so the optional
// wwand-qlog add-on can hand it to Quectel QLog (`-p`). The role rides in the
// same generated table as the others (ModemManager ID_MM_PORT_TYPE_QCDM); it
// used to be dropped by tools/gen-atport-table.py.
//
// `gps` is the modem's NMEA stream, and wwand NEVER opens it: it is reported so
// gpsd can be pointed at it (see modem_common, which publishes a stable
// /dev/wwand-gpsN symlink for it). The role was already in the generated table
// for 60-odd USB ids — it came from ModemManager's udev rules along with the AT
// roles — and nothing had ever read it.
export function find_at_channels(fx, device, tty_override, base_override, skip)
{
	let primary = find_tty(fx, device, tty_override, base_override, skip);

	if (!primary)
		return { primary: null, telemetry: null, gps: null, qcdm: null };

	// resolve the USB-device dir to enumerate sibling ttys for the 'at2' role:
	// explicit base, else the cdc-wdm device, else the primary tty's own USB
	// parent. The old single-shot logic died on NCM modems: `device` is the
	// NETDEV name there (usb0), so the usbmisc-derived path never resolves and
	// the tty fallback was unreachable (HW-verified on the SLM770A/LT300 — at2
	// silently absent).
	let tn = substr(primary, rindex(primary, '/') + 1);
	let candidates = [];

	if (base_override != null)
		push(candidates, base_override);

	if (device != null) {
		let name = substr(device, rindex(device, '/') + 1);
		push(candidates, sprintf('/sys/class/usbmisc/%s/device/..', name));
	}

	// tty -> usb-serial port -> INTERFACE (1-1:1.x) -> DEVICE (1-1):
	// idVendor/idProduct live on the device, two levels up
	push(candidates, sprintf('/sys/class/tty/%s/device/../..', tn));

	let base = null, vid = '', pid = '';

	for (let c in candidates) {
		let v = lc(trim(fx.read(sprintf('%s/idVendor', c)) ?? ''));

		if (!length(v))
			continue;

		base = c;
		vid = v;
		pid = lc(trim(fx.read(sprintf('%s/idProduct', c)) ?? ''));
		break;
	}

	if (base == null)
		return { primary: primary, telemetry: null, gps: null, qcdm: null };

	let ports = LOCAL_PORTS[sprintf('%s:%s', vid, pid)] ?? atport_table()[sprintf('%s:%s', vid, pid)];

	if (!ports)
		return { primary: primary, telemetry: null, gps: null, qcdm: null };

	let telemetry = null, gps = null, qcdm = null;

	// One pass for both roles. It used to return from inside the loop on the
	// first 'at2', so a 'gps' port enumerating after it would never be seen.
	for (let path in (fx.glob(sprintf('%s/*/tty*', base)) ?? [])) {
		let tty = substr(path, rindex(path, '/') + 1);

		if (substr(tty, 0, 3) != 'tty')
			continue;

		let ifdir = substr(path, 0, rindex(path, '/'));
		let ifnum_raw = trim(fx.read(sprintf('%s/bInterfaceNumber', ifdir)) ?? '');
		let ifnum = length(ifnum_raw) ? hex('0x' + ifnum_raw) : null;
		let role = (ifnum != null) ? ports[sprintf('%d', ifnum)] : null;
		let dev = sprintf('/dev/%s', tty);

		if (role == 'at2' && telemetry == null && dev != primary)
			telemetry = dev;

		// never the port we talk AT on: a modem that maps both roles to one
		// interface would otherwise have gpsd and wwand on the same fd
		else if (role == 'gps' && gps == null && dev != primary)
			gps = dev;

		// the DIAG port is never the one we talk AT on either
		else if (role == 'qcdm' && qcdm == null && dev != primary)
			qcdm = dev;
	}

	return { primary: primary, telemetry: telemetry, gps: gps, qcdm: qcdm };
};

// --- transport ---------------------------------------------------------------

// real tty transport; kept separate so the engine stays host-testable
export function open_transport(path, baud, log)
{
	// deferred import: wwand_io is a native module, tests never load it
	let qmit = require('wwand_io');

	// a cdc-wdm is a char device, not a tty — termios setup would fail with
	// ENOTTY. The huawei_cdc_ncm AT channel lives on one (the driver registers
	// its wdm as the embedded AT port; kernel drivers/net/usb/huawei_cdc_ncm.c),
	// so open it as a plain stream — the same raw open the QMI/MBIM sessions use.
	let handle = match(path ?? '', /^\/dev\/cdc-wdm[0-9]+$/)
		? qmit.open(path)
		: qmit.open_tty(path, baud ?? 115200);

	if (!handle) {
		if (log)
			log('warn', sprintf('cannot open %s: %s', path, qmit.last_error()));

		return null;
	}

	let self = { closed: false };
	let data_cb = null;

	let uhandle = uloop.handle(handle.fileno(), (events) => {
		if (self.closed)
			return;

		while (true) {
			let chunk = handle.read();

			if (chunk === null || chunk === false)
				break;

			if (data_cb)
				data_cb(chunk);
		}
	}, uloop.ULOOP_READ);

	self.write = (data) => handle.write(data);
	self.on_data = (cb) => { data_cb = cb; };
	self.drain = () => {
		while (true) {
			let chunk = handle.read();

			if (chunk === null || chunk === false)
				break;
		}
	};
	self.close = () => {
		if (self.closed)
			return;

		self.closed = true;

		// Deferred for the same reason as the hub in transport.uc: close() is
		// reachable from a command callback, which runs inside this handle's
		// own uloop callback, and deleting the handle there frees something
		// uloop is still using. Harmless on 64-bit, SIGSEGV on MIPS32.
		let uh = uhandle;

		uhandle = null;

		timer_once(0, () => {
			if (uh)
				uh.delete();

			handle.close();
		});
	};

	return self;
};

// --- engine ------------------------------------------------------------------

// GENERIC (3GPP / V.250) unsolicited result codes. Kept HERE as the single
// source of truth for modem_ncm's identify filter and its URC handler alike:
// two copies of it drift, and a prefix added to one is then silently missing
// from the other.
//
// Vendor-specific codes do NOT belong here — a prefix in this list is filtered
// out of the responses of EVERY modem, so a wrong entry breaks parsing on
// hardware it was never meant for. They live on the vendor recipe (ncm_vendors
// `urcs`) and are merged in via at.add_urc_prefixes() once identify has
// resolved the manufacturer.
//
// A prefix in this list is only treated as unsolicited when it differs from the
// running command's OWN prefix — AT+CEREG? legitimately answers "+CEREG:", and
// its answer must not be mistaken for the URC of the same name.
export const DEFAULT_URC_PREFIXES = [
	'CREG', 'CGREG', 'CEREG', 'C5GREG',   // registration
	'CGEV',                                // PDP/PDN lifecycle
	'CTZV', 'CTZE', 'NITZ',                // time zone
	'CSCON',                               // signalling connection
	'ESIMS', 'CIREPI', 'CNEMIU', 'EONSNWNAME',
	'CMTI', 'CMT', 'CDS', 'CBM',           // SMS delivery
	'CUSD', 'CIEV',

	// Quectel temperature. Vendor-specific, and normally that would put it on
	// the vendor recipe — but it has to work on MBIM and QMI too, where no NCM
	// recipe is consulted, and the own-prefix rule above makes it safe here:
	// AT+QTEMP's OWN answer is never taken for a URC, so the only lines this
	// affects are +QTEMP: lines arriving OUTSIDE that command, which is
	// precisely the case it exists for. The EG18 answers OK first and prints
	// the reading afterwards (ddimension/wwand#12, picocom transcript), so
	// without this the value is emitted into a window nothing is listening on.
	'QTEMP',
];

// Unsolicited codes that carry NO prefix at all (V.250 call progress). They
// matter because a bare answer — AT+CGMI's "Fibocom", AT+CGMM's "FM350-GL",
// the IMEI/IMSI digits — is taken verbatim by its caller: without this list a
// stray RING landing in that window would become the manufacturer. No identify
// value can collide with them, so matching the whole line exactly is safe.
export const DEFAULT_URC_BARE = [
	'RING', 'NO CARRIER', 'BUSY', 'NO ANSWER', 'NO DIALTONE', 'RING 1',
];

// the result-code prefix a command answers with: AT+CEREG? -> CEREG,
// AT+CGACT=1,1 -> CGACT. Commands whose answer is a bare value (AT+CGMI)
// still resolve to their own name, which simply never appears in the reply.
function cmd_prefix(cmd)
{
	let m = match(cmd ?? '', /^AT[+^$]([A-Z0-9]+)/i);

	return m ? uc(m[1]) : null;
};

// never log credentials: auth commands carry username+password in their
// argument list — mask every quoted argument (covers the user/pass
// positions in all quoted forms: CGAUTH/MGAUTH/QICSGP/QCPDPP/NDISDUP),
// and the trailing comma fields for the unquoted AT^AUTHDATA form.
// CPIN/CPUK (PIN/PUK entry) mask everything after the '='. The prefix
// class must cover AT+/AT^/AT$ — Huawei/MeiG/Sierra use ^/$.
function redact_at(cmd)
{
	let cls = match(cmd, /^AT[+^$](CGAUTH|MGAUTH|QICSGP|AUTHDATA|QCPDPP|NDISDUP|CPIN|CPUK)\s*=/);

	if (!cls)
		return cmd;

	if (cls[1] == 'CPIN' || cls[1] == 'CPUK')
		return replace(cmd, /^(AT\+(CPIN|CPUK)\s*=\s*).*$/, '$1***');

	cmd = replace(cmd, /"([^"]*)"/g, '"***"');

	// unquoted AUTHDATA carries the credentials as the last two comma
	// fields — either may be empty (one-credential forms exist), so
	// requiring two non-empty fields leaked them into the log
	return replace(cmd, /(,[^,"]*)(,[^,"]*)$/, ',***,***');
}

// run a list of commands sequentially, best-effort (errors logged only)
// A step is a command, or a SETTING the modem should have:
//   { check, want, set, note, reset }
// `check` reads it; when one of the answer's lines matches `want` (a
// regex source) the modem is as wanted and nothing is written — so the
// sequence can run on every start without wearing out the modem's flash.
// Otherwise `set` writes it and `check` confirms it. done(changed): the
// steps that changed something (their `note` and `reset`), for the
// caller to act on — an EFS item, for one, is read at modem boot only.
function run_step(self, log, st, next)
{
	let matches = (res) => length(filter(res?.lines ?? [], (l) => match(l, regexp(st.want)))) > 0;

	// `timeout` (ms, optional): how long the check may take
	let copts = (st.timeout > 0) ? { timeout: st.timeout } : null;

	self.send(st.check, (err, res) => {
		if (!err && matches(res)) {
			log('debug', sprintf('%s: already set', st.note ?? redact_at(st.check)));
			return next(null);
		}

		// A check that got NO ANSWER says nothing about the setting (a
		// port still busy after enumeration, a timeout): writing on it would
		// spend a flash write — and, with `reset`, a modem reset — on every
		// start while the value is already right. Left for the next start.
		// An answer that refuses (ERROR, +CME) is one: Quectel's QNVFR
		// answers ERROR for an EFS item that does not exist yet (RG650E).
		// ...and so are the answers of a SIM or port still busy (CME 14 SIM
		// busy, 515 please wait): no word on the value either
		if (err && ((err.error != 'ERROR' && err.error != 'cme') ||
		            (err.error == 'cme' && (+err.code == 14 || +err.code == 515)))) {
			log('warn', sprintf('%s: cannot read it (%J) — left as it is', st.note ?? redact_at(st.check), err));
			return next(null);
		}

		self.send(st.set, (serr) => {
			if (serr) {
				log('warn', sprintf('%s: %s failed: %J', st.note ?? 'init setting', redact_at(st.set), serr));
				return next(null);
			}

			self.send(st.check, (cerr, cres) => {
				if (cerr || !matches(cres)) {
					log('warn', sprintf('%s: written, but it does not read back as wanted', st.note ?? redact_at(st.set)));
					return next(null);
				}

				log('notice', sprintf('%s: set%s', st.note ?? redact_at(st.set),
					st.reset ? ' (takes effect after a modem reset)' : ''));
				next(st);
			});
		});
	}, copts);
}

// The sequence runner both AT engines share — the tty one here and the
// AT-over-MBIM tunnel (mbim_backend make_at_engine) — so a setting step is
// read, written and confirmed the same way on either. `self` is the engine;
// it needs only send(cmd, cb, o).
export function run_sequence(self, log, cmds, done)
{
	let idx = 0;
	let changed = [];
	let step;

	step = () => {
		if (idx >= length(cmds))
			return done ? done(changed) : null;

		let cmd = cmds[idx++];

		if (type(cmd) == 'object')
			return run_step(self, log, cmd, (st) => {
				if (st)
					push(changed, { note: st.note, set: st.set, reset: !!st.reset });
				step();
			});

		self.send(cmd, (err, res) => {
			if (err)
				log('warn', sprintf('%s failed: %J', redact_at(cmd), err));
			else
				log('info', sprintf('%s ok', redact_at(cmd)));

			step();
		});
	};

	step();
};

export function create(transport, opts)
{
	let log = opts?.log ?? ((level, msg) => warn(sprintf('%s: at: %s\n', level, msg)));

	let self = {
		queue: [],
		current: null,
		// ONE buffer for the whole byte stream. The modem sends a single
		// stream; splitting it per command state used to tear a line that
		// straddled a command boundary into two buffers — its head was
		// dropped and the tail was pushed into the NEXT command's lines as
		// if it were an answer (a bare-value command like AT+CGMI would
		// have taken that fragment as the manufacturer).
		buffer: '',
		// THE COMMANDS WE WROTE, most recent last. An echo is our own text
		// coming back, and the only reliable way to know our own text is to
		// remember it: comparing against the CURRENT command alone leaves a
		// STALE echo — one belonging to a command that timed out or whose
		// answer arrived late — to pose as the next command's reply. Field
		// evidence, FM350-GL after a re-enumeration (ddimension/wwand#32):
		//
		//   ncm modem AT+CGMI (AT), imei AT+CGMR\rAT+CGSN, imsi 353165094409590
		//
		// — the manufacturer read as the echo of a bare `AT` probe, the model as
		// the echo of AT+CGMI, the IMEI as TWO echoes glued together (the modem
		// echoes with CR only and the line loop splits on LF, so they arrive as
		// one line), and the real IMEI landed in the IMSI. Every field shifted
		// by one, and the vendor recipe fell to `generic` on garbage.
		sent: [],
		on_urc: opts?.on_urc ?? null,
		// called whenever a command completes with a RESULT CODE — OK, ERROR or
		// a CME/CMS error alike. Not "the command worked": the fact on offer is
		// that the port answered at all, which is what tells a caller the modem
		// speaks AT here. A timeout is the one completion that proves nothing.
		on_answer: opts?.on_answer ?? null,
		// prefixes that are unsolicited on this port. A URC is framed exactly
		// like a result code (manual 2.4.3: <CR><LF>…<CR><LF>), so it always
		// arrives as a WHOLE line and can be classified per line — but it may
		// land between the lines of a multi-line response, which is why every
		// line is classified, not just the first.
		// COPIED, never aliased: add_urc_prefixes() extends this list in place
		// when the vendor recipe is known, and the defaults are a module-level
		// const shared by every engine in the process. Storing the reference let
		// one modem's vendor codes leak into every AT engine created afterwards
		// — including other modems' — which is how a code that is really a
		// command's own answer elsewhere (the ^CELLLOCK class) could start
		// eating that answer on a modem that never had it.
		urc_prefixes: [ ...(opts?.urc_prefixes ?? DEFAULT_URC_PREFIXES) ],
		urc_bare: [ ...(opts?.urc_bare ?? DEFAULT_URC_BARE) ],
	};

	let finish, next;

	let redact = redact_at;

	// prefix-less call-progress codes (RING, NO CARRIER, ...): compared as a
	// WHOLE line so a bare identify value can never be swallowed by a substring
	// match. Shared by both recognition paths.
	let is_bare_urc = (line) => {
		let u = uc(trim(line));

		for (let b in self.urc_bare)
			if (u == b)
				return true;

		return false;
	};

	// does this line LOOK like a result code at all? Used by the idle path,
	// where there is no command to confuse it with, so anything code-shaped is
	// surfaced rather than dropped — an unknown vendor code stays visible.
	//
	// The prefix class MUST match is_urc_line's: Huawei, MeiG and Sierra emit
	// their codes with ^ and $. It did not, and the whole huawei `urcs:` list
	// is ^-prefixed — so those reached on_urc only when a command happened to
	// be running, and were dropped the rest of the time, which is most of it.
	let looks_unsolicited = (line) =>
		match(line, /^\s*[+^$][A-Z]/) != null || is_bare_urc(line);

	// is this line an unsolicited code rather than `cur`'s answer? A URC is
	// framed exactly like a result code, so the decision is per LINE. The
	// running command's own prefix always wins: AT+CEREG? answers "+CEREG:",
	// and that answer must stay an answer.
	let is_urc_line = (line, own) => {
		// prefixed form. The prefix class covers AT+/AT^/AT$ — Huawei, MeiG
		// and Sierra emit vendor URCs with ^ and $.
		let m = match(line, /^[+^$]([A-Z0-9]+)[:[:space:]]/);

		if (m) {
			if (own != null && m[1] == own)
				return false;   // the running command's own answer

			for (let p in self.urc_prefixes)
				if (m[1] == p)
					return true;

			return false;
		}

		return is_bare_urc(line);
	};

	let emit_now = (line) => {
		if (self.on_urc)
			self.on_urc(line);
		else
			log('debug', sprintf('urc: %s', line));
	};

	// THE PDU URCS ARE TWO LINES: `+CMT: [<alpha>],<length>`, `+CBM: <length>`
	// and `+CDS: <length>` in PDU mode are followed by the PDU on a line of
	// its own (TS 27.005 3.4.1). That line is hex, no URC by its looks — idle
	// it was dropped, inside a command it was taken for the answer. The header
	// is held until it comes, and both go out as one `header\npdu`; anything
	// else arriving first releases the header alone.
	let pdu_header = null;

	let emit_urc = (line) => {
		// the length is the last field; the <alpha> before it may hold a
		// comma ("Doe, John"). A text-mode header that matches by chance is
		// released again by its next line, which is not hex.
		if (match(line, /^\+(CMT|CBM|CDS):(.*,)?[ ]*[0-9]+$/)) {
			if (pdu_header != null)
				emit_now(pdu_header);

			pdu_header = line;
			return;
		}

		emit_now(line);
	};

	// a line after a held header: its PDU (true, consumed), or something else
	// (the header goes out alone and the line is handled as usual)
	// A hex line is that PDU only when its length is the announced one: a
	// command's own answer can be hex too (an ICCID, a firmware value), and
	// must stay the answer. <length> counts octets — the whole page of +CBM,
	// the TPDU of +CMT and +CDS, i.e. without the SMSC address in front of it
	// (its length octet first) (27.005 3.4.1).
	let pdu_fits = (h, hex) => {
		let n = +match(h, /([0-9]+)$/)[1], octets = length(hex) / 2;

		if (substr(h, 0, 5) == '+CBM:')
			return octets == n;

		return octets - 1 - int(substr(hex, 0, 2), 16) == n;
	};

	let take_pdu_line = (line) => {
		if (pdu_header == null)
			return false;

		let h = pdu_header;

		pdu_header = null;

		if (match(line, /^([0-9A-Fa-f][0-9A-Fa-f])+$/) && pdu_fits(h, line)) {
			emit_now(h + '\n' + line);
			return true;
		}

		emit_now(h);
		return false;
	};

	// drain complete lines while NO command is running: URCs arrive while idle
	// AND buffered BEHIND a finished command (the T700's first +CTZV lands
	// right after AT+CTZR=1's OK, a +CGEV right after a dial read) — surface
	// URC-looking lines, discard the rest. The partial tail stays in the
	// buffer: it is the head of a line whose rest has not arrived yet, and
	// dropping it is how a URC used to get lost across a command boundary.
	// Strip our own commands back out of a response line.
	//
	//
	// Exactly our own text, never a guess: a piece is removed only when it is a
	// command this engine actually wrote. That matters because a
	// plausible-looking rule ("starts with AT") would eat a real answer — an
	// operator called AT&T is a legitimate value for a bare-value command.
	//
	// Per PIECE rather than per line, so an echo glued to a real answer loses
	// the echo instead of taking the answer down with it (or, worse, handing
	// the caller both as one value).
	//
	// Split on CR, because a modem echoes with CR alone: with the line loop
	// splitting on LF, two echoes that arrive back to back reach us as one line
	// (`AT+CGMR\rAT+CGSN`) and no single-command comparison can match it. The
	// framing itself is deliberately left as it is — it belongs to the byte
	// stream, and every other reader in the tree depends on it.
	let strip_echo = (line) => {
		if (index(line, '\r') < 0)
			return (index(self.sent, line) >= 0) ? '' : line;

		let keep = [];

		for (let part in split(line, '\r')) {
			let t = trim(part);

			if (t != '' && index(self.sent, t) < 0)
				push(keep, t);
		}

		// what is left is the answer; nothing left means the whole line was
		// ours. Rejoined with CR because that is how it arrived — a caller
		// that gets two real values glued together has the same problem it
		// had before, and no worse.
		return join('\r', keep);
	};

	let drain_urcs = () => {
		let idx;

		while ((idx = index(self.buffer, '\n')) >= 0) {
			// strip_echo HERE TOO, and for the same reason it exists at all:
			// a URC that arrives glued BEHIND a late echo (`AT+CGSN\r+CGEV: …`)
			// no longer starts with +/^/$, fails looks_unsolicited and is
			// DISCARDED. On the NCM path that is a lost PDN event, so a dead
			// bearer goes unnoticed until the next poll picks it up.
			let line = strip_echo(trim(substr(self.buffer, 0, idx)));

			self.buffer = substr(self.buffer, idx + 1);

			if (line == '' || take_pdu_line(line) || !looks_unsolicited(line))
				continue;

			emit_urc(line);
		}
	};

	// drain leftover URCs BEFORE the callback — it may synchronously queue
	// the next command
	let dispatch_urcs = () => drain_urcs();


	finish = (err, lines) => {
		let cur = self.current;

		if (!cur)
			return;

		self.current = null;

		if (cur.timer)
			cur.timer.cancel();

		// drain leftover URCs BEFORE the callback — it may synchronously queue
		// the next command, which resets the buffer
		dispatch_urcs();

		// the port answered (see on_answer above) — everything except silence
		if (self.on_answer && err?.error != 'timeout' && err?.error != 'closed')
			self.on_answer();

		// every exchange at debug level, raw response lines included — the
		// field-analysis gold (CGCONTRDP/CGPADDR dotted tokens, GTDNS, …).
		// Errors log at warn so a silent line-drop never hides a failure.
		// Auth commands are redacted — never log credentials.
		//
		// EXCEPT a bare ERROR to a PROBE (send option `probe`): a read of a
		// vendor setting that only some modules have, asked to find out.
		// Mostly its ERROR means "not in this firmware", printed as a warning
		// on every modem start — AT+QCFG="autoconnect" and "iotopmode" on an
		// RG502Q-EA, AT+QNWLOCK="common/5g" on an EG25-G, which has no 5G
		// (ddimension/wwand#47). But a busy modem answers a bare ERROR too, so
		// the line says only what was seen, not that the command is absent.
		// A timeout or a +CME ERROR to a probe still warns. A probe may name
		// what its bare ERROR means instead (a string): the setting wording is
		// wrong for an eUICC probe, where it means "no ISD-R on this card".
		//
		// AND an error the CALLER HANDLES ITSELF (send option `expect_errors`,
		// a regex over "<error> <code>"): a +CME ERROR the caller reads as
		// success, like Quectel's 504 "session is ongoing" to AT+QGPS=1 — the
		// receiver is already running. Logged as a warning, it contradicted
		// the very next line ("receiver on — was already running") on every
		// reload (ddimension/wwand#51).
		let declined = (cur.probe && err?.error == 'ERROR');
		let expected = (err && cur.expect_errors &&
			match(sprintf('%s %s', err.error ?? '', err.code ?? ''), cur.expect_errors));
		let note = declined
			? sprintf(' (%s)', type(cur.probe) == 'string' ? cur.probe : 'optional setting, declined by the modem')
			: expected ? ' (an answer the caller expects)' : '';

		log(!err ? 'debug' : (declined || expected) ? 'info' : 'warn', sprintf('%s -> %s%s', redact(cur.cmd),
			err ? sprintf('error: %s%s', err.error ?? '?', err.code != null ? sprintf(' %s', err.code) : '')
			    : join(' | ', lines ?? []),
			note));

		if (cur.cb)
			cur.cb(err, { lines: lines });

		next();
	};

	next = () => {
		if (self.current || !length(self.queue))
			return;

		let cur = self.current = shift(self.queue);

		// the buffer is NOT cleared: it belongs to the byte stream, not to a
		// command. Anything still in it is either a partial line whose rest is
		// on the way, or idle noise the line loop below skips.
		cur.lines = [];
		cur.prefix = cmd_prefix(cur.cmd);
		// ATD, ATA and ATO end in a call-progress code, not in OK: V.250
		// (07/2003) 6.3.1 lists NO CARRIER, BUSY, NO ANSWER and NO DIALTONE
		// as the final results of a dial. Treated as URCs they were dropped
		// and the dial ran into its timeout (HW-observed: a VoLTE ATD on the
		// RG650E answered NO CARRIER at once, 2026-11-13).
		cur.dial = match(cur.cmd ?? '', /^AT[DAO]/i) != null;

		cur.timer = timer_once(cur.timeout, () => {
			log('warn', sprintf('timeout waiting for reply to %s', redact(cur.cmd)));
			finish({ error: 'timeout' }, cur.lines);
		});

		push(self.sent, cur.cmd);

		while (length(self.sent) > ECHO_MEMORY)
			shift(self.sent);

		transport.write(cur.cmd + '\r');
	};

	transport.on_data((chunk) => {
		let cur = self.current;

		self.buffer += chunk;

		if (!cur) {
			// unsolicited data outside a command: surface URC-looking lines
			// (+CODE...), discard the rest
			drain_urcs();
			return;
		}

		// PDU-prompt commands (AT+CMGS=<len>): the modem answers with a bare
		// '> ' prompt (NO newline) and then waits for the payload + Ctrl-Z. Send
		// it once the prompt appears, before the line loop (which needs '\n').
		if (cur.payload != null && !cur.payload_sent) {
			let p = index(self.buffer, '>');

			if (p >= 0) {
				cur.payload_sent = true;
				// consume only THROUGH the prompt — wiping the whole buffer
				// would also drop anything the modem already sent behind it
				self.buffer = substr(self.buffer, p + 1);
				transport.write(cur.payload + '\x1a');
			}
		}

		let idx;

		while ((idx = index(self.buffer, '\n')) >= 0) {
			let line = trim(substr(self.buffer, 0, idx));

			self.buffer = substr(self.buffer, idx + 1);

			line = strip_echo(line);   // drop blanks and our own echo

			if (line == '' || take_pdu_line(line))
				continue;

			if (line == 'OK')
				return finish(null, cur.lines);

			if (line == 'ERROR' || line == 'COMMAND NOT SUPPORT')
				return finish({ error: 'ERROR' }, cur.lines);

			let m = match(line, /^\+(CME|CMS) ERROR: *(.*)$/);

			if (m)
				return finish({ error: lc(m[1]), code: m[2] }, cur.lines);

			// RING stays a URC even here: it announces a call, it does not
			// answer the dial
			if (cur.dial && !match(uc(line), /^RING( [0-9]+)?$/) && is_bare_urc(line))
				return finish({ error: lc(line) }, cur.lines);

			// a URC that lands between the lines of a response is NOT part of
			// the answer: route it to the state machine instead of letting it
			// pose as a reply line (it used to be pushed here and never
			// reached on_urc at all — every PDN/registration event arriving
			// inside a command window was lost).
			if (is_urc_line(line, cur.prefix)) {
				emit_urc(line);
				continue;
			}

			push(cur.lines, line);
		}
	});

	// The URC set is extended AFTER the port is open: which vendor URCs a modem
	// emits is only known once identify has run, and identify runs over this very
	// engine. Merged, never replaced — the 3GPP defaults always apply.
	self.add_urc_prefixes = function(list) {
		let seen = {};

		for (let p in self.urc_prefixes)
			seen[p] = true;

		for (let p in (list ?? [])) {
			// a prefix is stored without its sigil; tolerate '+QIND' / '^RSSI'
			let u = uc(trim(replace(trim(p), /^[+^$]/, '')));

			if (u != '' && !seen[u]) {
				seen[u] = true;
				push(self.urc_prefixes, u);
			}
		}

		return self.urc_prefixes;
	};

	// An AT command is terminated by CR, so a control character INSIDE one
	// splits it into two commands on the wire: a modem told to dial
	// `AT+CGDCONT=1,"IP","x<CR>ATD*99#"` executes the second half. Config
	// values (apn, username, password) are interpolated into these strings by
	// the per-vendor tables, and quoted AT strings have no escape mechanism at
	// all — so the command is refused HERE, the one point every command passes
	// through, instead of escaping at each of those build sites (and every
	// future one). A plain `"` cannot inject anything; it only makes the modem
	// answer ERROR, and config.uc warns about it when parsing.
	// scanned BYTE-WISE on purpose: ucode's regexes run on a C string and stop
	// at a NUL, so match(/[[:cntrl:]]/) reports "clean" for "ATI\0…\rATD…" —
	// it never sees the CR behind the NUL. length()/ord() are NUL-safe.
	let ctrl_at = (s) => {
		for (let i = 0; i < length(s); i++) {
			let c = ord(s, i);

			if (c < 0x20 || c == 0x7f)
				return i;
		}

		return -1;
	};

	let unsendable = (cmd) => (type(cmd) != 'string') || ctrl_at(cmd) >= 0;

	// for the log only: control bytes as '.', built byte-wise for the same
	// reason (a replace() would silently drop everything past a NUL)
	let visible = (s) => {
		let out = '';

		for (let i = 0; i < length(s); i++) {
			let c = ord(s, i);

			out += (c < 0x20 || c == 0x7f) ? '.' : chr(c);
		}

		return out;
	};

	let refuse = (cmd, cb) => {
		log('err', sprintf('refusing AT command with embedded control characters: %s',
			redact(visible(type(cmd) == 'string' ? cmd : ''))));

		// async like every other completion, so callers cannot be re-entered
		// from inside their own send() call
		if (cb)
			timer_once(0, () => cb({ error: 'invalid_command' }, []));
	};

	self.send = function(cmd, cb, o) {
		if (unsendable(cmd))
			return refuse(cmd, cb);

		push(self.queue, {
			cmd: cmd,
			cb: cb,
			timeout: o?.timeout ?? DEFAULT_TIMEOUT,
			// true, or a string naming what a bare ERROR means (see finish)
			probe: (type(o?.probe) == 'string') ? o.probe : !!o?.probe,
			expect_errors: o?.expect_errors,
		});

		next();
	};

	// two-phase prompt command (AT+CMGS PDU mode): send `cmd`, wait for the '>'
	// prompt, then write `payload` + Ctrl-Z. cb gets the final reply lines (e.g.
	// "+CMGS: <ref>"). Longer default timeout — sending includes an OTA round trip.
	self.send_pdu = function(cmd, payload, cb, o) {
		if (unsendable(cmd))
			return refuse(cmd, cb);

		push(self.queue, {
			cmd: cmd,
			payload: payload,
			cb: cb,
			timeout: o?.timeout ?? 60000,
		});

		next();
	};

	self.run_sequence = function(cmds, done) {
		run_sequence(self, log, cmds, done);
	};

	// discard pending serial noise (old M9200B empty_serial_buffers quirk)
	self.drain = function() {
		if (!self.current && transport.drain)
			transport.drain();
	};

	// close(): stop and drop. Whatever was queued is discarded WITHOUT its
	// callback — every teardown is written against that: a callback that ran
	// here would re-arm timers, advance an init chain or count a failure
	// after the modem object has started to go (modem.uc teardown, NCM's
	// cfun_cycle, make_fail). Use abort() where a caller must hear back.
	self.close = function() {
		if (self.current?.timer)
			self.current.timer.cancel();

		self.closed = true;
		self.current = null;
		self.queue = [];
		transport.close();
	};

	// abort(): close, and complete what was in flight with { error: why }
	// (default 'closed') — for the one owner that stops using a port while
	// the modem lives on and somebody is waiting: telemetry giving up a dead
	// at2, whose refresh would otherwise never call done() and leave its
	// driver 'running' for good (ddimension/wwand#60). The callbacks run
	// after the close; one that sends again must not do so on THIS engine
	// (send() does not refuse a closed one — teardown relies on close()
	// staying silent) — the at2 give-up switches telemetry to the control
	// engine before it aborts, and telemetry_at() resolves it per send.
	self.abort = function(why) {
		let pending = [];

		if (self.current)
			push(pending, self.current);

		for (let e in self.queue)
			push(pending, e);

		self.close();

		for (let e in pending)
			if (e.cb)
				e.cb({ error: why ?? 'closed' }, null);
	};

	return self;
};
