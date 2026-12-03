// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — configuration model. parse(raw) is pure (raw = uci get_all() section
// objects) so it stays host-testable; UCI access itself lives in main.uc.
//
// Compat: legacy-style interfaces (proto 'wwand' with the connection carried
// inline, no `option modem`) are translated in-memory (parent netdev ->
// synthesized modem, interface -> context); bash-only options warn + are
// ignored. `proto wwand` is the only proto read here — a stock `proto qmi`
// interface stays uqmi's until the user migrates it (migrate_plan rewrites it
// to `proto wwand`), it is merely noted as a device claim (see `blocked`).

'use strict';

// only for canon_mux(): `option mux` names a datapath, and the one place that
// decides what a datapath is called is netlink.uc — spelling it out a second
// time here is how the two drift apart.
import * as context_common from 'wwand.context_common';
import * as netlink from 'wwand.netlink';
import * as catmod from 'wwand.codec.schema.cat';
import * as nasmod from 'wwand.codec.schema.nas';
import * as recovery from 'wwand.recovery';
import * as siminventory from 'wwand.siminventory';

const OLD_DEPRECATED = [ 'dhcp', 'autocreateif', 'customroutes', 'strongestnetwork' ];

const PDP_TYPES = { ipv4: true, ipv6: true, ipv4v6: true };


// A numeric option that a typo turns into NaN is worse than one that is simply
// wrong: `+('sixty')` is NaN, and NaN fails EVERY comparison -- `interval <= 0`
// is false for it -- so it slips past the guards the consumers do have and
// reaches uloop, where a NaN delay fires immediately, over and over. Verified
// on the host interpreter (2026-08-31): a timer re-armed with NaN spins.
// So: parse here, and hand on a number or the default, never NaN.
// `option recovery_steps '2 6 12'`: the attempt counts of the ladder's radio
// cycle, modem reset and hardware reset (recovery.steps_from has the rules).
// null = the defaults, also for a value that makes no ladder — said, not
// guessed at: a half-applied list would move one rung past the next.
function steps_opt(value, warnings)
{
	if (value == null || value == '')
		return null;

	let list = (type(value) == 'array') ? value
		: filter(split(trim(sprintf('%s', value)), /[ ,]+/), (x) => x != '');
	let steps = recovery.steps_from(list);

	if (!steps)
		push(warnings, sprintf('recovery_steps: %J is not 1-3 rising positive whole numbers, using %s',
			value, join(' ', recovery.DEFAULT_STEPS)));

	return steps;
}

// steer_networks: 'registered' | 'allowed'; anything else is registered, and said so
function steer_networks_opt(value, warnings)
{
	if (value == null || value == '' || value == 'registered' || value == 'allowed')
		return (value == 'allowed') ? 'allowed' : 'registered';

	push(warnings ?? [], sprintf('steer_networks: %J is not registered or allowed, using registered', value));
	return 'registered';
}

// anchor_steering: 'off' | 'auto'; anything else is off, and said so
function steer_mode_opt(value, warnings)
{
	if (value == null || value == '' || value == 'off' || value == 'auto')
		return (value == 'auto') ? 'auto' : 'off';

	push(warnings ?? [], sprintf('anchor_steering: %J is not off or auto, using off', value));
	return 'off';
}

function num_opt(value, dflt, what, warnings)
{
	if (value == null || value == '')
		return dflt;

	let n = +value;

	// the only value that is not equal to itself
	if (n != n) {
		// %J, not %d: a null default (repower_time) printed as "using 0",
		// which names a value the option never takes.
		push(warnings ?? [], sprintf('%s: %J is not a number, using %J', what, value, dflt));
		return dflt;
	}

	return n;
}

function bool_opt(v, dflt)
{
	if (v == null)
		return dflt;

	return !(v == '0' || v == 'false' || v == 'off' || v == 'no');
}

function addr_alloc_opt(v, warnings)
{
	if (v == null || v == '')
		return null;

	let w = lc(sprintf('%s', v));

	if (w == 'nas' || w == 'dhcp')
		return w;

	push(warnings, sprintf("invalid address_allocation '%s' (nas|dhcp), ignoring", v));

	return null;
}

// the connection option bundle every context flavor shares (apn/auth/creds/mtu/
// cadence); flavor-specific fields stay at the call sites.
function conn_fields(s, warnings)
{
	return {
		apn: s.apn,
		auth: s.auth,
		username: s.username,
		password: s.password,
		mtu: (s.mtu != null) ? num_opt(s.mtu, null, 'mtu', warnings) : null,
		use_pushed_prefix: bool_opt(s.use_pushed_prefix, false),
		// IPv6 prefix delegation on the bearer, a flag in the modem's profile
		// (QMI; NCM where the vendor has an AT command for it). TRI-STATE: unset leaves the profile as it is, because the
		// write is to modem NV and nobody who never asked should get one.
		ipv6_pd: (s.ipv6_pd != null && s.ipv6_pd != '') ? bool_opt(s.ipv6_pd, null) : null,
		// the same tri-state, for 464XLAT in the modem (profile "CLAT Enabled")
		clat: (s.clat != null && s.clat != '') ? bool_opt(s.clat, null) : null,
		// profile "Address Allocation Preference": 'nas' | 'dhcp', unset =
		// leave it; anything else is warned about and ignored, never guessed
		address_allocation: addr_alloc_opt(s.address_allocation, warnings),
		// an IMS PDN: profile "PCSCF Address Using PCO" + "IMCN Flag", and the
		// P-CSCF addresses read into the status. TRI-STATE like the flags above.
		ims: (s.ims != null && s.ims != '') ? bool_opt(s.ims, null) : null,
		settings_poll: num_opt(s.settings_poll, 300, 'settings_poll', warnings),
		// on a reconnect that changes the IP, do a netifd link down->up instead of
		// an in-place renew, so dependent tunnels/xfrm re-follow the new local
		// address (netifd ignores an in-place address update for resolved host
		// dependencies). Costs the WAN's own IPv6-PD/VRF a rebuild + a brief blip;
		// default off (WireGuard doesn't need it — it follows the route).
		hard_reconnect_on_ip_change: bool_opt(s.hard_reconnect_on_ip_change, false),
	};
}

// The mux child's chosen NAME (what netifd claims). Explicit wwan0mN used as-is;
// a bare netdev + `mux_id` derives <netdev>m<mux_id> (NEVER the bare netdev — it
// would collide with the parent). null => runtime re-derives from the real
// netdev. Shared by both interface parsers, which must never drift.
//
// It used to fall back to the literal 'wwan0' when no netdev was known — which
// is the normal case for a modem bound by `path` or `serial`, since the netdev
// only exists once the hardware is found. That guess names a child inside
// ANOTHER device's namespace as soon as a box has a second modem: a GL-X3000
// with a Huawei on qmi_wwan (netdev wwan0) and an RM520N on cdc_mbim (wwan1)
// ended up with `wwan0m1@wwan1` — a child of wwan1 carrying wwan0's name, which
// every parser then reads back as "mux child 1 of the Huawei". Not guessing is
// strictly better: null is already defined to mean "re-derive at runtime", and
// at runtime the real parent is known.
// QMAP/rmnet mux ids are 8 bit wide, with 0 reserved for the untagged parent:
// the kernel takes 1..254 (rmnet_config.c rejects anything above
// RMNET_MAX_LOGICAL_EP - 1 with -ERANGE; qmimux is the same range). Validate
// the configured value HERE, because neither layer below complains usefully:
// wwand_io casts it to uint16_t for IFLA_RMNET_MUX_ID, so 65537 would silently
// become channel 1 and collide with whatever really uses channel 1, while 300
// only surfaces as an obscure link-creation errno. An out-of-range id is
// warned about and disables muxing for that interface rather than guessing a
// channel.
const MUX_ID_MAX = 254;

// resolve the mux channel of one interface section: an explicit `option mux_id`
// wins (the 2-field UX), else it is derived from a wwan0mN device name.
// Shared by both interface parsers, which must never drift.
function resolve_mux(s, nd, name, warnings)
{
	let raw = s.mux_id;

	// `auto`: mux THIS modem if it can actually carry a QMAP channel, and run
	// it as a plain raw-IP parent if it cannot. It resolves to channel 1 here
	// so every name derived from it (the child device, the mux list, the L3
	// naming rule) is built exactly as for a pinned `mux_id 1` — the fallback
	// happens later, in the datapath, where the modem's own WDA answer is the
	// evidence. `mux_auto` is what tells the runtime it may fall back; a PINNED
	// channel still fails loudly, because the operator asked for that channel.
	//
	// Why the question cannot be settled here: the only authority on QMAP
	// support is the modem's reply to WDA SET_DATA_FORMAT, which needs an open
	// WDA client on a modem that may not even be enumerated when the config is
	// parsed. Everything a config parser can see — the driver's sysfs nodes —
	// answers "can the HOST mux", a different question with a different answer
	// (a Huawei E392 passes every host-side probe and has no QMAP at all).
	// The channel NUMBER is not decided here: two `auto` interfaces on the same
	// modem need two different channels, and this function sees one interface
	// at a time. assign_auto_mux() allocates them once every context is parsed.
	if (type(raw) == 'string' && lc(trim(raw)) == 'auto')
		return { mux_id: 0, muxed: true, mux_auto: true };

	let mux_id = (raw != null) ? +raw : (nd?.mux_id ?? 0);
	let muxed = (mux_id > 0) || (nd?.muxed ?? false);

	if (mux_id != int(mux_id) || mux_id < 0 || mux_id > MUX_ID_MAX) {
		push(warnings, sprintf("interface %s: mux_id '%s' out of range (0-%d), muxing disabled",
			name, raw ?? nd?.mux_id, MUX_ID_MAX));

		return { mux_id: 0, muxed: false };
	}

	return { mux_id: mux_id, muxed: muxed, mux_auto: false };
}

// The mux channel actually IN FORCE, as opposed to the one the config asked
// for. They differ in exactly one case: `mux_id 'auto'` on a modem whose
// datapath came up unmuxed, because the modem answered that it cannot carry
// QMAP. Both callers that bind a context to a channel — the WDS mux bind in
// context.uc and derive_netdev() in daemon.uc — must agree on this, and a
// second copy of the rule would be a silent split-brain: one would announce
// `wwan0m1` to netifd while the other ran the session on the parent.
//
// `dp` is the modem's LIVE datapath record (self.datapath), not config.
export function effective_mux_id(cfg, dp)
{
	let id = +(cfg?.mux_id ?? 0);

	if (id <= 0)
		return 0;

	// pinned by the operator: the config is the truth, and a datapath that
	// cannot serve it is an error reported elsewhere, not a quiet demotion
	if (!(cfg?.mux_auto ?? false))
		return id;

	// auto: only where the datapath really built channels. Absent datapath =
	// not set up yet; keep the intent rather than demote on a race.
	if (!dp)
		return id;

	// `untagged` joins them: it is what a cdc_mbim parent with no channels is,
	// and like the other two it means the context rides the parent with no
	// child device of its own.
	return (dp.backend == 'raw_ip' || dp.backend == 'ethernet' ||
	        dp.backend == 'untagged') ? 0 : id;
};

