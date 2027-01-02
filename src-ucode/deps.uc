// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — the dependency object the daemon is constructed with.
//
// Everything the daemon needs from the outside world and refuses to reach for
// itself: opening a transport, logging, re-reading uci, driving netifd over
// ubus, and the handful of writers that put learnt facts BACK into the user's
// config. It lived inside main.uc's run_daemon(), 470 lines deep in a function
// that also builds the ubus connection and enters the uloop — so nothing here
// was reachable from a test, including the uci writers, which are the only code
// in the tree that edits a user's /etc/config/network on its own initiative.
//
// The seam turned out to be small: these closures capture six values from
// run_daemon and never call back into the daemon object. They are parameters
// now, and `cursor` among them — the eleven inline libuci.cursor() calls were
// what made the writers untestable, more than the nesting did.
//
//   o = { conn, datapath_fx, netifd_cb, autosetup_mux_id, cursor, read_config }
//
// `netdev` and `proto` are NOT among them, though a first cut passed both: they
// occur here only as PROPERTY names (`s.proto`, `control?.netdev`), while the
// identifiers of those names are locals of autosetup_mux_id over in main.uc.
// Reading that off a grep instead of off the scope produced a daemon that died
// at start-up with "access to undeclared variable netdev" — caught on hardware,
// because no test in this tree reaches main.uc's wiring. That gap is what this
// split exists to start closing.
//
// `cursor` is a FACTORY, not a cursor: the original called o.cursor() at
// each site and let it go out of scope, and a long-lived cursor caches, which
// would change when a writer sees another writer's commit.

'use strict';

import * as board from 'wwand.board';
import * as config from 'wwand.config';
import { SIM_OVERRIDABLE } from 'wwand.context_common';
import * as discovery from 'wwand.discovery';
import * as logmod from 'wwand.log';
import * as modeswitch from 'wwand.modeswitch';
import * as netlink from 'wwand.netlink';
import * as transport from 'wwand.transport';
import * as uloop from 'uloop';
import * as fs from 'fs';

// netifd device detour placeholder (netifd_device_detour): a name no device
// ever carries — netifd keeps an interface on it waiting, harmlessly
const DETOUR_DEVICE = 'wwand-detour';

// A netifd device detour the daemon did not finish (it died between the two
// reloads, netifd_device_detour): put every interface's device back. Run by
// main.uc BEFORE the first config read, so the daemon never parses the
// placeholder as a device. Returns the section names restored; commits only
// when there is one.
export function detour_restore(c)
{
	let done = [];

	c.foreach('network', 'interface', (sec) => {
		if (sec.wwand_detour == null)
			return;

		c.set('network', sec['.name'], 'device', sec.wwand_detour);
		c.delete('network', sec['.name'], 'wwand_detour');
		push(done, sec['.name']);
	});

	if (length(done))
		c.commit('network');

	return done;
};

// the environment of an event's hotplug scripts (create, `hotplug`). PATH is
// set here: the map handed to uloop.process is the child's whole environment.
// (`ev`, not `type`: the builtin type() is needed in here.)
export function hotplug_env(ev, data)
{
	let env = { PATH: '/usr/sbin:/usr/bin:/sbin:/bin',
	            WWAND_EVENT: replace(ev ?? '', /^wwand\./, ''), ACTION: data?.event ?? '',
	            DATA: sprintf('%J', data ?? {}) };

	for (let k, v in (data ?? {}))
		if (k != 'event' && match(k, /^[a-z][a-z0-9_]*$/) && index([ 'string', 'int', 'double', 'bool' ], type(v)) >= 0)
			env[uc(k)] = sprintf('%s', v);

	return env;
};

