// wwand tests — config model: network-native schema + stock-config compat layer.

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as fs from 'fs';
import * as config from 'wwand/config.uc';

// wwand manages `proto wwand` and nothing else — a stock `proto qmi` interface
// is never adopted, so exactly one stack owns any given interface. padopt() used
// to enable the old global `takeover` for the adoption tests; it is now a plain
// parse and kept only so the call sites below read unchanged.
function padopt(raw) {
	return config.parse(raw);
}

// --- network-native schema ---------------------------------------------------

let r = padopt({
	network: {
		globals: { '.type': 'wwand_globals', log_level: 'debug', hold_max: '120' },
		m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', pincode: '1234',
		      modes: 'lte,nr5g', mux: 'auto', at_init: [ 'ATI' ], location: '1',
		      serial: '99efe861', imei: '350000000000000', repower_time: '10' },
		m1: { '.type': 'wwand_modem', device: '/dev/cdc-wdm1', sim_detect: 'HIGH', reset_fallback: '45', nr5g_mode: 'SA' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'internet',
		       pdp_type: 'ipv4v6', mux_id: '0' },
		wan2: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: '#2',
		        pdp_type: 'ipv4', mux_id: '2', auto: '0',
		        hard_reconnect_on_ip_change: '1', ipv6_pd: '0',
		        clat: '1', address_allocation: 'DHCP' },
	},
});

eq(r.globals.log_level, 'debug', 'native: log level');
eq(r.globals.hold_max, 120, 'native: hold_max parsed (seconds)');

// context_failed's rate limit. It has a DEFAULT because the method drives
// hardware: a prober stuck in a loop must not walk a healthy modem up to the
// reboot rung, and a config that never mentions the option is the common case.
eq(r.globals.failed_min_gap, 30, 'native: failed_min_gap defaults to 30s');
eq(r.modems.m0.device, '/dev/cdc-wdm0', 'native: modem device');
eq(r.modems.m0.at_init, [ 'ATI' ], 'native: at_init list');
eq(r.modems.m0.location, true, 'native: location bool');
eq(r.modems.m0.gnss, true, 'native: location is an alias of gnss — GNSS has one switch');
eq(r.modems.m0.failreboot, 100, 'native: failreboot default');

// recovery_steps (ddimension/wwand#52): unset = the defaults (null), a partial
// list replaces the first rungs, a list that does not rise is refused with a
// warning instead of being half-applied
{
	let st = (v) => {
		let c = config.parse({ network: {
			m9: { '.type': 'wwand_modem', device: '/dev/cdc-wdm9', recovery_steps: v },
		} });

		return [ c.modems.m9.recovery_steps,
		         length(filter(c.warnings ?? [], (w) => index(w, 'recovery_steps') >= 0)) ];
	};

	eq(r.modems.m0.recovery_steps, null, 'recovery_steps: unset = the defaults');
	eq(st('2 6 12'), [ [ 2, 6, 12 ], 0 ], 'recovery_steps: three rising numbers');
	eq(st('2'), [ [ 2, 16, 24 ], 0 ], 'recovery_steps: one number moves only the radio cycle');
	eq(st('4,10'), [ [ 4, 10, 24 ], 0 ], 'recovery_steps: commas work as well');
	eq(st('20'), [ null, 1 ], 'recovery_steps: past the next default rung is refused, said once');
	eq(st('2 2 5'), [ null, 1 ], 'recovery_steps: not rising is refused');
	eq(st('0'), [ null, 1 ], 'recovery_steps: 0 is not an attempt count');
	eq(st('two'), [ null, 1 ], 'recovery_steps: a typo is refused');
}
eq(r.modems.m0.serial, '99efe861', 'native: modem serial anchor');
eq(r.modems.m0.imei, '350000000000000', 'native: modem imei anchor');
eq(r.modems.m0.repower_time, 10, 'native: repower_time parsed (seconds)');
eq(r.contexts.wan.modem, 'm0', 'native: context modem ref');
eq(r.contexts.wan.interface, 'wan', 'native: interface attached');
eq(r.contexts.wan2.mux_id, 2, 'native: mux id');
eq(r.contexts.wan2.hard_reconnect_on_ip_change, true, 'native: hard_reconnect_on_ip_change parsed (bool)');
eq(r.contexts.wan.hard_reconnect_on_ip_change, false, 'native: hard_reconnect defaults off');
// tri-state: '0' is an instruction (clear the profile flag), unset is none
eq(r.contexts.wan2.ipv6_pd, false, 'native: ipv6_pd 0 parsed as false');
eq(r.contexts.wan.ipv6_pd, null, 'native: ipv6_pd unset stays null (profile left alone)');
eq(r.contexts.wan2.clat, true, 'native: clat 1 parsed as true');
eq(r.contexts.wan.clat, null, 'native: clat unset stays null');
eq(r.contexts.wan2.address_allocation, 'dhcp', 'native: address_allocation parsed, case-insensitive');
eq(r.contexts.wan.address_allocation, null, 'native: address_allocation unset stays null');
eq(r.modems.m0.sim_detect, null, 'native: sim_detect unset stays null');
eq(r.modems.m1.sim_detect, 'high', 'native: sim_detect parsed, case-insensitive');
eq(r.modems.m1.reset_fallback, 45, 'native: reset_fallback parsed as seconds');
eq([ r.modems.m0.nr5g_mode, r.modems.m1.nr5g_mode ], [ null, 'sa' ], 'native: nr5g_mode unset stays null, set parsed case-insensitive');
eq(r.contexts.wan2.apn, '#2', 'native: profile passthrough apn');
eq(r.contexts.wan.auto, true, 'native: interface auto defaults true');
eq(r.contexts.wan2.auto, false, 'native: auto 0 -> not proactively brought up');
// wan shares the modem with the muxed wan2 -> auto-assigned channel
eq(r.contexts.wan.mux_id, 1, 'native: sibling context auto-muxed');
eq(length(r.warnings), 1, 'native: only the auto-mux warning');
eq(config.context_for_interface(r, 'wan2'), 'wan2', 'native: interface lookup');

// --- sim_slot lives on the modem; on a native interface it is DEAD ----------
//
// Proven by probe, not assumed: with `option modem` present, an interface-level
// `sim_slot` never reaches the modem — and said nothing about it. Silent dead
// config is the worst way to be wrong about a setting; a reporter chasing slot
// switches he had not asked for could not rule out that a leftover interface key
// was still being applied (ddimension/wwand#34). It was not, and nothing said so.
{
	let rn = padopt({
		network: {
			m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
			wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i',
			       sim_slot: '1' },
		},
	});

	eq(rn.modems.m0.sim_slot, 0, 'sim_slot: a native interface key never reaches the modem');
	eq(length(filter(rn.warnings, (w) => match(w, /option sim_slot` does nothing here/) &&
	                                     match(w, /wwand_modem m0/))), 1,
		'sim_slot: ...and now it says so, naming where the setting belongs');

	// the modem section is where it works, and that must stay quiet
	let rm = padopt({
		network: {
			m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', sim_slot: '2' },
			wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
		},
	});

	eq(rm.modems.m0.sim_slot, 2, 'sim_slot: the modem section is where it applies');
	eq(length(filter(rm.warnings, (w) => match(w, /does nothing here/))), 0,
		'sim_slot: a correctly placed setting draws no warning');

	// EVERY modem-only key warns, and the list is held against the merge
	// function's own source rather than against a second hand-written copy: the
	// list was derived by hand once and was already short by seven keys, which
	// is how a warning like this quietly becomes a half-truth. Read the
	// function, take the `s.<key>` it actually consumes, compare.
	let src = fs.readfile('../src-ucode/config.uc') ?? '';
	let fn = substr(src, index(src, 'function merge_iface_modem_opts'));
	let body = substr(fn, 0, index(fn, "\n}\n"));
	let consumed = {};

	for (let m in (match(body, /[^A-Za-z0-9_.]s\.[a-z0-9_]+/g) ?? [])) {
		// m[0] is "<one char>s.<key>" — the leading char is part of the match
		// because ucode has no lookbehind, so the key starts at index 3
		let k = substr(m[0], 3);
		// `s.js` only ever appears inside a comment naming a .js file
		if (k != 'js')
			consumed[k] = true;
	}

	ok(length(keys(consumed)) > 15,
		sprintf('inert opts: the source scan found the merge keys (%d)', length(keys(consumed))));

	for (let k in keys(consumed))
		ok(index(config.IFACE_MODEM_ONLY_OPTS, k) >= 0,
			sprintf('inert opts: `%s` is consumed by the legacy merge and named in the warning list', k));

	for (let k in config.IFACE_MODEM_ONLY_OPTS)
		ok(consumed[k] == true,
			sprintf('inert opts: `%s` is in the warning list and really is a legacy merge key', k));

	// and each one actually produces its warning on a native interface
	let iface = { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' };

	for (let k in config.IFACE_MODEM_ONLY_OPTS)
		iface[k] = (k == 'at_init' || k == 'lock_4g') ? [ '1' ] : '1';

	let rk = padopt({
		network: {
			m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
			wan: iface,
		},
	});

	eq(length(filter(rk.warnings, (w) => match(w, /does nothing here/))),
		length(config.IFACE_MODEM_ONLY_OPTS),
		'inert opts: every key in the list warns, exactly once');
	// ...and a context option on the interface is NOT one of them
	eq(length(filter(rk.warnings, (w) => match(w, /option apn` does nothing/))), 0,
		'inert opts: a real interface option is left alone');

	// LEGACY (no `option modem`): the same key still fills in the synthesized
	// modem, which is the whole point of that path — and is not warned about
	let rl = padopt({
		network: {
			wan: { '.type': 'interface', proto: 'wwand', ctldevice: '/dev/cdc-wdm0',
			       apn: 'i', sim_slot: '1' },
		},
	});

	let lm = values(rl.modems)[0];

	eq(lm.sim_slot, 1, 'sim_slot: the legacy inline key still configures its synthesized modem');
	eq(length(filter(rl.warnings, (w) => match(w, /does nothing here/))), 0,
		'sim_slot: ...and the legacy spelling is not scolded for working');

	// two legacy interfaces on ONE synthesized modem CAN disagree — that is a
	// real conflict, and it now reads like its lock_4g/lock_5g neighbours
	let rc = padopt({
		network: {
			wan: { '.type': 'interface', proto: 'wwand', ctldevice: '/dev/cdc-wdm0',
			       apn: 'a', sim_slot: '2' },
			wan2: { '.type': 'interface', proto: 'wwand', ctldevice: '/dev/cdc-wdm0',
			        apn: 'b', sim_slot: '1' },
		},
	});

	eq(length(filter(rc.warnings, (w) => match(w, /conflicting sim_slot 1 ignored/))), 1,
		'sim_slot: two legacy interfaces disagreeing over one modem is named');
}

// bearer_poll_count was added to the modem options in d598e19 and never added to
// the migration's move list, so migrating a config that carried it left the key
// on the interface, where it does nothing — the migration was itself producing
// the dead config the warning above reports.
{
	let ch = config.migrate_plan({ network: {
		wan: { '.type': 'interface', proto: 'qmi', device: 'wwan0',
		       apn: 'internet', bearer_poll_count: '7' },
	} });

	// a change is [ op, config, section, option, value ]
	let moved = filter(ch, (c) => c[0] == 'set' && c[3] == 'bearer_poll_count');
	let stripped = filter(ch, (c) => c[0] == 'delete' && c[2] == 'wan' &&
	                                 c[3] == 'bearer_poll_count');

	eq(length(moved), 1, 'migrate: bearer_poll_count is moved onto the modem section');
	eq(moved[0]?.[4], '7', 'migrate: ...with its value');
	ok(match(moved[0]?.[2] ?? '', /^wwmodem/) != null, 'migrate: ...onto the wwand_modem it created');
	eq(length(stripped), 1, 'migrate: ...and stripped from the interface it does nothing on');
}