// The L3 name an interface pins, or null to take wwand's suggestion (wwandN).
//
// A path is a control device and was never a name. Everything else is the
// operator's choice — EXCEPT a muxed context naming its own modem's parent
// netdev, which reads as "this modem is the one on wwan0" far more often than
// as "call the mux child wwan0"; see the call site.
function l3_pin(device, muxed, modem, iface, warnings)
{
	if (device == null || device == '' || substr(device, 0, 1) == '/')
		return null;

	if (muxed && modem) {
		let parent = (modem.netdev != null && modem.netdev != '')
			? modem.netdev
			: ((modem.device != null && substr(sprintf('%s', modem.device), 0, 1) != '/')
				? modem.device : null);

		if (parent != null && parent == device) {
			push(warnings, sprintf(
				"interface %s: `option device %s` is this modem's own netdev, so it names the PARENT, not the mux child — the child takes the assigned name instead. Use a different name to pin the child.",
				iface, device));

			return null;
		}
	}

	return device;
}

function derive_mux_link(nd, device, mux_id, muxed, fallback_netdev)
{
	if (!muxed)
		return null;

	if (nd?.muxed ?? false)
		return device;

	let parent = nd?.netdev ?? fallback_netdev;

	return parent ? sprintf('%sm%d', parent, mux_id) : null;
}

export function modem_defaults(over)
{
	return {
		device: null, netdev: null, usb_path: null, reset_gpio: null, reset_fallback: null,
		sim_detect: null, nr5g_mode: null,
		serial: null, imei: null,   // stable identity anchors (USB iSerial / IMEI)
		repower_time: null,         // recovery power-cycle off / reset hold seconds
		pincode: null, modes: null, rat_order: null, mcc: null, mnc: null,
		mux: 'auto', dl_datagram_max_size: 0, tty: null,
		diag_port: null,       // explicit DM/DIAG node for wwand-qlog (never opened)
		at_init: [], location: false, delay: 0,
		at2_external: false,   // release the secondary AT port for external tools
		gnss: false,           // switch the modem's GNSS receiver on (NMEA port)
		gnss_nmea: null,       // 'fix' | 'full': the NMEA the receiver emits (null = untouched)
		nitz_time: true,       // step the system clock from NITZ (see deps set_clock)
		fcc_auth: null,        // RF unlock for laptop-SKU modems (see reference.md)
		ipa_mode: null,        // 'ipad': declare the router's IPA to an SGP.32 card (sim.uc declare_ipad)
		failreboot: 100, recovery_steps: null, proto_error_limit: 25, zero_rx_timeout: 21600,
		tx_stall_timeout: 120, // s: a stuck transmit queue resets the modem (0 = watch only)
		unarmed_reset_after: 300,   // s: first reset-line pulse of a never-answering modem
		card_hold: 2100,       // s: no card-resetting recovery after a subscription change
		bearer_poll_count: 3,  // empty dial-status polls before the bearer is gone (NCM)
		lock_4g: [], lock_5g: null, lock_persist: false,
		anchor_steering: 'off', // 'auto': steer a fixed modem onto an EN-DC anchor cell (steering.uc)
		steer_rsrp_min: -105, steer_scan_interval: 21600,
		steer_networks: 'registered', // 'allowed': a multi-network card may be moved to another network
		sim_slot: 0,
		stats_interval: 60,
		auto_correct_config: false,   // gated runtime auto-correction (default off)
		...(over ?? {}),
	};
};

// `option ipa_mode`: 'ipad' or unset. Anything else warns and stays unset — the
// option switches a card's own IPA off, so a typo must not be read as yes.
function ipa_mode_opt(v, warnings)
{
	if (v == null || v == '')
		return null;

	if (lc(v) == 'ipad')
		return 'ipad';

	push(warnings ?? [], sprintf('ipa_mode: unknown value %J (only \'ipad\') — ignored', v));
	return null;
}

// `option iccid` of an interface: 18-20 digits (ITU-T E.118; a trailing F and
// blanks as the modems and the card print it are tolerated), else a warning
// and no binding — a typo bound to no card would hold the interface down for
// good, where unbound it at least connects.
function iccid_opt(v, name, warnings)
{
	if (v == null || v == '')
		return null;

	let id = siminventory.norm_iccid(sprintf('%s', v));

	if (!id) {
		push(warnings, sprintf("interface %s: invalid iccid '%s', ignoring (18-20 digits)", name, v));
		return null;
	}

	return id;
}

// Two interfaces brought up at boot on one modem, bound to different cards,
// cannot both come up: the first takes the card and the second is refused
// (sim_in_use). Which one is first is netifd's order, so it is said here
// rather than left to be found at the next reboot.
function check_iccid_bindings(result)
{
	let seen = {};

	for (let name in sort(keys(result.contexts))) {
		let c = result.contexts[name];

		if (!c.iccid || !(c.auto ?? true))
			continue;

		let prev = seen[c.modem];

		if (prev && prev.iccid != c.iccid)
			push(result.warnings, sprintf("interfaces %s and %s: both auto on modem %s, bound to different cards — only one comes up; set `option auto '0'` on the other",
				prev.name, name, c.modem));
		else if (!prev)
			seen[c.modem] = { name: name, iccid: c.iccid };
	}
}

export function context_defaults(over)
{
	return {
		modem: null, interface: null, mux_id: 0,
		muxed: false, mux_link: null, mux_auto: false,
		l3_name: null,   // assigned datapath netdev name (wwandN / explicit device)
		apn: null, pdp_type: 'ipv4v6', auth: null,
		username: null, password: null, profile: null,
		mtu: null, use_pushed_mtu: true,
		use_pushed_prefix: false,
		ipv6_pd: null, clat: null, address_allocation: null, ims: null,
		settings_poll: 300,
		auto: true,   // netifd 'auto 0' => daemon won't proactively bring it up
		iccid: null,  // option iccid: the card this connection needs
		...(over ?? {}),
	};
};

// apply a `config wwand_globals` section.
function apply_globals(s, result)
{
	result.globals.log_level = s.log_level ?? result.globals.log_level;

	// off-switch for the daemon writing the resolved l3 device name back onto the
	// interface section as `option device` (default on).
	if (s.write_device != null)
		result.globals.write_device = bool_opt(s.write_device, true);

	// zero-config autosetup (default on): when NO wwand_modem / proto-wwand
	// interface exists and a modem shows up, wwand creates wwmodem_auto +
	// interface wwan0 (default wan firewall zone) and later copies the
	// ICCID-matched APN defaults (apndb) into the config — one-shot.
	if (s.autosetup != null)
		result.globals.autosetup = bool_opt(s.autosetup, true);

	// opt-in adoption of the stock/legacy netifd stack (default OFF). When off,
	if (s.hold_max != null) {
		let hm = +s.hold_max;

		if (hm > 0)
			result.globals.hold_max = hm;
		else
			push(result.warnings, sprintf('invalid hold_max %J, keeping %d',
				s.hold_max, result.globals.hold_max));
	}

	// smallest gap between two accepted context_failed calls on one context.
	// It exists because that method drives HARDWARE — a prober stuck in a loop
	// would otherwise walk a healthy modem up the recovery ladder to the reboot
	// rung in under a minute. 0 is accepted and means "no limit", for a caller
	// that does its own rate limiting and says so.
	if (s.failed_min_gap != null) {
		let fg = +s.failed_min_gap;

		if (fg >= 0)
			result.globals.failed_min_gap = fg;
		else
			push(result.warnings, sprintf('invalid failed_min_gap %J, keeping %d',
				s.failed_min_gap, result.globals.failed_min_gap));
	}
}

// every option the wwand_modem / wwand_sim parsers consume — used to flag
// unknown options: those are silently dead config, usually a typo ('pin'
// instead of 'pincode' cost a HW debugging session — the daemon saw "PIN
// required but none configured" and safety-blocked the SIM).
const MODEM_KNOWN_OPTS = [ 'protocol', 'device', 'netdev', 'path', 'usb_path', 'serial',
	'imei', 'repower_time', 'reset_gpio', 'reset_fallback', 'sim_detect', 'nr5g_mode', 'recovery_steps', 'pincode', 'modes', 'rat_order', 'mcc', 'mnc',
	'mux', 'dl_datagram_max_size', 'tty', 'diag_port', 'at2_external', 'gnss', 'gnss_set_time', 'nitz_time', 'fcc_auth',
	'gnss_nmea', 'at_init', 'location', 'delay', 'failreboot', 'proto_error_limit',
	'unarmed_reset_after', 'card_hold', 'ipa_mode',
	'zero_rx_timeout', 'tx_stall_timeout', 'bearer_poll_count', 'lock_4g', 'lock_5g', 'lock_persist', 'sim_slot',
	// anchor steering (steering.uc)
	'anchor_steering', 'steer_rsrp_min', 'steer_scan_interval', 'steer_networks',
	'stats_interval', 'auto_correct_config', 'plmn_list',
	// Cell Broadcast (sms_rx.uc): on/off, and which message identifiers
	'cell_broadcast', 'cb_channels',
	// the AT-over-MBIM pipe: `at_over_mbim` forces it and picks the vendor CID
	// flavour, `at_mbim '0'` disables the automatic fallback. Both are read by
	// the backends (modem_mbim step_at, modem_common open_at_over_mbim) and
	// neither was listed here or copied below — so setting either produced an
	// "unknown option" warning AND did nothing.
	'at_over_mbim', 'at_mbim',
	// band allow-lists, applied where the modem's band command is not NV
	// (Fibocom +GTACT, re-applied at every bring-up)
	'band_lte', 'band_nr', 'band_umts',
	// SIM Application Toolkit routing (QMI CAT). Unset = leave the modem as the
	// vendor configured it; 'disabled' stops the card expecting a terminal that
	// can render proactive commands, which a headless CPE cannot.
	'cat_mode',
	// Put the RADIO to sleep while no context of this modem is up. For
	// battery and solar installs; off by default, because a sleeping radio is
	// not reachable and most routers want the opposite.
	'lowpower',
	// The INITIAL-ATTACH bearer, when it differs from the data connection.
	// Unset = the attach profile keeps using the interface's APN, which is the
	// common case and stays the default.
	'init_apn', 'init_auth', 'init_user', 'init_pass',
	// cap the QMAP header version the datapath may negotiate (1 | 4 | 5;
	// unset/0 = whatever the datapath can drive). Mostly a bring-up handle:
	// pinning it is how a specific version gets exercised on real hardware.
	'qmap_version',
	// WDA data endpoint override (type: 2 HSUSB / 3 PCIE / 4 EMBEDDED; iface id).
	// Derived from the data netdev's bus otherwise (netlink.ep_type_number /
	// ep_iface_number: USB -> the QMI interface, PCIe -> 4); set only for a modem
	// that refuses the derived endpoint.
	'ep_type', 'ep_id',
	// the QRTR node of a `device 'qrtr'` modem, for a box with more than one
	// (default: the node that serves QMI DMS)
	'qrtr_node' ];