export function create(o)
{
	// a cursor whose commits carry only its own changes (main.uc gives it a
	// private delta directory); the shared one where none was handed in
	let isolated_cursor = () => {
		let mk = o.cursor_isolated ?? o.cursor;

		return mk();
	};

	let conn = o.conn;

	// One NMEA reader per modem id. wwand.gps ships in the OPTIONAL wwand-gps
	// package, so it is require()d lazily and remembered — including the
	// failure, so a missing package is reported once rather than once a second.
	let gps_readers = {}, gps_loc_said = {}, gps_mod, gps_tried = false;

	// retire_wan6: the last shape of a `<parent>_6` section we declined to
	// park, per section name — so the reason is stated once and again only when
	// it changes. See the comment at the refusal.
	let retire_declined = {};

	// Injected the way the cursor is, and for the same reason: the RULE below
	// is the part worth pinning and it cannot be reached through a real
	// `system()` and a real clock.
	let run = o.run ?? ((cmd) => system(cmd));
	let now_s = o.now ?? (() => time());

	// Apply a network- or GNSS-supplied time ONLY when the clock is clearly
	// unset (an RTC-less router before NTP), so we never fight sysntpd.
	// Threshold: any clock before 2021 is unset. busybox date sets UTC; the RTC
	// is left to the OS.
	//
	// A LOCAL, not just a property of the returned object. It is called from
	// two places — NITZ, and the GNSS reader's epoch callback — and the second
	// one used to reach for `o.set_clock`, which nothing ever sets: main.uc
	// builds deps without it (main.uc:361), so `option gnss_set_time` was a
	// silent no-op and the test that "proved" it passed only because it
	// injected the property the production path does not have.
	//
	// opts.tolerance (seconds) is the NITZ rule instead (modem option
	// nitz_time): step whenever the clock is further off than that. A box
	// without an RTC boots with its image's BUILD DATE, which the "plainly
	// unset" rule takes for a sane clock — so a router whose NTP servers are
	// out of reach kept that date (a Raspberry Pi 4 on 2026-06-29 a week after
	// the fact, 2026-10-01). The tolerance is what keeps NITZ from fighting
	// sysntpd: within it NTP's finer time stands, beyond it the clock is not
	// merely drifting but wrong.
	//
	// CLOCK_FLOOR: no real network or GNSS time is older than this code, so an
	// epoch before it is treated as the source's stale fallback date, never as
	// a correction. Without it the tolerance rule takes such a time for a clock
	// "far off" and steps to it: a Fibocom FM350-GL (81600.0000.00.29.23.06_GC) answers MBIM NITZ
	// with 2010-01-01 00:00:36 right after the radio comes on, a valid date
	// that nitz_epoch passes, and the router ran in 2010 until the network's
	// real time arrived seconds later (HW-observed, J3455 box, 2026-11-30).
	const CLOCK_FLOOR = 1767225600;   // 2026-01-01 00:00 UTC
	let set_clock = (epoch, tz_min, source, opts) => {
		if (!epoch || epoch < CLOCK_FLOOR)
			return false;

		let now = now_s();

		if (opts?.tolerance != null) {
			let off = (epoch > now) ? epoch - now : now - epoch;

			if (off <= opts.tolerance)
				return false;
		}
		else if (now >= 1609459200)   // 2021-01-01: clock already sane
			return false;

		run(sprintf('date -u -s @%d >/dev/null 2>&1', epoch));
		logmod.log('notice', 'set system clock from %s: %d utc (was %d)', source ?? 'NITZ', epoch, now);

		return true;
	};

	let load_gps = () => {
		if (gps_tried)
			return gps_mod;

		gps_tried = true;

		// injected by the tests, the same way the uci cursor is: the rules
		// below (one port one reader, a changed port, a re-registering modem)
		// are the part worth pinning, and they cannot be reached through a
		// module that insists on a real tty
		if (o.gps != null) {
			gps_mod = o.gps;

			return gps_mod;
		}

		try {
			gps_mod = require('wwand.gps');
		}
		catch (e) {
			// NOT SILENT. A missing package and a BROKEN one look identical
			// from here, and the broken case is the one worth a line: it
			// disables the feature for the life of the daemon while
			// `modem_gps` reports "package not installed", which sends the
			// reader looking in the wrong place. The message only appears
			// where wwand-gps is genuinely expected — nothing calls this
			// unless a modem has `option gnss`.
			logmod.log('info', 'gps: wwand.gps could not be loaded (%s) — is wwand-gps installed?',
				replace(sprintf('%s', e), /\n.*$/, ''));
			gps_mod = null;
		}

		return gps_mod;
	};
	let datapath_fx = o.datapath_fx;
	let netifd_cb = o.netifd_cb;
	let autosetup_mux_id = o.autosetup_mux_id;
	let load_config = o.read_config;

	// Every event also runs the scripts in /etc/hotplug.d/wwand/, the
	// OpenWrt way (hotplug-call): a script needs no resident `ubus listen`.
	// The environment carries the event — ACTION (its name), WWAND_EVENT
	// (modem | context), MODEM / INTERFACE / CONTEXT, each scalar field upper
	// case (TEXT, SENDER, ...) and the whole of it as JSON in DATA. Passed by
	// uloop.process as an environment, never through a shell: an SMS text is
	// written by whoever knows the number. Nothing is spawned while the
	// directory does not exist.
	let hotplug = o.hotplug ?? ((ev, data) => {
		if (!fs.stat('/etc/hotplug.d/wwand'))
			return;

		uloop.process('/sbin/hotplug-call', [ 'wwand' ], hotplug_env(ev, data), () => null);
	});

	return {
		transport_open: transport.open,
		log: (level, msg) => logmod.log(level, '%s', msg),
		// re-parse uci on demand (context_up refreshes params on every up)
		read_config: load_config,
		emit_event: (type, data) => {
			conn.event(type, data);
			hotplug(type, data);
		},
		datapath_fx: datapath_fx,
		// THE COMMAND EXECUTOR for the router-level actions (a reboot). It was
		// never passed on: the modem ladder did not notice, because
		// modem_common.make_recovery falls back to netlink.default_fx on its
		// own, but the vanished-modem escalation in daemon.uc called
		// `deps.recovery_fx?.run?.(['reboot'])` with no fallback — so its
		// reboot rung logged "rebooting" and did nothing, on every install.
		// Measured on the NR7101 (192.168.203.242, 2026-09-25): the modem left
		// the USB bus, the reset pulse did not revive it (as its own comment
		// says it does not on that board), and the router sat without WAN
		// for 37 hours. datapath_fx IS a netlink.default_fx, whose run() is
		// the same system() the modem ladder uses.
		recovery_fx: datapath_fx,
		// board profile: modem power/reset GPIOs + status LEDs (no-op on an
		// unknown board). Recovery power-cycles/resets the modem through it.
		board: board.create({ log: (level, msg) => logmod.log(level, '%s', msg) }),
		resolve_modem_device: discovery.resolve_modem_device,
		// enumerate physically-present control devices for the LuCI picker
		list_present: () => discovery.list_present(),
		control_sibling: (netdev) => discovery.rich_control_sibling(netdev),
		// learn-back: record a discovered IMEI onto its wwand_modem section so a
		// loose config self-stabilises. Best-effort; never blocks bring-up.
		learn_identity: (section, info) => {
			if (!info?.imei)
				return;
			let cursor = o.cursor();
			if (cursor.get('network', section) == null)
				return;   // not a real section (e.g. a compat_* synthesized modem)
			if (cursor.get('network', section, 'imei') == info.imei)
				return;   // already recorded
			cursor.set('network', section, 'imei', info.imei);
			if (info.serial && !cursor.get('network', section, 'serial'))
				cursor.set('network', section, 'serial', info.serial);
			cursor.commit('network');
			logmod.log('notice', 'learn_identity: recorded IMEI %s on modem %s', info.imei, section);
		},
		// learn-back: replace a fragile `device '/dev/cdc-wdmX'` node artifact on a
		// wwand_modem with its STABLE USB path (`option path`). The cdc-wdm number
		// shuffles across USB enumeration order / reboots, so a two-modem box can
		// wake up with the section pointing at the wrong modem (HW-seen on the
		// GL-X3000: RM520N + an E392 stick). Fires from modem_registered, i.e. only
		// once THIS modem has actually registered on that node — so it always
		// records the working modem's path and can never lock in a wrong/flapping
		// one, and it converts the binding while the node is still correct (before
		// a reboot can shuffle it). Only ever touches a cdc-wdm node artifact;
		// netdev / imei / serial / existing path bindings are left untouched.
		learn_modem_path: (section, control_device) => {
			if (!control_device || substr(control_device, 0, 12) != '/dev/cdc-wdm')
				return;   // only USB cdc-wdm control nodes have a resolvable sysfs path
			let cursor = o.cursor();
			let cur_dev = cursor.get('network', section, 'device');
			if (!cur_dev || substr(cur_dev, 0, 12) != '/dev/cdc-wdm')
				return;   // no cdc-wdm node artifact to fix (or a compat modem)
			let spath = discovery.sysfs_path_of('/sys/class/usbmisc/' +
				substr(control_device, 5) + '/device');
			if (!spath)
				return;
			cursor.set('network', section, 'path', spath);
			cursor.delete('network', section, 'device');
			cursor.commit('network');
			logmod.log('notice', 'learn_path: modem %s rebound to stable USB path %s (dropped cdc-wdm node artifact)',
				section, spath);
		},
		// A protocol switch just made `option protocol` wrong. Clearing it
		// is the point (see daemon.modem_set_protocol): a pin that
		// contradicts the recognised driver disarms hardware recovery for
		// that modem, persistently. Only ever REMOVES, and only when the pin
		// disagrees with what was just switched to.
		clear_protocol_pin: (section, target) => {
			if (!section || !target)
				return;

			let cursor = o.cursor();
			let pin = cursor.get('network', section, 'protocol');

			if (pin == null || pin == '' || pin == target)
				return;   // nothing pinned, or it already names the new one

			cursor.delete('network', section, 'protocol');
			cursor.commit('network');
			logmod.log('notice', 'modem %s: switched to %s — cleared the stale `option protocol %s` (a pin the driver contradicts disarms hardware recovery)',
				section, target, pin);
		},
		// A PIN the card now holds (simops: a PIN change, or a PIN query turned
		// on with `store`): onto the wwand_modem or wwand_sim section it is to
		// come from at the next SIM step. Left as it was, the next boot enters
		// the old PIN and burns an attempt on every start until the guard
		// stops it. `expect` = the value the section must still hold, so a
		// pincode edited meanwhile is never overwritten. The isolated cursor
		// commits this one option, never an operator's staged edits; the
		// daemon has already updated its running config, so the reload that
		// follows applies nothing (a pincode is outside the restart signature).
		// `card` = { iccid, imsi } of the card in use, for a wwand_sim: the
		// section must still name that card, or an override re-pointed at
		// another card meanwhile would receive this card's PIN.
		// -> { written, reason? }
		store_pincode: (section, stype, pin, expect, card) => {
			if (!section || !match(pin ?? '', /^[0-9]{4,8}$/))
				return { written: false, reason: 'invalid' };

			let cursor = isolated_cursor();

			if (cursor.get('network', section) != stype)
				return { written: false, reason: 'no_section' };

			if (stype == 'wwand_sim') {
				// the same normalisation as modem_common.match_sim_override
				let norm = (x) => replace(lc(x ?? ''), /f+$/, '');
				let s_iccid = cursor.get('network', section, 'iccid');
				let s_imsi = cursor.get('network', section, 'imsi');
				let same = (s_iccid && card?.iccid && norm(s_iccid) == norm(card.iccid)) ||
				           (s_imsi && card?.imsi && s_imsi == card.imsi);

				if (!same)
					return { written: false, reason: 'other_card' };
			}

			let cur = cursor.get('network', section, 'pincode') ?? '';

			if (expect != null && cur != expect)
				return { written: false, reason: 'changed' };

			if (cur == pin)
				return { written: false, reason: 'unchanged' };

			cursor.set('network', section, 'pincode', pin);
			cursor.commit('network');
			logmod.log('notice', 'stored the new SIM PIN on %s %s', stype, section);

			return { written: true };
		},
		// A band edit the modem does not keep (daemon persist_bands): the lists
		// go onto its wwand_modem section, an empty one removes the option.
		// commit() only — the reload that may follow applies nothing, the
		// daemon has already updated its running config. false = no such
		// section (a compat_* modem synthesized from a legacy interface).
		record_bands: (section, lists) => {
			let cursor = o.cursor();

			if (cursor.get('network', section) != 'wwand_modem')
				return false;

			for (let k, v in lists) {
				if (length(v))
					cursor.set('network', section, k, v);
				else
					cursor.delete('network', section, k);
			}

			cursor.commit('network');
			logmod.log('notice', 'modem %s: band lists kept in uci (%s) — the modem does not store them itself',
				section, join(', ', map(keys(lists), (k) => sprintf('%s=%s', k,
					length(lists[k]) ? join(' ', lists[k]) : 'all'))));
			return true;
		},
		// learn-back: record the resolved l3 device name on the interface as
		// `option device` (one stable handle for VRF/firewall/LuCI). Idempotent;
		// NEVER overwrites a user value. commit() only (no netifd reload → no bounce).
		learn_device: (iface_section, l3name) => {
			if (!iface_section || !l3name)
				return;
			let cursor = o.cursor();
			if (cursor.get('network', iface_section) == null)
				return;   // not a real section
			let cur = cursor.get('network', iface_section, 'device');
			if (cur == l3name)
				return;   // already recorded
			if (cur != null && cur != '')
				return;   // user sovereignty: never clobber an explicit device
			cursor.set('network', iface_section, 'device', l3name);
			cursor.commit('network');
			logmod.log('notice', 'learn_device: recorded l3 device %s on interface %s',
				l3name, iface_section);
		},
		// autosetup phase 1: create initial config for the first modem on an
		// unconfigured box (wwmodem_auto + interface wwan0, wan zone). Returns
		// true when written. `plugins` is the daemon's installed-datapath map,
		// needed to answer the mux question below.
		autosetup_create: (devname, plugins) => {
			let cursor = o.cursor();

			// re-check emptiness against LIVE config (a manual edit may be newer)
			let occupied = false;
			cursor.foreach('network', 'wwand_modem', () => { occupied = true; return false; });
			cursor.foreach('network', 'interface', (s) => {
				// any existing mobile-WAN interface — wwand's own or a stock
				// qmi/mbim/ncm one (uqmi / umbim / comgt-ncm) — means the box is
				// already configured, so never auto-grab a control device the
				// stock stack owns (device-ownership coexistence).
				if (s.proto == 'wwand' || s.proto == 'qmi' ||
				    s.proto == 'mbim' || s.proto == 'ncm') {
					occupied = true;
					return false;
				}
			});

			if (occupied || cursor.get('network', 'wwan0') != null)
				return false;

			// A kernel-`wwan` modem offers several control ports and the
			// hotplug that fires first is an accident of attach order, not
			// a choice — so ask for the best sibling on the same device
			// (qmi over mbim) instead of taking what arrived.
			devname = discovery.preferred_wwan_port(devname);

			// The same for a USB modem whose ECM/RNDIS netdev arrived before
			// its QMI/MBIM cdc-wdm: claim the cdc-wdm, never the weaker NCM
			// path of the same device (discovery.rich_control_sibling).
			// The name that ARRIVED stays in `arrived` for the owner check
			// below: an interface naming that netdev owns the modem as well.
			let arrived = devname;
			devname = discovery.rich_control_sibling(devname) ?? devname;

			// USB, kernel WWAN, and vendor MHI hotplug events use bare control
			// names. Store their character-device paths under /dev.
			let dev = (substr(devname ?? '', 0, 1) == '/') ? devname
				: ((match(devname ?? '', /^(cdc-wdm|wwan[0-9]+(qmi|mbim))/) ||
				    discovery.mhi_uci_control(devname))
					? '/dev/' + devname : devname);

			// device blocklist: even on an otherwise unconfigured box, a
			// non-wwand interface may already name this exact device (the
			// proto check above only catches the cellular ones — a
			// `proto dhcp` on wwan0 from a comgt-ncm setup would slip past).
			// Never auto-claim hardware someone else points at.
			let owner = null;

			cursor.foreach('network', 'interface', (s) => {
				if (s.proto == 'wwand' ||
				    (s.disabled != null && s.disabled != '0' && s.disabled != ''))
					return;

				for (let opt in [ 'device', 'ifname', 'ctldevice' ])
					if (s[opt] == dev || s[opt] == devname || s[opt] == arrived) {
						owner = { interface: s['.name'], proto: s.proto ?? '?' };
						return false;
					}
			});

			if (owner) {
				logmod.log('notice', 'autosetup: %s is owned by interface %s (proto %s) — not claiming it',
					dev, owner.interface, owner.proto);
				return false;
			}

			// bind by the sysfs path (stable across USB enumeration order); device
			// name is only the fallback when the path can't be resolved
			let clink = (substr(devname ?? '', 0, 7) == 'cdc-wdm')
				? '/sys/class/usbmisc/' + devname + '/device'
				: (discovery.mhi_uci_control(devname)
					? '/sys/class/mhi_uci_q/' + devname
					: '/sys/class/net/' + devname + '/device');
			let spath = discovery.sysfs_path_of(clink);

			cursor.set('network', 'wwmodem_auto', 'wwand_modem');
			if (spath)
				cursor.set('network', 'wwmodem_auto', 'path', spath);
			else
				cursor.set('network', 'wwmodem_auto', 'device', dev);
			cursor.set('network', 'wwan0', 'interface');
			cursor.set('network', 'wwan0', 'proto', 'wwand');
			// stable L3 name: datapath netdev renamed to wwand0 (matches the parser)
			cursor.set('network', 'wwan0', 'device', 'wwand0');
			cursor.set('network', 'wwan0', 'modem', 'wwmodem_auto');
			cursor.set('network', 'wwan0', 'autosetup', '1');

			// QMI gets a mux channel when this modem can actually carry one.
			// Muxing is the better datapath on QMI (a QMAP channel is what an
			// accelerated datapath attaches to, and a second APN later needs
			// no re-plumbing), but only where it works — so the question is
			// asked per MODEM, against this device's own netdev, not once per
			// box: qmimux reads that netdev's `add_mux` node and an add-on
			// answers with its own probe. MBIM and NCM keep their defaults:
			// MBIM sessions need no channel and NCM has no mux at all.
			let mux_id = autosetup_mux_id(dev, plugins);

			if (mux_id != null) {
				cursor.set('network', 'wwan0', 'mux_id', sprintf('%s', mux_id));
				logmod.log('notice', 'autosetup: %s can mux on the host side (mux_id %s) — the datapath settles it against the modem\'s own WDA answer and runs unmuxed if it says no',
					dev, mux_id);
			}

			cursor.commit('network');

			// join the default wan firewall zone
			let fw = o.cursor();
			let zone = null;

			fw.foreach('firewall', 'zone', (s) => {
				if (s.name == 'wan') {
					zone = s['.name'];
					return false;
				}
			});

			if (zone) {
				let nets = fw.get('firewall', zone, 'network');

				nets = (type(nets) == 'array') ? [ ...nets ]
					: ((nets != null && nets != '') ? [ nets ] : []);

				if (!('wwan0' in nets)) {
					push(nets, 'wwan0');
					fw.set('firewall', zone, 'network', nets);
					fw.commit('firewall');
				}
			}

			return true;
		},
		// autosetup phase 2: copy ICCID/IMSI-matched APN defaults onto the
		// autosetup interface and clear the marker — one-shot, never clobbers
		// operator values.
		autosetup_fill: (iface_section, vals) => {
			let cursor = o.cursor();

			if (cursor.get('network', iface_section) == null)
				return false;

			if (cursor.get('network', iface_section, 'autosetup') != '1')
				return false;   // marker gone: the operator took over

			let cur_apn = cursor.get('network', iface_section, 'apn');

			// nothing to fill (vals null: no table match) or the operator set an
			// APN meanwhile: write nothing, but end the one-shot all the same —
			// the autosetup run is over either way
			if (vals == null || (cur_apn != null && cur_apn != '')) {
				cursor.delete('network', iface_section, 'autosetup');
				cursor.commit('network');
				return false;
			}

			cursor.set('network', iface_section, 'apn', vals.apn);

			if (vals.pdp_type)
				cursor.set('network', iface_section, 'pdp_type', vals.pdp_type);

			if (vals.auth)
				cursor.set('network', iface_section, 'auth', vals.auth);

			if (vals.username)
				cursor.set('network', iface_section, 'username', vals.username);

			if (vals.password)
				cursor.set('network', iface_section, 'password', vals.password);

			cursor.delete('network', iface_section, 'autosetup');
			cursor.commit('network');
			return true;
		},
		// A per-SIM section written for a module, not by the user: an SGP.32
		// assistant reporting the connectivity parameters of the profile it
		// just enabled (SGP.32 v1.3 5.9.24) is the case it exists for. One
		// section per ICCID, `wwsim_<iccid>`, marked `option origin <origin>`.
		//
		// IT NEVER TOUCHES A SECTION IT DID NOT WRITE. Any other wwand_sim
		// for the same ICCID (no origin, or another one) is the user's, and a
		// hand-written override must beat whatever a card or an eIM reports —
		// the same rule autosetup_fill keeps for the interface. Removing the
		// `origin` line is how a user takes a written section over.
		//
		// fields: the SIM_OVERRIDABLE options; null or '' removes one. An
		// unknown pdp_type or auth is dropped rather than written, because the
		// parser would only warn about it and fall back anyway.
		// opts.create_only: write only when there is no section yet. For a
		// card that reports nothing (an emulated consumer eUICC): the section
		// is left for the user to fill in, and the next report must not empty
		// what they put there.
		// -> { written, section?, reason? } with reason 'invalid' | 'foreign'
		//    | 'exists' | 'unchanged'
		sim_upsert: (iccid, fields, origin, opts) => {
			if (type(iccid) != 'string' || !match(iccid, /^[0-9]{18,20}[Ff]?$/) ||
			    type(origin) != 'string' || !match(origin, /^[a-z0-9_]+$/))
				return { written: false, reason: 'invalid' };

			let cursor = o.cursor();
			let name = 'wwsim_' + lc(iccid);
			let mine = null, foreign = null;

			cursor.foreach('network', 'wwand_sim', (s) => {
				if (lc(s.iccid ?? '') != lc(iccid))
					return;

				if (s.origin == origin)
					mine = s['.name'];
				else
					foreign = s['.name'];
			});

			if (foreign)
				return { written: false, section: foreign, reason: 'foreign' };

			// the name is taken by something that is not our section for
			// this card (another type, another ICCID): not ours either
			if (!mine && cursor.get('network', name) != null)
				return { written: false, section: name, reason: 'foreign' };

			if (mine && opts?.create_only)
				return { written: false, section: mine, reason: 'exists' };

			name = mine ?? name;

			let allowed = {
				pdp_type: [ 'ipv4', 'ipv6', 'ipv4v6' ],
				auth: [ 'none', 'pap', 'chap', 'both' ],
			};
			let want = {};

			for (let k in SIM_OVERRIDABLE) {
				let v = fields?.[k];

				v = (v != null && v != '') ? sprintf('%s', v) : null;

				if (v != null && allowed[k] && !(v in allowed[k]))
					v = null;

				want[k] = v;
			}

			if (mine) {
				let same = true;

				for (let k, v in want)
					if ((cursor.get('network', name, k) ?? null) != v)
						same = false;

				if (same)
					return { written: false, section: name, reason: 'unchanged' };
			} else {
				cursor.set('network', name, 'wwand_sim');
				cursor.set('network', name, 'iccid', iccid);
				cursor.set('network', name, 'origin', origin);
			}

			for (let k, v in want)
				if (v == null)
					cursor.delete('network', name, k);
				else
					cursor.set('network', name, k, v);

			cursor.commit('network');
			logmod.log('notice', 'sim_upsert: %s %s for ICCID %s (origin %s)',
				mine ? 'updated' : 'created', name, iccid, origin);
			return { written: true, section: name };
		},
		// RNDIS v6 model (see docs/reference.md "RNDIS IPv6"): the modem's
		// v6 arrives via RA on the parent netdev; a dhcpv6 subinterface
		// <parent>_6 on @<parent> lets netifd run the v6 client natively.
		// Persisted (LuCI-visible, never deleted, auto 1, parent's zone
		// as `option zone`), then committed and brought up with a
		// `network reload` + down/up — the same sequence /sbin/ifup runs.
		// The commit is the load-bearing step: netifd re-reads uci on
		// reload, so the section must be on disk first. A user-defined
		// section (device/ifname @<parent> + proto dhcpv6) wins: nothing
		// is written, and the up targets THAT section's name.
		ensure_wan6: (parent, pdp_type) => {
			let name = parent + '_6';
			let want = '@' + parent;

			// RFC 7278 on an IPv6-ONLY APN. A mobile network hands out a
			// single /64 on the WAN link and delegates no prefix, so
			// odhcp6c has nothing to give the LAN and clients get no
			// address at all. `extendprefix` is what makes it share that
			// /64 (dhcpv6.script: mask 64 + no PREFIXES + EXTENDPREFIX ->
			// proto_add_ipv6_prefix). The `proto wwand` path already does
			// the equivalent itself in the shim; this is the subinterface,
			// which is the only place the ipv6-only RNDIS/NCM model has an
			// address at all — there the modem's RA is the whole story.
			//
			// Set for EVERY v6-capable PDP, ipv4v6 included — and reaching
			// this function already means the context is one (the daemon
			// gates on pdp_type != 'ipv4').
			//
			// What makes RFC 7278 necessary is IPv6 WITHOUT a delegated
			// prefix, and nothing else. Whether IPv4 is also present does
			// not enter into it: a dual-stack PDP is handed the same single
			// /64 with no delegation, so its LAN clients get no IPv6 either
			// — the working IPv4 merely hides the symptom. (The
			// IPv4-unavailable case is a different problem with a different
			// answer, RFC 6877 / 464XLAT, which lives in the modem or the
			// network, not here.) Keying the option on ipv6-only was
			// therefore wrong on its own terms, and doubly so because
			// pdp_type defaults to ipv4v6 — an interface that never spelled
			// it out never qualified.
			let want_extend = true;

			// logmod, not bare log — there is no `log` in this scope (the
			// deps arrows live outside daemon.create's opts); a bare call
			// here threw "Reference error: access to undeclared variable
			// log" on every RNDIS v6 connect (sponsor field report,
			// 2026-08-30)
			logmod.log('info', 'dhcpv6 subinterface %s: extendprefix=1 (RFC 7278, pdp %s)',
				name, pdp_type ?? 'v6-capable');

			// the parent's firewall zone (read-only lookup): carried as
			// `option zone`, so fw4 joins the subif to that zone and
			// tracks its IP updates. The zone IDENTIFIER is the zone's
			// NAME (option name) — NOT the uci section name, which is
			// an anonymous cfgXXXXXX on most boxes.
			let zone = null;
			let fw = o.cursor();
			fw.foreach('firewall', 'zone', (s) => {
				let nets = fw.get('firewall', s['.name'], 'network');

				// both spellings: `list network 'wan'` and the classic
				// space-separated `option network 'wan wan6'`
				nets = (type(nets) == 'array') ? [ ...nets ]
					: ((nets != null && nets != '') ? split(nets, /[ \t]+/) : []);

				if (parent in nets) {
					zone = s.name ?? s['.name'];
					return false;
				}
			});

			// a matching section already exists (user-defined OR our own) —
			// netifd manages it, nothing to write. Both spellings of the
			// device reference count (ifname is the legacy uci option,
			// device the modern one).
			let have = false, have_name = null;
			let cursor = o.cursor();
			cursor.foreach('network', 'interface', (s) => {
				if ((s.device == want || s.ifname == want) &&
				    (s.proto == 'dhcpv6' || s.proto == 'dhcpv6c')) {
					have = true;
					have_name = s['.name'];
					return false;
				}
			});

			// ONE description of the subinterface: the section, from which
			// netifd builds the interface. A second one assembled separately
			// from the same intent — an add_dynamic payload, say — comes
			// apart from it: extendprefix reaches the saved section and never
			// the running instance, so the config on disk and the interface
			// actually doing the work disagree.
			let opts = { proto: 'dhcpv6', device: want, auto: '1' };

			if (zone)
				opts.zone = zone;

			if (want_extend)
				opts.extendprefix = '1';

			// `option sourcefilter '0'` HAS TO REACH HERE TOO. On this model
			// the v6 default route comes from the modem's RA through odhcp6c,
			// not from the shim — and odhcp6c source-restricts RA routes unless
			// it is told otherwise (dhcpv6.sh:207 exports NOSOURCEFILTER=1;
			// dhcpv6.script:119 reads it and :138-144 acts on it). Without this
			// the option looked applied on the parent and silently did nothing
			// for the half that actually installs the default route on this
			// model — a split that cannot be debugged from the outside.
			//
			// ONE KNOWN WAY the filter turns fatal rather than merely
			// suboptimal, stated because it is easy to reach for and hard to
			// see: a kernel built without CONFIG_IPV6_SUBTREES refuses any
			// route carrying a source prefix outright (net/ipv6/route.c:
			// 3805-3810, 6.18.41 — "Specifying source address requires
			// IPV6_SUBTREES to be enabled"), so no default route is installed
			// and IPv6 is dead while everything else looks right. OpenWrt
			// enables the symbol by default; targets do turn it off
			// (target/linux/airoha/an7581/config-6.18 in this tree). NOTE this
			// is NOT what ddimension/wwand#31 turned out to be — that reporter
			// demonstrated his kernel accepting such a route by hand. It is a
			// real failure mode, not that one's explanation.
			//
			// uqmi hands the same flag to its own subinterface for the same
			// reason (qmi.sh:478); wwand read it in the shim and stopped there.
			//
			// BOTH SPELLINGS, AND ONLY THOSE TWO. The shim gets this option
			// through netifd, which converts it with libuci: a boolean accepts
			// exactly "true"/"1" and "false"/"0", case-sensitively, and REJECTS
			// anything else outright — the option is then dropped and never
			// reaches the handler at all (uci/blob.c:34-40, uci 2025.12.02). So
			// `no`, `off`, `disabled` and `FALSE` do not disable the filter in
			// the shim either; honouring them here would recreate the very split
			// this inherits away, only in the other direction.
			let sf = sprintf('%s', cursor.get('network', parent, 'sourcefilter') ?? '');

			if (sf == '0' || sf == 'false')
				opts.sourcefilter = '0';

			if (!have) {
				cursor.set('network', name, 'interface');

				for (let k, v in opts)
					cursor.set('network', name, k, v);

				cursor.commit('network');
			}
			else if (have_name == name) {
				// OUR OWN section from an earlier connect, predating one of
				// these defaults: fill it in. That is the case that matters in
				// the field — the subinterface already exists, so the creation
				// branch above never runs again.
				//
				// Gated on the name being ours (`<parent>_6`). A section a user
				// wrote themselves is left completely alone, which is the
				// promise made in docs/reference.md; and an explicit value is an
				// operator decision, so only an ABSENT option is ever filled in.
				let fill = (opt, val, msg) => {
					if (val == null || cursor.get('network', have_name, opt) != null)
						return false;

					logmod.log('notice', msg, have_name);
					cursor.set('network', have_name, opt, val);
					return true;
				};

				// UN-PARK, and only what we parked. `fill` cannot do this job:
				// it skips any option that is already present, and after
				// retire_wan6 `auto` is present and reads '0' — so without this
				// the subinterface would come back for a v6-capable PDP in
				// every respect except the one that starts it, permanently.
				// Keyed on our own marker rather than on `auto` itself, so an
				// operator who switched the section off by hand keeps it off.
				if (sprintf('%s', cursor.get('network', have_name, 'wwand_parked') ?? '') == '1') {
					logmod.log('notice',
						'dhcpv6 subinterface %s: un-parking it (auto 1) — the PDP is v6-capable again',
						have_name);
					cursor.set('network', have_name, 'auto', '1');
					cursor.delete('network', have_name, 'wwand_parked');
					cursor.commit('network');
				}

				let touched = fill('extendprefix', want_extend ? '1' : null,
					'interface %s: IPv6 without a delegated prefix — defaulting extendprefix=1 (RFC 7278)');

				touched = fill('sourcefilter', opts.sourcefilter,
					'dhcpv6 subinterface %s: sourcefilter=0 inherited from the parent interface') || touched;

				if (touched)
					cursor.commit('network');
			}

			// A committed section plus a reload IS the interface — which is
			// why nothing dynamic is created here any more. netifd re-reads
			// uci on `network reload`, so the commit above is the load-
			// bearing step; /sbin/ifup does exactly this (reload, then
			// down+up) and it is the sequence an operator would run by hand.
			//
			// down/up rather than a bare up, for two reasons: netifd's `up`
			// returns early on an interface that is already up (verified
			// live — the subinterface kept its uptime across the call), and
			// switching the APN between families changes nothing in uci, so
			// netifd never re-evaluates the section on its own and odhcp6c
			// keeps its old state. Field-seen on the FM350-GL, where only a
			// REBOOT used to bring v6 back. `down` also clears autostart, so
			// the `up` MUST follow it — hence the chain.
			//
			// The target is the section that actually exists: a user's may
			// carry our device alias under a different name.
			let target = have ? have_name : name;

			logmod.log('info', sprintf('dhcpv6 subinterface %s: reload + down/up for the v6-capable context',
				target));

			conn.defer('network', 'reload', {}, () =>
				conn.defer('network.interface', 'down', { interface: target }, () =>
					conn.defer('network.interface', 'up', { interface: target },
						netifd_cb('up ' + target))));

			return true;
		},

		// THE COUNTERPART TO ensure_wan6, and the reason it needs one: that
		// function persists the section deliberately ("never deleted", so the
		// operator can see and edit it in LuCI), with `auto 1`. Switching the
		// interface to an IPv4-only PDP stops wwand from ensuring it — and
		// stops there. netifd, which does not know why, goes on starting the
		// section it still finds on disk at every reload, odhcp6c comes back
		// up on a link with no v6, and the DHCPv6 resolver it installs undoes
		// the v6 DNS suppression that was the whole point. (Evidence:
		// ddimension/wwand#35 — `Interface 'fm350_6' is now up` six and a half
		// minutes after a connect wwand had already decided was v4-only.)
		//
		// `auto 0` rather than a delete, for the same reason ensure_wan6 does
		// not delete: the section is the operator's record of what wwand set
		// up, and it is turned back on below if the PDP regains its v6 half.
		//
		// OWNERSHIP IS BY NAME, and that is worth stating plainly rather than
		// claiming more. `<parent>_6` with proto dhcpv6 on `@<parent>` is an
		// ordinary OpenWrt shape a user could have written themselves, and
		// nothing on disk distinguishes the two. This makes the SAME assumption
		// ensure_wan6 already makes when it fills options into an existing
		// section of that name (:719) — one rule, not a new one. A section
		// under a DIFFERENT name is never looked up here, so the "user-defined
		// section wins" case in ensure_wan6 keeps its own lifecycle untouched,
		// which is right: a section wwand did not start is not wwand's to stop.
		retire_wan6: (parent) => {
			let name = parent + '_6';
			let want = '@' + parent;
			let cursor = o.cursor();

			if (cursor.get('network', name) == null)
				return false;

			let proto = cursor.get('network', name, 'proto');
			let dev = cursor.get('network', name, 'device') ??
				cursor.get('network', name, 'ifname');

			// not ours to touch if it is not the shape we write
			if ((proto != 'dhcpv6' && proto != 'dhcpv6c') || dev != want) {
				// ...and SAY so. This refusal was silent, which made it
				// indistinguishable from "the fix is not in this build" — the
				// position the reporter of ddimension/wwand#35 was left in on
				// 2026-09-24, holding an `ifstatus` that cannot show a uci
				// `device` and a log that said nothing.
				//
				// ONCE PER OBSERVED SHAPE, which is the same discipline the
				// `already` branch below keeps and for the same reason: this
				// runs on every connect, so a reconnect loop on an ipv4 PDP
				// would otherwise repeat it forever — and `info` is the DEFAULT
				// threshold (log.uc:19), not something one has to turn on. A
				// changed shape logs again, because that is new information.
				let seen = sprintf('%s|%s|%s', name, proto ?? '-', dev ?? '-');

				if (retire_declined[name] != seen) {
					retire_declined[name] = seen;
					logmod.log('info',
						'dhcpv6 subinterface %s: not parking it — this is not the section wwand writes (proto %s, device %s; expected dhcpv6 on %s). An IPv4-only PDP will leave it running.',
						name, proto ?? '-', dev ?? '-', want);
				}

				return false;
			}

			delete retire_declined[name];

			// `auto` is boot/reload POLICY, not runtime state: a section that
			// already reads 0 can still be running, because somebody ran
			// `ifup <parent>_6` by hand or an earlier down never landed. So the
			// write and the log are skipped on a second pass — a v4-only
			// context must not log once per connect forever — but the down is
			// issued either way. netifd takes a down on an interface that is
			// already down without complaint, and that is the only way this
			// stays idempotent in policy AND in fact.
			let already = (sprintf('%s', cursor.get('network', name, 'auto') ?? '') == '0');

			if (!already) {
				logmod.log('notice',
					'dhcpv6 subinterface %s: parking it (auto 0) — the PDP is IPv4-only',
					name);

				cursor.set('network', name, 'auto', '0');

				// marked only where WE are the one switching it off, so an
				// operator's own `auto 0` never acquires the marker and is
				// never undone by the un-park below
				cursor.set('network', name, 'wwand_parked', '1');
				cursor.commit('network');
			}

			// reload so netifd re-reads the section, then take it down: a
			// reload alone leaves a running instance running.
			conn.defer('network', 'reload', {}, () =>
				conn.defer('network.interface', 'down', { interface: name },
					netifd_cb('down ' + name)));

			return !already;
		},

		network_reload: () => conn.defer('network', 'reload', {}, netifd_cb('reload')),

		// THE NETIFD DEVICE DETOUR. netifd records a simple device's parent
		// once (device.c:197-201) and drops it only when the device object is
		// freed (device.c:238-240, simple_device_free) — never while an
		// interface's `option device` names it, down or not. A name that was a
		// mux child and is now a renamed parent (a datapath that went from QMAP
		// to raw-IP) is therefore claimed through a parent that is gone, and
		// every claim fails with DEVICE_CLAIM_FAILED (interface.c:1349-1353;
		// netifd 2026.07.08~6088f7b3). Releasing or downing it does not help;
		// only freeing does, and netifd frees a device once nothing uses it.
		//
		// So: point the interface at a placeholder and reload — the old object
		// loses its last user and goes, stale parent and all — then point it
		// back and reload again, which builds a fresh object that reads its
		// parent from sysfs. Only this interface's section changes, through a
		// cursor with its OWN delta directory, so an operator's staged but
		// uncommitted network changes stay theirs. The original device is kept
		// in `option wwand_detour` while the placeholder is in; a daemon that
		// dies between the two reloads is undone at the next start
		// (detour_restore).
		netifd_device_detour: (iface, cb) => {
			let c = isolated_cursor();
			let dev = c.get('network', iface, 'device');

			if (dev == null || dev == DETOUR_DEVICE)
				return cb({ error: 'no_device', interface: iface });

			c.set('network', iface, 'wwand_detour', dev);
			c.set('network', iface, 'device', DETOUR_DEVICE);
			c.commit('network');

			conn.defer('network', 'reload', {}, (r1) => {
				let c2 = isolated_cursor();

				c2.set('network', iface, 'device', dev);
				c2.delete('network', iface, 'wwand_detour');
				c2.commit('network');

				conn.defer('network', 'reload', {}, (r2) =>
					cb((r1 == 0 && r2 == 0) ? null : { error: 'reload_failed', first: r1, second: r2 }));
			});
		},

		set_clock: set_clock,
		// the bus a control device hangs on (discovery.attachment)
		bus_of: (device) => discovery.attachment(device),
		resolve_netdev: discovery.resolve_netdev,
		resolve_protocol: discovery.protocol_of,
		// how this modem is controlled (qmi/mbim/ncm/ppp), incl. NCM (no cdc-wdm)
		resolve_control: discovery.resolve_control,
		// hardware-path comparison for the device blocklist: a foreign
		// `devpath`/`bus` claim names the same modem without naming its
		// device node, so the block has to be decided on the sysfs path.
		hw_path: {
			claim: (raw) => discovery.claim_path(raw),
			same: (a, b) => discovery.same_hw_path(a, b),
			// an explicit `option path` is authoritative; otherwise resolve
			// from whichever node the modem actually got bound to
			modem: (cfg, control) => {
				if (cfg?.usb_path != null && cfg.usb_path != '')
					return cfg.usb_path;

				let dev = control?.device ?? cfg?.device;
				let nd = control?.netdev ?? cfg?.netdev;
				let m = dev ? match(dev, /^\/dev\/(cdc-wdm[0-9]+)$/) : null;

				if (m)
					return discovery.sysfs_path_of(sprintf('/sys/class/usbmisc/%s/device', m[1]));

				if (nd)
					return discovery.sysfs_path_of(sprintf('/sys/class/net/%s/device', nd));

				return null;
			},
		},
		// one-time usbnet mode switch for a PPP-only modem (serial port only)
		modeswitch: (o, cb) => modeswitch.attempt(o, cb),
		// the presence gate of a QRTR modem (discovery.qrtr_probe)
		qrtr_probe: (cfg) => discovery.qrtr_probe(cfg.qrtr_node),
		// ...and why it may never open: no QRTR channel driver on the MHI bus
		qrtr_channel_missing: () => discovery.qrtr_channel_missing(),
		resolve_ep_id: (cfg, device, netdev) =>
			netdev ? netlink.ep_iface_number(netdev) : null,
		resolve_ep_type: (cfg, device, netdev) =>
			netdev ? netlink.ep_type_number(netdev) : null,
		kick_interface: (interface) =>
			conn.defer('network.interface', 'up', { interface: interface }, netifd_cb('up ' + interface)),
		renew_interface: (interface) =>
			conn.defer('network.interface', 'renew', { interface: interface }, netifd_cb('renew ' + interface)),
		down_interface: (interface) =>
			conn.defer('network.interface', 'down', { interface: interface }, netifd_cb('down ' + interface)),
		// async status probe (adopt-in-place vs kick): cb(status|null). Must
		// not block — see netifd_cb above.

		// --- GNSS ------------------------------------------------------------
		//
		// ONE READER PER MODEM, which is the point of owning this. The ugps
		// arrangement this replaces had a single `config gps` section and a
		// single `gps` ubus object, so on a two-modem box only one modem could
		// ever have a position and the daemon had to arbitrate which. Nothing in
		// the hardware said so.
		//
		// wwand.gps is loaded lazily and ONCE: it ships in the optional
		// wwand-gps package, and nothing reaches here unless a modem carries
		// `option gnss`.
		gps_start: (ref, port, opts) => {
			let gps = load_gps();

			if (!gps || port == null)
				return null;

			let cur = gps_readers[ref];

			// already reading THAT port: leave it alone. Re-opening would drop a
			// fix the receiver took minutes to acquire.
			if (cur && cur.running && cur.path == port)
				return { started: false, unchanged: true, port: port };

			// ONE PORT, ONE READER. Two modem sections can name the same tty —
			// a stale `option tty`, a rebound device, a copy-pasted section —
			// and opening it twice does not give two streams: the kernel hands
			// each read to whichever fd asks first, so BOTH readers get torn
			// sentences and each modem is answered with a shredded version of
			// the same receiver. The second one is refused and told why, which
			// is a truer answer than half a fix.
			for (let other, r in gps_readers)
				if (other != ref && r && r.path == port) {
					logmod.log('warn', 'gps: %s: %s is already being read for %s — refusing to open it twice',
						ref, port, other);

					return { started: false, error: 'port_in_use', owner: other };
				}

			// a LOC reader before it (the port was not there yet) goes whole:
			// its session too, or the engine keeps reporting to a client
			// nobody reads
			if (cur) {
				cur.loc?.stop();
				cur.stop();
			}

			let r = gps.create({
				path: port,
				baud: opts?.baud,
				// The receiver's clock, subject to OUR policy: set_clock only ever
				// steps a clock that is plainly unset (pre-2021), so it cannot
				// fight sysntpd. ugps' -a steps whenever it differs by 5 s, which
				// on an NTP-synced box is a tug of war.
				on_epoch: (opts?.adjust_time ?? false)
					? (epoch) => set_clock(epoch, null, 'GNSS') : null,
				on_gone: (why) => {
					gps_readers[ref] = null;
					logmod.log('info', 'gps: %s: NMEA port %s ended (%s) — waiting for it to come back',
						ref, port, why);
				},
			});

			gps_readers[ref] = r;

			if (!r.start()) {
				// said HERE, not in gps.uc: that module is require()d and its own
				// `wwand.log` would be a second instance with no output target set
				logmod.log('warn', 'gps: %s: cannot open %s (%s)', ref, port, r.error ?? 'unknown');
				gps_readers[ref] = null;

				return { started: false, error: r.error };
			}

			logmod.log('notice', 'gps: %s: reading NMEA from %s', ref, port);

			return { started: true, port: port };
		},

		// NO NMEA PORT, BUT QMI: the same reader, fed by LOC's NMEA
		// indications instead of a tty (gps.uc loc_session) — natively on a
		// QMI modem, over the passthrough on an MBIM one. The daemon asks for
		// this only when the modem has no port; a port wins, because it needs
		// no QMI session and is the path that works on Quectel.
		gps_start_loc: (ref, modem, opts) => {
			let gps = load_gps();

			if (!gps)
				return null;

			let cur = gps_readers[ref];

			// a live session survives a re-registration; a destroyed client (the
			// modem was torn down) does not, and starts again here
			if (cur?.loc?.alive())
				return { started: false, unchanged: true, source: 'qmi_loc' };

			if (cur) {
				cur.loc?.stop();
				cur.stop();
			}

			let r = gps.create({
				path: 'qmi-loc',
				feed: true,
				on_epoch: (opts?.adjust_time ?? false)
					? (epoch) => set_clock(epoch, null, 'GNSS') : null,
			});

			r.start();

			r.loc = gps.loc_session({
				modem: modem,
				on_line: (line) => r.push(line + '\n'),
				on_state: (ev, detail) => {
					if (ev == 'started') {
						gps_loc_said[ref] = null;
						logmod.log('notice', 'gps: %s: no NMEA port — reading NMEA over QMI LOC', ref);
						return;
					}

					// said once per distinct reason: a modem without LOC answers
					// the same on every registration
					let why = sprintf('%J', detail);

					if (gps_loc_said[ref] != why) {
						gps_loc_said[ref] = why;
						logmod.log('info', 'gps: %s: no NMEA port and no QMI LOC session (%s: %J)',
							ref, detail?.stage, detail?.err);
					}
				},
			});

			gps_readers[ref] = r;
			r.loc.start();

			return { started: true, source: 'qmi_loc' };
		},

		gps_stop: (ref) => {
			let r = gps_readers[ref];

			if (!r)
				return false;

			r.loc?.stop();
			r.stop();
			gps_readers[ref] = null;
			logmod.log('info', 'gps: %s: stopped reading', ref);

			return true;
		},

		// the reader's own view, or null when there is none for this modem
		// no clock argument: the reader stamps monotonically, and handing it a
		// wall-clock `now` here would defeat that
		gps_snapshot: (ref) => {
			let r = gps_readers[ref];

			if (!r)
				return null;

			let snap = r.snapshot();

			if (r.loc)
				snap.loc = { state: r.loc.state, error: r.loc.error, indications: r.loc.indications };

			return snap;
		},

		// the shape of a modem_gps reply, which lives with the reader
		gps_status: (modem, snap) => {
			let gps = load_gps();

			return gps ? gps.status(modem, snap) : null;
		},

		iface_status: (interface, cb) =>
			conn.defer('network.interface', 'status', { interface: interface },
				(ret, reply) => cb(ret == 0 ? reply : null)),
	};
};