// --- named PLMN lists (wwand_plmnlist) + plmn_list attach --------------------
r = config.parse({
	network: {
		flist:  { '.type': 'wwand_plmnlist', type: 'fplmn', plmn: [ '26202', '310410' ] },
		nlist:  { '.type': 'wwand_plmnlist', type: 'nas', plmn: [ '26201 utran,eutran' ] },
		notype: { '.type': 'wwand_plmnlist', plmn: [ '26203' ] },
		mp:     { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', plmn_list: 'flist' },
		msim:   { '.type': 'wwand_sim', iccid: '8988000000012345678', plmn_list: 'nlist' },
		bad:    { '.type': 'wwand_modem', device: '/dev/cdc-wdm9', plmn_list: 'ghost' },
		wan:    { '.type': 'interface', proto: 'wwand', modem: 'mp', apn: 'i' },
	},
});
eq(r.plmnlists.flist.type, 'fplmn', 'plmnlist: fplmn type parsed');
eq(r.plmnlists.flist.entries[0], { mcc: '262', mnc: '02', gsm: false, utran: false, eutran: false, ngran: false },
	'plmnlist: fplmn entry parsed (no AcT flags set)');
eq(r.plmnlists.flist.entries[1].mnc, '410', 'plmnlist: 3-digit MNC entry');
eq(r.plmnlists.nlist.type, 'nas', 'plmnlist: nas type');
eq(r.plmnlists.nlist.entries[0].eutran, true, 'plmnlist: nas entry AcT parsed');
eq(r.plmnlists.notype.type, 'nas', 'plmnlist: missing type -> nas default');
eq(r.modems.mp.plmn_restore, { type: 'fplmn', entries: r.plmnlists.flist.entries },
	'plmnlist: modem plmn_list resolves to fplmn restore');
eq(r.sims.msim.plmn_restore.type, 'nas', 'plmnlist: per-SIM plmn_list resolves (nas)');
ok(length(filter(r.warnings, (w) => match(w, /unknown plmn_list 'ghost'/))) == 1,
	'plmnlist: dangling plmn_list reference warns');

// --- unknown/dead options are flagged with a typo hint -----------------------
// ('pin' instead of 'pincode' silently produced "PIN required but none
// configured" -> SIM_BLOCKED on real hardware)

r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', pin: '0000', bogus: 'x' },
		s0:  { '.type': 'wwand_sim', iccid: '8988000000012345678', pincode: '1234', pn: 'y' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
ok(length(filter(r.warnings, (w) => match(w, /wwand_modem m0: unknown option 'pin'/) && match(w, /did you mean 'pincode'/))) == 1,
	'unknown-opt: pin suggests pincode');
ok(length(filter(r.warnings, (w) => match(w, /unknown option 'bogus' \(ignored\)/))) == 1,
	'unknown-opt: bogus flagged (no hint)');
eq(length(r.modems.m0.config_notes), 2, 'unknown-opt: notes attached to the modem config');
ok(length(filter(r.warnings, (w) => match(w, /wwand_sim s0: unknown option 'pn'/))) == 1,
	'unknown-opt: sim section checked too');

// A qmap_version the ladder cannot act on is not an error but it IS silently
// reinterpreted (the ladder filters `v <= want`, so 3 means v1 and 99 means
// automatic). Say so through the same channel as a dead option rather than let
// the operator wonder which version they actually got.
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', qmap_version: '3' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
ok(length(filter(r.warnings, (w) => match(w, /qmap_version '3' is not one of 1, 4, 5/))) == 1,
	'qmapver: an unusable cap is reported');
eq(length(r.modems.m0.config_notes), 1, 'qmapver: ...and travels with the modem config');
eq(r.modems.m0.qmap_version, 3, 'qmapver: the value itself is still passed to the ladder');

// the usable ones stay silent
for (let v in [ '0', '1', '4', '5' ]) {
	let rv = padopt({
		network: {
			m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', qmap_version: v },
			wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
		},
	});
	eq(length(filter(rv.warnings, (w) => match(w, /qmap_version/))), 0,
		sprintf('qmapver: %s is accepted without a note', v));
}

// `option protocol` pins the control protocol. It is the documented remedy for
// a control node wwand cannot classify — the daemon's own error message tells
// the user to set it — and it was in NEITHER the known-options list nor the
// section parser, so it warned "unknown option" and did nothing at all.
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', protocol: 'ncm' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
eq(r.modems.m0.protocol, 'ncm', 'protocol: the pin reaches the modem config');
eq(length(filter(r.warnings, (w) => match(w, /unknown option 'protocol'/))), 0,
	'protocol: and is not reported as dead config');

// unset means detect
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
eq(r.modems.m0.protocol, null, 'protocol: unset stays null (detection decides)');

// a protocol no backend answers to would override a good detection with a name
// nothing responds to, and then look exactly like broken hardware
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', protocol: 'qmi2' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
ok(length(filter(r.warnings, (w) => match(w, /protocol 'qmi2' is not one of/))) == 1,
	'protocol: a name with no backend is reported');
eq(r.modems.m0.protocol, null, 'protocol: ...and dropped, so detection still runs');

// 'ppp' too: there is no PPP/serial dial-up backend (and none is planned) —
// accepted, it pinned the modem to a backend nothing provides
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/ttyUSB2', protocol: 'ppp' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
ok(length(filter(r.warnings, (w) => match(w, /protocol 'ppp' is not one of qmi, mbim, ncm/))) == 1,
	'protocol: ppp is refused like any name without a backend');
eq(r.modems.m0.protocol, null, 'protocol: ...and dropped');

// case is not the operator's problem
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', protocol: 'MBIM' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
eq(r.modems.m0.protocol, 'mbim', 'protocol: accepted case-insensitively');

// anchor steering (steering.uc): off by default, 'auto' turns it on, any other
// word is off and named; the thresholds are numbers
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', anchor_steering: 'auto',
		       steer_rsrp_min: '-100', steer_scan_interval: '3600', steer_networks: 'allowed' },
		m1:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm1', anchor_steering: 'on', steer_networks: 'any' },
		m2:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm2' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
eq([ r.modems.m0.anchor_steering, r.modems.m0.steer_rsrp_min, r.modems.m0.steer_scan_interval ],
	[ 'auto', -100, 3600 ], 'anchor_steering: auto and its thresholds');
eq(r.modems.m1.anchor_steering, 'off', 'anchor_steering: an unknown word is off...');
ok(length(filter(r.warnings, (w) => match(w, /anchor_steering: "on" is not off or auto/))) == 1, '...and named');
eq(r.modems.m2.anchor_steering, 'off', 'anchor_steering: off by default');
eq([ r.modems.m0.steer_networks, r.modems.m1.steer_networks, r.modems.m2.steer_networks ],
	[ 'allowed', 'registered', 'registered' ], 'steer_networks: allowed, an unknown word and the default are registered');
ok(length(filter(r.warnings, (w) => match(w, /steer_networks: "any" is not/))) == 1, 'steer_networks: ...and the unknown word is named');
ok(!length(filter(r.warnings, (w) => match(w, /unknown option.*(anchor_steering|steer_)/))),
	'anchor_steering: its options are known');

// `option diag_port` — the explicit DM/DIAG node for the wwand-qlog add-on.
// wwand never opens it; it is the escape hatch for a modem whose USB id has no
// 'qcdm' row in the generated port table, and no table is ever complete.
// It hit the same trap `protocol` did: an option in the defaults but missing
// from MODEM_KNOWN_OPTS and the parser warns "unknown option" AND does nothing.
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', diag_port: '/dev/ttyUSB0' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
eq(r.modems.m0.diag_port, '/dev/ttyUSB0', 'diag_port: the pin reaches the modem config');
eq(length(filter(r.warnings, (w) => match(w, /unknown option 'diag_port'/))), 0,
	'diag_port: and is not reported as dead config');

r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
eq(r.modems.m0.diag_port, null, 'diag_port: unset stays null (discovery decides)');
eq(r.modems.m0.nitz_time, true, 'nitz_time: unset means ON (the network sets the clock)');

r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', nitz_time: '0' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
eq(r.modems.m0.nitz_time, false, "nitz_time: '0' switches it off");
eq(length(filter(r.warnings, (w) => match(w, /unknown option 'nitz_time'/))), 0,
	'nitz_time: and is not reported as dead config');

// SIM toolkit routing. Unset must mean "leave the modem alone" — this changes
// how the card and the network talk to each other, and a default would break a
// working deployment on one operator's network and nowhere else.
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
eq(r.modems.m0.cat_mode, null, 'cat_mode: unset means do not touch the modem');

r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', cat_mode: 'DISABLED' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
eq(r.modems.m0.cat_mode, 'disabled', 'cat_mode: accepted, case-insensitively');
eq(length(filter(r.warnings, (w) => match(w, /unknown option 'cat_mode'/))), 0,
	'cat_mode: not reported as dead config');

// a mode the CAT service does not define would go out as a literal byte and
// mean something else entirely
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', cat_mode: 'off' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
ok(length(filter(r.warnings, (w) => match(w, /cat_mode 'off' is not one of/))) == 1,
	'cat_mode: an undefined mode is reported');
eq(r.modems.m0.cat_mode, null, 'cat_mode: ...and dropped, so the modem keeps its own');

// gnss_nmea (#69): unset leaves the receiver's NMEA alone, a known profile is
// taken case-insensitively, anything else is reported and dropped
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', gnss: '1', gnss_nmea: 'Fix' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
eq(r.modems.m0.gnss_nmea, 'fix', 'gnss_nmea: accepted, case-insensitively');
eq(length(filter(r.warnings, (w) => match(w, /gnss_nmea/))), 0, 'gnss_nmea: a known option, no warning');

r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', gnss_nmea: 'gga' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
ok(length(filter(r.warnings, (w) => match(w, /gnss_nmea 'gga' is not one of/))) == 1,
	'gnss_nmea: an unknown profile is reported');
eq(r.modems.m0.gnss_nmea, null, 'gnss_nmea: ...and dropped, the receiver keeps its own output');

// rat_order (#75): the acquisition order by RAT name; an unknown or repeated
// one is reported and dropped — a guessed order would go to NV
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', rat_order: 'NR5G,lte umts' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
eq(r.modems.m0.rat_order, 'nr5g,lte umts', 'rat_order: accepted, lower-cased');
eq(length(filter(r.warnings, (w) => match(w, /rat_order/))), 0, 'rat_order: a known option, no warning');

for (let bad in [ 'nr5g,5g', 'lte,lte' ]) {
	r = padopt({
		network: {
			m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', rat_order: bad },
			wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
		},
	});
	ok(length(filter(r.warnings, (w) => match(w, /rat_order '.*' names an unknown or repeated/))) == 1,
		sprintf('rat_order: %s is reported', bad));
	eq(r.modems.m0.rat_order, null, sprintf('rat_order: %s is dropped, the modem keeps its own order', bad));
}

// The initial-attach bearer, when the network wants a different one from the
// data connection. Unset = same as the interface, which is what every
// deployment did before these options existed.
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0',
		       init_apn: 'ims', init_auth: 'CHAP', init_user: 'u', init_pass: 'p' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
eq(r.modems.m0.init_apn, 'ims', 'attach: init_apn parsed');
eq(r.modems.m0.init_auth, 'chap', 'attach: init_auth lowercased');
eq(r.modems.m0.init_user, 'u', 'attach: init_user parsed');

// an auth method the profile write cannot express would silently become "both"
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0',
		       init_apn: 'ims', init_auth: 'eap' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
ok(length(filter(r.warnings, (w) => match(w, /init_auth 'eap' is not one of/))) == 1,
	'attach: an unsupported auth method is reported');
eq(r.modems.m0.init_auth, null, 'attach: ...and dropped rather than guessed');

// credentials without an APN would apply to whatever APN the profile held
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', init_user: 'u' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
ok(length(filter(r.warnings, (w) => match(w, /init_user\/init_pass without init_apn/))) == 1,
	'attach: credentials without an APN are flagged');

// `option lowpower` parks the radio when nothing is up. Off by default: a modem
// in low power has no radio, and most routers want to stay reachable.
r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
eq(r.modems.m0.lowpower, false, 'lowpower: off unless asked for');

r = padopt({
	network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', lowpower: '1' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'i' },
	},
});
eq(r.modems.m0.lowpower, true, 'lowpower: enabled when set');

// --- old-style compat --------------------------------------------------------

r = padopt({
	network: {
		wan: { '.type': 'interface', proto: 'wwand', device: 'wwan0',
		       apn: 'internet.telekom', pincode: '4321', modes: 'lte',
		       username: 'tm', password: 'tm', ipv6: '0',
		       zero_rx_timeout: '3600', failreboot: '50', delay: '5',
		       dhcp: '1', strongestnetwork: '1', location: '2',
		       metric: '10', use_pushed_mtu: '1', mtu: '1430' },
		wanb: { '.type': 'interface', proto: 'wwand', device: 'wwan0m2',
		        apn: 'work', ipv4: '1', ipv6: '1',
		        lock_4g: [ '1300:246' ], lock_persist: '1', sim_slot: '2' },
		wanc: { '.type': 'interface', proto: 'wwand', device: 'wwan0m3',
		        apn: 'off', disabled: '1' },
		lan: { '.type': 'interface', proto: 'static' },
	},
});