// option ip6ifaceid / ifaceid — resolve the alias and say so when the value is
// one apply_iface_id() will refuse. Without the warning a typo'd identifier is
// perfectly silent: the address simply stays what the network assigned, which
// is also what a CORRECT empty setting does, so nothing distinguishes the two.
//
// The kernel generation-mode names are not literals and are checked against the
// names netlink.apply_iface_id() actually implements — keeping this list here
// and that one there in sync is exactly the drift a warning should catch.
const IFACE_ID_MODES = [ 'eui64', 'stable', 'random' ];

function iface_id(name, s, result)
{
	let v = (s.ip6ifaceid != null && s.ip6ifaceid != '') ? s.ip6ifaceid : (s.ifaceid ?? null);

	if (v == null || v == '')
		return null;

	if (index(IFACE_ID_MODES, lc(trim(v))) >= 0)
		return lc(trim(v));

	if (!context_common.iface_id_ok(v)) {
		push(result.warnings, sprintf("interface %s: option ip6ifaceid '%s' is not a usable interface identifier (expected ::x with an empty network part, or %s) — ignoring",
			name, v, join('/', IFACE_ID_MODES)));

		return null;
	}

	return v;
};

// `origin` marks a section a module wrote (deps.uc sim_upsert) and is read
// by nothing else: it only has to not be warned about
const SIM_KNOWN_OPTS = [ 'modem', 'iccid', 'imsi', 'pincode', 'apn', 'auth',
	'username', 'password', 'plmn_list', 'pdp_type', 'origin', 'name' ];

// flag section options the parser does not consume; suggest the known option
// the unknown one is a prefix of (or vice versa) — catches pin/pincode-style
// typos. Returns the messages (also pushed onto `warnings` for the log).
function unknown_opts(s, known, warnings, label)
{
	let kmap = {};
	let out = [];

	for (let k in known)
		kmap[k] = true;

	for (let k in keys(s)) {
		if (substr(k, 0, 1) == '.' || kmap[k])
			continue;

		let hint = null;

		for (let cand in known)
			if (index(cand, k) == 0 || index(k, cand) == 0) { hint = cand; break; }

		let msg = sprintf("%s: unknown option '%s'%s (ignored)", label, k,
			hint ? sprintf(" — did you mean '%s'?", hint) : '');

		push(warnings, msg);
		push(out, msg);
	}

	return out;
}

// build a modem config from a raw `config wwand_modem` section.
function modem_from_section(s, warnings)
{
	return modem_defaults({
		// Pin the control protocol, overriding what the driver says. This is the
		// documented remedy for a control node wwand cannot classify — the
		// daemon's own error message tells the user to set it — and it was
		// missing from BOTH lists here, so it warned "unknown option" and did
		// nothing. `auto`/unset means detect (discovery.resolve_control).
		protocol: (s.protocol != null && s.protocol != '') ? lc(s.protocol) : null,
		device: s.device,
		netdev: s.netdev,
		// `path` is the stable USB topology anchor (named like wireless
		// `wifi-device option path`); `usb_path` is the deprecated old name.
		usb_path: s.path ?? s.usb_path,
		// stable identity anchors: `serial` (USB iSerial, matched pre-open) and
		// `imei` (matched post-open) follow the modem across re-enumeration and
		// port changes — see discovery.resolve_modem_device / daemon identity check.
		serial: s.serial,
		imei: s.imei,
		// the one numeric the native reader also takes bare
		repower_time: num_opt(s.repower_time, null, 'repower_time', warnings),
		// optional named GPIO wired to the modem RESET line; when set, recovery
		// pulses it instead of power-cycling (see board.uc / daemon repower).
		reset_gpio: s.reset_gpio,
		// seconds a soft reset may take before the reset line is pulsed
		// (hwops.modem_reset); unset = 30
		reset_fallback: (s.reset_fallback != null && s.reset_fallback != '') ? +s.reset_fallback : null,
		// Quectel SIM hot-plug detection: 'high' | 'low' | 'off' (atcmd.uc
		// sim_detect_commands); anything else is dropped, never guessed
		sim_detect: (index([ 'high', 'low', 'off' ], lc(sprintf('%s', s.sim_detect ?? ''))) >= 0)
			? lc(s.sim_detect) : null,
		// which 5G NR flavours the modem may use: 'nsa' | 'sa' | 'both'
		// (atcmd.uc nr5g_mode_commands); anything else is dropped
		// Cell Broadcast: '1' on, '0' off, unset = the modem's own setting is
		// left alone (sms_rx.uc wanted); cb_channels "4370-4399" or ids
		cell_broadcast: (s.cell_broadcast == null || s.cell_broadcast == '') ? null
			: ((s.cell_broadcast == '0' || s.cell_broadcast == 'false' || s.cell_broadcast == 'off') ? '0' : '1'),
		cb_channels: s.cb_channels,
		nr5g_mode: (index([ 'nsa', 'sa', 'both' ], lc(sprintf('%s', s.nr5g_mode ?? ''))) >= 0)
			? lc(s.nr5g_mode) : null,
		pincode: s.pincode,
		modes: s.modes,
		// acquisition order, most preferred first (validated below)
		rat_order: (s.rat_order != null && s.rat_order != '') ? lc(s.rat_order) : null,
		mcc: s.mcc,
		mnc: s.mnc,
		mux: s.mux ?? 'auto',
		dl_datagram_max_size: num_opt(s.dl_datagram_max_size, 0, 'dl_datagram_max_size', warnings),
		// WDA data endpoint override; null (unset) keeps the derivation from the
		// data netdev (deps resolve_ep_id/resolve_ep_type). Coerced to a number
		// (uci gives strings).
		ep_type: (s.ep_type != null && s.ep_type != '') ? +s.ep_type : null,
		ep_id:   (s.ep_id   != null && s.ep_id   != '') ? +s.ep_id   : null,
		qrtr_node: (s.qrtr_node != null && s.qrtr_node != '') ? +s.qrtr_node : null,
		tty: s.tty,
		// explicit DM/DIAG node, the override for the generated 'qcdm' role
		// table. wwand NEVER opens it — it is published as status.diag_port for
		// the wwand-qlog add-on. No table is ever complete, hence this.
		diag_port: s.diag_port,
		// release the secondary AT port ('at2') for external tools: wwand then
		// never opens it and runs telemetry over the control channel instead
		at2_external: bool_opt(s.at2_external, false),
		// `option location` (the former QMI LOC switch) is an alias: GNSS has
		// one switch, and wwand-gps picks the source — the modem's NMEA port,
		// else QMI LOC (natively or over the MBIM passthrough)
		gnss: bool_opt(s.gnss, false) || bool_opt(s.location, false),
		// which NMEA sentences the receiver puts on its port (modem_common
		// GNSS_NMEA); unset leaves the modem's own setting alone
		gnss_nmea: (s.gnss_nmea != null && s.gnss_nmea != '') ? lc(s.gnss_nmea) : null,
		// step the system clock from the receiver's own time — through
		// deps.set_clock, which only ever touches a clock that is plainly
		// unset (pre-2021) and so cannot fight sysntpd. OFF by default: this
		// box already has NTP, and two things setting the clock is one more
		// than any box needs. For the RTC-less installs where the modem is the
		// only time source there is.
		gnss_set_time: bool_opt(s.gnss_set_time, false),
		// the network's time (NITZ) steps the system clock when it is more
		// than a couple of minutes off — ON by default. An RTC-less box boots
		// with the image's build date, which the gnss rule above ("plainly
		// unset, pre-2021") reads as a sane clock, so without this a router
		// with no NTP reachable keeps that date for good (seen on a Raspberry
		// Pi 4 booting into 2026-06-29, 2026-10-01). '0' leaves the clock alone.
		nitz_time: bool_opt(s.nitz_time, true),
		// '' / unset = automatic (a tty when there is one, else the MBIM pipe);
		// 'fibocom' | 'compal' | '1' forces the pipe and picks the vendor CID
		at_over_mbim: s.at_over_mbim,
		// '0' disables the automatic AT-over-MBIM fallback entirely
		at_mbim: s.at_mbim,
		// SIM toolkit routing, see cat.uc. null = do not touch the modem.
		cat_mode: (s.cat_mode != null && s.cat_mode != '') ? lc(s.cat_mode) : null,
		// radio low-power while nothing is up (battery/solar). Default off: a
		// modem in low power has no radio, so an incoming-reachable install
		// must not get this by accident.
		lowpower: bool_opt(s.lowpower, false),
		// Initial-attach bearer. The attach happens BEFORE wwand activates a
		// data session, and on some networks it needs its own APN and
		// credentials — an IMS or admin bearer — while the data connection uses
		// another. Unset means "the same as the interface", which is what every
		// deployment did before these existed.
		init_apn:  (s.init_apn  != null && s.init_apn  != '') ? s.init_apn  : null,
		init_auth: (s.init_auth != null && s.init_auth != '') ? lc(s.init_auth) : null,
		init_user: (s.init_user != null && s.init_user != '') ? s.init_user : null,
		init_pass: (s.init_pass != null && s.init_pass != '') ? s.init_pass : null,
		// 0/unset = automatic (the datapath's best); otherwise a CAP on the
		// version ladder. Only 1|4|5 exist as far as wwand is concerned —
		// anything else is reported as a config note (see modem_from_section's
		// caller), because the ladder filters `v <= want` and would otherwise
		// turn a stray 3 into v1 and a stray 99 into "automatic" without a word.
		qmap_version: num_opt(s.qmap_version, 0, 'qmap_version', warnings),
		fcc_auth: s.fcc_auth,
		ipa_mode: ipa_mode_opt(s.ipa_mode, warnings),
		at_init: (type(s.at_init) == 'array') ? s.at_init :
		         (s.at_init != null ? [ s.at_init ] : []),
		location: bool_opt(s.location, false),
		delay: num_opt(s.delay, 0, 'delay', warnings),
		failreboot: num_opt(s.failreboot, 100, 'failreboot', warnings),
		recovery_steps: steps_opt(s.recovery_steps, warnings),
		proto_error_limit: num_opt(s.proto_error_limit, 25, 'proto_error_limit', warnings),
		unarmed_reset_after: num_opt(s.unarmed_reset_after, 300, 'unarmed_reset_after', warnings),
		card_hold: num_opt(s.card_hold, 2100, 'card_hold', warnings),
		zero_rx_timeout: num_opt(s.zero_rx_timeout, 21600, 'zero_rx_timeout', warnings),
		tx_stall_timeout: num_opt(s.tx_stall_timeout, 120, 'tx_stall_timeout', warnings),
		bearer_poll_count: num_opt(s.bearer_poll_count, 3, 'bearer_poll_count', warnings),
		lock_4g: (type(s.lock_4g) == 'array') ? s.lock_4g :
		         (s.lock_4g != null ? [ s.lock_4g ] : []),
		lock_5g: s.lock_5g,
		lock_persist: bool_opt(s.lock_persist, false),
		anchor_steering: steer_mode_opt(s.anchor_steering, warnings),
		steer_rsrp_min: num_opt(s.steer_rsrp_min, -105, 'steer_rsrp_min', warnings),
		steer_scan_interval: num_opt(s.steer_scan_interval, 21600, 'steer_scan_interval', warnings),
		steer_networks: steer_networks_opt(s.steer_networks, warnings),
		// Band allow-lists of 3GPP numbers, never a mask string: the codec
		// owns the encoding. Applied only where the band command is not NV
		// (Fibocom +GTACT, modem_ncm apply_config_bands) — a QMI/MBIM modem
		// keeps its bands in its own NV and the daemon warns about a list
		// here that nothing applies. Unset means "leave this RAT alone", so
		// a partial edit never drops the other RATs' bands.
		band_lte: (type(s.band_lte) == 'array') ? s.band_lte :
		          (s.band_lte != null ? [ s.band_lte ] : []),
		band_nr: (type(s.band_nr) == 'array') ? s.band_nr :
		         (s.band_nr != null ? [ s.band_nr ] : []),
		band_umts: (type(s.band_umts) == 'array') ? s.band_umts :
		           (s.band_umts != null ? [ s.band_umts ] : []),
		sim_slot: num_opt(s.sim_slot, 0, 'sim_slot', warnings),
		stats_interval: num_opt(s.stats_interval, 60, 'stats_interval', warnings),
		auto_correct_config: bool_opt(s.auto_correct_config, false),
		// optional named user-PLMN list to restore before radio-on (wwand_plmnlist)
		plmn_list: (s.plmn_list != null && s.plmn_list != '') ? s.plmn_list : null,
		plmn_restore: null,   // resolved from plmn_list at the end of parse()
	});
}

