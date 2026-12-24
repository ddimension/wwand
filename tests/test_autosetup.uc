// wwand tests — zero-config autosetup boot-time sweep (daemon.autosetup_scan).
//
// The hotplug 'add' that triggers autosetup phase 1 is LOST when the modem
// enumerated before the daemon was on the bus (slow cold boot: kmods bind the
// netdev tens of seconds before procd starts wwand — the Cudy LT300 case).
// autosetup_scan replays what is already present at startup through the same
// hotplug path; autosetup_create re-checks the live uci, so a configured box
// is never touched.

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as daemon_mod from 'wwand/daemon.uc';
import * as config from 'wwand/config.uc';

let netifd_reloads = 0;

let created_plugins = null;

function mk(present, created, opts)
{
	return daemon_mod.create({ deps: {
		log: (lvl, msg) => null,
		autosetup_create: (dev, plugins) => {
			push(created, dev);
			created_plugins = plugins;
			return opts?.create_result ?? true;
		},
		list_present: () => present,
		network_reload: () => netifd_reloads++,
		...(opts?.deps ?? {}),
	} });
}

// (1) NCM netdev present on an unconfigured box -> replayed as hotplug add,
// successful create reloads the config
let created = [];
let d = mk([ { kind: 'ncm', netdev: 'usb0', protocol: 'ncm' } ], created);
let reloads = 0;
d.reload = () => reloads++;
d.autosetup_scan();
eq(created, [ 'usb0' ], 'scan: ncm netdev replayed into autosetup_create');
eq(reloads, 1, 'scan: successful create triggers a config reload');
// netifd has to be told as well: the sections went straight into uci, so until
// it re-reads them `network.interface.wwan0` does not exist for it (NOT_FOUND
// on every kick — a virgin BPi-R4 sat there with a created-but-unknown iface).
eq(netifd_reloads, 1, 'scan: successful create also reloads netifd');

// modem_probe: a modem driven over NCM on a USB device that also has a QMI
// cdc-wdm is listed by discovery as that cdc-wdm, and must still show as managed
let probe = null;
d = mk([ { kind: 'cdc-wdm', device: '/dev/cdc-wdm0', protocol: 'qmi' } ], [], {
	deps: { control_sibling: (n) => (n == 'usb0') ? 'cdc-wdm0' : null },
});
d.modems = { wwm: { cfg: {}, device: null, netdev: 'usb0', modem: { info: { model: 'MF286D' } } } };
d.modem_probe((e, r) => { probe = r; });
eq(probe?.present?.[0]?.managed_by, 'wwm',
	'probe: the cdc-wdm beside a managed NCM netdev is that managed modem');

// (2) cdc-wdm control device -> replayed as the hotplug BASENAME ('cdc-wdm0'),
// not the /dev path (autosetup_create re-prefixes /dev/ itself)
created = [];
d = mk([ { kind: 'cdc-wdm', device: '/dev/cdc-wdm0', protocol: 'qmi' } ], created);
d.autosetup_scan();
eq(created, [ 'cdc-wdm0' ], 'scan: cdc-wdm replayed as basename');

// autosetup decides whether the interface it creates carries a mux channel, and
// it can only do that if the daemon hands it the datapaths installed on THIS
// box — the daemon is the side that scans for them.
created = [];
d = mk([ { kind: 'cdc-wdm', device: '/dev/cdc-wdm0', protocol: 'qmi' } ], created, {
	deps: {
		datapath_fx: { glob: () => [ '/usr/share/ucode/wwand/datapath_vendorx.uc' ] },
		load_datapath: (n) => (n == 'vendorx') ? { links: () => [] } : null,
	},
});
d.autosetup_scan();
ok(created_plugins != null && created_plugins.vendorx != null,
	'scan: the installed datapaths are handed to autosetup_create');

// `datapath_<name>.uc` is the ADD-ON namespace: only a real plugin may answer
// this glob. Our own QMI bring-up used to sit there as datapath_qmi.uc and was
// offered as a plugin on every start; it is modem_datapath_qmi.uc now, so the
// glob no longer sees it at all.
created = [];
d = mk([ { kind: 'cdc-wdm', device: '/dev/cdc-wdm0', protocol: 'qmi' } ], created, {
	deps: {
		datapath_fx: { glob: () => [ '/usr/share/ucode/wwand/modem_datapath_qmi.uc',
		                             '/usr/share/ucode/wwand/datapath_vendorx.uc' ] },
		load_datapath: (n) => (n == 'vendorx') ? { links: () => [] } : null,
	},
});
d.autosetup_scan();
eq(keys(created_plugins ?? {}), [ 'vendorx' ],
	'scan: an internal module outside the add-on namespace is not scanned');

// (3) one-shot: only the first candidate is replayed
created = [];
d = mk([ { kind: 'cdc-wdm', device: '/dev/cdc-wdm0' },
         { kind: 'ncm', netdev: 'usb0' } ], created);
d.autosetup_scan();
eq(created, [ 'cdc-wdm0' ], 'scan: first candidate only');

// (4) configured box (modems exist) -> untouched
created = [];
d = mk([ { kind: 'ncm', netdev: 'usb0' } ], created);
d.modems.wwmodem0 = { cfg: {} };
d.autosetup_scan();
eq(created, [], 'scan: skipped when modems are configured');

// (5) gated by wwand_globals autosetup
created = [];
d = mk([ { kind: 'ncm', netdev: 'usb0' } ], created);
d.autosetup = false;
d.autosetup_scan();
eq(created, [], 'scan: gated by the autosetup global');