// A TYPO IN A NUMERIC MUST NOT SILENTLY TURN A GUARD OFF. A bare `+` makes NaN,
// and NaN fails every comparison — `interval <= 0` is false for it — so it slips
// past the guards the consumers have. num_opt (config.uc:54) exists for exactly
// that, and the legacy inline reader was the one path that bypassed it: a
// misspelled failreboot silently disabled the reboot rung, a misspelled
// zero_rx_timeout silently disabled the watchdog, and neither warned. Found by a
// full review, 2026-09-19.
{
	let bad = padopt({
		network: {
			wan: { '.type': 'interface', proto: 'wwand', device: 'wwan9',
			       apn: 'x', failreboot: '100s', zero_rx_timeout: 'sixty',
			       stats_interval: 'often', delay: '5s' },
		},
	});

	let bm = bad.modems.compat_wwan9;

	eq(bm.failreboot, 100, 'num: a typo\'d failreboot falls back to the default');
	eq(bm.zero_rx_timeout, 21600, 'num: ...and so does zero_rx_timeout');
	eq(bm.stats_interval, 60, 'num: ...and stats_interval');
	eq(bm.delay, 0, 'num: ...and delay');

	// sim_slot took the same shortcut, and its failure was quieter still:
	// `!NaN` is false, so a typo'd slot neither took effect nor warned — it
	// simply vanished. Raised by review, 2026-09-19.
	let bad2 = padopt({
		network: {
			wan: { '.type': 'interface', proto: 'wwand', device: 'wwan8',
			       apn: 'x', sim_slot: 'two', proto_error_limit: 'many',
			       bearer_poll_count: 'few' },
		},
	});

	eq(bad2.modems.compat_wwan8.sim_slot, 0, 'num: a typo\'d sim_slot falls back, not to NaN');
	eq(bad2.modems.compat_wwan8.proto_error_limit, 25, 'num: ...and proto_error_limit');
	eq(bad2.modems.compat_wwan8.bearer_poll_count, 3, 'num: ...and bearer_poll_count');
	ok(length(filter(bad2.warnings ?? [], (w) => match(w, /sim_slot/))) > 0,
		'num: ...and the slot typo is NAMED, not swallowed');

	// the defaults must be the SAME ones the native reader uses, or the two
	// paths drift apart silently
	let nat = padopt({
		network: {
			m9: { '.type': 'wwand_modem', netdev: 'wwan9' },
		},
	});

	eq(bm.failreboot, nat.modems.m9.failreboot, 'num: legacy and native agree on failreboot');
	eq(bm.zero_rx_timeout, nat.modems.m9.zero_rx_timeout, 'num: ...and on zero_rx_timeout');

	ok(length(bad.warnings ?? []) >= 4,
		'num: and every one of them WARNS instead of passing silently');
}

// a disabled qmi interface is ignored entirely (no context synthesized)
eq(r.contexts.wanc, null, 'compat: disabled interface produces no context');

// one modem synthesized for the shared parent netdev
eq(length(keys(r.modems)), 1, 'compat: one modem for wwan0 + wwan0m2');

let m = r.modems.compat_wwan0;
eq(m.netdev, 'wwan0', 'compat: parent netdev');
eq(m.pincode, '4321', 'compat: pincode moved to modem');
eq(m.modes, 'lte', 'compat: modes moved to modem');
eq(m.zero_rx_timeout, 3600, 'compat: zero rx timeout');
eq(m.failreboot, 50, 'compat: failreboot');
eq(m.delay, 5, 'compat: delay');
eq(m.location, true, 'compat: location>1 becomes true');
eq(m.gnss, true, 'compat: ...and switches gnss on');
// cell lock lives on the interface sections in old configs (LuCI writes it
// there) — it must end up on the synthesized modem
eq(m.lock_4g, [ '1300:246' ], 'compat: lock_4g moved to modem');
eq(m.lock_persist, true, 'compat: lock_persist moved to modem');
eq(m.sim_slot, 2, 'compat: sim_slot moved to modem');

let c = r.contexts.wan;
eq(c.modem, 'compat_wwan0', 'compat: context modem ref');
eq(c.interface, 'wan', 'compat: interface name');
eq(c.auto, true, 'compat: auto defaults true');
// wwan0m2 sibling forces muxing; the parent context gets a free channel
eq(c.mux_id, 1, 'compat: wwan0 auto-muxed alongside wwan0m2');
eq(c.pdp_type, 'ipv4', 'compat: ipv6=0 -> ipv4');
eq(c.apn, 'internet.telekom', 'compat: apn');
eq(c.username, 'tm', 'compat: username');
eq(c.mtu, 1430, 'compat: mtu');
eq(c.use_pushed_mtu, true, 'compat: pushed mtu enabled');
eq(c.use_pushed_prefix, false, 'compat: pushed prefix off by default');

eq(r.contexts.wanb.mux_id, 2, 'compat: wwan0m2 -> mux 2');
eq(r.contexts.wanb.pdp_type, 'ipv4v6', 'compat: dual stack default');

// deprecated options produce warnings
let dep = filter(r.warnings, (w) => index(w, 'no longer supported') >= 0);
eq(length(dep), 2, 'compat: dhcp + strongestnetwork warned');

// --- edge cases --------------------------------------------------------------

// unknown modem reference drops the context
r = padopt({
	network: {
		wan: { '.type': 'interface', proto: 'wwand', modem: 'nope', apn: 'x' },
	},
});
eq(length(keys(r.contexts)), 0, 'edge: unknown modem ref dropped');
ok(length(r.warnings) > 0, 'edge: warning for unknown modem');

// modem without any address info is dropped
r = padopt({
	network: { m1: { '.type': 'wwand_modem', pincode: '1111' } },
});
eq(length(keys(r.modems)), 0, 'edge: modem without device dropped');

// indirect @device reference is skipped with warning
r = padopt({
	network: {
		wan: { '.type': 'interface', proto: 'wwand', device: '@wan6', apn: 'x' },
	},
});
eq(length(keys(r.contexts)), 0, 'edge: @device skipped');

// pincode conflict: first wins, warning emitted
r = padopt({
	network: {
		a: { '.type': 'interface', proto: 'wwand', device: 'wwan0', apn: 'x', pincode: '1111' },
		b: { '.type': 'interface', proto: 'wwand', device: 'wwan0m1', apn: 'y', pincode: '2222' },
	},
});
eq(r.modems.compat_wwan0.pincode, '1111', 'edge: first pincode wins');
ok(length(filter(r.warnings, (w) => index(w, 'conflicting pincode') >= 0)) == 1,
	'edge: pincode conflict warned');

// 'pdptype' option variant (seen in deployed configs) wins over flags
r = padopt({
	network: {
		wan: { '.type': 'interface', proto: 'wwand', device: 'wwan0',
		       apn: 'x', pdptype: 'ipv4', ipv4: '1', ipv6: '1' },
	},
});
eq(r.contexts.wan.pdp_type, 'ipv4', 'compat: pdptype option wins');

// cell lock options on a wwand_modem
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0',
		      lock_4g: '1300:246', lock_persist: '1' },
	},
});
eq(r.modems.m0.lock_4g, [ '1300:246' ], 'native: lock_4g normalized to list');
eq(r.modems.m0.lock_persist, true, 'native: lock_persist');

// mixed muxed/unmuxed contexts on one modem: the unmuxed one gets a channel
r = padopt({
	network: {
		wan: { '.type': 'interface', proto: 'wwand', device: 'wwan0', apn: 'a' },
		wanb: { '.type': 'interface', proto: 'wwand', device: 'wwan0m1', apn: 'b' },
	},
});
eq(r.contexts.wanb.mux_id, 1, 'automux: explicit mux kept');
eq(r.contexts.wan.mux_id, 2, 'automux: parent context assigned free channel');
ok(length(filter(r.warnings, (w) => index(w, 'auto-assigned mux id') >= 0)) == 1,
	'automux: warning emitted');

// an interface pulled into muxing by a sibling keeps the netdev netifd claims:
// the autosetup interface (device wwand0, no mux_id) next to the IMS PDN that
// `wwand-ims-setup` adds with mux_id auto. Its channel must be named wwand0 —
// with no name the datapath made wwan0s1 and netifd failed to claim wwand0
// (DEVICE_CLAIM_FAILED, HP EliteBook, T99W175, 2026-12-03)
r = padopt({
	network: {
		wwmodem_auto: { '.type': 'wwand_modem', '.name': 'wwmodem_auto', device: '/dev/wwan0mbim0' },
		wwan0: { '.type': 'interface', proto: 'wwand', modem: 'wwmodem_auto', device: 'wwand0', apn: 'a' },
		wwims: { '.type': 'interface', proto: 'wwand', modem: 'wwmodem_auto', device: 'wwims', apn: 'ims', mux_id: 'auto' },
	},
});
eq([ r.contexts.wwan0.muxed, r.contexts.wwan0.mux_link, r.contexts.wwims.mux_link ], [ true, 'wwand0', 'wwims' ],
	'automux: a context pulled into muxing is claimed under its own device name');

// `mux_id 'auto'` — MULTIPLE CONTEXTS ON ONE MODEM, which is the case that
// decides the design. `auto` cannot resolve to a channel NUMBER where it is
// parsed: resolve_mux() sees one interface, and two auto interfaces are two
// APNs that need two different channels. Giving both channel 1 would collide on
// the WDS mux bind and the second context would take over the first one's
// session. So it parses as "muxed, number not yet chosen" and goes through the
// SAME allocator that has always numbered unnumbered siblings.
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', '.name': 'm0', device: '/dev/cdc-wdm0' },
		a: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'a', mux_id: 'auto' },
		b: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'b', mux_id: 'auto' },
		c: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'c', mux_id: '2' },
	},
});
eq(r.contexts.c.mux_id, 2, 'auto: a pinned channel keeps its number');
eq(r.contexts.a.mux_id, 1, 'auto: the first auto interface takes channel 1');
eq(r.contexts.b.mux_id, 3, 'auto: the second gets 3 — 2 is taken, not shared');
eq(r.contexts.a.mux_auto, true, 'auto: marked auto, so the datapath may demote it');
eq(r.contexts.c.mux_auto, false, 'auto: a pinned channel is never demoted');
eq(r.contexts.a.muxed, true, 'auto: muxed from the start (the parent is not renamed)');
ok(length(filter(r.warnings, (w) => index(w, 'auto-assigned mux id') >= 0)) == 0,
	'auto: no "auto-assigned" warning — this interface ASKED for a channel');

// a single auto interface is the autosetup case
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', '.name': 'm0', device: '/dev/cdc-wdm0' },
		a: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'a', mux_id: 'auto' },
	},
});
eq(r.contexts.a.mux_id, 1, 'auto-solo: channel 1');
eq(r.contexts.a.mux_auto, true, 'auto-solo: still demotable');

// spelling: the value is trimmed and case-insensitive, because it is typed by
// hand into /etc/config/network as often as it is written by autosetup
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', '.name': 'm0', device: '/dev/cdc-wdm0' },
		a: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'a', mux_id: ' AUTO ' },
	},
});
eq(r.contexts.a.mux_auto, true, 'auto: accepted regardless of case and padding');

// THE RULE THE RUNTIME USES. Both places that bind a context to a channel ask
// this one function, because a second copy would be a split-brain: one would
// announce wwan0m1 to netifd while the other ran the session on the parent.
eq(config.effective_mux_id({ mux_id: 1, mux_auto: true }, { backend: 'rmnet' }), 1,
	'effective: auto channel on a muxed datapath is in force');
eq(config.effective_mux_id({ mux_id: 1, mux_auto: true }, { backend: 'raw_ip' }), 0,
	'effective: auto channel demoted where the datapath came up unmuxed');
eq(config.effective_mux_id({ mux_id: 1, mux_auto: true }, { backend: 'ethernet' }), 0,
	'effective: 802.3 carries no QMAP either');
eq(config.effective_mux_id({ mux_id: 1, mux_auto: false }, { backend: 'raw_ip' }), 1,
	'effective: a PINNED channel keeps its number — the mismatch is reported, not hidden');
eq(config.effective_mux_id({ mux_id: 1, mux_auto: true }, null), 1,
	'effective: no datapath yet is not a demotion — keep the intent over a race');
eq(config.effective_mux_id({ mux_id: 0, mux_auto: false }, { backend: 'rmnet' }), 0,
	'effective: an unmuxed context stays unmuxed');