// parse one `list plmn '<mccmnc> <rat>,<rat>...'` entry into the write shape.
// RAT tokens: gsm/2g, utran/3g/umts, eutran/4g/lte, ngran/5g/nr. null if the
// PLMN id is malformed.
function parse_plmn_entry(str)
{
	let f = split(trim(sprintf('%s', str ?? '')), /[ \t,]+/);
	let id = f[0] ?? '';

	if (!match(id, /^[0-9]{5,6}$/))
		return null;

	let e = { mcc: substr(id, 0, 3), mnc: substr(id, 3),
	          gsm: false, utran: false, eutran: false, ngran: false };

	for (let i = 1; i < length(f); i++) {
		let r = lc(f[i]);

		if (r == 'gsm' || r == '2g')                       e.gsm = true;
		else if (r == 'utran' || r == '3g' || r == 'umts') e.utran = true;
		else if (r == 'eutran' || r == '4g' || r == 'lte') e.eutran = true;
		else if (r == 'ngran' || r == '5g' || r == 'nr' || r == 'nr5g') e.ngran = true;
	}

	return e;
}

// a `config wwand_plmnlist <name>` section -> { type, entries } in priority
// order. `option type` selects which modem list this targets: 'nas' (QMI NAS
// preferred networks), 'user' (SIM EF 6F60 user list, via AT+CPOL) or 'fplmn'
// (SIM EF 6F7B forbidden list, via UIM/AT+CRSM); default 'nas' since that is the
// one wwand can reliably re-apply. fplmn entries carry no access technology.
function plmnlist_from_section(s)
{
	let raw = (type(s.plmn) == 'array') ? s.plmn : (s.plmn != null ? [ s.plmn ] : []);
	let entries = [];

	for (let str in raw) {
		let e = parse_plmn_entry(str);

		if (e)
			push(entries, e);
	}

	return { type: (s.type == 'user') ? 'user' : (s.type == 'fplmn') ? 'fplmn' : 'nas', entries: entries };
}

// build a per-SIM override from a `config wwand_sim` section. Matched at runtime
// to the active card by (modem, iccid); overrides the modem's pincode and,
// optionally, the carrier apn/auth/pdp for that card.
function sim_from_section(s, warnings, label)
{
	// THE IP FAMILY IS A PROPERTY OF THE SUBSCRIPTION, not only of the
	// connection. Keeping it on the interface alone fails the first box with
	// two cards in it: one subscription that answers on IPv4 only and one that
	// wants dual stack, through the SAME interface. The interface cannot carry
	// both, and the only interface-level answer — a global `pdp_type 'ipv4'` —
	// costs the other card its IPv6 (evidence: ddimension/wwand#35).
	//
	// Same validation as the interface, and for the same reason: the stock
	// qmi/mbim protos write IPV4V6 / IPV4, the lookup is case-sensitive, and an
	// unrecognised value silently became dual stack — which for IPV4 turns an
	// IPv4-only subscription into one the network may reject.
	let pdp_raw = s.pdp_type;
	let pdp_in = (pdp_raw != null && pdp_raw != '') ? lc(sprintf('%s', pdp_raw)) : null;

	if (pdp_in != null && !PDP_TYPES[pdp_in]) {
		if (warnings)
			push(warnings, sprintf("%s: invalid pdp_type '%s', ignoring", label ?? 'wwand_sim', pdp_raw));

		pdp_in = null;
	}

	return {
		// the uci section, for the one writer that puts a value back onto it
		// (a changed SIM PIN, deps.store_pincode)
		section: s['.name'],
		modem: s.modem,
		iccid: s.iccid,
		imsi: s.imsi,
		pincode: s.pincode,
		apn: s.apn,
		auth: s.auth,
		username: s.username,
		password: s.password,
		// null when unset: conn_cfg treats null as "not overridden" and falls
		// through to the interface, which is what an absent option must do
		pdp_type: pdp_in,
		// optional per-SIM user-PLMN list (wwand_plmnlist), wins over the modem's
		plmn_list: (s.plmn_list != null && s.plmn_list != '') ? s.plmn_list : null,
		// a label for the card ("work", "travel"), shown wherever the card is:
		// on a box with several cards the ICCID alone does not say which one
		// is which (ddimension/wwand#44). Display only — nothing matches on it.
		name: (s.name != null && s.name != '') ? sprintf('%s', s.name) : null,
		plmn_restore: null,   // resolved at the end of parse()
	};
}

// parse the network-native wwand sections (WireGuard-style typed sections in
// /etc/config/network: wwand_globals / wwand_modem / wwand_sim). The interface
// referencing a wwand_modem via `option modem` is handled in compat_translate.
function parse_network_sections(raw, result, ext_options)
{
	ext_options = ext_options ?? [];

	for (let name, s in (raw.network ?? {})) {
		switch (s['.type']) {
		case 'wwand_globals':
			apply_globals(s, result);
			break;

		case 'wwand_modem':
			result.modems[name] = modem_from_section(s, result.warnings);
			// dead-option detection travels with the modem config so the
			// per-modem status warnings can surface it in LuCI too
			result.modems[name].config_notes = unknown_opts(s, [ ...MODEM_KNOWN_OPTS, ...ext_options ],
				result.warnings, sprintf('wwand_modem %s', name));

			// The options an installed plugin reads (plugins.uc), passed to it
			// raw: the plugin owns their meaning. Kept apart from the modem's
			// own config because the daemon leaves `ext` out of the modem's
			// reload signature — a plugin's options never restart the modem.
			result.modems[name].ext = {};

			for (let o in ext_options)
				if (s[o] != null)
					result.modems[name].ext[o] = s[o];

			// an auth method the profile write cannot express would silently
			// become "both", which is not what was asked for
			if (s.init_auth != null && s.init_auth != '' &&
			    !(lc(s.init_auth) in [ 'none', 'pap', 'chap', 'both' ])) {
				let m = sprintf("wwand_modem %s: init_auth '%s' is not one of none, pap, chap, both — ignored, the attach profile keeps its own auth",
					name, s.init_auth);

				push(result.warnings, m);
				push(result.modems[name].config_notes, m);
				result.modems[name].init_auth = null;
			}

			// credentials without an APN are almost certainly a mistake: the
			// attach profile would then carry a user for whatever APN it
			// already had
			if (result.modems[name].init_apn == null &&
			    (result.modems[name].init_user != null || result.modems[name].init_pass != null)) {
				let m = sprintf('wwand_modem %s: init_user/init_pass without init_apn — the attach profile keeps its own APN, so the credentials would apply to that one',
					name);

				push(result.warnings, m);
				push(result.modems[name].config_notes, m);
			}

			// a toolkit mode the CAT service does not define would be sent as
			// a literal byte and mean something else entirely
			if (s.cat_mode != null && s.cat_mode != '' &&
			    catmod.MODES[lc(s.cat_mode)] == null) {
				let m = sprintf("wwand_modem %s: cat_mode '%s' is not one of %s — ignored, the modem keeps its own toolkit configuration",
					name, s.cat_mode, join(', ', sort(keys(catmod.MODES))));

				push(result.warnings, m);
				push(result.modems[name].config_notes, m);
				result.modems[name].cat_mode = null;
			}

			if (s.rat_order != null && s.rat_order != '' && !nasmod.rat_order_ids(s.rat_order)) {
				let m = sprintf("wwand_modem %s: rat_order '%s' names an unknown or repeated technology (one of %s) — ignored, the modem keeps its own acquisition order",
					name, s.rat_order, join(', ', sort(keys(nasmod.RAT_ORDER_IDS))));

				push(result.warnings, m);
				push(result.modems[name].config_notes, m);
				result.modems[name].rat_order = null;
			}

			if (s.gnss_nmea != null && s.gnss_nmea != '' &&
			    index([ 'fix', 'full' ], lc(s.gnss_nmea)) < 0) {
				let m = sprintf("wwand_modem %s: gnss_nmea '%s' is not one of fix, full — ignored, the receiver keeps its own NMEA output",
					name, s.gnss_nmea);

				push(result.warnings, m);
				push(result.modems[name].config_notes, m);
				result.modems[name].gnss_nmea = null;
			}

			// a protocol wwand has no backend for is a typo, and a silent one:
			// it would override a perfectly good detection with a name nothing
			// answers to, and then look exactly like broken hardware. 'ppp' is
			// one of them: wwand has no PPP/serial dial-up backend, and none is
			// planned — discovery names a serial-only device that way, but as a
			// setting it would only pin the modem to nothing.
			if (s.protocol != null && s.protocol != '' &&
			    !(lc(s.protocol) in [ 'auto', 'qmi', 'mbim', 'ncm' ])) {
				let m = sprintf("wwand_modem %s: protocol '%s' is not one of qmi, mbim, ncm (or auto/unset for detection) — ignored, the driver decides",
					name, s.protocol);

				push(result.warnings, m);
				push(result.modems[name].config_notes, m);
				result.modems[name].protocol = null;
			}

			// a value the QMAP ladder cannot act on is silently reinterpreted
			// (see qmap_version above), so say so through the same channel as a
			// dead option — it reaches the per-modem warnings and LuCI
			if (s.qmap_version != null && !(+(s.qmap_version) in [ 0, 1, 4, 5 ])) {
				let m = sprintf("wwand_modem %s: qmap_version '%s' is not one of 1, 4, 5 (or 0/unset for automatic) — the closest lower version is used instead",
					name, s.qmap_version);

				push(result.warnings, m);
				push(result.modems[name].config_notes, m);
			}
			break;

		case 'wwand_sim':
			if ((s.iccid == null || s.iccid == '') && (s.imsi == null || s.imsi == '')) {
				push(result.warnings, sprintf("wwand_sim %s: no iccid/imsi, ignoring", name));
				break;
			}

			result.sims[name] = sim_from_section(s, result.warnings,
				sprintf('wwand_sim %s', name));
			unknown_opts(s, SIM_KNOWN_OPTS, result.warnings, sprintf('wwand_sim %s', name));
			break;

		case 'wwand_plmnlist':
			result.plmnlists[name] = plmnlist_from_section(s);
			break;
		}
	}
}