// (6) no create -> netifd is left alone
netifd_reloads = 0;
created = [];
d = mk([ { kind: 'ncm', netdev: 'usb0' } ], created, { create_result: false });
d.autosetup_scan();
eq(created, [ 'usb0' ], 'scan: candidate offered');
eq(netifd_reloads, 0, 'scan: a declined create does not reload netifd');

// (6) nothing present -> nothing created
created = [];
d = mk([], created);
d.autosetup_scan();
eq(created, [], 'scan: empty box, no candidates, no-op');

// (7) an entry without a usable devname (defensive) is skipped in favour of
// the next candidate
created = [];
d = mk([ { kind: 'ncm' /* no netdev */ },
         { kind: 'ncm', netdev: 'usb1' } ], created);
d.autosetup_scan();
eq(created, [ 'usb1' ], 'scan: devname-less entry skipped');

// ---------------------------------------------------------------------------
// phase 2 (maybe_autosetup_fill): the APN table must not override an APN the
// CARD already provisions.
//
// The table guesses an operator default from an IMSI prefix. A card that
// provisions its own attach APN has answered the same question for this
// SUBSCRIPTION, which an IMSI prefix cannot see. Measured on a Chateau
// (RG650E, 2026-09-12): card APN "nonbonding.hybrid", IMSI matching the
// Telekom DE consumer entry — the table won, the network answered "Requested
// service option not subscribed" and then throttled the PDN. The box had no
// WAN at all until the card's own APN was restored.

let fills = [];

function mk_fill(card_apn, iccid)
{
	let on_event = null;

	let d = daemon_mod.create({ deps: {
		log: (l, m) => null,
		load_qmi: () => ({
			modem: { create: (o) => { on_event = o.deps.on_event;
			                          return { start: () => null, stop: () => null }; } },
			context: { create: (o) => ({ state: 'IDLE', up: (cb) => cb?.(null, {}),
			                             down: (cb) => cb?.(), attach: () => null,
			                             detach: () => null }) },
		}),
		emit_event: () => null,
		kick_interface: () => null,
		renew_interface: () => null,
		down_interface: () => null,
		iface_status: (i, cb) => cb({ up: false }),
		resolve_modem_device: (cfg) => cfg.device,
		resolve_netdev: () => 'wwan0',
		learn_device: () => null,
		learn_modem_path: () => null,
		network_reload: () => null,
		autosetup_fill: (iface, vals) => { push(fills, { iface: iface, apn: vals?.apn, pdp: vals?.pdp_type }); return vals != null; },
	} });

	d.apply_config(config.parse({ network: {
		m0:    { '.type': 'wwand_modem', device: '/dev/mock0' },
		wwan0: { '.type': 'interface', proto: 'wwand', modem: 'm0', autosetup: '1' },
	} }));

	// swap in a modem stub carrying what the attach-profile read published
	let modem = { id: 'm0', card_apn: card_apn,
	              info: { iccid: iccid, imsi: '262011234567890' },
	              stop: () => null };
	d.modems.m0.modem = modem;
	d.reload = () => null;

	return { d: d, modem: modem, fire: () => on_event(modem, 'registered', {}) };
}

// (8) WHATEVER PROFILE 1 HELD, the autosetup run takes the table: the
// backends write the configured APN, an unset one as empty, so a stale APN
// from the modem's previous life is cleared anyway (deborah-3, 2026-10-04) —
// a card that needs its own APN gets it configured
fills = [];
let h = mk_fill('nonbonding.hybrid', '89490200001844967110');
h.fire();
ok(length(fills) == 1 && fills[0].iface == 'wwan0' && fills[0].apn != null,
	'fill: the autosetup run takes the APN table whatever profile 1 held');

// (9) profile 1 empty -> the table, as ever
fills = [];
h = mk_fill('', '89490200001844967110');
h.fire();
ok(length(fills) == 1 && fills[0].iface == 'wwan0', 'fill: an empty profile takes the operator default');

// (10) not even read -> the table all the same: nothing is guarded on it
fills = [];
h = mk_fill(null, '89490200001844967110');
h.fire();
eq(length(fills), 1, 'fill: an unread profile does not hold the table back either');

// (11) ONE attempt: no table match ends the autosetup run too (marker off),
// so no later boot fills anything — the config alone decides from then on
fills = [];
h = mk_fill(null, '00000000000000000000');
h.d.modems.m0.modem.info.imsi = '001019999999999';
h.fire();
eq(fills, [ { iface: 'wwan0', apn: null, pdp: null } ], 'fill: no match still ends the run (called with nothing to write)');

h.fire();
eq(length(fills), 1, 'fill: ...and only once per run');

// (12) a modem that cannot do IPv6 (modem_quirks ipv4_only, the MC7710) gets
// the carrier's IPv4 APN and pdp_type ipv4 — a dual-stack entry would be
// written and never dialled
fills = [];
h = mk_fill(null, '89490200001820553637');
h.modem.info.model = 'MC7710';
h.fire();
eq(fills, [ { iface: 'wwan0', apn: 'internet.telekom', pdp: 'ipv4' } ],
	'fill: an ipv4-only modem gets the IPv4 APN and pdp ipv4');

fills = [];
h = mk_fill(null, '89490200001820553637');
h.fire();
eq(fills, [ { iface: 'wwan0', apn: 'internet.v6.telekom', pdp: 'ipv4v6' } ],
	'fill: ...any other modem the dual-stack entry');

done('test_autosetup');