// THE NAME IS THE OPERATOR'S; wwandN IS ONLY A SUGGESTION.
//
// An explicit `option device` is the L3 name whether or not the context is
// muxed. It used to be discarded on a muxed one, on the reasoning that a mux
// child must never shadow its parent — sound, but the test was not: it dropped
// ANY name that was not <netdev>m<N>, so `lte0` went the same way as the
// parent's own name although it can shadow nothing. wwandN is what wwand
// SUGGESTS when nobody said otherwise: a new device, or autosetup.
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', '.name': 'm0', device: '/dev/cdc-wdm0' },
		a: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'a',
		     device: 'lte0', mux_id: '1' },
	},
});
eq(r.contexts.a.l3_name, 'lte0', 'devpin: a muxed context keeps its own name');
eq(r.contexts.a.mux_link, 'lte0', 'devpin: and the mux child is claimed under it');
eq(length(r.warnings), 0, 'devpin: nothing to warn about');

// the same for an auto channel — the name must not depend on the outcome
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', '.name': 'm0', device: '/dev/cdc-wdm0' },
		a: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'a',
		     device: 'lte0', mux_id: 'auto' },
	},
});
eq(r.contexts.a.l3_name, 'lte0', 'devpin: an auto channel keeps it too');

// no name given -> the suggestion. This is the autosetup/new-device case, and
// it is the ONLY case that produces wwandN.
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', '.name': 'm0', device: '/dev/cdc-wdm0' },
		a: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'a', mux_id: '1' },
	},
});
eq(r.contexts.a.l3_name, 'wwand0', 'devpin: nothing said -> wwand suggests wwandN');

// a control device is not a name and never was
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', '.name': 'm0', device: '/dev/cdc-wdm0' },
		a: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'a',
		     device: '/dev/cdc-wdm0', mux_id: '1' },
	},
});
eq(r.contexts.a.l3_name, 'wwand0', 'devpin: a /dev path is a control device, not an L3 name');

// ONE name is not taken at face value: this modem's own parent netdev on a
// muxed context. Two readings — "call the child wwan0" and "this modem is the
// one on wwan0" — and the second is what people write. Disambiguated with what
// the config already says, and warned about rather than dropped in silence.
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', '.name': 'm0', device: 'wwan0', mux: 'rmnet' },
		a: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'a',
		     device: 'wwan0', mux_id: '1' },
	},
});
eq(r.contexts.a.l3_name, 'wwand0', 'devpin: the modem\'s own netdev names the parent, not the child');
ok(length(filter(r.warnings, (w) => index(w, 'names the PARENT') >= 0)) == 1,
	'devpin: and it is said out loud');

// a parent-SHAPED name that is not THIS modem's parent is just a name
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', '.name': 'm0', device: '/dev/cdc-wdm0' },
		a: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'a',
		     device: 'wwan5', mux_id: '1' },
	},
});
eq(r.contexts.a.l3_name, 'wwan5', 'devpin: only THIS modem\'s netdev is ambiguous');
eq(length(r.warnings), 0, 'devpin: no warning for a name that collides with nothing');

// unmuxed, the same string simply IS the parent — no child, nothing ambiguous
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', '.name': 'm0', device: 'wwan0' },
		a: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'a', device: 'wwan0' },
	},
});
eq(r.contexts.a.l3_name, 'wwan0', 'devpin: unmuxed, the parent name is the L3 name');
eq(length(r.warnings), 0, 'devpin: and needs no warning');

// no mux anywhere: nothing auto-assigned
r = padopt({
	network: {
		wan: { '.type': 'interface', proto: 'wwand', device: 'wwan0', apn: 'a' },
	},
});
eq(r.contexts.wan.mux_id, 0, 'automux: plain modem untouched');

// explicit m0 device: muxed with auto channel, link keeps the configured name
r = padopt({
	network: {
		wwan0m0: { '.type': 'interface', proto: 'wwand', device: 'wwan0m0', apn: 'a' },
		wwan0m1: { '.type': 'interface', proto: 'wwand', device: 'wwan0m1', apn: 'b' },
	},
});
eq(r.contexts.wwan0m1.mux_id, 1, 'm0: explicit channel kept');
eq(r.contexts.wwan0m0.muxed, true, 'm0: marked muxed');
eq(r.contexts.wwan0m0.mux_id, 2, 'm0: free channel assigned');
eq(r.contexts.wwan0m0.mux_link, 'wwan0m0', 'm0: link name preserved');

// m0 alone also enables muxing
r = padopt({
	network: {
		wwan0m0: { '.type': 'interface', proto: 'wwand', device: 'wwan0m0', apn: 'a' },
	},
});
eq(r.contexts.wwan0m0.mux_id, 1, 'm0-solo: channel assigned');
eq(r.contexts.wwan0m0.mux_link, 'wwan0m0', 'm0-solo: link name');

// parse_netdev
eq(config.parse_netdev('wwan0m3'), { netdev: 'wwan0', mux_id: 3, muxed: true }, 'parse_netdev mux');
eq(config.parse_netdev('wwan1'), { netdev: 'wwan1', mux_id: 0, muxed: false }, 'parse_netdev plain');
eq(config.parse_netdev('eth0'), { netdev: 'eth0', mux_id: 0, muxed: false }, 'parse_netdev other');

// --- network-native model (WireGuard-style, everything in /etc/config/network) -

r = padopt({
	network: {
		globals: { '.type': 'wwand_globals', log_level: 'notice', hold_max: '45' },
		m0: { '.type': 'wwand_modem', usb_path: '1-1.2', pincode: '1234',
		      sim_slot: '1', modes: 'lte,nr5g', mcc: '262', mnc: '01' },
		// per-SIM override, matched at runtime by (modem, iccid)
		telekom: { '.type': 'wwand_sim', modem: 'm0', iccid: '8949...01',
		           pincode: '5678', apn: 'internet.t-d1.de', auth: 'chap' },
		// connection: references the modem, connection options inline
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0',
		       apn: 'internet', pdp_type: 'ipv4v6', auth: 'chap' },
	},
});

eq(r.globals.log_level, 'notice', 'net: wwand_globals log_level');
eq(r.globals.hold_max, 45, 'net: wwand_globals hold_max');

{
	// 0 is a legitimate value — "no limit" for a caller that rate limits itself
	// — so the guard is >= 0, not > 0 like hold_max's. A negative one is a typo
	// and keeps the default rather than disabling the protection silently.
	let g = (v) => config.parse({ network: {
		globals: { '.type': 'wwand_globals', failed_min_gap: v },
	} });

	eq(g('5').globals.failed_min_gap, 5, 'globals: failed_min_gap parsed');
	eq(g('0').globals.failed_min_gap, 0, 'globals: 0 means no limit, and is kept');
	eq(g('-1').globals.failed_min_gap, 30, 'globals: a negative one keeps the default');
	ok(length(filter(g('-1').warnings, (w) => match(w, /failed_min_gap/))) == 1,
		'globals: ...and says so');
}
// --- option ip6ifaceid / ifaceid ---------------------------------------------
//
// A value that apply_iface_id() would refuse must be reported at parse time.
// Without that it is perfectly silent: the address simply stays what the
// network assigned — which is also what a CORRECT empty setting does, so
// nothing tells the operator their typo did nothing.
{
	let g = (v, key) => config.parse({ network: {
		m0: { '.type': 'wwand_modem', path: '1-1' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0',
		       [key ?? 'ip6ifaceid']: v },
	} });

	eq(g('::1').contexts.wan.ip6ifaceid, '::1', 'ifaceid: a literal is kept');
	eq(g('::1234:5678').contexts.wan.ip6ifaceid, '::1234:5678', 'ifaceid: multi-group literal');

	// `ifaceid` is the alias odhcp6c's proto has carried for years
	eq(g('::9', 'ifaceid').contexts.wan.ip6ifaceid, '::9', 'ifaceid: the plain alias works too');

	// generation-mode names pass through, normalised
	eq(g('EUI64').contexts.wan.ip6ifaceid, 'eui64', 'ifaceid: a mode name is lowercased');
	eq(g('random').contexts.wan.ip6ifaceid, 'random', 'ifaceid: random is a mode');

	// unset stays unset — the default must change nothing
	eq(g('').contexts.wan.ip6ifaceid, null, 'ifaceid: empty stays unset');

	// and every refusal is dropped AND reported
	for (let bad in [ '::', 'fe80::1', '::1:2:3:4:5', 'garbage', 'none' ]) {
		eq(g(bad).contexts.wan.ip6ifaceid, null,
			sprintf('ifaceid: %s is not used', bad));
		ok(length(filter(g(bad).warnings, (w) => match(w, /ip6ifaceid/))) == 1,
			sprintf('ifaceid: ...and %s is reported', bad));
	}
}

eq(r.modems.m0.usb_path, '1-1.2', 'net: wwand_modem usb_path');
eq(r.modems.m0.pincode, '1234', 'net: wwand_modem pincode (default)');
eq(r.modems.m0.sim_slot, 1, 'net: wwand_modem sim_slot');
eq(r.modems.m0.mcc, '262', 'net: mcc on the modem');
eq(r.contexts.wan.modem, 'm0', 'net: interface option modem -> context bound to modem');
eq(r.contexts.wan.interface, 'wan', 'net: interface name recorded');
eq(r.contexts.wan.apn, 'internet', 'net: apn inline on the interface');
eq(r.contexts.wan.pdp_type, 'ipv4v6', 'net: pdp_type inline');
eq(r.contexts.wan.auth, 'chap', 'net: auth inline');

// the SIM override is attached to its modem for runtime iccid matching
eq(length(r.modems.m0.sims ?? []), 1, 'net: wwand_sim attached to its modem');
eq(r.modems.m0.sims[0].iccid, '8949...01', 'net: sim override iccid');
eq(r.modems.m0.sims[0].pincode, '5678', 'net: sim override pincode');
eq(r.modems.m0.sims[0].apn, 'internet.t-d1.de', 'net: sim override apn');

// legacy pdptype alias on a network-native interface
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', usb_path: '1-1' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', pdptype: 'ipv4' },
	},
});
eq(r.contexts.wan.pdp_type, 'ipv4', 'net: legacy pdptype alias honoured');

// the current proto name `wwand` parses identically to the legacy `qmi` alias
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', usb_path: '1-1' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'internet' },
	},
});
eq(r.contexts.wan.modem, 'm0', 'net: proto wwand interface bound to modem');
eq(r.contexts.wan.apn, 'internet', 'net: proto wwand apn inline');

// mux: two interfaces on one wwand_modem
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', usb_path: '1-1', mux: 'rmnet' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'wwan0m1', apn: 'internet' },
		ims: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'wwan0m2', apn: 'ims' },
	},
});
eq(r.contexts.wan.mux_id, 1, 'net-mux: wan channel 1');
eq(r.contexts.ims.mux_id, 2, 'net-mux: ims channel 2');
eq(r.contexts.wan.modem, 'm0', 'net-mux: both share the modem');
eq(r.contexts.ims.modem, 'm0', 'net-mux: both share the modem (2)');

// explicit option mux_id (the 2-field UX: Modem + Mux channel)
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', usb_path: '1-1', mux: 'rmnet' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', mux_id: '3', apn: 'internet' },
	},
});
eq(r.contexts.wan.mux_id, 3, 'net: explicit mux_id honoured');
eq(r.contexts.wan.muxed, true, 'net: explicit mux_id -> muxed');
eq(r.contexts.wan.mux_link, 'wwand0', 'net: derived mux child now auto-named wwand0');

// mux_id range. QMAP/rmnet channels are 8 bit with 0 = untagged parent, so the
// kernel takes 1..254. An out-of-range value used to be passed straight down to
// wwand_io, which casts it to uint16_t for IFLA_RMNET_MUX_ID: 65537 SILENTLY
// became channel 1 and collided with a real one, while 300 only surfaced as an
// obscure link-creation errno. Now it warns and drops muxing for the interface.
let mux_bad = (raw) => padopt({
	network: {
		m0: { '.type': 'wwand_modem', usb_path: '1-1', mux: 'rmnet' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', mux_id: raw, apn: 'internet' },
	},
});

r = mux_bad('65537');
eq(r.contexts.wan.mux_id, 0, 'mux range: 65537 rejected (would alias channel 1)');
eq(r.contexts.wan.muxed, false, 'mux range: rejected id disables muxing');
ok(length(filter(r.warnings, (w) => index(w, 'mux_id') >= 0)) == 1,
	'mux range: 65537 warns');

r = mux_bad('300');
eq(r.contexts.wan.mux_id, 0, 'mux range: 300 rejected (kernel -ERANGE)');

r = mux_bad('255');
eq(r.contexts.wan.mux_id, 0, 'mux range: 255 rejected (RMNET_MAX_LOGICAL_EP - 1)');

r = mux_bad('254');
eq(r.contexts.wan.mux_id, 254, 'mux range: 254 is the highest valid channel');
eq(r.contexts.wan.muxed, true, 'mux range: 254 muxed');

r = mux_bad('-1');
eq(r.contexts.wan.mux_id, 0, 'mux range: negative rejected');

r = mux_bad('abc');
eq(r.contexts.wan.mux_id, 0, 'mux range: non-numeric rejected');

r = mux_bad('1.5');
eq(r.contexts.wan.mux_id, 0, 'mux range: fractional rejected');

// two contexts of ONE modem must not claim the same QMAP channel: the second
// rmnet link cannot be created on that parent, and whichever comes up owns the
// other's downlink frames. The first claimant (uci order) keeps the id.
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', usb_path: '1-1', mux: 'rmnet' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', mux_id: '3', apn: 'a' },
		ims: { '.type': 'interface', proto: 'wwand', modem: 'm0', mux_id: '3', apn: 'b' },
	},
});
eq(r.contexts.wan.mux_id, 3, 'mux dup: first claimant keeps the channel');
ok(r.contexts.ims.mux_id != 3 && r.contexts.ims.mux_id > 0,
	'mux dup: second gets a different channel');