// map a netifd device name to { netdev (parent), mux_id, muxed }.
// An explicit mN suffix always means "muxed" — including m0, which requests
// muxing with an auto-assigned channel (QMAP channel 0 is invalid) while the
// link keeps the configured name.
export function parse_netdev(device)
{
	if (device == null)
		return null;

	let m = match(device, /^(wwan[0-9]+)m([0-9]+)$/);

	if (m)
		return { netdev: m[1], mux_id: +m[2], muxed: true };

	return { netdev: device, mux_id: 0, muxed: false };
};

// merge the modem-level options a legacy-style qmi interface section
// carries into the synthesized modem (first interface wins; conflicts warn).
// The keys merge_iface_modem_opts() consumes are exactly the ones that mean
// something on a LEGACY interface (no `option modem`, synthesized modem) and
// NOTHING on a native one, where radio and SIM settings live on the wwand_modem
// section. Left on a migrated interface they are dead config — and they were
// dead in SILENCE, which is the worst way to be wrong about a setting: a
// reporter chasing SIM-slot switches he had not asked for could not tell whether
// an interface-level `sim_slot` he had left behind was still being applied
// somewhere (ddimension/wwand#34). The answer was no, and nothing said so.
//
// Not a blanket unknown-option check: an `interface` section legitimately
// carries whatever netifd and every other package put there, so only wwand's
// own modem keys are named here.
//
// EXPORTED so the test can hold it against the merge function's own source and
// fail when the two drift — the list was hand-derived once and was already short
// by seven keys when a review checked it, which is precisely how a warning like
// this decays into a half-truth.
export const IFACE_MODEM_ONLY_OPTS = [ 'pincode', 'modes', 'mcc', 'mnc',
	'at_init', 'lock_4g', 'lock_5g', 'lock_persist', 'sim_slot', 'location',
	'delay', 'failreboot', 'serial', 'imei', 'repower_time',
	'proto_error_limit', 'zero_rx_timeout', 'bearer_poll_count',
	'stats_interval' ];

function warn_inert_modem_opts(s, name, mkey, warnings)
{
	for (let k in IFACE_MODEM_ONLY_OPTS)
		if (s[k] != null)
			push(warnings, sprintf("interface %s: `option %s` does nothing here — it is a modem setting, so put it on `config wwand_modem %s` (ignored)",
				name, k, mkey));
}

function merge_iface_modem_opts(modem, s, name, mkey, warnings)
{
	let scalars = { pincode: s.pincode, modes: s.modes, mcc: s.mcc, mnc: s.mnc, tty: null };

	for (let key, val in scalars) {
		if (val == null)
			continue;

		if (modem[key] == null)
			modem[key] = val;
		else if (modem[key] != val)
			push(warnings, sprintf("interface %s: conflicting %s ignored (modem %s)", name, key, mkey));
	}

	if (type(s.at_init) == 'array' && !length(modem.at_init))
		modem.at_init = s.at_init;

	// cell lock is a modem-level property; old-style configs carry it on the
	// interface sections (LuCI's "Lock this cell" writes it there)
	let l4 = (type(s.lock_4g) == 'array') ? s.lock_4g :
	         (s.lock_4g != null ? [ s.lock_4g ] : []);

	if (length(l4)) {
		if (!length(modem.lock_4g))
			modem.lock_4g = l4;
		else if (join(',', modem.lock_4g) != join(',', l4))
			push(warnings, sprintf("interface %s: conflicting lock_4g ignored (modem %s)", name, mkey));
	}

	if (s.lock_5g != null) {
		if (modem.lock_5g == null)
			modem.lock_5g = s.lock_5g;
		else if (modem.lock_5g != s.lock_5g)
			push(warnings, sprintf("interface %s: conflicting lock_5g ignored (modem %s)", name, mkey));
	}

	if (s.lock_persist != null)
		modem.lock_persist = bool_opt(s.lock_persist, false);

	// SAME PRECEDENCE AS THE CELL LOCKS ABOVE, and now the same visibility. The
	// modem section owns the slot; an interface-level `sim_slot` is the legacy
	// inline spelling and only fills in when the modem has none (LuCI writes the
	// modem section and unsets the inline key, settings.js simSlotUci). A
	// disagreement used to be dropped in silence, which is exactly the shape a
	// user cannot debug: a reporter chasing unexplained slot switches asked
	// which of the two places was authoritative and could not tell from the log
	// (ddimension/wwand#34).
	if (s.sim_slot != null) {
		// through num_opt like every other numeric on this path: a typo'd slot
		// was NaN, and `!NaN` is false, so it neither took effect nor warned —
		// it simply vanished.
		let want = num_opt(s.sim_slot, 0, sprintf('interface %s: sim_slot', name), warnings);

		if (!modem.sim_slot)
			modem.sim_slot = want;
		else if (modem.sim_slot != want)
			push(warnings, sprintf("interface %s: conflicting sim_slot %d ignored (modem %s asks for %d)",
				name, want, mkey, modem.sim_slot));
	}

	if (s.location != null)
		// THROUGH num_opt, LIKE THE NATIVE PATH. A bare `+` turns a typo into
		// NaN, and NaN fails every comparison — `interval <= 0` is false for it
		// — so it slips past the guards the consumers do have. That is the whole
		// reason num_opt exists (:54), and this legacy path was the one place
		// that bypassed it: `option failreboot '100s'` silently turned the
		// reboot rung off (recovery.uc reads it as a number), and a typo'd
		// zero_rx_timeout silently turned the watchdog off. Warning-free, on
		// this path only. The defaults match
		// the native reader at :558-571 so the two cannot drift apart.
	{
		modem.location = num_opt(s.location, 0, 'location', warnings) > 1;   // old gate: location > 1

		// the same alias as the native reader: location means gnss
		if (modem.location)
			modem.gnss = true;
	}

	if (s.delay != null)
		modem.delay = num_opt(s.delay, 0, 'delay', warnings);

	if (s.failreboot != null)
		modem.failreboot = num_opt(s.failreboot, 100, 'failreboot', warnings);

	if (s.proto_error_limit != null)
		modem.proto_error_limit = num_opt(s.proto_error_limit, 25, 'proto_error_limit', warnings);

	if (s.serial != null)
		modem.serial = s.serial;

	if (s.imei != null)
		modem.imei = s.imei;

	if (s.repower_time != null)
		modem.repower_time = num_opt(s.repower_time, null, 'repower_time', warnings);

	if (s.zero_rx_timeout != null)
		modem.zero_rx_timeout = num_opt(s.zero_rx_timeout, 21600, 'zero_rx_timeout', warnings);

	if (s.bearer_poll_count != null)
		modem.bearer_poll_count = num_opt(s.bearer_poll_count, 3, 'bearer_poll_count', warnings);

	if (s.stats_interval != null)
		modem.stats_interval = num_opt(s.stats_interval, 60, 'stats_interval', warnings);
}