eq(r.contexts.ims.muxed, true, 'mux dup: second stays muxed');
ok(length(filter(r.warnings, (w) => index(w, 'already used by interface wan') >= 0)) == 1,
	'mux dup: collision warned, naming the other interface');

// the same channel on DIFFERENT modems is fine
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', usb_path: '1-1', mux: 'rmnet' },
		m1: { '.type': 'wwand_modem', usb_path: '1-2', mux: 'rmnet' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', mux_id: '1', apn: 'a' },
		wanb: { '.type': 'interface', proto: 'wwand', modem: 'm1', mux_id: '1', apn: 'b' },
	},
});
eq(r.contexts.wan.mux_id, 1, 'mux dup: per-modem namespace (m0)');
eq(r.contexts.wanb.mux_id, 1, 'mux dup: per-modem namespace (m1)');
eq(length(filter(r.warnings, (w) => index(w, 'already used') >= 0)), 0,
	'mux dup: no warning across modems');

// AT backends interpolate apn/user/password into QUOTED AT strings, which have
// no escape mechanism — the engine refuses such a command outright, so warn at
// parse time where the user can still see why. QMI/MBIM carry them as TLVs.
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', usb_path: '1-1', pincode: '12ab' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0',
		       apn: 'inter"net', username: "a\rATD*99#", password: 'ok' },
	},
});
ok(length(filter(r.warnings, (w) => index(w, 'interface wan: apn contains') >= 0)) == 1,
	'at-safe: quoted apn warned');
ok(length(filter(r.warnings, (w) => index(w, 'interface wan: username contains') >= 0)) == 1,
	'at-safe: control char in username warned');
eq(length(filter(r.warnings, (w) => index(w, 'password contains') >= 0)), 0,
	'at-safe: clean password not warned');
ok(length(filter(r.warnings, (w) => index(w, 'pincode must be digits') >= 0)) == 1,
	'at-safe: non-numeric pincode warned');
ok(!length(filter(r.warnings, (w) => index(w, 'ATD*99#') >= 0)),
	'at-safe: the offending value is never put in the warning');

// The AT-over-MBIM options must REACH the backends. Both are read
// (modem_mbim step_at, modem_common open_at_over_mbim) but neither was in
// MODEM_KNOWN_OPTS nor copied into the parsed modem, so setting either earned
// an "unknown option" warning and then did nothing at all.
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', usb_path: '1-1',
		      at_over_mbim: 'compal', at_mbim: '0' },
	},
});
eq(r.modems.m0.at_over_mbim, 'compal', 'at-over-mbim: the vendor CID flavour reaches the backend');
eq(r.modems.m0.at_mbim, '0', 'at-over-mbim: ...and so does the opt-out');
eq(length(filter(r.warnings, (w) => index(w, 'unknown option') >= 0)), 0,
	'at-over-mbim: and neither is reported as unknown any more');

// `option mux` may name a datapath plugin, which the daemon require()s as
// wwand.datapath_<name> — so the value lands in a MODULE PATH and its shape is
// checked here. Whether the package exists is a runtime question (control_note).
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', usb_path: '1-1', mux: 'vendor_x2' },
		m1: { '.type': 'wwand_modem', usb_path: '1-2', mux: '../evil' },
		m2: { '.type': 'wwand_modem', usb_path: '1-3', mux: 'rmnet' },
		m3: { '.type': 'wwand_modem', usb_path: '1-4', mux: 'none' },
		m4: { '.type': 'wwand_modem', usb_path: '1-5', mux: 'raw-ip' },
	},
});
eq(r.modems.m0.mux, 'vendor_x2', 'mux name: a plugin name passes through');
eq(r.modems.m1.mux, 'auto', 'mux name: a path-shaped value is refused');
eq(r.modems.m2.mux, 'rmnet', 'mux name: built-ins unaffected');
ok(length(filter(r.warnings, (w) => index(w, 'invalid mux') >= 0)) == 1,
	'mux name: exactly the bad one warns');

// The no-mux datapath is `raw_ip` since 1.6. Both older spellings must survive
// the shape check: `none` is what every config written before it says, and
// `raw-ip` is how anyone types it — and a hyphen would fail the regex and turn
// into 'auto', i.e. muxing switched back ON in a config that asked for it off.
eq(r.modems.m3.mux, 'raw_ip', 'mux name: legacy `none` canonicalises to raw_ip');
eq(r.modems.m4.mux, 'raw_ip', 'mux name: hyphenated raw-ip canonicalises too');

// `option mux` off on the modem beats a channel on the interface — for EVERY
// spelling, which needs the canonicalisation to run before the interface loop
// reads it. And clearing mux_id alone is not enough: `muxed` drives the
// auto-assign pass, which would hand the channel straight back, and `mux_link`
// is the name netifd would then look for on a datapath that builds no child.
for (let spelling in [ 'none', 'raw-ip', 'raw_ip' ]) {
	let off = padopt({
		network: {
			m0: { '.type': 'wwand_modem', usb_path: '1-1', mux: spelling },
			wan: { '.type': 'interface', proto: 'wwand', modem: 'm0',
			       device: 'wwand0', mux_id: '1', apn: 'internet' },
		},
	});

	eq(off.contexts.wan.mux_id, 0, sprintf('mux off (%s): the channel is dropped', spelling));
	eq(off.contexts.wan.muxed, false, sprintf('mux off (%s): ...and not auto-assigned back', spelling));
	eq(off.contexts.wan.mux_link, null, sprintf('mux off (%s): ...and no mux child is expected', spelling));
	eq(off.contexts.wan.l3_name, 'wwand0', sprintf('mux off (%s): the parent carries the stable name', spelling));
	ok(length(filter(off.warnings, (w) => index(w, 'has mux disabled') >= 0)) == 1,
		sprintf('mux off (%s): and it is warned about', spelling));
}

// the 802.3 `ethernet` mode is mux-less the same way — a channel on the
// interface has nothing to bind to
{
	let off = padopt({
		network: {
			m0: { '.type': 'wwand_modem', usb_path: '1-1', mux: 'ethernet' },
			wan: { '.type': 'interface', proto: 'wwand', modem: 'm0',
			       device: 'wwand0', mux_id: '1', apn: 'internet' },
		},
	});

	eq(off.modems.m0.mux, 'ethernet', 'mux ethernet: the mode survives the shape check');
	eq(off.contexts.wan.mux_id, 0, 'mux ethernet: the channel is dropped');
	eq(off.contexts.wan.muxed, false, 'mux ethernet: ...and not auto-assigned back');
	eq(off.contexts.wan.mux_link, null, 'mux ethernet: ...and no mux child is expected');
	ok(length(filter(off.warnings, (w) => index(w, 'has mux disabled') >= 0)) == 1,
		'mux ethernet: and it is warned about');
}

// ...and so is MBIM's `untagged`, for a sharper reason than the other two. It
// has no implementation, so the datapath builds nothing and ignores the mux
// links it is handed, while a PINNED channel is never demoted — so a context
// left holding session 1 would dial it against an untagged parent, come up,
// take an address and pass no traffic. Raised by Codex review, 2026-09-20.
{
	let off = padopt({
		network: {
			m0: { '.type': 'wwand_modem', usb_path: '1-1', protocol: 'mbim', mux: 'untagged' },
			wan: { '.type': 'interface', proto: 'wwand', modem: 'm0',
			       device: 'wwand0', mux_id: '1', apn: 'internet' },
		},
	});

	eq(off.modems.m0.mux, 'untagged', 'mux untagged: the mode survives the shape check');
	eq(off.contexts.wan.mux_id, 0, 'mux untagged: the pinned channel is dropped');
	eq(off.contexts.wan.muxed, false, 'mux untagged: ...and not auto-assigned back');
	eq(off.contexts.wan.mux_link, null, 'mux untagged: ...and no vlan child is expected');
	ok(length(filter(off.warnings, (w) => index(w, 'has mux disabled') >= 0)) == 1,
		'mux untagged: and it is warned about');
}

// the compat parser (no `option modem`) resolves the channel through the same
// helper — the two interface parsers must not drift
r = padopt({
	network: {
		wanq: { '.type': 'interface', proto: 'wwand', device: 'wwan0',
		        mux_id: '9999', apn: 'internet' },
	},
});
eq(r.contexts.wanq?.mux_id, 0, 'mux range: compat parser validates too');

// native path: a BARE netdev device + mux_id must derive <netdev>m<mux_id>, not
// name the child the same as the parent (regression: mux_link was 'wwan0')
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', device: 'wwan0', mux: 'rmnet' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'wwan0', mux_id: '1', apn: 'internet' },
	},
});
eq(r.contexts.wan.mux_id, 1, 'net: bare-netdev device + mux_id -> mux_id 1');
eq(r.contexts.wan.mux_link, 'wwand0', 'net: bare parent + mux_id -> auto wwand0 (never the parent name)');
// ...and it now SAYS so. Naming a muxed interface after its own modem's netdev
// reads as "this modem is the one on wwan0", which is what uqmi-style configs
// meant by `option device`; taking it as a child name would put the child on
// the parent's name and displace the parent. Every OTHER name is honoured.
ok(length(filter(r.warnings, (w) => index(w, "names the PARENT") >= 0)) == 1,
	'net: and the ambiguous name is reported rather than dropped in silence');

// native path: an explicit muxed device name is used as-is + its suffix -> mux_id
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', device: 'wwan0', mux: 'rmnet' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'wwan0m2', apn: 'internet' },
	},
});
eq(r.contexts.wan.mux_id, 2, 'net: mux id derived from explicit device name');
eq(r.contexts.wan.mux_link, 'wwan0m2', 'net: explicit muxed device name used as-is');

// compat path (no `option modem`): a separate option mux_id must be honoured
// (regression: the compat path ignored mux_id and only read the device suffix)
r = padopt({
	network: {
		wan: { '.type': 'interface', proto: 'wwand', device: 'wwan0', mux_id: '4', apn: 'internet' },
	},
});
eq(r.contexts.wan.mux_id, 4, 'compat: explicit mux_id honoured');
eq(r.contexts.wan.muxed, true, 'compat: explicit mux_id -> muxed');
eq(r.contexts.wan.mux_link, 'wwand0', 'compat: bare parent + mux_id -> auto wwand0');

// --- stable L3 names (wwandN auto-assignment) --------------------------------
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
		m1: { '.type': 'wwand_modem', device: '/dev/cdc-wdm1' },
		a: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'x' },
		b: { '.type': 'interface', proto: 'wwand', modem: 'm1', apn: 'y' },
		c: { '.type': 'interface', proto: 'wwand', modem: 'm0', mux_id: '2', apn: 'z' },
	},
});
eq(r.contexts.a.l3_name, 'wwand0', 'l3: first context auto wwand0');
eq(r.contexts.b.l3_name, 'wwand1', 'l3: second context auto wwand1 (across modems)');
eq(r.contexts.c.l3_name, 'wwand2', 'l3: muxed context in the same namespace');
eq(r.contexts.c.mux_link, 'wwand2', 'l3: mux child claimed under the wwandN name');

// explicit device pins the name; auto assignment skips it
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
		a: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'wwand0', apn: 'x' },
		b: { '.type': 'interface', proto: 'wwand', modem: 'm0', mux_id: '1', apn: 'y' },
	},
});
eq(r.contexts.a.l3_name, 'wwand0', 'l3: explicit wwand0 honoured');
eq(r.contexts.b.l3_name, 'wwand1', 'l3: auto assignment skips the pinned name');

// a control-device path never becomes an L3 name
r = padopt({
	network: {
		wan: { '.type': 'interface', proto: 'wwand', device: '/dev/cdc-wdm0', apn: 'x' },
	},
});
eq(r.contexts.wan.l3_name, 'wwand0', 'l3: /dev control path -> auto name');

// modem hardware-quirk options reach the modem config
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', fcc_auth: 'foxconn:0' },
	},
});
eq(r.modems.m0.fcc_auth, 'foxconn:0', 'modem: fcc_auth passed through');

// option ipa_mode switches a card's own IPA off, so only the one value counts
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', ipa_mode: 'IPAd' },
		m1: { '.type': 'wwand_modem', device: '/dev/cdc-wdm1', ipa_mode: 'yes' },
		m2: { '.type': 'wwand_modem', device: '/dev/cdc-wdm2' },
	},
});
eq([ r.modems.m0.ipa_mode, r.modems.m1.ipa_mode, r.modems.m2.ipa_mode ], [ 'ipad', null, null ],
	'modem: ipa_mode is ipad or unset, a typo is not read as yes');
eq(length(filter(r.warnings, (w) => index(w, 'ipa_mode: unknown value') == 0)), 1,
	'modem: an unknown ipa_mode value warns');

// wwand_sim.modem is OPTIONAL: an unbound sim applies to every modem (matched
// by ICCID), a bound one only to its modem
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', usb_path: '1-1' },
		m1: { '.type': 'wwand_modem', usb_path: '1-2' },
		anysim:  { '.type': 'wwand_sim', iccid: '8949X', pincode: '4321' },   // no modem
		m0only:  { '.type': 'wwand_sim', modem: 'm0', iccid: '8949Y', pincode: '1111' },
	},
});
eq(length(r.modems.m0.sims ?? []), 2, 'sim-unbound: m0 gets the unbound sim + its own');
eq(length(r.modems.m1.sims ?? []), 1, 'sim-unbound: m1 gets only the unbound sim');

// guards
r = padopt({
	network: {
		m0: { '.type': 'wwand_modem', usb_path: '1-1' },
		bad_sim: { '.type': 'wwand_sim', modem: 'm0' },              // no iccid
		orphan: { '.type': 'wwand_sim', modem: 'nope', iccid: 'x' }, // unknown modem
		wan: { '.type': 'interface', proto: 'wwand', modem: 'ghost' }, // unknown modem
	},
});
ok(length(filter(r.warnings, w => index(w, 'no iccid') >= 0)) == 1, 'guard: wwand_sim without iccid warns');
ok(length(filter(r.warnings, w => index(w, "unknown modem 'nope'") >= 0)) == 1, 'guard: sim unknown modem warns');
ok(length(filter(r.warnings, w => index(w, "unknown modem 'ghost'") >= 0)) == 1, 'guard: interface unknown modem warns');
eq(r.contexts.wan, null, 'guard: interface with unknown modem builds no context');

// --- proto ownership: `proto qmi` is never adopted ---------------------------
// uqmi owns `proto qmi`. wwand claims only `proto wwand`, so a given interface
// (and its control device) has exactly one owner and netifd's handler load order
// never decides anything. There is no switch that changes this — the former
// global `takeover` is gone.
r = config.parse({
	network: {
		q: { '.type': 'interface', proto: 'qmi', device: 'wwan0', apn: 'a' },
		w: { '.type': 'interface', proto: 'wwand', device: 'wwan1', apn: 'b' },
	},
});
eq(r.contexts.q, null, 'ownership: bare proto qmi is left to uqmi');
ok(r.contexts.w != null, 'ownership: proto wwand is managed');

// a stale `option takeover` in a carried-over config must not resurrect it
r = config.parse({
	network: {
		g: { '.type': 'wwand_globals', takeover: '1' },
		q: { '.type': 'interface', proto: 'qmi', device: 'wwan0', apn: 'a' },
	},
});
eq(r.contexts.q, null, 'ownership: a leftover option takeover does not re-enable adoption');
eq(r.globals.takeover, null, 'ownership: takeover is no longer a global');

// migrate_plan is the explicit (user-triggered) conversion path and converts a
// `proto qmi` interface regardless — that is how an interface changes owner.

// --- device blocklist --------------------------------------------------------
// A device named by a NON-wwand interface belongs to that stack. Two dialers on
// one control node is the one failure the coexistence model has to prevent, and
// packaging cannot express it — so the daemon collects the claims here.
r = config.parse({
	network: {
		wan:  { '.type': 'interface', proto: 'qmi', device: '/dev/cdc-wdm0' },
		lan:  { '.type': 'interface', proto: 'static', device: 'br-lan' },
		ncm:  { '.type': 'interface', proto: 'ncm', ifname: 'wwan1', ctldevice: '/dev/ttyUSB2' },
		mine: { '.type': 'interface', proto: 'wwand', device: 'wwan0', apn: 'a' },
	},
});

eq(r.blocked['/dev/cdc-wdm0'], { interface: 'wan', proto: 'qmi' },
	'blocklist: a stock qmi interface claims its control device');
eq(r.blocked['br-lan'], { interface: 'lan', proto: 'static' },
	'blocklist: any non-wwand proto claims its device, not just cellular ones');
eq(r.blocked.wwan1, { interface: 'ncm', proto: 'ncm' }, 'blocklist: ifname counts');
eq(r.blocked['/dev/ttyUSB2'], { interface: 'ncm', proto: 'ncm' }, 'blocklist: ctldevice counts');
eq(r.blocked.wwan0, null, 'blocklist: wwand-owned devices are NOT blocked');

// a DISABLED interface is never brought up by netifd, so it owns nothing — a
// stale section must not block a device forever
r = config.parse({
	network: {
		old: { '.type': 'interface', proto: 'qmi', device: '/dev/cdc-wdm0', disabled: '1' },
	},
});
eq(r.blocked['/dev/cdc-wdm0'], null, 'blocklist: a disabled interface claims nothing');

// `@name` references an interface, not a device
r = config.parse({
	network: { six: { '.type': 'interface', proto: 'dhcpv6', device: '@wan' } },
});
eq(r.blocked['@wan'], null, 'blocklist: an @alias is not a device claim');

// first claimant wins the attribution; the device is blocked either way
r = config.parse({
	network: {
		a: { '.type': 'interface', proto: 'qmi', device: '/dev/cdc-wdm0' },
		b: { '.type': 'interface', proto: 'mbim', device: '/dev/cdc-wdm0' },
	},
});
eq(r.blocked['/dev/cdc-wdm0'].interface, 'a', 'blocklist: first claimant is attributed');

// path-shaped claims: uqmi/umbim `devpath` and wwan.sh `bus`. wwan.sh declares
// NO `device` option at all, so without these two a `proto wwan` interface
// claims a modem entirely invisibly.
r = config.parse({
	network: {
		q: { '.type': 'interface', proto: 'qmi',  devpath: '/sys/devices/platform/x/usb1/1-1' },
		w: { '.type': 'interface', proto: 'wwan', bus: '1-2' },
		d: { '.type': 'interface', proto: 'mbim', devpath: '/sys/devices/y', disabled: '1' },
	},
});

eq(r.blocked_paths['/sys/devices/platform/x/usb1/1-1'],
	{ interface: 'q', proto: 'qmi', opt: 'devpath' }, 'blocklist: qmi devpath collected');
eq(r.blocked_paths['1-2'], { interface: 'w', proto: 'wwan', opt: 'bus' },
	'blocklist: wwan bus collected (that proto has no device option at all)');
eq(r.blocked_paths['/sys/devices/y'], null,
	'blocklist: a disabled interface claims no path either');

// `device` is not always a device NAME. Raised by a maintainer on
// openwrt/packages#30185: the coexistence check covered qmi/mbim/ncm/wwan but
// not 3g, directip and modemmanager. comgt's 3g and directip declare
// `device:device` — a real device node, already covered by the name branch.
// modemmanager declares a plain `device` and puts a SYSFS PATH in it
// ("validate sysfs path given in config", modemmanager.sh), which can never
// match a /dev node or a netdev name, so it has to be recorded as a path too.
r = config.parse({
	network: {
		mm: { '.type': 'interface', proto: 'modemmanager',
		      device: '/sys/devices/platform/soc/usb1/1-1' },
		g3: { '.type': 'interface', proto: '3g',       device: '/dev/ttyUSB0' },
		di: { '.type': 'interface', proto: 'directip', device: '/dev/ttyUSB2' },
		ix: { '.type': 'interface', proto: 'modemmanager', device: '0' },
	},
});

eq(r.blocked_paths['/sys/devices/platform/soc/usb1/1-1'],
	{ interface: 'mm', proto: 'modemmanager', opt: 'device' },
	'blocklist: a modemmanager sysfs path in `device` is a PATH claim');
eq(r.blocked['/sys/devices/platform/soc/usb1/1-1'].proto, 'modemmanager',
	'blocklist: and stays a literal claim as well');
eq(r.blocked['/dev/ttyUSB0'], { interface: 'g3', proto: '3g' },
	'blocklist: comgt 3g binds by device node, covered by the name branch');
eq(r.blocked['/dev/ttyUSB2'], { interface: 'di', proto: 'directip' },
	'blocklist: comgt directip likewise');
eq(r.blocked_paths['/dev/ttyUSB0'], null,
	'blocklist: a device NODE is not turned into a path claim');
eq(r.blocked_paths['0'], null,
	'blocklist: an mmcli index names no hardware and is not a path claim');

function filter_modems(ch)
{
	let m = {};
	for (let c in ch)
		if (c[0] == 'add' && c[4] == 'wwand_modem')
			m[c[2]] = true;
	return m;
}

// TWO INTERFACES, ONE MODEM: the options are spread across both, and the strip
// loop deletes MIGRATE_MODEM_OPTS from EVERY interface. ensure_modem returned
// immediately on a repeat identity, so anything carried only on the SECOND
// section was deleted and written nowhere — a pincode most damagingly, which
// safety-blocks the SIM on the next PIN-required boot with nothing to say why.
// The runtime merge this migration replaces read them all, first-wins. Found by
// a full review, 2026-09-19.
{
	let ch = config.migrate_plan({ network: {
		wan: { '.type': 'interface', proto: 'qmi', device: 'wwan0',
		       apn: 'internet' },
		wanb: { '.type': 'interface', proto: 'qmi', device: 'wwan0m2',
		        apn: 'work', pincode: '4321', imei: '353165094409590' },
	} });

	let set_of = (opt) => filter(ch, (c) => c[0] == 'set' && c[3] == opt);
	let stripped = (sec, opt) => length(filter(ch, (c) => c[0] == 'delete' &&
	                                                     c[2] == sec && c[3] == opt));

	eq(length(keys(filter_modems(ch))), 1, 'migrate2: one modem for the shared parent');

	eq(length(set_of('pincode')), 1,
		'migrate2: a pincode carried only on the SECOND interface is still moved');
	eq(set_of('pincode')[0]?.[4], '4321', 'migrate2: ...with its value');
	ok(match(set_of('pincode')[0]?.[2] ?? '', /^wwmodem/) != null,
		'migrate2: ...onto the wwand_modem section');

	eq(length(set_of('imei')), 1, 'migrate2: and so is an imei only it carries');

	ok(stripped('wanb', 'pincode') > 0,
		'migrate2: the option IS deleted from the interface — which is why it had to be copied');

	// the anchors still belong to the interface the modem was created from
	let dev = set_of('device');
	eq(dev[0]?.[4], 'wwan0', 'migrate2: the device anchor is the FIRST interface\'s parent');

	// ...and netdev is an anchor too: discovery resolves the modem and picks
	// its datapath from it, so a second interface must not supply a different
	// one. Raised by review, 2026-09-19.
	let ch2 = config.migrate_plan({ network: {
		wan: { '.type': 'interface', proto: 'qmi', device: 'wwan0', apn: 'a' },
		wanb: { '.type': 'interface', proto: 'qmi', device: 'wwan0m2',
		        netdev: 'wwan7', apn: 'b', pincode: '1111' },
	} });

	eq(length(filter(ch2, (c) => c[0] == 'set' && c[3] == 'netdev')), 0,
		'migrate2: a second interface cannot re-anchor the modem on its own netdev');
	eq(length(filter(ch2, (c) => c[0] == 'set' && c[3] == 'pincode')), 1,
		'migrate2: ...while its policy options are still collected');
}