function compat_translate(raw, result)
{
	for (let name, s in (raw.network ?? {})) {
		// `wwand` is the ONLY proto wwand manages. A stock `proto qmi` interface
		// belongs to uqmi and is never adopted, so exactly one stack owns a given
		// interface and its control device — netifd sources every handler in
		// /lib/netifd/proto, and two of them claiming `qmi` would be settled by
		// load order, which no package can control. Moving an interface over is an
		// explicit act that rewrites it to `proto wwand`: the LuCI modem list,
		// /usr/libexec/wwand/migrate, or the example uci-defaults script.
		// Device blocklist: a non-wwand interface OWNS the device it names, and
		// wwand must not touch it — two dialers on one control node is the one
		// failure the coexistence model has to prevent, and packaging cannot
		// express it. Collected here, logged once at start, enforced when a
		// modem binds and when autosetup considers claiming a device.
		//
		// A DISABLED interface is skipped: netifd never brings it up, so it owns
		// nothing — a stale section must not block a device forever. `@name`
		// references an interface, not a device, so it is skipped too.
		if (s['.type'] == 'interface' && s.proto != 'wwand' &&
		    !bool_opt(s.disabled, false)) {
			for (let opt in [ 'device', 'ifname', 'ctldevice' ]) {
				let dev = s[opt];

				if (dev == null || dev == '' || substr(dev, 0, 1) == '@')
					continue;

				// first claimant wins the attribution; the device is blocked
				// either way
				result.blocked[dev] ??= { interface: name, proto: s.proto ?? '?' };

				// `device` is not always a device NAME. modemmanager's proto
				// takes a sysfs path there ("validate sysfs path given in
				// config" — modemmanager.sh), which would never match a
				// /dev node or a netdev name, so it also has to be recorded
				// as a path-shaped claim. Keyed on the /sys/ prefix: a
				// modemmanager `device` may instead be an mmcli index or a
				// D-Bus path, and neither names hardware we could resolve.
				// (comgt's 3g and directip use `device:device`, a real device
				// node, and are covered by the name above.)
				if (substr(dev, 0, 5) == '/sys/')
					result.blocked_paths[dev] ??= { interface: name,
						proto: s.proto ?? '?', opt: opt };
			}

			// PATH-shaped claims. The stock handlers bind hardware two ways and
			// only one of them is a device name: uqmi and umbim take `devpath`
			// (an absolute sysfs path used as a glob base) and wwan.sh takes
			// `bus` (a USB bus id) — wwan.sh declares no `device` option at all.
			// Those are exactly the configurations a careful user writes, so
			// they must not be the ones that slip through. Kept raw here;
			// config.uc stays filesystem-free, the daemon resolves them.
			for (let opt in [ 'devpath', 'bus' ]) {
				let raw = s[opt];

				if (raw == null || raw == '')
					continue;

				result.blocked_paths[raw] ??= { interface: name, proto: s.proto ?? '?', opt: opt };
			}
		}

		if (s['.type'] != 'interface' || s.proto != 'wwand')
			continue;

		// a disabled interface is not brought up by netifd; don't synthesize a
		// context (nor link one) for it, so the daemon doesn't manage/kick it
		if (bool_opt(s.disabled, false))
			continue;

		// network-native model: references a wwand_modem via `option modem`; the
		// connection (apn/pdp/auth/mux/…) is carried inline on the interface (the
		// old `context` folded in). Radio/SIM options live on the wwand_modem.
		if (s.modem != null) {
			if (!result.modems[s.modem]) {
				push(result.warnings, sprintf("interface %s references unknown modem '%s'", name, s.modem));
				continue;
			}

			warn_inert_modem_opts(s, name, s.modem, result.warnings);

			let nd = parse_netdev(s.device);
			let mux = resolve_mux(s, nd, name, result.warnings);
			let mux_id = mux.mux_id, muxed = mux.muxed;
			// accept both pdp_type (preferred) and the legacy proto-js pdptype,
			// and accept them in ANY case. The stock qmi/mbim protos and the
			// tools people migrate from write IPV4V6 / IPV4, and the lookup
			// below is case-sensitive: an uppercase value matched nothing and
			// fell back to the ipv4v6 default. For IPV4V6 that is invisible,
			// because the fallback happens to be the same value — but IPV4
			// silently became DUAL-STACK, turning an IPv4-only interface into
			// something the subscription may reject. Field-found on a migrated
			// config (2026-09-01, sponsor box: pdp_type='IPV4V6').
			let pdp_raw = s.pdp_type ?? s.pdptype;
			let pdp_in = (pdp_raw != null) ? lc(sprintf('%s', pdp_raw)) : null;

			if (pdp_in != null && !PDP_TYPES[pdp_in])
				push(result.warnings, sprintf("interface %s: invalid pdp_type '%s', using ipv4v6", name, pdp_raw));

			result.contexts[name] = context_defaults({
				...conn_fields(s, result.warnings),
				modem: s.modem,
				interface: name,
				mux_id: mux_id,
				muxed: muxed,
				mux_auto: mux.mux_auto ?? false,
				mux_link: derive_mux_link(nd, s.device, mux_id, muxed,
					result.modems[s.modem]?.netdev),
				// THE NAME IS THE OPERATOR'S. An explicit `option device`
				// is the L3 name, muxed or not; `wwandN` is only what wwand
				// SUGGESTS when nobody said otherwise — a new device, or
				// autosetup. A path (/dev/...) is the one exception: that is a
				// control device and was never a name for the L3 interface.
				//
				// It is NOT discarded on every muxed context, although a mux
				// child must never shadow its parent. parse_netdev() answers
				// `{ muxed: false }` for ANY name that is not <netdev>m<N>, so a
				// blanket discard would drop `option device lte0` exactly like the
				// parent's own name, though it can shadow nothing at all.
				//
				// One case is kept, and only one: the name IS this modem's own
				// parent netdev. There the string has two readings — "call the
				// child wwan0" and "this modem is the one on wwan0" — and the
				// second is what people write, carried over from uqmi-style
				// configs where `option device` named exactly that. Guessing the
				// first would rename the child onto the parent's name and
				// displace the parent, which is survivable (netlink.setup moves
				// it aside) but is nobody's intent. It is disambiguated with
				// what the config already says — the modem's own netdev — and
				// warned about rather than dropped in silence, which is how it
				// went unnoticed before.
				l3_name: l3_pin(s.device, muxed, result.modems[s.modem], name,
					result.warnings),
				pdp_type: PDP_TYPES[pdp_in] ? pdp_in : 'ipv4v6',
				// IPv6 interface identifier. `ifaceid` is accepted as the
				// alias because that is the spelling odhcp6c's proto has
				// carried for years (dhcpv6.sh reads ip6ifaceid, then falls
				// back to ifaceid), and an operator moving an interface over
				// should not have to notice. Default EMPTY = change nothing:
				// netifd's own ip6ifaceid defaults to ::1, which would silently
				// renumber every existing installation on upgrade.
				ip6ifaceid: iface_id(name, s, result),
				profile: (s.profile != null) ? +s.profile : null,
				use_pushed_mtu: bool_opt(s.use_pushed_mtu, true),
				auto: bool_opt(s.auto, true),
				// the card this connection needs (daemon.uc sim_binding):
				// normalised, so the spellings a modem reads back compare
				iccid: iccid_opt(s.iccid, name, result.warnings),
				// autosetup marker: this interface was created by the
				// zero-config autosetup and still awaits its one-shot
				// ICCID->APN fill-in (cleared by the daemon afterwards)
				autosetup: bool_opt(s.autosetup, false),
			});

			continue;
		}

		// --- inline/legacy-style interface (no `option modem`) ----

		for (let opt in OLD_DEPRECATED)
			if (s[opt] != null && s[opt] != '' && s[opt] != '0')
				push(result.warnings, sprintf("interface %s: option '%s' is no longer supported, ignoring", name, opt));

		let dev = s.device;

		if (dev != null && substr(dev, 0, 1) == '@') {
			push(result.warnings, sprintf("interface %s: indirect device reference '%s' is not supported, skipping", name, dev));
			continue;
		}

		let nd = parse_netdev(dev);

		if (!nd && s.ctldevice == null) {
			push(result.warnings, sprintf("interface %s: no device/ctldevice option, skipping", name));
			continue;
		}

		// one synthesized modem per parent netdev (or control device)
		let mkey = nd ? sprintf('compat_%s', nd.netdev) : sprintf('compat_%s', s.ctldevice);
		let modem = result.modems[mkey];

		if (!modem) {
			modem = result.modems[mkey] = modem_defaults({
				device: s.ctldevice,
				netdev: nd?.netdev,
			});
		}

		merge_iface_modem_opts(modem, s, name, mkey, result.warnings);

		// context-level options
		let v4 = bool_opt(s.ipv4, true);
		let v6 = bool_opt(s.ipv6, true);
		let pdp = (v4 && v6) ? 'ipv4v6' : (v6 ? 'ipv6' : 'ipv4');

		if (!v4 && !v6) {
			push(result.warnings, sprintf("interface %s: both ipv4 and ipv6 disabled, defaulting to ipv4v6", name));
			pdp = 'ipv4v6';
		}

		// 'pdptype' variant seen in deployed configs wins over the flags
		if (PDP_TYPES[s.pdptype])
			pdp = s.pdptype;

		// mux channel: same rule (and same validation) as the native path
		let cmux = resolve_mux(s, nd, name, result.warnings);
		let cmux_id = cmux.mux_id, cmuxed = cmux.muxed;

		result.contexts[name] = context_defaults({
			...conn_fields(s, result.warnings),
			modem: mkey,
			interface: name,
			mux_id: cmux_id,
			muxed: cmuxed,
			mux_auto: cmux.mux_auto ?? false,
			mux_link: derive_mux_link(nd, dev, cmux_id, cmuxed, null),
			// same explicit-device rule as the native parser (see there)
			l3_name: (dev != null && dev != '' && substr(dev, 0, 1) != '/' &&
			          (!cmuxed || (nd?.muxed ?? false))) ? dev : null,
			pdp_type: pdp,
			use_pushed_mtu: bool_opt(s.use_pushed_mtu, false),   // old default: off
			auto: bool_opt(s.auto, true),
		});
	}
}

// stable L3 device names: every context's datapath netdev gets a deterministic
// name. Explicit interface `option device` wins (any non-path name); everything
// else is auto-assigned wwand0..wwand100 in config order — one flat namespace
// independent of the modem. Raw netdevs are RENAMED to this by the daemon; QMAP
// mux children are created/renamed under it (mux_link unified onto the same name).
function assign_l3_names(result)
{
	let used = {};

	for (let name, c in result.contexts)
		if (c.l3_name)
			used[c.l3_name] = true;

	let next = 0;

	for (let name, c in result.contexts) {
		if (c.l3_name == null) {
			while (used[sprintf('wwand%d', next)])
				next++;

			if (next > 100)
				push(result.warnings, sprintf(
					'interface %s: more than 100 auto-named L3 devices (wwand%d)', name, next));

			c.l3_name = sprintf('wwand%d', next);
			used[c.l3_name] = true;
		}

		// the mux child is claimed by netifd under exactly this name
		if (c.muxed)
			c.mux_link = c.l3_name;
	}
}

function validate(result)
{
	// a wwand_sim is matched at runtime by the active card's ICCID; the modem
	// binding is OPTIONAL — an unbound sim applies to every modem, a bound one
	// only to that modem. A binding to a modem that does not exist is a typo →
	// warn + drop.
	for (let name, sim in result.sims) {
		if (sim.modem != null && !result.modems[sim.modem]) {
			push(result.warnings, sprintf("wwand_sim %s: unknown modem '%s', ignoring", name, sim.modem));
			delete result.sims[name];
		}
	}

	// give each modem the sims it could match (unbound, or bound to it); the
	// daemon then picks the one whose ICCID equals the inserted card's.
	for (let mname, m in result.modems)
		for (let sname, sim in result.sims)
			if (sim.modem == null || sim.modem == mname) {
				m.sims = m.sims ?? [];
				push(m.sims, sim);
			}

	// `option mux` names a datapath: the built-ins (auto/raw_ip/rmnet/qmimux/
	// vlan) or a plugin package, which the daemon require()s as
	// wwand.datapath_<name>. The value therefore ends up in a MODULE PATH, so
	// the shape is checked here — and an unusable value falls back to 'auto'
	// rather than reaching require(). Whether a named plugin is actually
	// installed can only be decided at runtime; the daemon reports that as a
	// control_note.
	//
	// Canonicalised first: 'none' is what every config written before 1.6 says
	// for "no mux", and a hyphen is how anyone would type 'raw-ip'. Both are
	// the same datapath as 'raw_ip', and neither may reach the regex as
	// written — a hyphen would be rejected outright and silently become 'auto',
	// i.e. muxing turned back ON in a config that asked for it off.
	for (let mname, m in result.modems) {
		m.mux = netlink.canon_mux(m.mux);

		if (m.mux != null && !match(m.mux, /^[a-z][a-z0-9_]*$/)) {
			push(result.warnings, sprintf("modem %s: invalid mux %J, using 'auto'", mname, m.mux));
			m.mux = 'auto';
		}
	}

	// Drop modems that name no hardware AT ALL -- before the contexts are
	// validated against them, not after. Validating first left an interface
	// bound to a modem this same function then deleted: permanently unbindable,
	// and reported as a modem-less warning nobody connects to the interface.
	//
	// `serial` and `imei` count as identity. They are documented standalone
	// bindings (serial matched in sysfs before the modem is opened, imei
	// verified after) and demanding a device node here dropped exactly those
	// configs -- the stable bindings, the ones chosen precisely because the
	// device node is what moves.
	for (let name, modem in result.modems) {
		if (modem.device == null && modem.netdev == null && modem.usb_path == null &&
		    modem.serial == null && modem.imei == null) {
			push(result.warnings, sprintf("modem %s: no device/netdev/path/serial/imei, ignoring", name));
			delete result.modems[name];
		}
	}

	for (let name, ctx in result.contexts) {
		if (ctx.modem == null) {
			push(result.warnings, sprintf("interface %s: no modem reference, ignoring", name));
			delete result.contexts[name];
			continue;
		}

		if (!result.modems[ctx.modem]) {
			push(result.warnings, sprintf("interface %s: unknown modem '%s', ignoring", name, ctx.modem));
			delete result.contexts[name];
			continue;
		}

		// `option mux 'raw_ip'` (or 'ethernet', or MBIM's 'untagged') on the
		// modem beats a channel on the interface. Clearing mux_id alone is not
		// enough and never was: `muxed` drives the auto-assign pass further
		// down, which would hand the channel straight back, and `mux_link` is
		// the name netifd would then look for. All three go, so the context
		// ends up on the plain parent — which is what the modem was configured
		// for.
		//
		// `untagged` belongs in this list for a reason worth stating: it has no
		// implementation, so setup() builds nothing and silently ignores the
		// mux links it was handed, while a PINNED channel is never demoted by
		// effective_mux_id — so the context would dial session 1 against an
		// untagged parent. Session up, address assigned, not one frame through:
		// the exact failure the auto path was fixed for, reached by another
		// door.
		let mmux = result.modems[ctx.modem].mux;

		if (ctx.mux_id > 0 && (mmux == 'raw_ip' || mmux == 'ethernet' || mmux == 'untagged')) {
			push(result.warnings, sprintf("interface %s: mux_id set but modem '%s' has mux disabled", name, ctx.modem));
			ctx.mux_id = 0;
			ctx.muxed = false;
			ctx.mux_link = null;
		}

		// The NCM backend interpolates these into QUOTED AT strings, which have
		// no escape mechanism: a control character would split the command in
		// two on the wire (atcmd refuses such a command outright, see there) and
		// a bare quote just makes the modem answer ERROR. QMI and MBIM carry the
		// same fields as binary TLVs and do not care — hence a warning rather
		// than a rejection. The value itself is never logged.
		for (let f in [ 'apn', 'username', 'password' ])
			if (type(ctx[f]) == 'string' && match(ctx[f], /["[:cntrl:]]/))
				push(result.warnings, sprintf(
					"interface %s: %s contains a quote or control character - AT-based backends cannot send it",
					name, f));
	}

	// same reasoning for the PIN (AT+CPIN="…"), which is digits by definition
	for (let mname, m in result.modems)
		if (type(m.pincode) == 'string' && length(m.pincode) && match(m.pincode, /[^0-9]/))
			push(result.warnings, sprintf("modem %s: pincode must be digits only", mname));

	for (let sname, sim in result.sims) {
		if (type(sim.pincode) == 'string' && length(sim.pincode) && match(sim.pincode, /[^0-9]/))
			push(result.warnings, sprintf("wwand_sim %s: pincode must be digits only", sname));

		// The same quoted-AT problem as the interface fields above — and this is
		// the side that MATTERS, because a per-SIM override is more specific and
		// therefore wins. Only the pincode was ever checked here, so an APN with
		// a quote in an override reached the AT builders without a word.
		for (let f in [ 'apn', 'username', 'password' ])
			if (type(sim[f]) == 'string' && match(sim[f], /["[:cntrl:]]/))
				push(result.warnings, sprintf(
					"wwand_sim %s: %s contains a quote or control character - AT-based backends cannot send it",
					sname, f));
	}


	// with QMAP active the parent device only carries mux frames — when any
	// context of a modem is muxed, every other context needs a channel too.
	// Contexts named "...m0" request muxing but need a real channel assigned
	// (QMAP channel 0 is invalid on kernel and modem side).
	//
	// `mux_id 'auto'` arrives here the same way, and deliberately so rather
	// than through an allocator of its own: it is parsed as "muxed, channel not
	// yet chosen" (muxed = true, mux_id = 0), so two auto interfaces on one
	// modem get two different channels, a pinned `mux_id 2` beside them keeps
	// its 2, and the duplicate-claim rule above covers all three without a
	// second implementation to drift from this one. No warning is pushed for
	// them: `muxed` is already true, and unlike a bare sibling that gets pulled
	// into muxing, an auto interface asked for this.
	let used = {}, needs_id = {}, has_mux = {};

	for (let name, ctx in result.contexts) {
		if (ctx.muxed)
			has_mux[ctx.modem] = true;

		if (ctx.mux_id > 0) {
			used[ctx.modem] = used[ctx.modem] ?? {};

			let key = sprintf('%d', ctx.mux_id);

			// two contexts of one modem cannot share a QMAP channel: the second
			// rmnet link fails to be created (the kernel refuses the duplicate
			// mux id on the same parent) and, worse, whichever one comes up owns
			// the other's downlink frames. The FIRST claimant keeps the id (uci
			// order, so this is stable); the later one is auto-assigned below.
			if (used[ctx.modem][key]) {
				push(result.warnings, sprintf(
					"interface %s: mux id %d already used by interface %s on modem '%s', auto-assigning another",
					name, ctx.mux_id, used[ctx.modem][key], ctx.modem));

				ctx.mux_id = 0;
				needs_id[ctx.modem] = needs_id[ctx.modem] ?? [];
				push(needs_id[ctx.modem], name);
			}
			else
				used[ctx.modem][key] = name;
		}
		else {
			needs_id[ctx.modem] = needs_id[ctx.modem] ?? [];
			push(needs_id[ctx.modem], name);
		}
	}

	for (let modem, names in needs_id) {
		if (!has_mux[modem])
			continue;

		used[modem] = used[modem] ?? {};

		for (let name in names) {
			let ctx = result.contexts[name];
			let id = 1;

			while (used[modem][sprintf('%d', id)])
				id++;

			used[modem][sprintf('%d', id)] = name;
			ctx.mux_id = id;

			if (!ctx.muxed) {
				ctx.muxed = true;
				// its channel is the netdev netifd claims, as for an interface
				// that asked for muxing (assign_l3_names ran before this and
				// named only those): without it the datapath fell back to its
				// default child name (wwan0s1) while netifd waited for the
				// interface's device (wwand0) — DEVICE_CLAIM_FAILED on the
				// autosetup interface once `wwand-ims-setup` added a muxed IMS
				// PDN beside it (HP EliteBook, T99W175, 2026-12-03)
				ctx.mux_link ??= ctx.l3_name;
				push(result.warnings, sprintf(
					"interface %s: modem '%s' uses muxing, auto-assigned mux id %d", name, modem, id));
			}
		}
	}
}

// opts.ext_options: the wwand_modem options installed plugins read
// (plugins.option_names), see parse_network_sections
export function parse(raw, opts)
{
	let result = {
		// hold_max: seconds the daemon holds a lost interface up while
		// reconnecting in place before giving up and downing it (netifd teardown)
		globals: { log_level: 'info', hold_max: 90, write_device: true, autosetup: true,
		           failed_min_gap: 30 },
		// devices owned by a non-wwand interface -> { interface, proto }
		blocked: {},
		// path-shaped claims (devpath/bus) -> { interface, proto, opt }; resolved
		// against a modem's hardware path by the daemon, which has the fs access
		blocked_paths: {},
		modems: {},
		contexts: {},
		sims: {},
		plmnlists: {},
		warnings: [],
	};

	parse_network_sections(raw ?? {}, result, opts?.ext_options);
	compat_translate(raw ?? {}, result);
	assign_l3_names(result);
	check_iccid_bindings(result);

	// resolve each modem's optional plmn_list -> the entries to restore before
	// radio-on; warn on a dangling reference.
	for (let mname, m in result.modems) {
		if (m.plmn_list == null)
			continue;

		let pl = result.plmnlists[m.plmn_list];

		if (pl)
			m.plmn_restore = { type: pl.type, entries: pl.entries };
		else
			push(result.warnings, sprintf("wwand_modem %s: unknown plmn_list '%s', ignoring", mname, m.plmn_list));
	}

	// same for the per-SIM plmn_list (wins over the modem's at runtime, resolved
	// when the active card matches — see the daemon's active_sim handling)
	for (let sname, sm in result.sims) {
		if (sm.plmn_list == null)
			continue;

		let pl = result.plmnlists[sm.plmn_list];

		if (pl)
			sm.plmn_restore = { type: pl.type, entries: pl.entries };
		else
			push(result.warnings, sprintf("wwand_sim %s: unknown plmn_list '%s', ignoring", sname, sm.plmn_list));
	}

	validate(result);

	return result;
};

// --- migration to the network-native model -----------------------------------
// migrate_plan(raw): ordered uci changes converting OLD configs to the
// network-native model, all in /etc/config/network. Stock `proto mbim`/`ncm`
// BREAK once wwand-mbim/-ncm replace the stock handler, so they are converted to
// `proto wwand`; legacy inline `proto qmi` and `proto modemmanager` too (a
// `proto qmi` already carrying
// `option modem` just gets its proto upgraded in place; `proto wwand` skipped).
// Each change is [ op, 'network', section, option|null, value ] with op
// add|set|add_list|delete. Pure + host-testable.

// radio/SIM/hardware options -> the wwand_modem section. NOTE: `usb_path`/`path`
// is deliberately NOT here — the stable USB anchor is optional and not migrated;
// the modem is anchored on the old netdev name instead (put in `device`, which
// discovery resolves as a netdev when it is not a /dev node).
const MIGRATE_MODEM_OPTS = [ 'device', 'netdev', 'serial', 'imei', 'tty', 'mux',
	'dl_datagram_max_size', 'sim_slot', 'pincode', 'modes', 'mcc', 'mnc',
	'lock_4g', 'lock_5g', 'lock_persist', 'at_init', 'location', 'delay',
	'failreboot', 'proto_error_limit', 'zero_rx_timeout', 'stats_interval',
	// `bearer_poll_count` was added to the modem options in d598e19 and never
	// added here, so migrating a config that carried it produced an interface
	// still holding a key that does nothing there — the migration was itself
	// manufacturing the dead config the new warning reports.
	'bearer_poll_count',
	'repower_time' ];
// options only stripped OFF the interface (moved to nowhere): the optional USB
// anchor and legacy per-family flags/junk have no place on the interface.
const MIGRATE_STRIP_IFACE = [ 'usb_path', 'path', 'ctldevice', 'dhcp',
	'ipv4', 'ipv6', 'mode', 'strongestnetwork', 'autocreateif', 'customroutes' ];
// connection options (apn/auth/username/password/profile/mtu/use_pushed_*/
// settings_poll) simply stay on the interface, so they need no explicit list.

// --- ModemManager (`proto modemmanager`) translation --------------------------
// MM's option set maps mostly 1:1; what has no wwand home is stripped and
// documented (reference.md): preferredmode (wwand has only the allowed set),
// lowpower/allow_roaming/force_connection (MM runtime behaviors), and the
// init_* attach-bearer group (wwand programs the LTE attach profile from the
// connection's apn/pdp_type). apn/username/password/metric stay.
//
// `sourcefilter` is NOT stripped: the proto shim grew the same option, with
// MM's name and semantics, so an interface migrated from ModemManager keeps
// the behaviour it had. Dropping it used to be silent AND behaviour-changing —
// an MM interface set to `0` (plain IPv6 default route) came out of migration
// with a source-specific one instead.
const MM_MODE_MAP = { '2g': 'gsm', '3g': 'umts', '4g': 'lte', '5g': 'nr5g' };
const MIGRATE_STRIP_IFACE_MM = [ 'device', 'allowedauth', 'allowedmode',
	'preferredmode', 'pincode', 'iptype', 'plmn', 'signalrate',
	'lowpower', 'allow_roaming', 'force_connection', 'init_epsbearer',
	'init_iptype', 'init_allowedauth', 'init_user', 'init_password', 'init_apn' ];

// MM `device` is a FULL sysfs path (/sys/devices/…), possibly down to an
// interface component — wwand's modem `path` is the same anchor relative to
// /sys/devices (wireless-style; discovery also accepts a bare '1-1.2' id).
function mm_path(dev)
{
	let p = replace(dev, /^\/sys\/devices\//, '');

	// drop a trailing USB interface component ("…/1-1:1.4" -> "…/1-1")
	return replace(p, /:[0-9]+\.[0-9]+$/, '');
}

// MM allowedauth is a list (or space/comma string) of pap/chap/mschap*/eap;
// wwand knows none|pap|chap|both. mschap*/eap have no equivalent -> null.
function mm_auth(v)
{
	let items = (type(v) == 'array') ? v : split(sprintf('%s', v ?? ''), /[ ,|]+/);
	let pap = false, chap = false;

	for (let a in items) {
		if (a == 'pap') pap = true;
		else if (a == 'chap') chap = true;
	}

	return (pap && chap) ? 'both' : pap ? 'pap' : chap ? 'chap' : null;
}

// MM allowedmode '4g|5g' -> wwand modes 'lte,nr5g'; 'any'/empty -> null (=all)
function mm_modes(v)
{
	if (v == null || v == '' || v == 'any')
		return null;

	let out = [];

	for (let m in split(sprintf('%s', v), /[|,]/)) {
		let w = MM_MODE_MAP[trim(m)];

		if (w)
			push(out, w);
	}

	return length(out) ? join(',', out) : null;
}

// MM plmn '26201' -> { mcc: '262', mnc: '01' } (mnc kept as string so the
// leading zero survives); malformed -> null
function mm_plmn(v)
{
	let s = sprintf('%s', v ?? '');

	if (!match(s, /^[0-9]{5,6}$/))
		return null;

	return { mcc: substr(s, 0, 3), mnc: substr(s, 3) };
}

// opts.resolve_path('/dev/...') -> the stable hardware anchor (`option path`
// value) or null; injected by the caller (discovery.path_of_device on the
// box, a fake in the tests) so the plan itself stays pure.
export function migrate_plan(raw, opts)
{
	let net = raw?.network ?? {};
	let changes = [];
	let modem_by_ident = {};   // modem identity -> wwand_modem section name

	// allocate `wwmodemN` section names that do NOT collide with sections
	// already present in the config — a box may already carry wwand_modem
	// sections (an existing wwand modem, or a prior partial migration), and
	// reusing `wwmodem0` would silently overwrite one. Skip every existing
	// section name, not just wwand_modem, to be safe.
	let seq = 0;
	let next_modem_name = () => {
		let name = sprintf('wwmodem%d', seq++);

		while (net[name] != null)
			name = sprintf('wwmodem%d', seq++);

		return name;
	};

	let put = (section, opt, val) => {
		if (type(val) == 'array') {
			for (let v in val)
				push(changes, [ 'add_list', 'network', section, opt, sprintf('%s', v) ]);
		}
		else {
			push(changes, [ 'set', 'network', section, opt,
				(type(val) == 'bool') ? (val ? '1' : '0') : sprintf('%s', val) ]);
		}
	};

	// create (once per identity) a wwand_modem section from an interface's radio/
	// SIM options; return its name.
	// what each synthesized modem section has actually been given, so a SECOND
	// interface sharing the same modem can fill the gaps the first left.
	let modem_written = {};

	let ensure_modem = (ident, s) => {
		// A REPEAT IDENT IS NOT NOTHING TO DO. Two legacy interfaces can share
		// one modem, and the options are spread across both — but this returned
		// immediately, copying only the FIRST one's, while the strip loop below
		// deletes MIGRATE_MODEM_OPTS from EVERY interface. A `pincode` carried
		// only on the second section was therefore destroyed and never written
		// anywhere, and the next PIN-required boot safety-blocked the SIM with
		// no warning to say why. The runtime merge this migration replaces
		// (merge_iface_modem_opts) read them all, first-wins — so this is a
		// fidelity regression, not a design choice.
		if (modem_by_ident[ident]) {
			let have = modem_by_ident[ident];

			for (let k in MIGRATE_MODEM_OPTS) {
				// first-wins: only what nobody has supplied yet
				if (modem_written[have][k])
					continue;

				let v = s[k];

				if (k == 'modes' && (v == null || v == ''))
					v = s.mode;

				// THE ANCHORS BELONG TO THE INTERFACE THE MODEM WAS CREATED
				// FROM. `device` is the obvious one; `netdev` is the same
				// thing by another name — discovery resolves the modem and
				// picks its datapath from it (discovery.uc:1180,1189), so a
				// second interface supplying a different one would bind the
				// section to the wrong hardware. Everything else in
				// MIGRATE_MODEM_OPTS is modem POLICY (pincode, modes, mux,
				// tty, the numerics) and is exactly what needs collecting.
				if (k == 'device' || k == 'netdev' || v == null || v == '')
					continue;

				modem_written[have][k] = true;
				put(have, k, v);
			}

			return have;
		}

		let name = next_modem_name();
		modem_by_ident[ident] = name;
		modem_written[name] = {};
		push(changes, [ 'add', 'network', name, null, 'wwand_modem' ]);

		for (let k in MIGRATE_MODEM_OPTS) {
			let v = s[k];

			// legacy interface `device` is a NETDEV name (wwan0 / wwan0mN), not a
			// control /dev node. Anchor the modem on it in `device` — for a muxed
			// child use the PARENT netdev (mN is the connection's mux channel).
			// discovery resolves a non-/dev `device` as a netdev name.
			//
			// A /dev/... node is an enumeration-order artifact, not an anchor:
			// with a second modem the cdc-wdm number can flip. When the caller
			// supplied a resolver, anchor on the stable hardware `path` instead
			// (sponsor field report: migrate wrote `option device
			// /dev/cdc-wdm0`; the modem section should default to the sysfs
			// path). Unresolvable (absent hardware) -> the raw device stays.
			if (k == 'device' && v != null && v != '') {
				if (substr(v, 0, 1) == '/' && opts?.resolve_path) {
					let p = opts.resolve_path(v);

					if (p) {
						put(name, 'path', p);
						continue;
					}
				}

				let nd = parse_netdev(v);

				modem_written[name].device = true;
				put(name, 'device', (nd && nd.muxed) ? nd.netdev : v);
				continue;
			}

			// stock ncm uses `mode` for the RAT restriction
			if (k == 'modes' && (v == null || v == ''))
				v = s.mode;

			if (v != null && v != '') {
				modem_written[name][k] = true;
				put(name, k, v);
			}
		}

		return name;
	};

	for (let name, s in net) {
		if (s['.type'] != 'interface')
			continue;

		let proto = s.proto;

		if (proto != 'wwand' && proto != 'qmi' && proto != 'mbim' &&
		    proto != 'ncm' && proto != 'modemmanager')
			continue;

		// already network-native: skip a `proto wwand` interface outright; a
		// `proto qmi` one (older wwand) just needs its proto name upgraded.
		if (s.modem != null) {
			if (proto == 'qmi')
				push(changes, [ 'set', 'network', name, 'proto', 'wwand' ]);

			continue;
		}

		// --- ModemManager interface --------------------------------------
		// MM's `device` is a full sysfs path — the ONLY anchor the section
		// carries (no netdev, no /dev node). It maps to the modem's `path`
		// (the wireless-style sysfs anchor discovery resolves), a deliberate
		// deviation from the netdev-anchor rule below; the control protocol
		// needs no option at all (discovery reads the driver binding).
		if (proto == 'modemmanager') {
			if (s.device == null || s.device == '')
				continue;

			let ident = 'mm:' + s.device;
			let modem = modem_by_ident[ident];

			if (!modem) {
				modem = next_modem_name();
				modem_by_ident[ident] = modem;
				push(changes, [ 'add', 'network', modem, null, 'wwand_modem' ]);
				put(modem, 'path', mm_path(s.device));

				if (s.pincode != null && s.pincode != '')
					put(modem, 'pincode', s.pincode);

				let modes = mm_modes(s.allowedmode);
				if (modes)
					put(modem, 'modes', modes);

				let plmn = mm_plmn(s.plmn);
				if (plmn) {
					put(modem, 'mcc', plmn.mcc);
					put(modem, 'mnc', plmn.mnc);
				}

				if (s.signalrate != null && s.signalrate != '')
					put(modem, 'stats_interval', s.signalrate);
			}

			put(name, 'proto', 'wwand');
			put(name, 'modem', modem);

			// values are identical (ipv4/ipv6/ipv4v6) — a straight rename
			if (s.iptype != null && s.iptype != '')
				put(name, 'pdp_type', s.iptype);

			let auth = mm_auth(s.allowedauth);
			if (auth)
				put(name, 'auth', auth);

			for (let k in MIGRATE_STRIP_IFACE_MM)
				if (s[k] != null)
					push(changes, [ 'delete', 'network', name, k, null ]);

			continue;
		}

		// the modem identity: for a wwan0mN device the PARENT netdev is the modem
		// (the mN is the connection's mux channel), so several muxed interfaces
		// share one wwand_modem. option-context configs (radio/SIM in
		// /etc/config/wwand) are left to the compat layer.
		let nd0 = parse_netdev(s.device);
		let ident = (nd0 ? nd0.netdev : null) ?? s.netdev ?? s.usb_path ?? s.ctldevice;

		if (s.context != null || ident == null)
			continue;

		let modem = ensure_modem(ident, s);
		let nd = parse_netdev(s.device);

		// interface: proto -> wwand, reference the modem, keep the connection
		// options (apn/auth/…) that are ALREADY on the interface in place.
		// (a bare legacy `proto qmi` reaches here too and is upgraded to wwand.)
		put(name, 'proto', 'wwand');

		put(name, 'modem', modem);

		if (nd?.muxed)
			put(name, 'mux_id', nd.mux_id);

		// pdp_type: prefer an explicit pdp_type/pdptype; otherwise DERIVE it from
		// the legacy ipv4/ipv6 boolean flags. Without this last step, dropping
		// those flags below would silently widen an ipv4-only (or ipv6-only)
		// interface to the ipv4v6 default — a real behaviour change on carriers
		// pinned to one family (seen migrating a Telekom ipv4-only wan).
		if (s.pdp_type != null && s.pdp_type != '') {
			put(name, 'pdp_type', s.pdp_type);
		}
		else if (s.pdptype != null && s.pdptype != '') {
			put(name, 'pdp_type', s.pdptype);
			push(changes, [ 'delete', 'network', name, 'pdptype', null ]);
		}
		else if (s.ipv4 != null || s.ipv6 != null) {
			let v4 = bool_opt(s.ipv4, true), v6 = bool_opt(s.ipv6, true);
			put(name, 'pdp_type', (v4 && v6) ? 'ipv4v6' : (v6 ? 'ipv6' : 'ipv4'));
		}

		// the radio/SIM options moved to the wwand_modem -> drop them here;
		// plus the optional USB anchor and stock junk that have no place on the
		// interface (the anchor is not migrated onto the modem either).
		for (let k in [ ...MIGRATE_MODEM_OPTS, ...MIGRATE_STRIP_IFACE ])
			if (s[k] != null)
				push(changes, [ 'delete', 'network', name, k, null ]);
	}

	return changes;
};

// find the context serving a given netifd interface
export function context_for_interface(result, interface)
{
	for (let name, ctx in result.contexts)
		if (ctx.interface == interface)
			return name;

	return null;
};