// --- migrate_plan must never touch a `proto 3g` interface --------------------
//
// `proto 3g` is OpenWrt's PPP dialer, and an interface using it is very likely
// on a PPP-only device — which wwand does not drive. Converting one would take
// a working connection away and give nothing back. It is also a deliberate
// choice for some operators even on capable modems, for `proto 3g`'s
// auto-reconnect. Asked for explicitly by the hardware sponsor (2026-09-09);
// asserted here so a later widening of the candidate list cannot take it
// silently.
{
	let plan = config.migrate_plan({ network: {
		wan3g: { '.type': 'interface', proto: '3g', device: '/dev/ttyUSB0',
		         apn: 'internet', service: 'umts' },
		// a migratable one beside it, so this proves selection and not that the
		// engine simply did nothing
		wanq:  { '.type': 'interface', proto: 'qmi', device: '/dev/cdc-wdm0',
		         apn: 'internet' },
	} });

	let touched = {};
	for (let c in plan)
		touched[c[2]] = true;

	eq(touched.wan3g, null, 'migrate: a `proto 3g` interface is never converted');
	ok(touched.wanq == true, 'migrate: ...while the qmi one beside it still is');
}

// --- migrate_plan: convert old configs to the network-native model -----------

function mp_set(ch, section, opt) {
	for (let c in ch)
		if (c[0] == 'set' && c[2] == section && c[3] == opt)
			return c[4];
	return null;
}
function mp_has(ch, op, section, opt) {
	for (let c in ch)
		if (c[0] == op && c[2] == section && c[3] == opt)
			return true;
	return false;
}

// stock OpenWrt `proto mbim` interface -> proto wwand + wwand_modem
let ch = config.migrate_plan({ network: {
	wan: { '.type': 'interface', proto: 'mbim', device: '/dev/cdc-wdm0',
	       apn: 'internet', pincode: '1234', pdptype: 'ipv4', auth: 'chap' },
} });
ok(mp_has(ch, 'add', 'wwmodem0', null), 'migrate-mbim: wwand_modem section created');
eq(mp_set(ch, 'wwmodem0', 'device'), '/dev/cdc-wdm0', 'migrate-mbim: device -> modem');
eq(mp_set(ch, 'wwmodem0', 'pincode'), '1234', 'migrate-mbim: pincode -> modem');
eq(mp_set(ch, 'wan', 'proto'), 'wwand', 'migrate-mbim: proto -> wwand');
eq(mp_set(ch, 'wan', 'modem'), 'wwmodem0', 'migrate-mbim: option modem set');
eq(mp_set(ch, 'wan', 'pdp_type'), 'ipv4', 'migrate-mbim: pdptype -> pdp_type');
ok(mp_has(ch, 'delete', 'wan', 'pincode'), 'migrate-mbim: pincode stripped off interface');
ok(mp_has(ch, 'delete', 'wan', 'device'), 'migrate-mbim: device stripped off interface');
ok(mp_has(ch, 'delete', 'wan', 'pdptype'), 'migrate-mbim: legacy pdptype deleted');
// apn/auth stay on the interface (not deleted, not re-set)
ok(!mp_has(ch, 'delete', 'wan', 'apn'), 'migrate-mbim: apn kept on interface');

// stock `proto ncm` with `mode` -> modes on the modem
ch = config.migrate_plan({ network: {
	wan: { '.type': 'interface', proto: 'ncm', device: 'wwan0', apn: 'web', mode: 'lte' },
} });
eq(mp_set(ch, 'wwmodem0', 'modes'), 'lte', 'migrate-ncm: mode -> modes on modem');
eq(mp_set(ch, 'wwmodem0', 'device'), 'wwan0', 'migrate-ncm: non-mux device = old netdev name');
eq(mp_set(ch, 'wan', 'proto'), 'wwand', 'migrate-ncm: proto -> wwand');
ok(mp_has(ch, 'delete', 'wan', 'mode'), 'migrate-ncm: stock mode stripped');

// legacy ipv4/ipv6 boolean flags (no pdptype) -> derived pdp_type, so the
// family constraint survives migration instead of widening to ipv4v6
ch = config.migrate_plan({ network: {
	wan: { '.type': 'interface', proto: 'qmi', device: 'wwan0', apn: 'x',
	       ipv4: '1', ipv6: '0' },
} });
eq(mp_set(ch, 'wan', 'pdp_type'), 'ipv4', 'migrate-v4only: ipv4=1/ipv6=0 -> pdp_type ipv4');
ok(mp_has(ch, 'delete', 'wan', 'ipv6'), 'migrate-v4only: legacy ipv6 flag stripped');

// an explicit pdptype still wins over the flags
ch = config.migrate_plan({ network: {
	wan: { '.type': 'interface', proto: 'qmi', device: 'wwan0', apn: 'x',
	       pdptype: 'ipv6', ipv4: '1', ipv6: '0' },
} });
eq(mp_set(ch, 'wan', 'pdp_type'), 'ipv6', 'migrate: explicit pdptype wins over ipv4/ipv6 flags');

// wwand legacy inline proto qmi with a mux device -> modem netdev + mux_id
ch = config.migrate_plan({ network: {
	wan: { '.type': 'interface', proto: 'qmi', device: 'wwan0m1', apn: 'internet' },
} });
// a muxed interface `device` (wwan0mN) anchors the modem on the PARENT netdev
// name in `device` (discovery resolves a non-/dev `device` as a netdev); the
// mN becomes the connection's mux channel.
eq(mp_set(ch, 'wwmodem0', 'device'), 'wwan0', 'migrate-mux: modem device = parent netdev name');
eq(mp_set(ch, 'wan', 'mux_id'), '1', 'migrate-mux: mux channel derived from wwan0m1');
eq(mp_set(ch, 'wan', 'modem'), 'wwmodem0', 'migrate-mux: option modem');

// the optional USB anchor is NOT migrated onto the modem (path stays user-only,
// like wireless `path`), but it IS stripped off the interface. The modem is
// anchored on the netdev name instead.
ch = config.migrate_plan({ network: {
	wan: { '.type': 'interface', proto: 'qmi', device: 'wwan0m1',
	       usb_path: '3-1', apn: 'internet' },
} });
eq(mp_set(ch, 'wwmodem0', 'device'), 'wwan0', 'migrate-path: modem anchored on netdev, not usb_path');
eq(mp_set(ch, 'wwmodem0', 'usb_path'), null, 'migrate-path: usb_path NOT set on modem');
eq(mp_set(ch, 'wwmodem0', 'path'), null, 'migrate-path: path NOT actively set on modem');
ok(mp_has(ch, 'delete', 'wan', 'usb_path'), 'migrate-path: usb_path stripped off interface');

// a /dev control node + resolver -> the modem is anchored on the STABLE
// hardware path, not the enumeration-order-dependent /dev node (sponsor
// field report: migrate wrote `option device /dev/cdc-wdm0`)
ch = config.migrate_plan({ network: {
	wan: { '.type': 'interface', proto: 'ncm', device: '/dev/cdc-wdm0', apn: 'internet' },
} }, { resolve_path: (dev) => dev == '/dev/cdc-wdm0' ? '1-1.3.4' : null });
eq(mp_set(ch, 'wwmodem0', 'path'), '1-1.3.4', 'migrate-devnode: resolved to option path');
eq(mp_set(ch, 'wwmodem0', 'device'), null, 'migrate-devnode: no device left on the modem');
ok(mp_has(ch, 'delete', 'wan', 'device'), 'migrate-devnode: device stripped off interface');

// resolver returns null (absent hardware) -> the raw device stays, as before
ch = config.migrate_plan({ network: {
	wan: { '.type': 'interface', proto: 'ncm', device: '/dev/cdc-wdm9', apn: 'internet' },
} }, { resolve_path: () => null });
eq(mp_set(ch, 'wwmodem0', 'device'), '/dev/cdc-wdm9', 'migrate-devnode: unresolvable keeps raw device');
eq(mp_set(ch, 'wwmodem0', 'path'), null, 'migrate-devnode: unresolvable sets no path');

// a netdev-name device is unaffected by the resolver
ch = config.migrate_plan({ network: {
	wan: { '.type': 'interface', proto: 'qmi', device: 'wwan0', apn: 'internet' },
} }, { resolve_path: () => '1-1.3.4' });
eq(mp_set(ch, 'wwmodem0', 'device'), 'wwan0', 'migrate-devnode: netdev device untouched');
eq(mp_set(ch, 'wwmodem0', 'path'), null, 'migrate-devnode: netdev device sets no path');

// the modem `path` option is read (preferred), with `usb_path` still accepted
r = padopt({ network: {
	m0: { '.type': 'wwand_modem', path: '1-1.4' },
	wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'x' },
} });
eq(r.modems.m0.usb_path, '1-1.4', 'net: wwand_modem `path` read as the USB anchor');
r = padopt({ network: {
	m0: { '.type': 'wwand_modem', usb_path: '1-1.5' },
	wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'x' },
} });
eq(r.modems.m0.usb_path, '1-1.5', 'net: legacy `usb_path` still accepted');

// already network-native (proto wwand + option modem) -> no changes
ch = config.migrate_plan({ network: {
	m0: { '.type': 'wwand_modem', usb_path: '1-1' },
	wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'internet' },
} });
eq(length(ch), 0, 'migrate: already new-style produces no changes');

// network-native but still on the legacy `qmi` proto name (written by an older
// wwand) -> upgraded in place to `wwand`, nothing else touched
ch = config.migrate_plan({ network: {
	m0: { '.type': 'wwand_modem', usb_path: '1-1' },
	wan: { '.type': 'interface', proto: 'qmi', modem: 'm0', apn: 'internet' },
} });
eq(length(ch), 1, 'migrate: legacy qmi+modem yields exactly one change');
eq(mp_set(ch, 'wan', 'proto'), 'wwand', 'migrate: qmi+modem proto upgraded to wwand');

// two interfaces sharing one modem device -> one wwand_modem
ch = config.migrate_plan({ network: {
	wan: { '.type': 'interface', proto: 'qmi', device: 'wwan0m1', apn: 'internet' },
	ims: { '.type': 'interface', proto: 'qmi', device: 'wwan0m2', apn: 'ims' },
} });
eq(mp_set(ch, 'wan', 'modem'), 'wwmodem0', 'migrate-share: wan -> wwmodem0');
eq(mp_set(ch, 'ims', 'modem'), 'wwmodem0', 'migrate-share: ims -> same wwmodem0');
eq(length(filter(ch, c => c[0] == 'add' && c[4] == 'wwand_modem')), 1, 'migrate-share: exactly one wwand_modem for a shared device');

// --- migrate_plan: ModemManager (`proto modemmanager`) ------------------------
// MM's `device` is a full sysfs path -> the modem's `path` anchor (interface
// component stripped); allowedauth/allowedmode/plmn/iptype/signalrate are
// translated; the MM-runtime and init_* options are stripped; apn/creds/metric
// stay on the interface untouched.
ch = config.migrate_plan({ network: {
	wan: { '.type': 'interface', proto: 'modemmanager',
	       device: '/sys/devices/platform/soc/8af8800.usb/usb1/1-1',
	       apn: 'internet.telekom', allowedauth: [ 'pap', 'chap' ],
	       username: 't', password: 'p', pincode: '1234', iptype: 'ipv4',
	       plmn: '26201', allowedmode: '4g|5g', preferredmode: '5g',
	       signalrate: '30', allow_roaming: '1', init_epsbearer: 'none',
	       sourcefilter: '0', metric: '10' },
} });
ok(mp_has(ch, 'add', 'wwmodem0', null), 'migrate-mm: wwand_modem created');
eq(mp_set(ch, 'wwmodem0', 'path'), 'platform/soc/8af8800.usb/usb1/1-1',
	'migrate-mm: sysfs device -> modem path (prefix stripped)');
eq(mp_set(ch, 'wwmodem0', 'pincode'), '1234', 'migrate-mm: pincode -> modem');
eq(mp_set(ch, 'wwmodem0', 'modes'), 'lte,nr5g', 'migrate-mm: allowedmode 4g|5g -> lte,nr5g');
eq(mp_set(ch, 'wwmodem0', 'mcc'), '262', 'migrate-mm: plmn mcc');
eq(mp_set(ch, 'wwmodem0', 'mnc'), '01', 'migrate-mm: plmn mnc keeps the leading zero');
eq(mp_set(ch, 'wwmodem0', 'stats_interval'), '30', 'migrate-mm: signalrate -> stats_interval');
eq(mp_set(ch, 'wan', 'proto'), 'wwand', 'migrate-mm: proto -> wwand');
eq(mp_set(ch, 'wan', 'modem'), 'wwmodem0', 'migrate-mm: option modem set');
eq(mp_set(ch, 'wan', 'pdp_type'), 'ipv4', 'migrate-mm: iptype -> pdp_type');
eq(mp_set(ch, 'wan', 'auth'), 'both', 'migrate-mm: pap+chap -> both');
ok(mp_has(ch, 'delete', 'wan', 'device'), 'migrate-mm: device stripped');
ok(mp_has(ch, 'delete', 'wan', 'iptype'), 'migrate-mm: iptype stripped');
ok(mp_has(ch, 'delete', 'wan', 'plmn'), 'migrate-mm: plmn stripped');
ok(mp_has(ch, 'delete', 'wan', 'preferredmode'), 'migrate-mm: preferredmode stripped (no wwand equivalent)');
ok(mp_has(ch, 'delete', 'wan', 'init_epsbearer'), 'migrate-mm: init_* stripped (attach follows apn)');
ok(mp_has(ch, 'delete', 'wan', 'allow_roaming'), 'migrate-mm: allow_roaming stripped');
ok(!mp_has(ch, 'delete', 'wan', 'apn'), 'migrate-mm: apn kept on interface');
ok(!mp_has(ch, 'delete', 'wan', 'metric'), 'migrate-mm: metric kept (generic netifd)');
// sourcefilter used to be stripped, which SILENTLY changed behaviour: an MM
// interface set to 0 (plain IPv6 default route) came out with a source-specific
// one. The proto handler now has the same option, so migration must keep it.
ok(!mp_has(ch, 'delete', 'wan', 'sourcefilter'),
	'migrate-mm: sourcefilter kept — the shim has the same option now');

// edge cases: string-form auth, bare usb id, unmappable mode/auth -> omitted
ch = config.migrate_plan({ network: {
	wan: { '.type': 'interface', proto: 'modemmanager', device: '1-1.2',
	       apn: 'x', allowedauth: 'chap', allowedmode: 'any' },
} });
eq(mp_set(ch, 'wwmodem0', 'path'), '1-1.2', 'migrate-mm: bare usb id kept verbatim');
eq(mp_set(ch, 'wan', 'auth'), 'chap', 'migrate-mm: string allowedauth chap');
ok(!mp_has(ch, 'set', 'wwmodem0', 'modes'), 'migrate-mm: allowedmode any -> no modes written');

ch = config.migrate_plan({ network: {
	wan: { '.type': 'interface', proto: 'modemmanager', device: '1-1',
	       apn: 'x', allowedauth: [ 'eap' ], plmn: 'garbage' },
} });
ok(!mp_has(ch, 'set', 'wan', 'auth'), 'migrate-mm: eap-only auth -> no auth written');
ok(!mp_has(ch, 'set', 'wwmodem0', 'mcc'), 'migrate-mm: malformed plmn dropped');

// device-less MM section: nothing to anchor on -> skipped entirely
ch = config.migrate_plan({ network: {
	wan: { '.type': 'interface', proto: 'modemmanager', apn: 'x' },
} });
eq(length(ch), 0, 'migrate-mm: no device -> not migratable, no changes');

// collision guard: a box ALREADY carrying wwmodem0 (an existing wwand modem)
// must not have a migration overwrite it — the new section skips to wwmodem1.
ch = config.migrate_plan({ network: {
	wwmodem0: { '.type': 'wwand_modem', serial: 'abc' },
	other:    { '.type': 'interface', proto: 'wwand', modem: 'wwmodem0', apn: 'a' },
	wan:      { '.type': 'interface', proto: 'mbim', device: '/dev/cdc-wdm0', apn: 'internet' },
} });
ok(mp_has(ch, 'add', 'wwmodem1', null), 'migrate-collision: new section is wwmodem1, not wwmodem0');
ok(!mp_has(ch, 'add', 'wwmodem0', null), 'migrate-collision: existing wwmodem0 untouched');
eq(mp_set(ch, 'wan', 'modem'), 'wwmodem1', 'migrate-collision: interface links the fresh wwmodem1');

// --- a modem is identified by more than a device node ---------------------
// `option serial` / `option imei` are documented standalone bindings: the modem
// is found by USB iSerial in sysfs before it is opened, or verified by IMEI
// after. A parse that demands device/netdev/path drops exactly those configs,
// and it drops them SILENTLY as far as the user is concerned -- the interface
// survives, bound to a modem that no longer exists.
let idr = config.parse({ network: {
	ms: { '.type': 'wwand_modem', serial: '99efe861', protocol: 'qmi' },
	mi: { '.type': 'wwand_modem', imei: '350000000000000', protocol: 'qmi' },
	wa: { '.type': 'interface', proto: 'wwand', modem: 'ms', apn: 'internet' },
} });

ok(idr.modems.ms != null, 'identity: a modem bound by serial survives the parse');
ok(idr.modems.mi != null, 'identity: ...and one bound by imei');
ok(idr.contexts.wa != null, 'identity: its interface keeps its modem');

// ...and a modem with NO identity at all still goes, together with the
// interfaces that referenced it -- an orphan context whose modem was deleted
// out from under it is a permanently unbindable interface.
let orf = config.parse({ network: {
	m0: { '.type': 'wwand_modem', protocol: 'qmi' },
	wb: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'internet' },
} });

eq(orf.modems.m0, null, 'identity: a modem with no identity is dropped');
eq(orf.contexts.wb, null, 'identity: ...and its orphaned interface goes with it');

// --- a mistyped number must not reach a timer ------------------------------
// `+('sixty')` is NaN, and NaN fails every comparison -- including the
// `interval <= 0` guard the telemetry loops already have. It therefore slips
// through to uloop, where a NaN delay fires immediately and keeps firing.
// (`0` is fine and stays fine: the loops read it as "telemetry off".)
let nn = config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0',
	      stats_interval: 'sixty', zero_rx_timeout: 'never' },
	g:  { '.type': 'wwand_globals', settings_poll: 'often' },
} });

eq(nn.modems.m0.stats_interval, 60, 'num: a non-numeric interval falls back to the default');
eq(nn.modems.m0.zero_rx_timeout, 21600, 'num: ...and so does a non-numeric timeout');
ok(length(filter(nn.warnings, (w) => index(w, 'stats_interval') >= 0)) > 0,
	'num: ...and the user is told, rather than the daemon spinning quietly');

// --- bearer_poll_count reaches the modem, and is a KNOWN option --------------
//
// The whole point of the option is that a reporter can shorten the dead-bearer
// run on his own box (ddimension/wwand#25). If it parsed but never landed on
// the modem, or tripped the unknown-option warning, it would look configured
// and do nothing — the exact failure mode MODEM_KNOWN_OPTS exists to prevent.
let bp = config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', bearer_poll_count: '2' },
	m1: { '.type': 'wwand_modem', device: '/dev/cdc-wdm1' },
	m2: { '.type': 'wwand_modem', device: '/dev/cdc-wdm2', bearer_poll_count: 'zwei' },
} });

eq(bp.modems.m0.bearer_poll_count, 2, 'bearer: the configured count reaches the modem');
eq(bp.modems.m1.bearer_poll_count, 3, 'bearer: unset means the default 3');
eq(bp.modems.m2.bearer_poll_count, 3, 'bearer: a non-number falls back to the default');
eq(length(filter(bp.warnings, (w) => match(w, /unknown option 'bearer_poll_count'/))), 0,
	'bearer: and it is a known option, not a silently ignored typo');
ok(length(filter(bp.warnings, (w) => index(w, 'bearer_poll_count') >= 0)) > 0,
	'bearer: ...while the non-numeric one is still reported');

let zz = config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', stats_interval: '0' },
} });

eq(zz.modems.m0.stats_interval, 0, 'num: 0 is kept — the loops read it as telemetry off');

// --- a per-SIM override reaches the AT builders and must be checked too ------
// The interface fields were warned about; the OVERRIDE was not — and the
// override is the one that wins, being the more specific match. An APN with a
// quote in it therefore reached the quoted-AT builders without a word.
let qw = config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
	s1: { '.type': 'wwand_sim', iccid: '8949', apn: 'foo"bar', password: 'p"w' },
	w1: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'internet' },
} });

ok(length(filter(qw.warnings, (w) => index(w, 'wwand_sim s1: apn') >= 0)) > 0,
	'sim-quote: an override apn with a quote is reported');
ok(length(filter(qw.warnings, (w) => index(w, 'wwand_sim s1: password') >= 0)) > 0,
	'sim-quote: ...and so is the password');

// --- pdp_type in any case -----------------------------------------------
// The stock qmi/mbim protos and the tools people migrate from write IPV4V6 /
// IPV4. The lookup is case-sensitive, so an uppercase value matched nothing and
// took the ipv4v6 default. For IPV4V6 that is invisible — the fallback IS the
// intended value — which is exactly why it survived: the harmless spelling hid
// that IPV4 silently became DUAL-STACK, turning an IPv4-only interface into
// something the subscription may reject. Found on a migrated sponsor config.
for (let pair in [ [ 'IPV4', 'ipv4' ], [ 'IPv6', 'ipv6' ], [ 'IPV4V6', 'ipv4v6' ],
                   [ 'ipv4', 'ipv4' ] ]) {
	let pr = config.parse({ network: {
		m: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
		w: { '.type': 'interface', proto: 'wwand', modem: 'm', apn: 'a', pdp_type: pair[0] },
	} });

	eq(pr.contexts.w?.pdp_type, pair[1],
		sprintf('pdp-case: %s is read as %s', pair[0], pair[1]));
	eq(length(filter(pr.warnings, (w) => index(w, 'pdp_type') >= 0)), 0,
		sprintf('pdp-case: ...without warning about a value that is fine (%s)', pair[0]));
}

// a genuinely unknown value is still reported, and still falls back
let pbad = config.parse({ network: {
	m: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
	w: { '.type': 'interface', proto: 'wwand', modem: 'm', apn: 'a', pdp_type: 'nonsense' },
} });

eq(pbad.contexts.w?.pdp_type, 'ipv4v6', 'pdp-case: an unknown value still falls back');
ok(length(filter(pbad.warnings, (w) => index(w, 'nonsense') >= 0)) > 0,
	'pdp-case: ...and is reported with the spelling the user wrote');

// --- per-SIM pdp_type (ddimension/wwand#35) ---------------------------------
//
// It was not in SIM_KNOWN_OPTS, so a `config wwand_sim` that carried it got an
// "unknown option 'pdp_type' (ignored)" warning and did nothing — observed in
// the field on 192.168.203.242, 2026-09-21, where somebody had already tried.

let psim = config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
	s4: { '.type': 'wwand_sim', iccid: '8949020000012345678', pdp_type: 'ipv4' },
	s6: { '.type': 'wwand_sim', iccid: '8988280000019215530', pdp_type: 'IPV4V6' },
	sx: { '.type': 'wwand_sim', iccid: '8912345678901234567', pdp_type: 'nonsense' },
	sn: { '.type': 'wwand_sim', iccid: '8900000000000000000' },
} });

eq(psim.sims.s4.pdp_type, 'ipv4', 'sim pdp: carried off the section');
eq(psim.sims.s6.pdp_type, 'ipv4v6',
	'sim pdp: ...case-folded, because the stock protos write IPV4V6');
eq(psim.sims.sn.pdp_type, null,
	'sim pdp: absent stays null, so conn_cfg falls through to the interface');

// an unrecognised value must NOT become a silent dual stack: for IPV4 that
// would turn an IPv4-only subscription into one the network may reject
eq(psim.sims.sx.pdp_type, null, 'sim pdp: a nonsense value is dropped, not guessed');
ok(length(filter(psim.warnings, (w) => index(w, 'nonsense') >= 0)) > 0,
	'sim pdp: ...and is reported, with the spelling the user wrote');

// and the option is KNOWN now — the "unknown option" warning is what made the
// field attempt silently do nothing
eq(length(filter(psim.warnings, (w) => index(w, "unknown option 'pdp_type'") >= 0)), 0,
	'sim pdp: no longer reported as an unknown option');

// option iccid on an interface
{
	let c = config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
		a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', iccid: '8949 0200 0010 2283 2490' },
		b:  { '.type': 'interface', proto: 'wwand', modem: 'm0', iccid: '89882390001598474352' },
		c:  { '.type': 'interface', proto: 'wwand', modem: 'm0', iccid: '12345' },
	} });

	eq(c.contexts.a.iccid, '89490200001022832490', 'iccid: blanks removed');
	eq(c.contexts.c.iccid, null, 'iccid: too short — no binding');
	ok(length(filter(c.warnings, (w) => index(w, "invalid iccid '12345'") >= 0)) == 1, 'iccid: ...and a warning');
	ok(length(filter(c.warnings, (w) => index(w, 'interfaces a and b: both auto') >= 0)) == 1,
	   'iccid: two auto interfaces bound to different cards on one modem are warned about');
	c = config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
		a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', iccid: '89490200001022832490' },
		b:  { '.type': 'interface', proto: 'wwand', modem: 'm0', iccid: '89882390001598474352', auto: '0' },
	} });
	eq(length(filter(c.warnings, (w) => index(w, 'both auto') >= 0)), 0, 'iccid: ...not when one is auto 0');
}

done('test_config');
