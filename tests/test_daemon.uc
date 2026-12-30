// wwand tests — daemon core + ubus API end-to-end against a private ubusd.
//
// Requires WWAND_TEST_UBUS_SOCK (run_tests.sh spawns a dedicated ubusd);
// skips cleanly when no ubusd is available.

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as uloop from 'uloop';
import * as libubus from 'ubus';
import { access, unlink, glob, readfile, writefile } from 'fs';
import * as mockhub from './lib/mockhub.uc';
import * as fakefx from './lib/fakefx.uc';
import * as config from 'wwand/config.uc';
import * as daemon_mod from 'wwand/daemon.uc';
import * as netlink_mod from 'wwand/netlink.uc';
import * as ubus_api from 'wwand/ubus.uc';
import * as board_mod from 'wwand/board.uc';
import * as sim_inv from 'wwand/siminventory.uc';

let sock = getenv('WWAND_TEST_UBUS_SOCK');

if (!sock || !access(sock)) {
	printf("test_daemon: SKIPPED (no ubusd available)\n");
	exit(0);
}

uloop.init();

const TIMING = {
	sync_retry: 1, settle: 1, sim_settle: 1, card_poll: 1,
	// the second look at an unrecorded ifdown (confirm_then), at once
	unrecorded_confirm_ms: 0,
	reg_timeout: 500,
	// reconnect backoff paced so only a few attempts fall inside the short hold
	// window below (avoids climbing the recovery ladder during the test)
	backoff_min: 40, backoff_max: 60,
	hold_max_ms: 120,   // short reconnect-hold window for the hold-fallback check
};

const V4_SETTINGS = {
	ipv4: '10.11.12.13', netmask: '255.255.255.248', gateway: '10.11.12.14',
	dns1: '9.9.9.9', dns2: '1.1.1.1', mtu: 1430, ip_family: 4,
};

// what netifd is pretending to have configured (see iface_status below)
let netifd_v4 = null;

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
		MODIFY_PROFILE: {},
		GET_PROFILE_SETTINGS: { pdp_type: 0, apn: 'web' },
		// the sweep of wwand's own profiles at every registration (daemon
		// on_modem_event -> modem.sweep_own_profiles): nothing marked here
		GET_PROFILE_LIST: { profiles: [ { type: 0, index: 1, name: 'default' } ] },
		SET_IP_FAMILY: {},
		// succeeds for the initial connect and the first transient-drop
		// reconnect; fails afterwards so the second drop exercises the
		// bounded-hold fallback (interface eventually driven down).
		// asked before every dial (context.uc start_activation): nothing
		// running, so the scenario dials as it always has
		GET_PACKET_SERVICE_STATUS: { status: 1 },
		START_NETWORK: (args, meta) =>
			(meta.count <= 2) ? { pdh: 4242 } : { __error: 0x0001 },
		// activation returns the base settings; a later refresh (triggered by
		// a serving-system change) returns a changed address -> renew
		// count 1 = the base settings; 2 = a changed address (drives the renew
		// test); 3+ = the SAME address with a DIFFERENT GATEWAY, which is the
		// shape `option ip6ifaceid` makes normal — the address is pinned, the
		// session's nexthop still moves.
		// count 1 = base; 2 = a changed address; 3 = the SAME address with a
		// DIFFERENT GATEWAY (the shape ip6ifaceid makes normal); 4+ = same
		// address AND same gateway, only the DNS moved — netifd would keep the
		// stale resolver if the renew decision looked at addresses alone.
		GET_CURRENT_SETTINGS: (args, meta) =>
			(meta.count <= 1) ? V4_SETTINGS
			                  : { ...V4_SETTINGS, ipv4: '10.11.12.99',
			                      gateway: (meta.count <= 2) ? '10.11.12.14' : '10.11.12.200',
			                      dns1: (meta.count <= 3) ? '9.9.9.9' : '8.8.4.4' },
		STOP_NETWORK: {},
		// the stats sample now fires immediately on connect
		GET_PACKET_STATISTICS: { tx_packets_ok: 0, rx_packets_ok: 0 },
		// bearer tech carrying the session (rat_mask bit 5 = LTE, matching
		// radio_ifs:[8]). Without this handler the context bring-up (get_bearer)
		// died inside the uloop callback and unwound uloop.run() before any
		// deferred ubus reply fired — which is why only the 3 pre-run checks
		// ever executed.
		GET_CURRENT_DATA_BEARER_TECHNOLOGY: {
			current: { network_type: 8, rat_mask: (1 << 5), so_mask: 0 },
		},
		// DMS Get Band Capabilities (dms.uc): LTE 3/8/20 and n78, as a list
		GET_BAND_CAPABILITIES: { lte_band_capability: 0x80084,
			ext_lte_band_capability: [ 20, 3, 8 ], nr5g_band_capability: [ 78 ] },
		GET_SYSTEM_SELECTION_PREFERENCE: {
			mode_preference: 0x18, roaming_preference: 0xFF,
			lte_band_preference: 524420, usage_preference: 1,
		},
		SET_SYSTEM_SELECTION_PREFERENCE: {},
		GET_CHANNEL_RATES: { rates: { tx_rate: 0, rx_rate: 0, max_tx_rate: 0, max_rx_rate: 0 } },
	};
}

let conn_srv = libubus.connect(sock);
let conn_cli = libubus.connect(sock);

ok(conn_srv != null && conn_cli != null, 'ubus connections established');

let events = [];
let iface_up = false;
// netifd's runtime autostart flag: cleared by `ifdown` and by nothing else (a
// vanished device reads up=false/available=false but autostart=TRUE)
let iface_autostart = true;
let mock = mockhub.create({ handlers: handlers() });
let dpfx = fakefx.create();

let daemon = daemon_mod.create({
	timing: TIMING,
	deps: {
		transport_open: mock.transport_open,
		log: (level, msg) => null,
		emit_event: (type, data) => push(events, { type: type, data: data }),
		kick_interface: (iface) => push(events, { type: 'kick', data: iface }),
		renew_interface: (iface) => push(events, { type: 'renew', data: iface }),
		down_interface: (iface) => push(events, { type: 'down', data: iface }),
		// async: false -> kick, true -> adopt. The address list matters for the
		// idempotence guard in renew_iface: without it every comparison differs
		// and the skip branch is never reached, so a test of that branch would
		// prove nothing. `netifd_v4` is what netifd is pretending to hold.
		iface_status: (iface, cb) => cb({ up: iface_up, autostart: iface_autostart,
			'ipv4-address': netifd_v4 ? [ { address: netifd_v4 } ] : [] }),
		datapath_fx: dpfx,
		// context_up re-reads config from disk on every up: return a version
		// with a changed apn so the refresh path is exercised
		read_config: () => config.parse({
			network: {
				m0: { '.type': 'wwand_modem', device: '/dev/mock0' },
				wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'web2', pdp_type: 'ipv4' },
			},
		}),
		resolve_modem_device: (cfg) => cfg.device,
		resolve_netdev: (cfg, device) => 'wwan0',
		learn_device: (iface, l3) => push(events, { type: 'learn_device', data: { iface: iface, l3: l3 } }),
		learn_modem_path: (section, dev) => push(events, { type: 'learn_modem_path', data: { section: section, dev: dev } }),
	},
});

let parsed = config.parse({
	network: {
		m0: { '.type': 'wwand_modem', device: '/dev/mock0' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'web', pdp_type: 'ipv4' },
	},
});

eq(length(parsed.warnings), 0, 'test config parses clean');

daemon.apply_config(parsed);

let published = ubus_api.publish(conn_srv, daemon, null);

ok(published != null, 'wwand object published');

// Without the object nothing below can run, and waiting out the guard only
// buries the cause under two more failures. The usual one is a ubusd that
// wants an ACL for a non-root client (see run_tests.sh, WWAND_TEST_UBUS_ACL).
if (published == null) {
	printf("test_daemon: publish refused (%s) — a current ubusd needs an ACL file for a non-root test user; see WWAND_TEST_UBUS_ACL in run_tests.sh\n",
		conn_srv.error() ?? '?');
	done('test_daemon');
}

let guard = uloop.timer(5000, () => {
	ok(false, 'daemon test timed out');
	uloop.end();
});

// completion sentinel: set true only by the innermost callback. If a future
// missing mock handler makes context bring-up die() inside a uloop callback,
// the exception unwinds uloop.run() before the guard fires and before the
// deferred chain finishes — which would silently drop the check count while
// still reporting "0 failures". Asserting this after the loop turns any such
// silent unwind into a visible failure.
let completed = false;

// context_up is called while the modem is still initializing — this
// exercises the queued-until-ready path.
conn_cli.defer('wwand', 'context_up', { interface: 'wan' }, (code, reply) => {
	eq(code, 0, 'context_up: status ok');
	eq(reply.up, true, 'context_up: reports up');
	eq(reply.context, 'wan', 'context_up: context name');
	eq(reply.interface, 'wan', 'context_up: interface');
	eq(reply.netdev, 'wwand0', 'context_up: netdev (renamed stable L3 name)');
	eq(reply.ipv4.addr, '10.11.12.13', 'context_up: v4 addr');
	eq(reply.ipv4.dns, [ '9.9.9.9', '1.1.1.1' ], 'context_up: v4 dns');
	eq(reply.ipv6, null, 'context_up: no v6 for ipv4 context');
	eq(reply.pushed_mtu, 1430, 'context_up: pushed mtu');
	eq(daemon.contexts.wan.cfg.apn, 'web2', 'context_up: apn refreshed from disk on up');
	ok(dpfx.action_index('link_set wwand0 mtu 1430') >= 0, 'context_up: mtu applied via rtnl layer');

	// A deferred method whose backend answers SYNCHRONOUSLY (argument
	// validation: no such modem) — over the real bus, not a fake request. The
	// reply then happens inside the handler call itself, which is the ordering
	// ubus.defer() has to get right; a request left incomplete here would
	// surface as a ubus timeout rather than this reply.
	conn_cli.defer('wwand', 'modem_reset', { modem: 'nosuch' }, (c1, r1) => {
		eq(c1, 0, 'sync reply: request completes over real ubus');
		eq(r1?.ok, false, 'sync reply: error envelope');
		eq(r1?.error, 'no_such_modem', 'sync reply: validation error passed through');
	});

	// modem_telemetry is the UNPRIVILEGED read: the four numbers the collectd
	// feed needs, and none of the subscriber identifiers status() carries. A
	// ubus ACL cannot filter a result, so anything that leaks in here is
	// readable by `nobody` on every box that installs the shipped ACL
	// (ddimension/wwand#14).
	// modem_esim_profiles is the READ-ONLY twin of modem_esim's `profiles` op.
	// The property that matters is that `op` is not a parameter, so no caller
	// can turn a read-granted method into a delete — rpcd grants a METHOD and
	// cannot look at arguments (openwrt/luci#8917).
	conn_cli.defer('wwand', 'modem_esim_profiles', { modem: 'm0' }, (ce, re) => {
		eq(ce, 0, 'esim-read: the method exists and routes');
		// the esim bridge is reached and reports the missing transport, which is
		// what proves this is wired to the same implementation modem_esim uses
		eq(re?.error, 'esim', 'esim-read: reaches the esim bridge');
		eq(re?.detail?.error, 'no_esim_backend', 'esim-read: ...and it ran the read op');

		// A caller must not be able to smuggle a write op past the argument
		// policy — and the ICCID is deliberately INVALID so the two routes are
		// distinguishable: `delete` rejects it with invalid_argument before it
		// ever reaches a backend, while the hard-coded `profiles` gets as far as
		// no_esim_backend. A valid ICCID would let both end in the same error
		// and prove nothing.
		conn_cli.defer('wwand', 'modem_esim_profiles',
			{ modem: 'm0', op: 'delete', iccid: 'not-an-iccid' }, (cw, rw) => {
			ok(cw != 0 || (rw?.error == 'esim' && rw?.detail?.error == 'no_esim_backend'),
				'esim-read: an op argument is refused or ignored, never honoured');
		});
	});

	// modem_esim_info: the same read-only shape for the card's own capabilities
	conn_cli.defer('wwand', 'modem_esim_info', { modem: 'm0' }, (ci, ri) => {
		eq(ci, 0, 'esim-info: the method exists and routes');
		eq([ ri?.error, ri?.detail?.error ], [ 'esim', 'no_esim_backend' ], 'esim-info: ...to the bridge\'s info op');
	});

	conn_cli.defer('wwand', 'modem_telemetry', {}, (ct, tl) => {
		eq(ct, 0, 'telemetry: ok');
		eq(tl.modems.m0.state, 'READY', 'telemetry: carries the state collectd graphs');
		eq(tl.modems.m0.attempts != null, true, 'telemetry: ...and the attempt counter');
		eq(tl.modems.m0.proto_errors != null, true, 'telemetry: ...and the protocol errors');

		// the collectd feed graphs `gauge-connected` per interface out of this —
		// it used to read status() for that, and when this method replaced the
		// call the contexts were not carried over, so the series was silently
		// never emitted. State ONLY: the status context also carries addresses
		// and the interface name, which an unprivileged reader has no business
		// getting from here.
		// `?.` on purpose: a plain tl.contexts.wan THROWS when the field is
		// missing, which aborts the rest of this callback — the suite then
		// reports fewer checks and zero failures, and the counterproof looks
		// like the fix was unnecessary. Ask the question so it can be answered
		// with "no".
		eq(tl?.contexts?.wan, { state: 'CONNECTED' }, 'telemetry: carries the context state');
		eq(length(keys(tl?.contexts?.wan ?? {})), 1, 'telemetry: ...and nothing else about it');

		for (let k in [ 'iccid', 'imsi', 'imei', 'msisdn', 'model', 'serial' ])
			eq(tl.modems.m0[k], null, sprintf('telemetry: no %s — an ACL cannot filter a result', k));

		// and it can be narrowed to one modem
		conn_cli.defer('wwand', 'modem_telemetry', { modem: 'nosuch' }, (cn, tn) => {
			eq(cn, 0, 'telemetry: a filter for an unknown modem is not an error');
			eq(length(keys(tn.modems ?? {})), 0, 'telemetry: ...it just selects nothing');
			eq(length(keys(tn.contexts ?? {})), 0, 'telemetry: ...including its contexts');
		});
	});

	conn_cli.defer('wwand', 'status', {}, (c2, st) => {
		eq(c2, 0, 'status: ok');
		eq(st.modems.m0.state, 'READY', 'status: modem READY');
		eq(st.modems.m0.model, 'RG502Q-EA', 'status: model');
		// the protocol-switch capability must be a MODEL property, not "the
		// modem currently speaks QMI/MBIM" — a UI that gates on the latter
		// offers the switch on hardware whose recipe does not exist
		eq(st.modems.m0.proto_switch, true, 'status: proto_switch true for a known recipe (RG502Q)');
		eq(st.contexts.wan.state, 'CONNECTED', 'status: context CONNECTED');
		eq(st.contexts.wan.interface, 'wan', 'status: interface mapping');
		// the recovery hardware ladder is armed only after a successful
		// exchange with the current protocol (recovery proven gate)
		eq(st.modems.m0.proven, true, 'status: recovery gate proven after connect');

		// In-place model: a settings change and a transient drop NEVER tear the
		// interface down — the daemon reconnects/renews in place. Only an admin
		// context_down (or a permanent loss) drives network.interface down.
		conn_cli.defer('wwand', 'context_settings', { interface: 'wan' }, (cs, rs) => {
			eq(cs, 0, 'context_settings: ok');
			eq(rs.up, true, 'context_settings: up while connected');
			eq(rs.ipv4.addr, '10.11.12.13', 'context_settings: v4 addr');

			let renews0 = length(filter(events, (e) => e.type == 'renew' && e.data == 'wan'));

			// netifd has finished proto setup by now, so it reports the
			// interface UP — up=false with pending=false is what it reports for
			// an interface it is NOT holding, and the renew decision reads that
			// as "kick it, a renew would go nowhere" (netifd ubus.c:829-830,
			// 2026.07.08~6088f7b3). Leaving the fixture at its pre-connect
			// default made the three renew checks below assert against a state
			// netifd never reports at this point.
			iface_up = true;

			// (1) settings change -> in-place renew (no teardown)
			mock.indicate(3, 0xff, 'SERVING_SYSTEM_IND', {
				serving_system: { registration: 1, cs_attach: 1, ps_attach: 1,
				                  selected_network: 1, radio_ifs: [ 8 ] },
				current_plmn: { mcc: 262, mnc: 1, description: 'Testnet' },
			});

			uloop.timer(80, () => {
				ok(length(filter(events, (e) => e.type == 'renew' && e.data == 'wan')) > renews0,
					'settings change -> in-place renew');

				// (1b) SAME address, NEW gateway -> must still renew.
				//
				// netifd now holds exactly the address the session has, so the
				// address comparison alone says "nothing to do". But everything
				// netifd gets goes out in ONE update, and the default route in it
				// carries the gateway (and, with sourcefilter on, the address
				// prefix as its source). Skipping here would leave netifd with the
				// previous session's nexthop and its <gw>/128 host route.
				//
				// Rare while every reconnect also changed the address; `option
				// ip6ifaceid` pins the address on purpose and makes this the
				// normal case.
				// the guard only reaches its skip branch when netifd reports the
				// interface UP and holding the same address — both have to be
				// true here or this proves nothing
				netifd_v4 = '10.11.12.99';
				iface_up = true;
				// NOTE this stays true through (2) below, which therefore also
				// runs through the guard's skip branch for the first time — the
				// transient-drop reconnect comes back on the same address, so it
				// is the same situation and the assertion there gets stricter
				// rather than different. Reset in the inner timer.

				let renews_gw = length(filter(events, (e) => e.type == 'renew' && e.data == 'wan'));

				mock.indicate(3, 0xff, 'SERVING_SYSTEM_IND', {
					serving_system: { registration: 1, cs_attach: 1, ps_attach: 1,
					                  selected_network: 1, radio_ifs: [ 8 ] },
					current_plmn: { mcc: 262, mnc: 1, description: 'Testnet' },
				});

				uloop.timer(80, () => {
					ok(length(filter(events, (e) => e.type == 'renew' && e.data == 'wan')) > renews_gw,
						'same address but a new gateway -> still renewed');

					// (1c) address AND gateway identical, only the DNS moved.
					// Everything netifd is told rides in one update, so a
					// resolver change has to reach it too — picking a few fields
					// to compare would leave netifd on the old server forever.
					let renews_dns = length(filter(events, (e) => e.type == 'renew' && e.data == 'wan'));

					mock.indicate(3, 0xff, 'SERVING_SYSTEM_IND', {
						serving_system: { registration: 1, cs_attach: 1, ps_attach: 1,
						                  selected_network: 1, radio_ifs: [ 8 ] },
						current_plmn: { mcc: 262, mnc: 1, description: 'Testnet' },
					});

					uloop.timer(80, () => {
						ok(length(filter(events, (e) => e.type == 'renew' && e.data == 'wan')) > renews_dns,
							'same address and gateway, changed DNS -> still renewed');

						iface_up = false;
						netifd_v4 = null;
					});
				});

				// (2) transient drop: must NOT down the interface; the daemon
				// reconnects the session and renews again — all in place.
				let downs0  = length(filter(events, (e) => e.type == 'down'));
				let renews1 = length(filter(events, (e) => e.type == 'renew' && e.data == 'wan'));
				mock.indicate(1, 0xff, 'PACKET_SERVICE_STATUS_IND', {
					status: { status: 1, reconfigure: 0 }, call_end_reason: 2, ip_family: 4,
				});

				uloop.timer(150, () => {
					eq(length(filter(events, (e) => e.type == 'down')), downs0,
						'transient drop: interface NOT downed');
					ok(length(filter(events, (e) => e.type == 'renew' && e.data == 'wan')) > renews1,
						'transient drop: reconnected + renewed in place');

					conn_cli.defer('wwand', 'context_status', { interface: 'wan' }, (c4, r4) => {
						eq(r4.state, 'CONNECTED', 'context reconnected after transient drop');

						// (3) hold-fallback: another drop, but reconnection now fails
						// (START_NETWORK errors) — after the bounded hold the daemon
						// gives up and drives the interface down.
						// nothing has marked this interface yet, so the marker asserted
						// after the give-up below can only have come from the hold
						// expiry itself. Raised by Codex review, 2026-09-19.
						eq(daemon._our_downs.wan, null,
							'hold expiry: no our-down marker before the give-up');

						let downs1 = length(filter(events, (e) => e.type == 'down' && e.data == 'wan'));
						mock.indicate(1, 0xff, 'PACKET_SERVICE_STATUS_IND', {
							status: { status: 1, reconfigure: 0 }, call_end_reason: 2, ip_family: 4,
						});

						uloop.timer(320, () => {
							ok(length(filter(events, (e) => e.type == 'down' && e.data == 'wan')) > downs1,
								'reconnect hold expired -> interface downed (bounded blackhole)');

							// wanted is cleared at the daemon-driven down, not only when
							// netifd later calls context_down — so a `registered` in the
							// gap cannot re-kick the interface being torn down.
							eq(daemon.contexts.wan.wanted, false,
								'hold expiry cleared wanted immediately (no re-kick race)');

							// ...but the give-up is marked INVOLUNTARY: context_down
							// re-arms it (reconnect_on_register) so a later `registered`
							// reconnects, unlike an operator ifdown which stays down.
							eq(daemon.contexts.wan._holdexpiry, true,
								'hold expiry marks an involuntary give-up (re-armable)');

							// ...AND THE DOWN IT ISSUES IS MARKED AS OURS. netifd's
							// ubus `down` clears autostart, which the ready path
							// otherwise reads as an operator ifdown and parks the
							// interface for good. reconnect.uc wrote that marker onto
							// the context entry, where it no longer lives — so the
							// give-up path, the one ddimension/wwand#35 actually took,
							// was unmarked for every reader. Raised by Codex review,
							// 2026-09-19.
							ok(daemon._our_downs.wan != null,
								'hold expiry: its down is marked as ours');

							ok(length(filter(events, (e) => e.type == 'kick' && e.data == 'wan')) >= 1,
								'boot-race kick after modem ready');
							let me = filter(events, (e) => e.type == 'wwand.modem');
							ok(length(filter(me, (e) => e.data.event == 'registered')) == 1,
								'modem registered emitted');

							// learn_device: on 'registered' the daemon writes the
							// resolved l3 device name back onto the interface section
							// (here no mux -> the plain netdev). Also exercises the
							// derive_netdev TDZ forward-declaration.
							ok(length(filter(events, (e) => e.type == 'learn_device' &&
								e.data.iface == 'wan' && e.data.l3 == 'wwand0')) >= 1,
								'learn_device: resolved l3 device written back');

							// learn_modem_path: on 'registered' the daemon also offers
							// the modem's control device for cdc-wdm-node -> stable-path
							// self-healing (the dep no-ops unless it's a cdc-wdm artifact).
							ok(length(filter(events, (e) => e.type == 'learn_modem_path' &&
								e.data.section == 'm0')) >= 1,
								'learn_modem_path: called with the modem section on register');

							// (4) adoption path: registration cycles while the
							// interface reports UP -> the daemon adopts in place
							// (retry_activate) instead of kicking netifd.
							// Regression: this closure crashed on an undeclared
							// retry_activate (use-before-declare in ucode).
							iface_up = true;
							let kicks1 = length(filter(events, (e) => e.type == 'kick' && e.data == 'wan'));

							mock.indicate(3, 0xff, 'SERVING_SYSTEM_IND', {
								serving_system: { registration: 0, cs_attach: 2, ps_attach: 2,
								                  selected_network: 1, radio_ifs: [] },
							});

							uloop.timer(50, () => {
								mock.indicate(3, 0xff, 'SERVING_SYSTEM_IND', {
									serving_system: { registration: 1, cs_attach: 1, ps_attach: 1,
									                  selected_network: 1, radio_ifs: [ 8 ] },
									current_plmn: { mcc: 262, mnc: 1, description: 'Testnet' },
								});

								uloop.timer(120, () => {
									eq(length(filter(events, (e) => e.type == 'kick' && e.data == 'wan')),
										kicks1, 'adopt: no kick while the interface is up');

									conn_cli.defer('wwand', 'status', {}, (c5, st5) => {
										eq(c5, 0, 'adopt: daemon alive after adopt path');

										// settings editor read path: NAS sys-sel-pref via ubus
										conn_cli.defer('wwand', 'modem_get_settings', { modem: 'm0' }, (c6, s6) => {
											eq(c6, 0, 'settings: call ok');
											eq(s6.ok, true, 'settings: ok flag');
											eq(s6.mode_preference, 0x18, 'settings: mode pref');
											eq(s6.lte_band_preference, 524420, 'settings: lte band mask');
											eq(s6.usage_preference, 1, 'settings: usage pref');
											// 524420 -> bits 2,7,19 -> bands 3,8,20
											eq(s6.lte_bands, [ 3, 8, 20 ], 'settings: band list decoded');

											// write path: whitelisted set, permanent duration
											conn_cli.defer('wwand', 'modem_set_settings',
												{ modem: 'm0', settings: { usage_preference: 2, lte_bands: [ 1, 3, 8 ] } }, (c7, s7) => {
												eq(s7.ok, true, 'set: ok');

												let set = mock.calls_for('SET_SYSTEM_SELECTION_PREFERENCE');
												eq(set[length(set) - 1].args.usage_preference, 2, 'set: value reached modem');
												eq(set[length(set) - 1].args.change_duration, 1, 'set: permanent duration');
												// bands 1,3,8 -> bits 0,2,7 -> 0x85. This mock reports no
												// extended LTE band mask, so the legacy TLV is the one sent —
												// never both (a Quectel RG502Q rejects that pair); the
												// extended-modem case is covered in test_netsel.
												eq(set[length(set) - 1].args.lte_band_preference, 133, 'set: band list -> mask');
												eq(set[length(set) - 1].args.ext_lte_band, null, 'set: no extended TLV alongside the legacy one');

												// non-whitelisted key is rejected before the modem
												conn_cli.defer('wwand', 'modem_set_settings',
													{ modem: 'm0', settings: { network_selection: 1 } }, (c8, s8) => {
													eq(s8.ok, false, 'set: unknown key rejected');
													eq(s8.error, 'invalid_setting', 'set: reject reason');

													// this test modem runs the DMS legacy path (no
													// UIM) — plmn lists must fail cleanly
													conn_cli.defer('wwand', 'modem_plmn_lists',
														{ modem: 'm0' }, (c9, s9) => {
														eq(s9.ok, false, 'plmn: no-uim guarded');
														eq(s9.error, 'no_sim_transport', 'plmn: guard reason');

														completed = true;
														guard.cancel();
														uloop.end();
													});
												});
											});
										});
									});
								});
							});
						});
					});
				});
			});
		});
	});
});

uloop.run();
// --- false device-gone recovery ---------------------------------------------
// The transport reports the device gone while it is still on the bus (HW-seen:
// GDSP provider SIM reset on the E392). The 'removed' event must detach the
// modem and enter the waiting state; the presence re-check path (shared with
// hotplug 'add') must then rebuild it.
let entry_m0 = daemon.modems.m0;
ok(entry_m0 != null && entry_m0.modem != null, 'gone: modem bound before the test');
entry_m0.modem._device_gone();
eq(entry_m0.modem, null, 'gone: modem detached on the removed event');
ok(length(entry_m0.control_note ?? '') > 0, 'gone: waiting control_note set');
daemon.hotplug('add', 'mock0');
ok(daemon.modems.m0.modem != null, 'gone: modem rebuilt via the add/presence path');

daemon.shutdown();

ok(completed, 'full deferred-callback chain completed (no silent uloop unwind)');

// --- generic modem_reset chain: the modem's own reset first, the reset line
// as the fallback (ddimension/openwrt-repo#4), multi-modem gating. Uses a bare
// daemon instance with a fake board + hand-built modem entries (no transport
// needed — the chain never opens the device); the fallback timer is captured.
let pulses = [];
let cycles = 0;
let hw_timers = [];
let rdeps = {
	log: (level, msg) => null,
	board: {
		has_power: true,
		profile: { reset_gpio: 'gpio900' },
		reset_pulse: (rg, off) => { push(pulses, rg); return true; },
		power_cycle: (off) => { cycles++; return true; },
	},
	hw_timer: (ms, fn) => {
		let t = { ms: ms, fn: fn, cancelled: false };
		t.cancel = () => { t.cancelled = true; };
		push(hw_timers, t);
		return t;
	},
};
let rd = daemon_mod.create({ timing: TIMING, deps: rdeps });
let backend_resets = [];
let mk_entry = (cfg, with_reset, fail) => ({
	cfg: cfg,
	modem: with_reset ?
		{ stop: () => null,
		  reset: (cb) => { push(backend_resets, 1); fail ? cb({ error: 'timeout' }) : cb(null, { resetting: true }); } } :
		{ stop: () => null },
});

// single modem with a board line: the SOFT reset first, the line armed as
// the fallback — not pulsed while the modem has a chance to reboot cleanly
rd.modems = { m0: mk_entry({}, true) };
rd.modem_reset('m0', (err, res) => {
	eq(err, null, 'reset single: no error');
	eq([ res.action, res.fallback_gpio, res.fallback_in ], [ 'backend', 'gpio900', 30 ],
		'reset single: soft reset, board line armed for 30 s');
});
eq(length(backend_resets), 1, 'reset single: the modem\'s own reset ran');
eq(pulses, [], 'reset single: the line is not pulsed up front');

// ...the modem did reboot (went ABSENT): the fallback stays quiet
rd.modems.m0.modem._absent_count = 1;
hw_timers[0].fn();
eq(pulses, [], 'reset single: a modem that rebooted gets no pulse');

// ...it acknowledged but never left the bus: now the line
rd.modems = { m0: mk_entry({ reset_fallback: 5 }, true) };
rd.modem_reset('m0', (err, res) => eq(res.fallback_in, 5, 'reset fallback: per-modem wait honoured'));
eq(hw_timers[1].ms, 5000, 'reset fallback: armed with the configured wait');
hw_timers[1].fn();
eq(pulses, [ 'gpio900' ], 'reset fallback: no reboot, so the line is pulsed');

// a daemon that stops disarms a pending fallback (stop_local leaves the modem
// objects running), and a newer request replaces an older one's timer
rd.modems = { m0: mk_entry({}, true) };
rd.modem_reset('m0', () => null);
rd.modem_reset('m0', () => null);
eq(hw_timers[2].cancelled, true, 'reset fallback: a newer request replaces the older timer');
rd.stop_local();
eq(hw_timers[3].cancelled, true, 'reset fallback: cancelled when the daemon stops');

// a modem a firmware reset strands (hwops.firmware_reset_strands): a pulse
// reboots the firmware just as AT+CFUN=1,1 does, so no line at all — its
// backend answers the reset with a radio cycle
{
	let n0 = length(hw_timers);
	rd.modems = { m0: { ...mk_entry({}, true),
		bus: { bus: 'pci', bdf: '0000:04:00.0', driver: 'mtk_t7xx', reset_method: [ 'bus' ] } } };
	rd.modem_reset('m0', (err, res) => eq([ res.action, res.fallback_gpio ], [ 'backend', null ],
		'reset t7xx: soft reset, no line fallback armed'));
	eq(length(hw_timers), n0, 'reset t7xx: ...and no timer either');

	// ...nor on the error paths: a refused radio cycle stays refused
	let p0 = length(pulses);
	let t7bus = { bus: 'pci', bdf: '0000:04:00.0', driver: 'mtk_t7xx', reset_method: [ 'bus' ] };
	rd.modems = { m0: { ...mk_entry({}, true, true), bus: t7bus } };
	rd.modem_reset('m0', (err, res) => eq(err?.error, 'timeout',
		'reset t7xx: a failed soft reset is reported, not pulsed over'));
	rd.modems = { m0: { ...mk_entry({}, false), bus: t7bus } };
	rd.modem_reset('m0', (err, res) => eq(err?.error, 'unsupported_on_backend',
		'reset t7xx: no soft reset at all -> unsupported, not a pulse'));
	eq(length(pulses), p0, 'reset t7xx: the line is never pulsed');

	// the backend's own name for what it did reaches the caller
	rd.modems = { m0: { cfg: {}, bus: t7bus, modem: { stop: () => null,
		reset: (cb) => cb(null, { resetting: false, action: 'radio_cycle', note: 'n' }) } } };
	rd.modem_reset('m0', (err, res) => eq([ res.action, res.resetting ], [ 'radio_cycle', false ],
		'reset t7xx: the answer is the radio cycle, not "backend"'));
}

// a REFUSED soft reset: the line at once
rd.modems = { m0: mk_entry({}, true, true) };
rd.modem_reset('m0', (err, res) => {
	eq(err, null, 'reset refused: answered');
	eq(res.action, 'gpio', 'reset refused: the line is used right away');
});
eq(pulses[1], 'gpio900', 'reset refused: board line pulsed');

// a backend with no soft reset at all: the line, as before
rd.modems = { m0: mk_entry({}, false) };
rd.modem_reset('m0', (err, res) => eq(res.action, 'gpio', 'reset no-backend: the line'));
eq(length(pulses), 3, 'reset no-backend: pulsed');

// two modems, no per-modem gpio -> board default is ambiguous, backend only
pulses = []; hw_timers = []; backend_resets = [];
rd.modems = { m0: mk_entry({}, true), m1: mk_entry({}, true) };
rd.modem_reset('m1', (err, res) => {
	eq(err, null, 'reset multi: no error');
	eq([ res.action, res.fallback_gpio ], [ 'backend', null ], 'reset multi: backend reset, no line to fall back to');
});
eq(length(hw_timers), 0, 'reset multi: no fallback armed');
eq(length(backend_resets), 1, 'reset multi: backend reset ran');

// two modems, per-modem reset_gpio -> that line is the fallback
rd.modems.m1.cfg = { reset_gpio: 'gpio7' };
rd.modem_reset('m1', (err, res) => {
	eq(res.fallback_gpio, 'gpio7', 'reset multi+gpio: per-modem line is the fallback');
});
hw_timers[0].fn();
eq(pulses, [ 'gpio7' ], 'reset multi+gpio: per-modem line pulsed when no reboot came');

// two modems, no gpio, backend without reset -> clean unsupported error
rd.modems = { m0: mk_entry({}, false), m1: mk_entry({}, false) };
rd.modem_reset('m0', (err, res) =>
	eq(err.error, 'unsupported_on_backend', 'reset multi no-backend: clean error'));

// repower: multi-modem without per-modem gpio must NOT power-cycle the shared rail
let rp = rd.repower_modem('m0');
eq(rp.error, 'multi_modem_needs_reset_gpio', 'repower multi: shared rail guarded');
eq(cycles, 0, 'repower multi: power_cycle not fired');

// repower: a named-but-unknown ref must error, never fall back to another
// modem's cfg (a typo'd ref used to pulse the FIRST modem's reset GPIO)
rp = rd.repower_modem('nope');
eq(rp.error, 'no_such_modem', 'repower unknown ref: clean error');
eq(cycles, 0, 'repower unknown ref: nothing pulsed');

// repower: single modem -> power-cycle allowed... but board default GPIO wins first
rd.modems = { m0: mk_entry({}, false) };
rp = rd.repower_modem('m0');
eq(rp.action, 'reset', 'repower single: board reset line preferred');
delete rdeps.board.profile.reset_gpio;
rp = rd.repower_modem('m0');
eq(rp.action, 'power_cycle', 'repower single: falls back to power cycle');
eq(cycles, 1, 'repower single: power_cycle fired');
// THE PLAN MUST MATCH THE ACTION. The status page shows what a repower would do
// on this box for this modem; if that answer came from a second copy of the
// precedence it would drift from the one that fires. repower_modem() is built
// on repower_plan(), so asking is the same as doing — minus the doing.
rdeps.board.profile.reset_gpio = 'gpio900';
rd.modems = { m0: mk_entry({}, false) };
eq(rd.repower_plan('m0').action, 'reset_gpio', 'plan: board reset line, as the action takes');
eq(rd.repower_plan('m0').source, 'board', 'plan: and says whose gpio it is');
rd.modems = { m0: mk_entry({ reset_gpio: 'gpio7' }, false) };
eq(rd.repower_plan('m0').gpio, 'gpio7', 'plan: a per-modem gpio wins');
eq(rd.repower_plan('m0').source, 'modem', 'plan: named as the modem\'s own');

// a per-modem reset_gpio that is PRESENT BUT EMPTY is not a line. uci keeps
// `option reset_gpio ''` as an empty string — what a LuCI picker set to "none"
// writes — and the plan and the action must agree about it, because the recovery
// ladder now ASKS this question before taking its one action on a modem that has
// never answered (recovery.unarmed_reset_line). Raised by Codex review,
// 2026-09-23.
rd.modems = { m0: mk_entry({ reset_gpio: '' }, false) };
eq(rd.repower_plan('m0').action, 'power_cycle',
	'plan: an empty per-modem gpio is not a reset line (and does not fall back to the board line either)');
eq(rd.repower_modem('m0').action, 'power_cycle',
	'plan: the action agrees — so the ladder can never authorise a pulse and get a power cut');

// two modems and no per-modem gpio: the board lines would hit the wrong modem,
// so the hardware rung has nothing to fire — and now says so instead of being
// a silent no-op at the moment it matters
rd.modems = { m0: mk_entry({}, false), m1: mk_entry({}, false) };
eq(rd.repower_plan('m0').action, 'none', 'plan: multi-modem box cannot use board lines');
eq(rd.repower_plan('m0').error, 'multi_modem_needs_reset_gpio',
	'plan: and names why, which is what an operator has to act on');
eq(rd.repower_modem('m0').error, 'multi_modem_needs_reset_gpio',
	'plan: the action agrees with the plan');

// --- modem_sim_reinit (ddimension/openwrt-repo#3): the card in the ACTIVE
// slot is power-cycled and then re-read like after a slot switch
{
	let uim_calls = [];
	let fm = {
		stop: () => null, active_slot: 2,
		uim: { request: (name, args, cb) => { push(uim_calls, [ name, args.slot ]); cb(null, {}); } },
	};

	rd.modems = { m0: { cfg: {}, modem: fm } };
	fm._esim_be = 'stale';
	rd.modem_sim_reinit('m0', (err, res) => {
		eq(err, null, 'sim reinit: no error');
		eq(res.slot, 2, 'sim reinit: the active slot');
	});
	eq(uim_calls, [ [ 'POWER_OFF_SIM', 2 ], [ 'POWER_ON_SIM', 2 ] ], 'sim reinit: card powered off and on');
	eq(fm._esim_be, null, 'sim reinit: card caches dropped, as after a slot switch');

	// no way to reset the card: a clean error, nothing else touched
	rd.modems = { m0: { cfg: {}, modem: { stop: () => null } } };
	rd.modem_sim_reinit('m0', (err) => eq(err?.error, 'sim_transport', 'sim reinit: no reset path -> clean error'));
}

rd.shutdown();

// --- the recovery ladder, as status reports it ------------------------------
//
// `attempts` alone is a number. What an operator needs when a box misbehaves is
// which escalations have already fired, what comes next and how far off it is —
// and at the hardware rung, WHICH of the two actions this box would take. The
// numbers come from recovery.rungs() rather than a copy here, so the UI cannot
// still say 8/16/24 after the ladder moves.
(function() {
	let sdeps = { ...rdeps };
	let sd = daemon_mod.create({ timing: TIMING, deps: sdeps });

	sdeps.board.profile.reset_gpio = 'gpio900';
	sd.modems = { m0: { cfg: {}, modem: { stop: () => null,
		counters: { attempts: 17, rung: 2, proto_ok: 1, proto_errors: 0 } } } };

	let st = sd.status();
	let r = st.modems.m0.recovery;

	eq(r.attempts, 17, 'recovery view: attempts carried');
	eq(r.fired, 2, 'recovery view: two rungs have gone off this outage');
	eq(r.armed, true, 'recovery view: armed once the protocol has proven itself');
	// four, not three: the reboot is part of the ladder. Leaving it out made the
	// page say "nothing comes next" while a reboot was still pending — at 25
	// attempts with the default failreboot of 100 there are 76 failures to go.
	eq(length(r.rungs), 4, 'recovery view: the whole ladder is listed, reboot included');

	// THE ASSIGNED IP CONFIGURATION, which lived only in a log line printed once
	// at connect and then rotated away. Two users on ddimension/wwand#41 could
	// not tell whether their interface showed no gateway because the modem gave
	// none or because wwand chose not to install one — and neither could I, from
	// `ubus call wwand status` on my own test router, which is what put this
	// here rather than in a reply (2026-09-24).
	sd.contexts = {
		c0: { cfg: { interface: 'wan', modem: 'm0' },
		      ctx: { state: 'CONNECTED', down: (cb) => (cb ? cb() : null), settings: {
			      ipv4: { addr: '100.70.230.10', prefix: 32, gateway: '100.70.230.9',
			              dns: [ '8.8.8.8' ], mtu: 1500 },
			      ipv6: null } } },
		c1: { cfg: { interface: 'wan2', modem: 'm0' },
		      ctx: { state: 'CONNECTED', down: (cb) => (cb ? cb() : null), settings: {
			      ipv4: { addr: '10.0.0.2', prefix: 32, gateway: null,
			              dns: [], mtu: null },
			      ipv6: null } } },
		c2: { cfg: { interface: 'wan3', modem: 'm0' }, ctx: null },
		// a scalar where an object belongs: no writer produces this, but a
		// member access on one THROWS in ucode, and status() is a ubus method
		// LuCI polls — the throw would blank the whole page, not one field
		c3: { cfg: { interface: 'wan4', modem: 'm0' },
		      ctx: { state: 'CONNECTED', down: (cb) => (cb ? cb() : null),
		             settings: { ipv4: 'nonsense', ipv6: 7 } } },
	};

	let cst = sd.status().contexts;

	eq(cst.c0.ipv4.gateway, '100.70.230.9',
	   'context view: the gateway the modem handed us is reported');
	eq(cst.c0.ipv4.addr, '100.70.230.10', 'context view: ...with the address it belongs to');
	eq(cst.c0.ipv4.mtu, 1500, 'context view: and the MTU');
	// the DISCRIMINATOR the issue turned on: "no gateway" as a fact about the
	// modem, told apart from "a gateway wwand did not install as a nexthop"
	eq(cst.c1.ipv4.gateway, null,
	   'context view: a modem that gave no gateway reports none, which is the other answer');
	eq(cst.c1.ipv4.addr, '10.0.0.2', 'context view: ...and still reports its address');
	eq(cst.c2.ipv4, null, 'context view: an unbound context has no assigned config at all');
	eq(cst.c0.ipv6, null, 'context view: a v4-only context reports no v6 half');
	eq(cst.c3.ipv4, null, 'context view: a scalar where an object belongs is refused, not dereferenced');
	eq(cst.c3.ipv6, null, 'context view: ...both families');
	eq(cst.c3.state, 'CONNECTED', 'context view: and the rest of the row survives it');

	// WHICH MBIM MESSAGE LAYOUT THIS MODEM'S DECODERS ARE USING. The agreed MS
	// extension version decides it — v1 Base Stations Info has no NR arrays and
	// every pointer after SystemType sits four bytes earlier — and it lived in
	// one log line at open. A reporter comparing wwand's reading against
	// mbimcli's could not see that mbimcli opens v1 unless told otherwise, so
	// the two were reading different structures of the same CID and neither
	// output said so (ddimension/wwand#30, 2026-09-23).
	eq(st.modems.m0.mbimex, null, 'mbimex: a modem with no MBIM client claims no version');

	sd.modems.m0.modem.mbim = { mbimex_version: 0x0300 };
	eq(sd.status().modems.m0.mbimex, '3.0', 'mbimex: the agreed version is reported');

	// 0 is "the handshake was refused", which is NOT the same as 1.0 and must
	// not be printed as a version the modem agreed to
	sd.modems.m0.modem.mbim = { mbimex_version: 0 };
	eq(sd.status().modems.m0.mbimex, null, 'mbimex: a refused handshake is not a version');

	// DELIBERATELY SYNTHETIC: libmbim 1.32.0 defines 1.0, 2.0 and 3.0 and
	// nothing with a non-zero minor. The point here is the extraction, which a
	// 0x0200 case could not distinguish from one that only reads the high
	// byte. Raised by Codex review, 2026-09-23 — worth saying so, because a
	// reader could otherwise take this for evidence that 2.1 exists.
	sd.modems.m0.modem.mbim = { mbimex_version: 0x0201 };
	eq(sd.status().modems.m0.mbimex, '2.1', 'mbimex: both halves of the number survive');
	delete sd.modems.m0.modem.mbim;

	// a card event names the card it was reported for (ddimension/wwand#39):
	// the leaving card's "card removed" arrives after a slot switch cleared
	// the note, and must not stay on the status for the card that replaced it
	let sm = sd.modems.m0.modem;
	let saved_info = sm.info;
	sm.info = { iccid: '8949A' };
	sm.sim_note = 'session closed: card removed';
	sm.sim_note_for = '8949A';
	eq(sd.status().modems.m0.sim_note, 'session closed: card removed', 'sim note: shown for the card it was reported for');
	sm.info = { iccid: '8949B' };
	eq(sd.status().modems.m0.sim_note, null, 'sim note: not for the card that replaced it');
	sm.sim_note_for = null;
	sm.info = { iccid: null };
	eq(sd.status().modems.m0.sim_note, 'session closed: card removed', 'sim note: one from the gap shows while no card is read...');
	sm.info = { iccid: '8949A' };
	eq(sd.status().modems.m0.sim_note, null, '...and goes once a card is (a switch back included)');
	sm.info = saved_info;
	delete sm.sim_note;
	delete sm.sim_note_for;
	eq(r.rungs[3].action, 'reboot', 'recovery view: and the reboot is last');
	eq(r.rungs[0].fired, true, 'recovery view: opmode cycle already fired');
	eq(r.rungs[2].fired, false, 'recovery view: the hardware rung has not');
	eq(r.next?.action, 'usb_repower', 'recovery view: names what comes next');
	eq(r.next?.at, 24, 'recovery view: and at which attempt count');
	eq(r.next?.in, 7, 'recovery view: and how many attempts away it is');

	// WHAT THE HARDWARE RUNG WOULD ACTUALLY DO on this box, for this modem
	eq(r.hardware?.action, 'reset_gpio', 'recovery view: a reset line, not a power cycle');
	eq(r.hardware?.source, 'board', 'recovery view: and whose line it is');

	// `option failreboot 0` disables ONLY the reboot; the hardware rungs still
	// run, so the ladder shown must shrink by exactly one entry
	sd.modems.m0.cfg = { failreboot: '0' };
	let nr = sd.status().modems.m0.recovery;
	eq(length(nr.rungs), 3, 'recovery view: failreboot 0 drops the reboot rung');
	eq(nr.rungs[2].action, 'usb_repower', 'recovery view: ...and nothing else');
	sd.modems.m0.cfg = {};

	// the ladder is gated until one exchange has succeeded in the selected
	// protocol — a misdetected modem must never be repowered, and the page has
	// to show that rather than promising an escalation that cannot fire
	sd.modems.m0.modem.counters.proto_ok = 0;
	eq(sd.status().modems.m0.recovery.armed, false,
		'recovery view: not armed while the protocol is unproven');

	// the unarmed pulse is promised only for a modem with its OWN reset_gpio:
	// the board line above (gpio900) is never taken for it, so reporting it
	// "available" there would promise an action that does not come
	eq(sd.status().modems.m0.recovery.unarmed_reset, null,
		'recovery view: the board default line does not make the unarmed pulse available');
	eq(sd.status().modems.m0.recovery.unarmed_reset_off, 'no_reset_gpio',
		'recovery view: ...and names the missing per-modem line as the reason');
	eq(sd.status().modems.m0.recovery.board_reset_gpio, 'gpio900',
		'recovery view: ...and the board line it deliberately does not take (#40)');
	sd.modems.m0.cfg = { reset_gpio: '' };
	eq(sd.status().modems.m0.recovery.board_reset_gpio, null,
		'recovery view: an empty reset_gpio names no board line — an explicit reset would not take it either');
	sd.modems.m0.cfg = {};
	sd.modems.m1 = sd.modems.m0;
	eq(sd.status().modems.m0.recovery.board_reset_gpio, null,
		'recovery view: with a second modem the board line is not this one\'s to name');
	delete sd.modems.m1;
	sd.modems.m0.cfg = { reset_gpio: 'gpio515', unarmed_reset_after: 300 };
	eq(sd.status().modems.m0.recovery.board_reset_gpio, null,
		'recovery view: no board line to explain once the modem has its own');
	sd.modems.m0.modem.counters.outage_since = clock(true)[0] - 100;
	let ur = sd.status().modems.m0.recovery;
	eq(ur.unarmed_reset, 'available', 'recovery view: with its own line the pulse is pending');
	ok(ur.unarmed_reset_in >= 199 && ur.unarmed_reset_in <= 200,
		'recovery view: ...and due by time since the outage began (~200 s left)');
	sd.modems.m0.modem.counters.outage_since = clock(true)[0] - 1000;
	eq(sd.status().modems.m0.recovery.unarmed_reset_in, 0,
		'recovery view: past the delay it is due on the next failure, never negative');
	sd.modems.m0.cfg.unarmed_reset_after = 0;
	eq(sd.status().modems.m0.recovery.unarmed_reset, null,
		'recovery view: unarmed_reset_after 0 is no pulse at all, not a pending one');
	eq(sd.status().modems.m0.recovery.unarmed_reset_off, 'disabled',
		'recovery view: ...and says it was switched off');
	eq(sd.status().modems.m0.recovery.unarmed_reset_in, null,
		'recovery view: ...and promises no time');
	sd.modems.m0.cfg = { reset_gpio: 'gpio515' };
	sd.modems.m0.modem.counters.unarmed_reset = 1;
	eq(sd.status().modems.m0.recovery.unarmed_reset, 'spent', 'recovery view: once used, spent');
	eq(sd.status().modems.m0.recovery.unarmed_reset_in, null, 'recovery view: ...and no longer counted down');
	sd.modems.m0.cfg = {};

	sd.shutdown();
})();

// --- idempotent reload diff -------------------------------------------------
// apply_config must bounce ONLY what actually changed: an unrelated edit leaves
// every session untouched; a single context's APN change re-applies just that
// context (its modem + siblings keep running); a changed/removed/added modem or
// mux channel is scoped to it. A fake QMI backend (deps.load_qmi) lets
// start_modem/start_context build trackable stand-ins with no transport;
// rl_events records every backend start/stop + context down. Interfaces pin an
// explicit `device` so the auto wwandN numbering can't renumber survivors and
// confound the diff (that stability is itself the point of the pinned names).
let rl_events = [];
let rl_modem_opts = {};   // id -> the opts the modem create() was called with
let fake_qmi = {
	modem: { create: (o) => {
		rl_modem_opts[o.id] = o;
		return {
			start: () => push(rl_events, 'mstart:' + o.id),
			stop:  () => push(rl_events, 'mstop:' + o.id),
		};
	} },
	context: { create: (o) => ({
		state: 'CONNECTED',
		down: (cb) => { push(rl_events, 'cdown:' + o.name); if (cb) cb(); },
	}) },
};
let rld = daemon_mod.create({ timing: TIMING, deps: {
	log: (l, m) => null,
	load_qmi: () => fake_qmi,
} });

let netcfg = (mut) => {
	let net = {
		g:    { '.type': 'wwand_globals' },
		m0:   { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		m1:   { '.type': 'wwand_modem', device: '/dev/mock1' },
		wanA: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a', pdp_type: 'ipv4' },
		wanB: { '.type': 'interface', proto: 'wwand', modem: 'm1', device: 'l3b', apn: 'b', pdp_type: 'ipv4' },
	};
	if (mut) mut(net);
	return config.parse({ network: net });
};

// initial apply: both modems + both contexts come up
rld.apply_config(netcfg());
eq(sort(keys(rld.modems)), [ 'm0', 'm1' ], 'reload init: both modems present');
eq(sort(keys(rld.contexts)), [ 'wanA', 'wanB' ], 'reload init: both contexts present');
ok(rld.modems.m0.modem != null && rld.contexts.wanA.ctx != null, 'reload init: m0/wanA built');
eq(rl_modem_opts.m0.protocol, 'qmi', 'reload init: an explicit option protocol reaches the modem create');
eq(rl_modem_opts.m1.protocol, 'qmi', 'reload init: the historic qmi default reaches the modem create');

// THE OUR-DOWN MARKERS ARE SWEPT ON RELOAD. They are keyed by interface and
// pruned on read, which only reaches names something still asks about — an
// interface renamed or deleted from the config leaves its key behind with
// nobody left to prune it. Deliberately NOT cleared when a context goes away:
// that is exactly the case the map exists for (an interface whose modem
// stopped resolving loses its entry and must still be recognised when it comes
// back, ddimension/wwand#35). The clock arbitrates, and a reload applies it.
// Raised by Codex review, 2026-09-19.
// ...AND THEY SURVIVE AN INTERFACE LOSING ITS ENTRY ENTIRELY, which is the
// whole reason the marker left the entry. A reload that cannot resolve an
// interface's modem produces no entry for it at all (config.uc warns
// "references unknown modem" and skips it), so the old carry-over had nothing
// to carry from: re-adding the modem built a fresh entry with no marker, the
// poll read netifd's cleared autostart as operator intent, and wwand parked an
// interface IT had taken down. ddimension/wwand#35. Found by a full review,
// 2026-09-19.
rld._our_downs.wanA = time();

rld.apply_config(netcfg((n) => { delete n.m0; }));
eq(index(sort(keys(rld.contexts)), 'wanA'), -1,
	'rebuild: the interface really did lose its entry');
ok(rld._our_downs.wanA != null, 'rebuild: the marker did not go with it');

rld.apply_config(netcfg());
ok(rld.contexts.wanA != null, 'rebuild: and the entry came back when the modem did');
ok(rld._our_downs.wanA != null,
	'rebuild: ...with our own down still recognisable');

delete rld._our_downs.wanA;

rld._our_downs.gone = time() - 10000;   // long past OUR_DOWN_TTL
rld._our_downs.wanA = time();           // fresh

rld.apply_config(netcfg());

eq(rld._our_downs.gone, null, 'sweep: a marker past its TTL is dropped on reload');
ok(rld._our_downs.wanA != null, 'sweep: ...and a fresh one is left alone');

delete rld._our_downs.wanA;

let m0_obj = rld.modems.m0.modem, m1_obj = rld.modems.m1.modem;
let ctxA_obj = rld.contexts.wanA.ctx, ctxB_obj = rld.contexts.wanB.ctx;

// (1) no-op reload: identical config -> zero churn (whole-config fast path)
rl_events = [];
rld.apply_config(netcfg());
eq(rl_events, [], 'reload no-op: nothing stopped or started');
ok(rld.modems.m0.modem == m0_obj, 'reload no-op: m0 modem object identical');
ok(rld.contexts.wanA.ctx == ctxA_obj, 'reload no-op: wanA ctx object identical');

// (2) change ONE context's APN -> only that context re-applies; siblings +
//     both modems keep running untouched (the core win)
rl_events = [];
rld.apply_config(netcfg((n) => { n.wanA.apn = 'a2'; }));
ok(index(rl_events, 'cdown:wanA') >= 0, 'reload apn: changed context taken down');
eq(index(rl_events, 'mstop:m0'), -1, 'reload apn: its modem NOT restarted');
eq(index(rl_events, 'mstop:m1'), -1, 'reload apn: other modem untouched');
eq(index(rl_events, 'cdown:wanB'), -1, 'reload apn: sibling context untouched');
ok(rld.modems.m0.modem == m0_obj, 'reload apn: m0 modem object preserved');
ok(rld.contexts.wanB.ctx == ctxB_obj, 'reload apn: wanB ctx object preserved');
ok(rld.contexts.wanA.ctx != ctxA_obj, 'reload apn: wanA ctx rebuilt with new config');
eq(rld.contexts.wanA.cfg.apn, 'a2', 'reload apn: wanA carries the new APN');
ctxA_obj = rld.contexts.wanA.ctx;

// (2a) anchor steering switched on for m0: a live option (LIVE_MODEM_OPTS) —
//      the running modem gets it, nothing restarts
rl_events = [];
rld.apply_config(netcfg((n) => { n.wanA.apn = 'a2'; n.m0.anchor_steering = 'auto'; n.m0.steer_rsrp_min = '-100'; }));
eq(rl_events, [], 'reload steering: no modem or context restarted');
ok(rld.modems.m0.modem == m0_obj, 'reload steering: m0 modem object preserved');
eq([ rld.modems.m0.cfg.anchor_steering, rld.modems.m0.cfg.steer_rsrp_min ], [ 'auto', -100 ],
	'reload steering: the new values reach the running modem entry');
rl_events = [];
rld.apply_config(netcfg((n) => { n.wanA.apn = 'a2'; }));
eq(rl_events, [], 'reload steering: switching it off restarts nothing either');
eq(rld.modems.m0.cfg.anchor_steering, 'off', 'reload steering: ...and it is off');

// (2b) a plugin's options (plugins.uc) changed for m0: the plugin reads them
//      from entry.ext, so the modem keeps running and only that record moves
//      — switching a plugin feature on must not bounce the connection
let netcfg_ext = (mut) => {
	let net = {
		g:    { '.type': 'wwand_globals' },
		m0:   { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		m1:   { '.type': 'wwand_modem', device: '/dev/mock1' },
		wanA: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a2', pdp_type: 'ipv4' },
		wanB: { '.type': 'interface', proto: 'wwand', modem: 'm1', device: 'l3b', apn: 'b', pdp_type: 'ipv4' },
	};
	if (mut) mut(net);
	return config.parse({ network: net }, { ext_options: [ 'feat', 'feat_interval' ] });
};
rl_events = [];
rld.apply_config(netcfg_ext((n) => { n.m0.feat = '1'; n.m0.feat_interval = '900'; }));
eq(rl_events, [], 'reload ext: nothing stopped or started');
ok(rld.modems.m0.modem == m0_obj, 'reload ext: m0 modem object preserved');
eq(rld.modems.m0.ext, { feat: '1', feat_interval: '900' }, 'reload ext: the options reach the entry, raw');
eq(netcfg_ext((n) => { n.m0.feat = '1'; }).modems.m0.config_notes, [],
	'reload ext: a plugin\'s option is not an unknown option');
eq(length(netcfg((n) => { n.m0.feat = '1'; }).modems.m0.config_notes), 1,
	'reload ext: ...and without the plugin installed, it is one');
rl_events = [];
rld.apply_config(netcfg_ext());
eq(rl_events, [], 'reload ext off: nothing stopped or started either');
eq(rld.modems.m0.ext, {}, 'reload ext off: and the entry says so');

// (3) add a new modem + interface -> only the new one starts; existing untouched
rl_events = [];
rld.apply_config(netcfg((n) => {
	n.wanA.apn = 'a2';
	n.m2 = { '.type': 'wwand_modem', device: '/dev/mock2' };
	n.wanC = { '.type': 'interface', proto: 'wwand', modem: 'm2', device: 'l3c', apn: 'c', pdp_type: 'ipv4' };
}));
ok(index(rl_events, 'mstart:m2') >= 0, 'reload add: new modem started');
eq(index(rl_events, 'mstop:m0'), -1, 'reload add: existing modem m0 untouched');
eq(index(rl_events, 'mstop:m1'), -1, 'reload add: existing modem m1 untouched');
eq(index(rl_events, 'cdown:wanA'), -1, 'reload add: existing context wanA untouched');
ok(rld.contexts.wanA.ctx == ctxA_obj, 'reload add: wanA ctx object preserved');
ok(rld.modems.m1.modem == m1_obj, 'reload add: m1 modem object preserved');

// (4) remove modem m1 + its interface -> only that one is torn down
rl_events = [];
rld.apply_config(netcfg((n) => {
	n.wanA.apn = 'a2';
	n.m2 = { '.type': 'wwand_modem', device: '/dev/mock2' };
	n.wanC = { '.type': 'interface', proto: 'wwand', modem: 'm2', device: 'l3c', apn: 'c', pdp_type: 'ipv4' };
	delete n.m1; delete n.wanB;
}));
ok(index(rl_events, 'mstop:m1') >= 0, 'reload remove: m1 modem stopped');
ok(index(rl_events, 'cdown:wanB') >= 0, 'reload remove: wanB context downed');
ok(!rld.modems.m1, 'reload remove: m1 dropped from the map');
ok(!rld.contexts.wanB, 'reload remove: wanB dropped from the map');
eq(index(rl_events, 'mstop:m0'), -1, 'reload remove: m0 untouched');
ok(rld.contexts.wanA.ctx == ctxA_obj, 'reload remove: wanA ctx preserved');

// (5) add a mux channel on m0 -> m0 rebuilds (datapath changes) and its contexts
//     bounce with it; the unrelated modem m2 + its context stay put
let m2_obj = rld.modems.m2.modem, ctxC_obj = rld.contexts.wanC.ctx;
rl_events = [];
rld.apply_config(netcfg((n) => {
	delete n.m1; delete n.wanB;
	n.wanA.apn = 'a2';
	n.wanA.mux_id = '1';
	n.m2 = { '.type': 'wwand_modem', device: '/dev/mock2' };
	n.wanC = { '.type': 'interface', proto: 'wwand', modem: 'm2', device: 'l3c', apn: 'c', pdp_type: 'ipv4' };
}));
ok(index(rl_events, 'mstop:m0') >= 0 && index(rl_events, 'mstart:m0') >= 0,
	'reload mux: m0 rebuilt for the datapath change');
eq(index(rl_events, 'mstop:m2'), -1, 'reload mux: m2 untouched');
ok(rld.modems.m2.modem == m2_obj, 'reload mux: m2 modem object preserved');
ok(rld.contexts.wanC.ctx == ctxC_obj, 'reload mux: wanC ctx preserved');

rld.shutdown();

// --- the recovery hold after an IPAe card changed its subscription ----------
// Only a card whose own IPA (IPAe) is in charge gets it — and a profile change
// that lands while the card is still being asked must not lose it.
(function() {
	let on_event = null;
	let holds = [];
	let pending = [];
	let answer = { sgp32: true, ipae_supported: true, svn: '2.5.0', ipa: 'ipae' };

	let hd = daemon_mod.create({
		timing: TIMING,
		deps: {
			transport_open: () => null,
			load_qmi: () => ({
				modem: { create: (o) => {
					on_event = o.deps.on_event;
					// still initialising: the status tick does not ask yet,
					// so the profile change below is what asks
					return { start: () => null, stop: () => null, state: 'INIT_SERVICES',
					         recovery: { hold_for_card: (secs, why) => push(holds, secs) } };
				} },
				context: { create: (o) => ({ state: 'IDLE', up: (cb) => cb?.(null, {}),
				                             down: (cb) => cb?.(), attach: () => null,
				                             detach: () => null }) },
			}),
			// the card is asked asynchronously; the answer is held back here
			card_euicc_info: (m, cb) => push(pending, cb),
			log: () => null, emit_event: () => null,
			kick_interface: () => null, renew_interface: () => null, down_interface: () => null,
			iface_status: (iface, cb) => cb({ up: false }),
			datapath_fx: dpfx, read_config: () => ({}),
			resolve_modem_device: (cfg) => cfg.device, resolve_netdev: () => 'wwan0',
			learn_device: () => null, learn_modem_path: () => null,
		},
	});

	hd.apply_config(config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/mock0', card_hold: '900' },
	} }));

	let m0 = { id: 'm0' };

	on_event(m0, 'sim_refresh', { iccid: '8988228000019215531', imsi: '901405004427899' });
	eq(length(pending), 0, 'card hold: the first identity asks nothing');

	// the profile changes; the card is asked, and its answer is still out
	on_event(m0, 'sim_refresh', { iccid: '8988239000159847435', imsi: '901289028893951' });
	eq(length(pending), 1, 'card hold: a change asks the card which IPA runs it');
	eq(holds, [], 'card hold: nothing held before the card has answered');

	// a second change while the same read is in flight joins it, no second read
	on_event(m0, 'sim_refresh', { iccid: '8988228000019215531', imsi: '901405004427899' });
	eq(length(pending), 1, 'card hold: a change during the read waits for it');

	pending[0](answer);
	eq(holds, [ 900, 900 ], 'card hold: both waiting changes get the hold once the card says IPAe');

	// known now: the next change holds at once, without asking again
	on_event(m0, 'sim_refresh', { iccid: '8988239000159847435', imsi: '901289028893951' });
	eq(length(pending), 1, 'card hold: the answer is kept for the modem');
	eq(length(holds), 3, 'card hold: ...and used straight away');
	eq(hd.status().modems.m0.euicc?.ipa, 'ipae', 'card hold: status reports what the card said');
})();

// ...and a card that is NOT run by its own IPA gets no hold
(function() {
	let on_event = null, holds = [];

	let hd = daemon_mod.create({
		timing: TIMING,
		deps: {
			transport_open: () => null,
			load_qmi: () => ({
				modem: { create: (o) => {
					on_event = o.deps.on_event;
					return { start: () => null, stop: () => null, state: 'REGISTERING',
					         recovery: { hold_for_card: (secs, why) => push(holds, secs) } };
				} },
				context: { create: (o) => ({ state: 'IDLE', up: (cb) => cb?.(null, {}),
				                             down: (cb) => cb?.(), attach: () => null,
				                             detach: () => null }) },
			}),
			card_euicc_info: (m, cb) => cb({ sgp32: true, ipae_supported: true, svn: '2.5.0', ipa: 'ipad' }),
			log: () => null, emit_event: () => null,
			kick_interface: () => null, renew_interface: () => null, down_interface: () => null,
			iface_status: (iface, cb) => cb({ up: false }),
			datapath_fx: dpfx, read_config: () => ({}),
			resolve_modem_device: (cfg) => cfg.device, resolve_netdev: () => 'wwan0',
			learn_device: () => null, learn_modem_path: () => null,
		},
	});

	hd.apply_config(config.parse({ network: { m0: { '.type': 'wwand_modem', device: '/dev/mock0' } } }));

	let m0 = { id: 'm0' };

	on_event(m0, 'sim_refresh', { iccid: '8988228000019215531', imsi: '901405004427899' });
	on_event(m0, 'sim_refresh', { iccid: '8988239000159847435', imsi: '901289028893951' });
	eq(holds, [], 'card hold: a card served by the device IPA (IPAd) gets none');
})();

// --- sim_refresh: a changed subscription drops the stale session --------------
//
// An eSIM profile switch or a card swap leaves the running context dialled with
// the PREVIOUS subscription's PDP session. The daemon knew — `sim_refresh`
// carries the new identity — and nothing listened, so the data path stayed up
// carrying nothing until somebody pressed Reconnect (patrakov on a Fibocom,
// OpenWrt forum 2026-09-22; the tail of ddimension/wwand#35).
//
// What must NOT happen is equally load-bearing: a re-read of the SAME card, or
// the first read of a modem, must leave a healthy session alone. And the
// mid-dial context must be dropped AND restarted — not skipped, because it may
// already hold a bearer, and not left to the `down` event, because one backend
// does not send one.
(function() {
	let sr_on_event = null;
	let sr_downs = [];

	let sd = daemon_mod.create({
		timing: TIMING,
		deps: {
			transport_open: () => null,
			load_qmi: () => ({
				modem: { create: (o) => {
					sr_on_event = o.deps.on_event;
					return { start: () => null, stop: () => null };
				} },
				context: { create: (o) => ({ state: 'IDLE', up: (cb) => cb?.(null, {}),
				                             down: (cb) => cb?.(), attach: () => null,
				                             detach: () => null }) },
			}),
			log: () => null,
			emit_event: () => null,
			kick_interface: () => null,
			renew_interface: () => null,
			down_interface: () => null,
			iface_status: (iface, cb) => cb({ up: false }),
			datapath_fx: dpfx,
			read_config: () => ({}),
			resolve_modem_device: (cfg) => cfg.device,
			resolve_netdev: () => 'wwan0',
			learn_device: () => null,
			learn_modem_path: () => null,
		},
	});

	sd.apply_config(config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/mock0' },
		m1: { '.type': 'wwand_modem', device: '/dev/mock1' },
		wanA: { '.type': 'interface', proto: 'wwand', modem: 'm0' },
		wanB: { '.type': 'interface', proto: 'wwand', modem: 'm0' },
		wanC: { '.type': 'interface', proto: 'wwand', modem: 'm1' },
	} }));

	// down() goes IDLE, as every real context does — without that the stub
	// would take a second drop for the same session
	let arm = (name, state, wanted) => {
		let c = sd.contexts[name].ctx;
		c.state = state;
		// the retry path reads the modem through the context; REGISTERING is
		// what a modem looks like just after its card was power-cycled, which
		// is exactly when this fires
		c.modem = { state: 'REGISTERING', id: 'm0' };
		c.down = (cb) => { push(sr_downs, name); c.state = 'IDLE'; cb?.(); };
		sd.contexts[name].wanted = wanted ?? true;
	};

	// wanA is carrying traffic; wanB is MID-DIAL, which is not the same as
	// "holds nothing" — MBIM sets its activated flag before it queries the IP
	// configuration (context_mbim.uc:393-394) and NCM before it reads its own
	// (context_ncm.uc:756). wanC belongs to the other modem.
	arm('wanA', 'CONNECTED');
	arm('wanB', 'ACTIVATING');
	arm('wanC', 'CONNECTED');

	let m0 = { id: 'm0' };

	// the FIRST identity this modem ever reported: there is nothing to compare
	// it against, and a modem coming up must not tear down what it just built
	sr_on_event(m0, 'sim_refresh', { iccid: '8949000000000000001', imsi: '262011111111111' });
	eq(sr_downs, [], 'sim_refresh: the first identity of a modem is not a change');

	// ...and the same card answering again is a re-read, not a swap. Without
	// this the shared reapply tail — which emits on EVERY re-read, unlike the
	// MBIM path that filters — would drop a healthy session on a UIM refresh.
	sr_on_event(m0, 'sim_refresh', { iccid: '8949000000000000001', imsi: '262011111111111' });
	eq(sr_downs, [], 'sim_refresh: a re-read of the same card changes nothing');

	// a different card: every session on that modem belongs to a subscription
	// that is gone, whatever state the context reports
	sr_on_event(m0, 'sim_refresh', { iccid: '8949000000000000002', imsi: '262012222222222' });
	eq(sr_downs, [ 'wanA', 'wanB' ], 'sim_refresh: a changed card drops every wanted session');
	eq(index(sr_downs, 'wanC'), -1, 'sim_refresh: another modem is not touched');

	// AND THE RECONNECT IS ACTUALLY ENTERED. This is the half the earlier
	// version left to an event that one backend does not send:
	// context_ncm.down() emits nothing when the activation had not set
	// `activated` yet (context_ncm.uc:901-904), so a mid-dial NCM context
	// would have been left IDLE and wanted with nothing scheduled.
	ok(sd.contexts.wanA.hold_timer != null, 'sim_refresh: the dropped session enters reconnect');
	ok(sd.contexts.wanB.hold_timer != null, 'sim_refresh: ...including the one that emitted no down event');
	eq(sd.contexts.wanC.hold_timer, null, 'sim_refresh: and the untouched modem is left alone');

	// a context nobody asked for has nothing to re-establish
	sd.contexts.wanA.wanted = false;
	sd.contexts.wanA.ctx.state = 'CONNECTED';
	let n = length(sr_downs);
	sr_on_event(m0, 'sim_refresh', { iccid: '8949000000000000003', imsi: '262013333333333' });
	eq(index(slice(sr_downs, n), 'wanA'), -1, 'sim_refresh: an unwanted context is not dropped');

	// the newest identity is the baseline, so a re-read of IT is quiet again
	let m = length(sr_downs);
	sr_on_event(m0, 'sim_refresh', { iccid: '8949000000000000003', imsi: '262013333333333' });
	eq(length(sr_downs), m, 'sim_refresh: the new card becomes the baseline');

	// A SECOND RETRY CHAIN IS A REAL STATE, not a hypothetical. schedule()
	// assigned over entry.retry_timer, and a dropped uloop handle still fires —
	// so anything calling retry_activate while a retry was already pending left
	// two chains walking one entry, both incrementing retry_n and both calling
	// ctx.up(). The modem-ready and adoption paths call it directly
	// (daemon.uc:1090,:1200) and this handler is a third.
	let ups = 0;
	let rc = sd.contexts.wanC.ctx;

	rc.state = 'IDLE';
	rc.modem = { state: 'READY', id: 'm1' };
	rc.up = (cb) => { ups++; cb?.({ error: 'no-service' }); };
	sd.contexts.wanC.wanted = true;

	sd._retry_activate('wanC');          // one chain, retry scheduled, no hold
	sd._retry_activate('wanC');          // ...and a second caller lands on it

	uloop.timer(300, () => {
		// The separation is structural, not a lucky measurement: with
		// backoff_min 40 the shortest possible spacing is 40 ms, so ONE chain
		// cannot exceed 300/40 = 8 attempts in the window however fast the
		// host is, while two chains share one entry and roughly double it.
		// Measured here: 7 with the fix, 11-12 without. The bound sits at 9 —
		// above the ceiling for one chain, below the floor for two. Setting it
		// on the measured 7 would pass here and flake on a slower machine,
		// which is a worse test than none.
		ok(ups > 0, 'retry: the chain is running at all');
		ok(ups <= 9, sprintf('retry: one chain, not two (%d attempts in 300 ms)', ups));

		sd.shutdown();
	});
})();

// --- a re-enumerating modem is not a PPP-only device ------------------------
//
// A device coming back from a reset passes through a state where only its
// serial port has appeared. Reading that as a diagnosis told an NR7101 owner
// his QMI modem "looks like a PPP-only device, which wwand does not support"
// thirty-one seconds after wwand pulsed its reset GPIO — and seventeen seconds
// later the QMI channel answered and it came up normally (MassiPi,
// ddimension/wwand#40, 2026-09-23). `_had_modem` is the distinction: this
// control device was once ours.
(function() {
	let pd_logs = [];
	// m1 answers QMI to begin with, so its `_had_modem` is set the way the
	// daemon sets it — by actually building a modem — rather than by the test
	// reaching in. m0 is serial-only throughout: a genuine PPP stick.
	let m1_proto = 'qmi';

	let pd = daemon_mod.create({
		timing: TIMING,
		deps: {
			transport_open: () => null,
			load_qmi: () => ({
				modem: { create: () => ({ start: () => null, stop: () => null }) },
				context: { create: () => ({ state: 'IDLE', up: (cb) => cb?.(null, {}),
				                            down: (cb) => cb?.(), attach: () => null,
				                            detach: () => null }) },
			}),
			log: (l, m) => push(pd_logs, m),
			emit_event: () => null,
			kick_interface: () => null, renew_interface: () => null,
			down_interface: () => null,
			iface_status: (iface, cb) => cb({ up: false }),
			datapath_fx: dpfx,
			read_config: () => ({}),
			resolve_control: (cfg) => (cfg.device == '/dev/mock1')
				? (m1_proto == 'qmi'
					? { protocol: 'qmi', device: '/dev/mock1', tty: null, netdev: null }
					: m1_proto == 'gone'
					? { protocol: 'ppp', device: null, tty: null, netdev: null }
					: { protocol: 'ppp', device: null, tty: '/dev/ttyUSB2', netdev: null })
				: { protocol: 'ppp', device: null, tty: '/dev/ttyUSB9', netdev: null },
			resolve_modem_device: (cfg) => cfg.device,
			resolve_netdev: () => 'wwan0',
			learn_device: () => null, learn_modem_path: () => null,
		},
	});

	pd.apply_config(config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/mock0' },
		m1: { '.type': 'wwand_modem', device: '/dev/mock1' },
		wan0: { '.type': 'interface', proto: 'wwand', modem: 'm0' },
		wan1: { '.type': 'interface', proto: 'wwand', modem: 'm1' },
	} }));

	// THE LOG, not the note: apply_config runs start_modem twice and the second
	// pass rebuilds the entry, so the note is a poor witness here.
	let said = (who, what) => length(filter(pd_logs,
		(l) => index(l, sprintf('modem %s:', who)) == 0 && index(l, what) >= 0)) > 0;

	ok(said('m0', 'PPP-only device'),
		'ppp: a modem that never spoke anything else is diagnosed as PPP-only');
	ok(pd.modems.m1._had_modem == true,
		'ppp: ...while driving m1 once is what sets _had_modem');

	// m1's modem is now gone and it comes back showing only its serial port —
	// the half-enumerated state after a reset pulse. hotplug is the real
	// rebuild path for that; a config reload would run stop_modem first and
	// delete the entry, which is not what a re-enumerating device does.
	pd_logs = [];
	m1_proto = 'ppp';
	pd.modems.m1.modem = null;
	pd.hotplug('add', 'cdc-wdm0');

	ok(said('m1', 'has been driven before'),
		'ppp: a modem we have driven is re-enumerating, not a PPP stick');
	ok(!said('m1', '(ppp), no rich control interface'),
		'ppp: ...and is not announced as one');
	ok(said('m0', '(ppp), no rich control interface'),
		'ppp: while the one we never drove is still read as what it presents');

	// ...AND THE WAIT IS BOUNDED. `_had_modem` is about the config entry, not
	// the hardware on the port: swap the QMI stick for a serial one and it
	// still says yes. A device that is STILL serial-only long after the
	// enumeration window is what it presents.
	pd_logs = [];
	pd.modems.m1._ppp_since = time() - 600;
	pd.modems.m1.modem = null;
	pd.hotplug('add', 'cdc-wdm0');

	ok(said('m1', '(ppp), no rich control interface'),
		'ppp: past the settle window it is read as what it presents after all');
	ok(!said('m1', 'has been driven before'),
		'ppp: ...and stops being called a re-enumeration');

	// ...and a spell ENDS when the device leaves, so the next one gets its own
	// window rather than inheriting an expired timestamp.
	pd_logs = [];
	m1_proto = 'gone';
	pd.hotplug('add', 'cdc-wdm0');
	eq(pd.modems.m1._ppp_since, null, 'ppp: a device that leaves ends the serial-only spell');

	m1_proto = 'ppp';
	pd.hotplug('add', 'cdc-wdm0');
	ok(said('m1', 'has been driven before'),
		'ppp: ...so the next re-enumeration is waited on again');

	pd.shutdown();
})();

// --- esim_ready bring-up refresh ---------------------------------------------
// A second, fully stubbed daemon: the modem stub's create() captures the
// on_event binding (the esim_ready handler), and the ubus-facing modem_esim is
// overridden with a fake — the chain under test is the handler itself: the
// 3 s defer, the modem.at gate, the eUICC-active slot filter, the physical
// slot hand-through, and the once-per-object refresh gate.
let ed_on_event = null;
let es_ops = [];

let ed = daemon_mod.create({
	timing: TIMING,
	deps: {
		transport_open: () => null,
		load_qmi: () => ({
			modem: {
				create: (o) => {
					ed_on_event = o.deps.on_event;
					return { start: () => null, stop: () => null };
				},
			},
			context: {
				create: (o) => ({ state: 'IDLE', up: (cb) => cb?.(null, {}),
				                  down: (cb) => cb?.(), attach: () => null, detach: () => null }),
			},
		}),
		log: (level, msg) => null,
		emit_event: (type, data) => null,
		kick_interface: (iface) => null,
		renew_interface: (iface) => null,
		down_interface: (iface) => null,
		iface_status: (iface, cb) => cb({ up: false }),
		datapath_fx: dpfx,
		read_config: () => config.parse({ network: {
			m0: { '.type': 'wwand_modem', device: '/dev/mock0' },
			wan: { '.type': 'interface', proto: 'wwand', modem: 'm0' },
		} }),
		resolve_modem_device: (cfg) => cfg.device,
		resolve_netdev: (cfg, device) => 'wwan0',
		learn_device: (iface, l3) => null,
		learn_modem_path: (section, dev) => null,
	},
});

ed.apply_config(config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/mock0' },
	wan: { '.type': 'interface', proto: 'wwand', modem: 'm0' },
} }));

let es_modem = {
	id: 'm0',
	at: { send: (cmd, cb) => cb(null, { lines: [ 'OK' ] }) },
	slot_status: (cb) => cb(null, [ { physical: 2, active: true, is_euicc: true,
		eid: '89000000000000000000000000000000', iccid: null } ]),
	stop: () => null,   // daemon.shutdown() calls it
};

ed.modems.m0.modem = es_modem;   // swap in the stub after the wiring ran

// override the ubus-facing modem_esim with a recorder — the handler's logic
// (defer/gates/slot) is the unit under test, not the ES10c transport
ed.modem_esim = (ref, op, params, cb) => {
	push(es_ops, { op: op, slot: params?.slot });
	if (op == 'eid')
		return cb(null, { eid: '89000000000000000000000000000000' });
	if (op == 'profiles')
		return cb(null, { profiles: [ { iccid: 'x' } ] });
	cb({ error: 'unexpected_op' });
};

ed_on_event(es_modem, 'esim_ready', { eslots: [] });

uloop.timer(3200, () => {
	eq(length(es_ops), 2, 'esim_ready: eid + profiles ops ran');
	eq(es_ops[0], { op: 'eid', slot: 2 }, 'esim_ready: eid op on the ACTIVE eUICC slot (2, not hardcoded 1)');
	eq(es_ops[1].op, 'profiles', 'esim_ready: profiles op second');
	eq(es_modem.esim_info?.eid, '89000000000000000000000000000000', 'esim_ready: eid read into esim_info');
	eq(length(es_modem.esim_info?.profiles), 1, 'esim_ready: profiles read');

	// once-per-object gate: a second event must not re-run the refresh
	let n = length(es_ops);
	ed_on_event(es_modem, 'esim_ready', { eslots: [] });
	uloop.timer(50, () => {
		eq(length(es_ops), n, 'esim_ready: _esim_refreshed gate — refresh once per object');
		ed.shutdown();
		// the main daemon instance keeps arming its own timers — end the loop
		// explicitly, else this second run never drains
		uloop.end();
	});
});

// --- dhcpv6 subinterface gate -------------------------------------------------
// The RNDIS v6 model applies to EVERY AT-driven NCM datapath: the E3372H on
// huawei_cdc_ncm shows the same kernel_ra addresses on the parent netdev
// (HW-observed 2026-08-30). A context 'up' from such a datapath must trigger
// ensure_wan6 like rndis_host does; a v4-only PDP never qualifies.
let wan6_calls = [];
let w6_on_event = null;

let w6 = daemon_mod.create({
	timing: TIMING,
	deps: {
		load_qmi: () => ({
			modem: { create: (o) => ({
				start: () => null,
				stop: () => null,
				note_connect_success: () => null,
				datapath: { backend: 'huawei_cdc_ncm' },
			}) },
			context: { create: (o) => {
				w6_on_event = o.deps.on_event;
				return {
					state: 'IDLE',
					modem: o.modem,
					config: { pdp_type: o.config.pdp_type },
					up: (cb) => cb?.(null, {}),
					down: (cb) => cb?.(),
					attach: () => null,
					detach: () => null,
				};
			} },
		}),
		log: (level, msg) => null,
		emit_event: (type, data) => null,
		kick_interface: (iface) => null,
		renew_interface: (iface) => null,
		down_interface: (iface) => null,
		iface_status: (iface, cb) => cb({ up: false }),
		ensure_wan6: (parent, pdp) => push(wan6_calls, parent + ':' + pdp),
		datapath_fx: dpfx,
		read_config: () => config.parse({ network: {
			m0: { '.type': 'wwand_modem', device: '/dev/mock0' },
			wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'a', pdp_type: 'ipv4v6' },
		} }),
		resolve_modem_device: (cfg) => cfg.device,
		resolve_netdev: (cfg, device) => 'wwan0',
	},
});

w6.apply_config(config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/mock0' },
	wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'a', pdp_type: 'ipv4v6' },
} }));

ok(w6_on_event != null && w6.contexts.wan.ctx != null, 'wan6 gate: context wired');

// AFTER THE LOOP TURNS, both of them. ensure_wan6 is deferred by a tick and
// confirmed on a second reading (daemon.uc), so the positive case has nothing
// to see yet at this point — and the negative case would report "not called"
// before anything had a chance to call it, which is not the same statement.
w6_on_event(w6.contexts.wan.ctx, 'up', {});

uloop.timer(900, () => {
	ok(index(wan6_calls, 'wan:ipv4v6') >= 0,
		'wan6 gate: huawei_cdc_ncm context up -> dhcpv6 subinterface ensured');

	// v4-only PDP: the same datapath must NOT trigger ensure_wan6
	wan6_calls = [];
	w6.contexts.wan.ctx.config.pdp_type = 'ipv4';
	w6_on_event(w6.contexts.wan.ctx, 'up', {});

	uloop.timer(900, () => {
		eq(length(wan6_calls), 0, 'wan6 gate: a v4-only PDP never qualifies');
		w6.shutdown();
	});
});

uloop.run();
// --- option mcc/mnc on a modem whose init does not write it ------------------
// The QMI init sets the manual PLMN itself; MBIM and NCM never did — an
// FM350-GL configured for 262/01 stayed automatic on 262/02 (2026-12-01). The
// first registration takes it through the network selection (here its AT
// path, whose read-back guard decides), once per modem object.
(() => {
	let sent = [], hook = null, refuse = false, held = null;
	let plmn_warns = (d) => length(filter(d.status().modems.m0.config_warnings ?? [], (x) => x.check == 'network_selection'));
	let mk = (proto, mnc) => {
		let fake = {
			modem: { create: (o) => {
				hook = o.deps.on_event;
				return { id: o.id, state: 'READY', config: o.config, protocol: proto,
				         start: () => null, stop: () => null, note_connect_success: () => null,
				         with_nas: (cb) => cb(null),
				         at: { send: (cmd, cb) => {
					push(sent, cmd);
					if (refuse && index(cmd, 'AT+COPS=1') == 0)
						return cb({ error: 'ERROR' }, null);
					// held: the answer comes when the test says so, as a
					// real manual COPS answers only once the modem moved
					if (held && index(cmd, 'AT+COPS=1') == 0)
						return push(held, cb);
					cb(null, { lines: (cmd == 'AT+COPS?') ? [ '+COPS: 0,2,"26202",7' ] : [] });
				} } };
			} },
			context: { create: (o) => ({ state: 'IDLE', name: o.name, modem: o.modem, config: o.config,
			                             down: (cb) => cb ? cb() : null, modem_event: () => null }) },
		};
		let d = daemon_mod.create({ timing: { ...TIMING, cfg_plmn_unreg_ms: 20 }, deps: { log: () => null,
			load_qmi: () => fake, load_mbim: () => fake } });

		d.apply_config(config.parse({ network: {
			m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: proto, mcc: '262', mnc: mnc ?? '01' },
		} }));
		return d;
	};

	let d = mk('mbim');
	sent = [];
	hook(d.modems.m0.modem, 'registered', {});
	ok(index(sent, 'AT+COPS=1,2,"26201"') >= 0, 'cfg plmn: an MBIM modem gets the configured PLMN, MNC width kept');
	let n = length(filter(sent, (c) => index(c, 'AT+COPS=1') == 0));
	hook(d.modems.m0.modem, 'registered', {});
	eq(length(filter(sent, (c) => index(c, 'AT+COPS=1') == 0)), n,
		'cfg plmn: ...once per modem, not at every registration');

	// another card starts the selection over: the FM350 came back in
	// automatic selection after a slot switch (2026-12-02), so the next
	// registration applies the configured PLMN again
	hook(d.modems.m0.modem, 'sim_refresh', { iccid: '8988228000019215531', imsi: '901405004427899' });
	hook(d.modems.m0.modem, 'sim_refresh', { iccid: '8948010020000000001', imsi: '260010000000001' });
	hook(d.modems.m0.modem, 'registered', {});
	eq(length(filter(sent, (c) => index(c, 'AT+COPS=1') == 0)), n + 1,
		'cfg plmn: ...and again after a card change');
	d.shutdown();

	d = mk('qmi');
	sent = [];
	hook(d.modems.m0.modem, 'registered', {});
	eq(filter(sent, (c) => index(c, 'COPS') >= 0), [], 'cfg plmn: a QMI modem is left to its own init');
	d.shutdown();

	// ...unless its init's selection did not move it: the ZTE MF286D stayed on
	// 222/01 after the QMI write, AT+COPS=1 moved it (wwand#4, 2026-12-29)
	d = mk('qmi');
	sent = [];
	d.modems.m0.modem.reg = { registration: 1, radio_ifs: [ 8 ], plmn: { mcc: 262, mnc: 2 } };
	hook(d.modems.m0.modem, 'registered', {});
	eq(filter(sent, (c) => index(c, 'COPS') >= 0), [ 'AT+COPS=1,2,"26201"' ],
		'cfg plmn: a QMI modem registered off the configured PLMN gets the AT selection');
	hook(d.modems.m0.modem, 'registered', {});
	eq(length(filter(sent, (c) => index(c, 'AT+COPS=1') == 0)), 1,
		'cfg plmn: ...once per modem object');
	d.shutdown();

	d = mk('qmi');
	sent = [];
	d.modems.m0.modem.reg = { registration: 1, radio_ifs: [ 8 ], plmn: { mcc: 262, mnc: 1 } };
	hook(d.modems.m0.modem, 'registered', {});
	eq(filter(sent, (c) => index(c, 'COPS') >= 0), [], 'cfg plmn: ...and none on the configured PLMN');
	d.shutdown();

	// while the AT selection runs, a registration is the modem moving under
	// it: noted, not handled; the answer settles it. A card change meanwhile
	// gives the new card its own try; a 3-digit MNC keeps its width
	held = [];
	d = mk('qmi', '001');
	sent = [];
	let m = d.modems.m0.modem;
	m.reg = { registration: 1, radio_ifs: [ 8 ], plmn: { mcc: 262, mnc: 2 } };
	hook(m, 'registered', {});
	eq(filter(sent, (c) => index(c, 'COPS') >= 0), [ 'AT+COPS=1,2,"262001"' ],
		'cfg plmn (QMI, held): the AT selection with the MNC width kept');
	ok(m._cfg_plmn_busy === true, 'cfg plmn (QMI, held): busy while it runs');
	eq(plmn_warns(d), 0, 'cfg plmn (QMI, held): no "refuses" warning while it runs');
	hook(m, 'registered', {});
	eq(length(held), 1, 'cfg plmn (QMI, held): a registration meanwhile sends nothing more');
	m.reg = { registration: 1, radio_ifs: [ 8 ], plmn: { mcc: 262, mnc: 1 } };
	hook(m, 'sim_refresh', { iccid: '8988228000019215531', imsi: '901405004427899' });
	hook(m, 'sim_refresh', { iccid: '8948010020000000001', imsi: '262010000000001' });
	held[0](null, { lines: [] });
	ok(m._cfg_plmn_busy === false, 'cfg plmn (QMI, held): the answer for the old card ends that wait');
	m.reg = { registration: 1, radio_ifs: [ 8 ], plmn: { mcc: 262, mnc: 2 } };
	hook(m, 'registered', {});
	eq(length(filter(sent, (c) => index(c, 'AT+COPS=1') == 0)), 2,
		'cfg plmn (QMI, held): ...and the new card gets its own try');
	d.shutdown();
	held = null;

	// the AT selection refused: the warning says so, once
	refuse = true;
	d = mk('qmi');
	m = d.modems.m0.modem;
	m.reg = { registration: 1, radio_ifs: [ 8 ], plmn: { mcc: 262, mnc: 2 } };
	hook(m, 'registered', {});
	ok(m._cfg_plmn_busy === false, 'cfg plmn (QMI, refused): not busy after the answer');
	eq(plmn_warns(d), 1, 'cfg plmn (QMI, refused): the network_selection warning stands');
	d.shutdown();
	refuse = false;

	// a selection the modem refuses is tried at the next registration, but
	// not forever: each try is a re-registration
	refuse = true;
	d = mk('mbim');
	sent = [];
	for (let i = 0; i < 5; i++)
		hook(d.modems.m0.modem, 'registered', {});
	eq(length(filter(sent, (c) => index(c, 'AT+COPS=1') == 0)), 3,
		'cfg plmn: a refused selection is tried at most three times per modem');
	d.shutdown();
	refuse = false;

	// A MODEM THAT NEVER REGISTERS still gets it: the FM350-GL sat in manual
	// mode with no PLMN after a cold start and registered nowhere until the
	// selection was written (J3455, 2026-12-30). Still REGISTERING after the
	// wait (20 ms here) -> the selection goes out without a registration.
	let spin = (ms) => { uloop.timer(ms, () => uloop.end()); uloop.run(); };
	d = mk('mbim');
	m = d.modems.m0.modem;
	sent = [];
	m.state = 'REGISTERING';
	hook(m, 'state', { state: 'REGISTERING' });
	spin(60);
	ok(index(sent, 'AT+COPS=1,2,"26201"') >= 0, 'cfg plmn (unregistered): written after the wait');
	ok(m._cfg_plmn_done === true, 'cfg plmn (unregistered): ...and settled, so the registration does not repeat it');
	hook(m, 'registered', {});
	eq(length(filter(sent, (c) => index(c, 'AT+COPS=1') == 0)), 1,
		'cfg plmn (unregistered): the registration that follows sends nothing more');
	d.shutdown();

	// a modem that registers within the wait takes the usual path, once
	d = mk('mbim');
	m = d.modems.m0.modem;
	sent = [];
	m.state = 'REGISTERING';
	hook(m, 'state', { state: 'REGISTERING' });
	m.state = 'READY';
	hook(m, 'state', { state: 'READY' });
	hook(m, 'registered', {});
	spin(60);
	eq(length(filter(sent, (c) => index(c, 'AT+COPS=1') == 0)), 1,
		'cfg plmn (registers in time): one selection, from the registration');
	d.shutdown();

	// QMI and an unconfigured modem: no timer at all
	d = mk('qmi');
	m = d.modems.m0.modem;
	sent = [];
	m.state = 'REGISTERING';
	hook(m, 'state', { state: 'REGISTERING' });
	spin(60);
	eq(filter(sent, (c) => index(c, 'COPS') >= 0), [], 'cfg plmn (unregistered): a QMI modem is left to its own init');
	d.shutdown();
})();

// --- a held modem is not dialled, parked or not; one that cannot be held says so
// After a non-destructive restart the modem registers again and the still-up
// interface is ADOPTED — through retry_activate, which knew nothing of the
// hold: a modem waiting for its remote SIM dialled on its own card. And a
// modem whose backend has no radio switch cannot be held at all: every park
// attempt answers unsupported, said once, and the status says the radio is on.
(() => {
	let logs = [], ups = 0, hook = null, why = 'rsim: waits for its remote SIM';
	let mk = (modem_extra) => {
		let fake = {
			modem: { create: (o) => {
				hook = o.deps.on_event;
				return { id: o.id, state: 'READY', config: o.config, start: () => null, stop: () => null,
				         note_connect_success: () => null, ...(modem_extra ?? {}) };
			} },
			context: { create: (o) => ({ state: 'IDLE', name: o.name, modem: o.modem, config: o.config,
			                             down: (cb) => cb ? cb() : null, up: (cb) => { ups++; },
			                             modem_event: () => null }) },
		};
		let d = daemon_mod.create({ timing: TIMING, deps: {
			log: (l, m) => push(logs, m), load_qmi: () => fake,
			plugins: [ { name: 'rsim', options: [], mod: { create: () => ({
				radio_hold: (ref) => (why && ref == 'm0') ? substr(why, 6) : null }) } } ],
			kick_interface: () => null, down_interface: () => null,
			iface_status: (i, cb) => cb({ up: true, pending: false, autostart: true }),
		} });

		d.apply_config(config.parse({ network: {
			m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
			wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
		} }));
		d.esim_guard('m0', 'enable');   // loads the plugins
		d.contexts.wan.wanted = true;
		return d;
	};

	// no radio switch at all (an NCM modem without an AT port answers the
	// same through set_opmode, below)
	let d = mk();

	ups = 0;
	hook(d.modems.m0.modem, 'registered', {});
	eq(ups, 0, 'held, restart: the still-up interface is not adopted into a dial on the modem\'s own card');
	ok(d.contexts.wan.retry_timer != null, 'held: ...it waits for the hold to end instead');

	why = null;
	d.contexts.wan.retry_timer?.cancel();
	d.contexts.wan.retry_timer = null;
	ups = 0;
	d.contexts.wan.ctx.state = 'IDLE';
	d._retry_activate('wan');
	eq(ups, 1, 'held: once nothing holds the radio, the interface is dialled');
	d.shutdown();

	// ...and that modem cannot be held: said once, and in the status
	why = 'rsim: waits for its remote SIM';
	logs = [];
	d = mk();
	hook(d.modems.m0.modem, 'registered', {});
	hook(d.modems.m0.modem, 'registered', {});
	d._plugin_radio('m0', false, () => null);
	eq(length(filter(logs, (l) => index(l, 'cannot be switched off') >= 0)), 1,
	   'unholdable: said once per modem, not per attempt');
	eq(d.status().modems.m0.radio_hold_error, 'cannot hold this modem (its backend has no radio switch)',
	   'unholdable: the status says the radio is on although held');
	d.shutdown();

	// a backend whose set_opmode answers unsupported (NCM without an AT port)
	logs = [];
	d = mk({ set_opmode: (mode, cb) => cb({ error: 'unsupported', detail: 'no at channel' }) });

	let res = [];

	d._plugin_radio('m0', false, (e) => push(res, e?.error));
	d._plugin_radio('m0', false, (e) => push(res, e?.error));
	eq(res, [ 'unsupported', 'unsupported' ], 'unholdable (set_opmode): every attempt is answered unsupported');
	eq(length(filter(logs, (l) => index(l, 'cannot be switched off') >= 0)), 1,
	   'unholdable (set_opmode): ...said once');
	eq(d.status().modems.m0.radio_hold_error, 'cannot hold this modem (no at channel)',
	   'unholdable (set_opmode): the status names why');

	why = null;
	eq(d.status().modems.m0.radio_hold_error, null, 'unholdable: nothing to report once nothing holds it');
	d.shutdown();
})();

// --- deps.retry_sim / deps.reader_card: the plugin hooks around a reader card -
// The two deps a card-serving plugin needs: resume a modem that stopped for
// want of the card once the plugin made it usable (its PIN was entered), and
// publish that card's identity — the modem's own reads cannot see it (it
// never appears in its UIM slots), sim.uc adopts the published one instead.
(() => {
	let pd = null, resumed = 0;
	let fake = {
		modem: { create: (o) => ({
			id: o.id, state: 'SIM_BLOCKED', config: o.config,
			retry_sim: () => { resumed++; return true; },
			start: () => null, stop: () => null,
		}) },
		context: { create: (o) => ({ state: 'IDLE', name: o.name, modem: o.modem, config: o.config,
		                             down: (cb) => cb ? cb() : null, status: () => ({ state: 'IDLE' }) }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: { log: () => null, load_qmi: () => fake,
		giveups_file: '/tmp/test-giveups-pincard.json', admin_downs_file: '/tmp/test-admin-pincard.json',
		plugins: [ { name: 'cap', options: [], mod: { create: (dd) => { pd = dd; return {}; } } } ] } });

	d.apply_config(config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a' },
	} }));
	d.esim_guard('m0', 'enable');   // loads the plugins
	let m = d.modems.m0.modem;

	ok(type(pd?.retry_sim) == 'function', 'retry_sim: a plugin dep');
	ok(type(pd?.reader_card) == 'function', 'reader_card: a plugin dep');

	eq(pd.retry_sim('m0'), true, 'retry_sim: the modem resumed from its SIM step');
	eq(resumed, 1, 'retry_sim: ...by its own retry_sim, the backends\'');
	eq(pd.retry_sim('m9'), false, 'retry_sim: no such modem -> false');

	delete m.retry_sim;
	eq(pd.retry_sim('m0'), false, 'retry_sim: a backend without it (NCM) -> false, not a crash');

	eq(pd.reader_card('m0', { iccid: 8944, imsi: null }), true, 'reader_card: published for a modem of ours');
	eq(m.reader_card, { iccid: '8944', imsi: null }, 'reader_card: ...normalized onto the modem object sim.uc reads');
	pd.reader_card('m0', { imsi: '204083209110281' });
	eq(m.reader_card, { iccid: null, imsi: '204083209110281' }, 'reader_card: a partial identity, null where unknown');
	eq(pd.reader_card('m9', { iccid: '8944' }), false, 'reader_card: no such modem -> false');
	pd.reader_card('m0', null);
	eq(m.reader_card, null, 'reader_card: withdrawn when the session ends');

	d.shutdown();
	unlink('/tmp/test-giveups-pincard.json');
	unlink('/tmp/test-admin-pincard.json');
})();

// --- option lowpower: park the radio when nothing on this modem is up --------
// For battery and solar installs. Two things make it dangerous if done naively,
// and both are asserted: it must fire only on an OPERATOR down (a transient
// loss keeps the interface up by design and is exactly when the radio must
// stay on), and only when no OTHER context of the same modem still wants up —
// two interfaces commonly share one modem.
(() => {
	let ops = [];
	let lp_events = {};
	let mk = (lp, plugins) => {
		let fake = {
			modem: { create: (o) => (lp_events[o.id] = o.deps?.on_event, {
				id: o.id, state: 'READY', config: o.config,
				start: () => null, stop: () => null,
				// mirrors the real set_opmode: it is the SUCCESSFUL write that
				// records the parked state, and the supervisors read that flag
				set_opmode: function(mode, cb) {
					push(ops, o.id + ':' + mode);
					this.lowpower_parked = (mode == 'low_power');
					cb(null);
				},
			}) },
			context: { create: (o) => ({
				// the real context carries its modem, and activate() reads
				// `ctx.modem.state` before anything else — a fixture without it
				// cannot exercise the bring-up path at all
				state: 'CONNECTED', name: o.name, modem: o.modem,
				down: (cb) => cb ? cb() : null,
			}) },
		};
		let d = daemon_mod.create({ timing: TIMING,
			deps: { log: () => null, load_qmi: () => fake, plugins: plugins ?? [] } });
		d.apply_config(config.parse({ network: {
			m0:   { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi',
			        lowpower: lp },
			wanA: { '.type': 'interface', proto: 'wwand', modem: 'm0',
			        device: 'l3a', apn: 'a', pdp_type: 'ipv4' },
			wanB: { '.type': 'interface', proto: 'wwand', modem: 'm0',
			        device: 'l3b', apn: 'b', pdp_type: 'ipv4' },
		} }));
		return d;
	};

	// both interfaces want up; downing one must NOT park the shared radio
	let d = mk('1');
	for (let n, e in d.contexts)
		e.wanted = true;

	ops = [];
	d.context_down('wanA', () => null);
	eq(ops, [ ], 'lowpower: the other interface still wants the modem, radio stays on');

	// now the last one goes down too
	d.context_down('wanB', () => null);
	eq(ops, [ 'm0:low_power' ], 'lowpower: with nothing left up, the radio is parked');

	// ...and an ifup must WAKE it. Parking without a wake path is worse than
	// never parking: the radio is off, so activating would dial a modem that
	// cannot register, and the interface would stay down until something else
	// happened to power the radio back up.
	ops = [];
	d.context_up('wanA', () => null);
	eq(ops[0], 'm0:online', 'lowpower: an ifup on a parked modem wakes the radio first');

	// ...unless a plugin lent the modem's card to another modem: then the
	// radio is off on purpose, and waking it registers one IMSI twice
	{
		let held = true;
		let dh = mk('1', [ { name: 'rsim', options: [], mod: { create: () => ({
			radio_hold: (ref) => (held && ref == 'm0') ? 'lends its card to m1' : null }) } } ]);

		dh.esim_guard('m0', 'enable');   // loads the plugins
		for (let n, e in dh.contexts)
			e.wanted = true;
		dh.context_down('wanA', () => null);
		dh.context_down('wanB', () => null);

		let herr = null;

		ops = [];
		dh.context_up('wanA', (e) => { herr = e; });
		eq([ ops, herr?.error, herr?.detail ], [ [], 'radio_held', 'rsim: lends its card to m1' ],
		   'radio hold: an ifup does not wake a radio parked for a lent card, and says why');
		eq(dh.status().modems.m0.radio_held, 'rsim: lends its card to m1',
		   'radio hold: the status says why the radio is off, for the status pages');
		eq(dh.modems.m0.modem.radio_hold?.(), 'rsim: lends its card to m1',
		   'radio hold: the modem\'s init chain asks the plugins before it switches the radio on');

		// a modem re-initialised while its card is lent comes up online and
		// unparked: the bring-up is refused all the same, and a registration
		// switches the radio off again
		held = true;
		dh.modems.m0.modem.lowpower_parked = false;
		ops = [];
		herr = null;
		dh.context_up('wanA', (e) => { herr = e; });
		eq([ ops, herr?.error ], [ [], 'radio_held' ], 'radio hold: an unparked modem is not brought up either');

		lp_events.m0(dh.modems.m0.modem, 'registered', {});
		eq(ops, [ 'm0:low_power' ], 'radio hold: a registration while the card is lent parks the radio again');

		held = false;
		ops = [];
		dh.modems.m0.modem.lowpower_parked = true;
		dh.context_up('wanA', () => null);
		eq(ops[0], 'm0:online', 'radio hold: once the card is back, the ifup wakes it as before');
		eq(dh.status().modems.m0.radio_held, null, 'radio hold: ...and the status no longer says off');
	}

	// a plugin handing the radio back does not override `option lowpower`:
	// with no interface of the modem wanted up it stays parked
	{
		let pdeps = null;
		let dk = mk('1', [ { name: 'p', options: [], mod: { create: (d) => { pdeps = d; return {}; } } } ]);

		dk.esim_guard('m0', 'enable');   // loads the plugins
		for (let n, e in dk.contexts)
			e.wanted = false;
		dk.modems.m0.modem.lowpower_parked = true;

		let res = null;

		ops = [];
		pdeps.modem_radio('m0', true, (e, r) => { res = r; });
		eq([ ops, res?.kept_off ], [ [], 'lowpower' ], 'plugin wake: `option lowpower` with nothing up keeps the radio off');

		dk.contexts.wanA.wanted = true;
		ops = [];
		pdeps.modem_radio('m0', true, () => null);
		eq(ops, [ 'm0:online' ], 'plugin wake: ...with an interface wanted up it is woken');

		// ...and so it is for one the daemon gave up on while the card was
		// lent, which a registration re-arms (reconnect_on_register)
		dk.contexts.wanA.wanted = false;
		dk.contexts.wanA.reconnect_on_register = true;
		dk.modems.m0.modem.lowpower_parked = true;
		ops = [];
		pdeps.modem_radio('m0', true, () => null);
		eq(ops, [ 'm0:online' ], 'plugin wake: ...an interface waiting to be re-armed counts as wanted');

		// a plugin park no plugin holds any more is handed back by the tick
		dk.contexts.wanA.wanted = true;
		dk.modems.m0.modem.lowpower_parked = true;
		dk.modems.m0.modem._plugin_held = true;
		ops = [];
		dk._tick();
		eq([ ops, dk.modems.m0.modem._plugin_held ], [ [ 'm0:online' ], false ],
		   'plugin wake: a park nothing holds any more is released on the tick');

		// a wake that fails stays the daemon's, and the next tick tries again
		let real = dk.modems.m0.modem.set_opmode;

		dk.modems.m0.modem.set_opmode = (mode, cb) => { push(ops, 'fail:' + mode); cb({ error: 'qmi' }); };
		dk.modems.m0.modem.lowpower_parked = true;
		dk.modems.m0.modem._plugin_held = true;
		ops = [];
		dk._tick();
		eq([ ops, dk.modems.m0.modem._plugin_held ], [ [ 'fail:online' ], true ],
		   'plugin wake: a failed wake keeps the park the daemon\'s');
		dk.modems.m0.modem.set_opmode = real;
		ops = [];
		dk._tick();
		eq([ ops, dk.modems.m0.modem._plugin_held ], [ [ 'm0:online' ], false ],
		   'plugin wake: ...and the next tick wakes it');

		// the reconnect path does not dial a parked radio: it cannot
		// register, and every failed dial climbs the recovery ladder whose
		// cycles and resets end the park
		let ups = 0;
		let c = dk.contexts.wanA;

		c.wanted = true;
		c.ctx.state = 'IDLE';
		c.ctx.up = (cb) => { ups++; };
		dk.modems.m0.modem.lowpower_parked = true;
		dk._retry_activate('wanA');
		eq(ups, 0, 'reconnect: a parked radio is not dialled');
		ok(c.retry_timer != null, 'reconnect: ...it waits instead');
		c.retry_timer.cancel();
		c.retry_timer = null;

		dk.modems.m0.modem.lowpower_parked = false;
		dk._retry_activate('wanA');
		eq(ups, 1, 'reconnect: once it is on, it dials again');
	}

	// A HAND-BACK IS NOT A WAKE WHILE ANOTHER HOLD STANDS: a lent card coming
	// back must not wake a modem that is itself waiting for its remote SIM
	{
		let why = 'waits for its remote SIM';
		let pd = null;
		let dc = mk('0', [ { name: 'rsim', options: [], mod: { create: (d) => {
			pd = d;
			return { radio_hold: (ref) => (ref == 'm0') ? why : null };
		} } } ]);

		dc.esim_guard('m0', 'enable');   // loads the plugins
		dc.contexts.wanA.wanted = true;
		dc.modems.m0.modem.lowpower_parked = true;
		dc.modems.m0.modem._plugin_held = true;

		let res = null;

		ops = [];
		pd.modem_radio('m0', true, (e) => { res = e; });
		eq([ ops, res?.error, dc.modems.m0.modem._plugin_held ], [ [], 'radio_held', true ],
		   'hand-back: a modem another hold keeps off is not woken, and stays the daemon\'s park');

		why = null;
		ops = [];
		pd.modem_radio('m0', true, () => null);
		eq(ops, [ 'm0:online' ], 'hand-back: ...once nothing holds it, the hand-back wakes it');
	}

	// a modem still coming up must not be parked: its init chain sets the mode
	// online itself, and two writers on one setting is decided by timing
	let d3 = mk('1');
	for (let n, e in d3.contexts)
		e.wanted = true;
	d3.modems.m0.modem.state = 'INIT_SERVICES';

	ops = [];
	d3.context_down('wanA', () => null);
	d3.context_down('wanB', () => null);
	eq(ops, [ ], 'lowpower: a modem that is not READY is left alone');

	// and with the option off, nothing happens at all
	let d2 = mk('0');
	for (let n, e in d2.contexts)
		e.wanted = true;

	ops = [];
	d2.context_down('wanA', () => null);
	d2.context_down('wanB', () => null);
	eq(ops, [ ], 'lowpower: off by default, the radio is never parked');
})();


// --- a firmware protocol switch must not leave a pin that disarms recovery ---
//
// `option protocol` pins which protocol wwand uses to drive a modem. A pin that
// contradicts the driver wwand recognises is NOT inert: recovery.revoke_arming
// withdraws the permission to touch hardware for that modem, persistently. So a
// modem switched from QMI to MBIM while pinned to `qmi` comes back with its
// reset and power-cycle rungs silently disabled, and nothing says why.
//
// Cleared, not rewritten to the target: the option exists for a device wwand
// cannot classify ("leave on detect"), and the reason for the pin — detection
// failing on the OLD protocol — usually does not survive the switch. Raised in
// review on openwrt/luci#8917 (the Tools page carries a second control with the
// same label and issues this switch).
(() => {
	let cleared = [], switched = [];
	let fail = false;

	let fake = {
		modem: { create: (o) => ({
			id: o.id, state: 'READY', config: o.config,
			start: () => null, stop: () => null,
			note_connect_success: () => null, note_connect_failure: () => null,
			switch_protocol: (t, cb) => { push(switched, t); cb(fail ? { error: 'x' } : null, {}); },
		}) },
		context: { create: (o) => ({ state: 'IDLE', config: o.config, modem: o.modem,
					// part of the context contract (context.uc:1282); the
					// daemon tells a bound context when its modem is removed
					modem_event: () => null }) },
	};

	let mk = () => daemon_mod.create({ timing: TIMING, deps: {
		log: () => null, load_qmi: () => fake,
		clear_protocol_pin: (sec, target) => push(cleared, sec + ':' + target),
	} });

	let d = mk();
	d.apply_config(config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
	} }));

	d.modem_set_protocol('m0', 'mbim', () => null);
	eq(switched, [ 'mbim' ], 'setproto: the switch is issued');
	eq(cleared, [ 'm0:mbim' ],
		'setproto: ...and the now-stale pin is cleared, by uci SECTION name');

	// a switch that FAILED leaves the pin alone — it still describes reality
	cleared = []; switched = []; fail = true;
	let d2 = mk();
	d2.apply_config(config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
	} }));
	d2.modem_set_protocol('m0', 'mbim', () => null);

	eq(switched, [ 'mbim' ], 'setproto: the failing switch was attempted');
	eq(cleared, [], 'setproto: a failed switch does not touch the pin');
})();

// --- a throttled dial: no ladder climb, and the retry waits it out -----------
//
// The modem refuses every dial on an APN it holds back after network
// rejections until a back-off runs out (callend.throttled; context.uc sets
// err.throttled). Counted as a failure it would walk the recovery ladder into
// radio cycles and resets that cannot help (HW: the BG96 on 5.201 with an
// NB-IoT card on LTE-M, "PDN IPv4 call throttled", 8 failed attempts).
(() => {
	let climbed = 0, ups = 0, c = null, pending_thr = null;
	let LIST = [ { apn: 'Other', ipv4_s: 5, ipv6_s: null },
	             { apn: 'IoT.Example', ipv4_s: 120, ipv6_s: null } ];

	let fake = {
		modem: { create: (o) => ({
			id: o.id, state: 'READY', config: o.config,
			start: () => null, stop: () => null,
			note_connect_success: () => null,
			note_connect_failure: () => { climbed++; },
			// answered later, like the modem: held until the test releases it
			pdn_throttle: (cb) => { pending_thr = cb; },
		}) },
		context: { create: (o) => {
			c = { state: 'IDLE', name: o.name, modem: o.modem, config: o.config, deps: o.deps,
			      modem_event: () => null,
			      up: (cb) => { ups++; return cb({ error: 'x' }); },
			      down: (cb) => cb ? cb() : null };
			return c;
		} },
	};

	let d = daemon_mod.create({ timing: TIMING, deps: { log: () => null, load_qmi: () => fake } });

	d.apply_config(config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0',
		       device: 'l3a', apn: 'iot.example', pdp_type: 'ipv4' },
	} }));
	d.contexts.wan.wanted = true;

	c.deps.on_event(c, 'error', { stage: 'start_network', throttled: true,
		verbose: { type: 2, reason: 209 } });

	eq(climbed, 0, 'throttle: a throttled dial does not climb the recovery ladder');
	ok(d.contexts.wan.throttle?.querying, 'throttle: marked while the modem is asked, so no dial races the answer');
	ups = 0;
	d._retry_activate('wan');
	eq(ups, 0, 'throttle: ...and the retry does not dial meanwhile');

	pending_thr(LIST);
	eq(d.contexts.wan.throttle?.seconds, 120, 'throttle: the time left for THIS APN, matched case-insensitively');

	d._retry_activate('wan');
	eq(ups, 0, 'throttle: a known hold is waited out — the retry does not dial during the throttle');
	ok(d.contexts.wan.hold_timer != null,
		'throttle: the reconnect hold is DEFERRED past the throttle, not dropped — so a persistent failure after the throttle still gives the interface up (stays bounded)');
	eq(d.status().contexts.wan.throttle?.apn, 'iot.example', 'throttle: published on the interface status');

	let got = null;
	ups = 0;
	d.context_up('wan', (err) => { got = err; });
	eq([ got?.error, ups ], [ 'throttled', 0 ], 'throttle: netifd setup is answered without a dial');

	// an APN set that the modem does not list is not held by a stranger's entry
	d.contexts.wan.throttle = null;
	d.contexts.wan.cfg.apn = 'mine.example';
	c.deps.on_event(c, 'error', { stage: 'start_network', throttled: true, verbose: { type: 2, reason: 209 } });
	pending_thr(LIST);
	eq(d.contexts.wan.throttle?.seconds, null, 'throttle: an unlisted APN gets no time from another one');

	// no APN set (network default): the longest hold the modem reports
	d.contexts.wan.throttle = null;
	d.contexts.wan.cfg.apn = null;
	c.deps.on_event(c, 'error', { stage: 'start_network', throttled: true, verbose: { type: 2, reason: 209 } });
	pending_thr(LIST);
	eq(d.contexts.wan.throttle?.seconds, 120, 'throttle: the default APN takes the longest reported hold');

	// any other failure still counts
	c.deps.on_event(c, 'error', { stage: 'start_network', verbose: { type: 6, reason: 33 } });
	eq(climbed, 1, 'throttle: an ordinary rejection still climbs');

	// a session coming up ends it
	c.state = 'CONNECTED';
	c.deps.on_event(c, 'up', {});
	eq(d.contexts.wan.throttle, null, 'throttle: cleared once connected');
	d.contexts.wan.wanted = false;
	for (let n, e in d.contexts) { if (e.retry_timer) e.retry_timer.cancel(); if (e.hold_timer) e.hold_timer.cancel(); }
})();

// --- context_failed: an external prober drives the rungs it cannot reach -----
//
// L3 reachability is measured OUTSIDE (watchcat, mwan3, cron): with policy
// routing in play the source address and table are decided elsewhere, so a
// probe the daemon built itself would fail towards false alarms and tear down
// working sessions. What the daemon owns is the recovery ladder, and nothing
// external can drive it — `ifup` is a no-op on a live no_proto_task interface
// and `context_down` records operator intent, the opposite of what a prober
// means. See ddimension/wwand#13.
(() => {
	let climbed = 0, downs = 0;
	let ctxs = [];
	// the order events actually happen in, so a race between them is visible
	let seq = [];

	let fake = {
		modem: { create: (o) => ({
			id: o.id, state: 'READY', config: o.config,
			start: () => null, stop: () => null,
			note_connect_success: () => null,
			note_connect_failure: (done) => { climbed++; push(seq, 'climb'); done('opmode_cycle'); },
		}) },
		context: { create: (o) => {
			// forward-declared: the object's own `down` references it, and a
			// self-referencing `let` throws "Can't access lexical declaration
			// before initialization" — the ucode TDZ trap, hit here while
			// writing the very test that audits for it
			let c;

			c = { state: 'CONNECTED', name: o.name, modem: o.modem,
			      config: o.config,
			      /* Faithful to every real context (context.uc:1218,
			         context_mbim.uc, context_ncm.uc): the 'down' EVENT is emitted
			         BEFORE the callback runs. A fake that only flips state and
			         calls back cannot see an ordering bug, and this one did not —
			         the daemon's own down handler reconnects a still-wanted
			         context, so downing before the ladder climbs raced a redial
			         against the recovery rung. Found by audit, 2026-09-08. */
			      down: (cb) => {
			              downs++;
			              c.state = 'IDLE';
			              push(seq, 'down');
			              o.deps.on_event(c, 'down', { reason: 'admin' });
			              return cb ? cb() : null;
			      },
			      up: (cb) => { push(seq, 'up'); return cb(null); } };
			push(ctxs, c);
			return c;
		} },
	};

	let d = daemon_mod.create({ timing: { ...TIMING, failed_min_gap: 30 },
		deps: { log: () => null, load_qmi: () => fake } });

	d.apply_config(config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0',
		       device: 'l3a', apn: 'a', pdp_type: 'ipv4' },
	} }));

	d.contexts.wan.wanted = true;

	let got = null;
	d.context_failed('wan', 'probe', (err, res) => { got = err ?? res; });

	eq(downs, 1, 'failed: the live session is dropped so the redial is honest');
	eq(climbed, 1, 'failed: ...and it counts against the recovery ladder');
	eq(got.action, 'opmode_cycle', 'failed: the rung the ladder chose is reported back');

	// the ladder picks (and runs) its rung BEFORE anything tears the session
	// down, so no activation can start against a modem that is about to be
	// opmode-cycled, reset or power-cycled
	eq(seq[0], 'climb', 'failed: the rung is chosen before the teardown');
	eq(index(seq, 'down') > index(seq, 'climb'), true,
		'failed: ...and the redial cannot race the recovery it asked for');

	// `wanted` must survive: this is NOT an operator ifdown, and clearing it
	// would park the interface instead of reconnecting it — the exact thing
	// context_down does and this method exists to avoid
	eq(d.contexts.wan.wanted, true, 'failed: the context is still wanted');

	// This drives HARDWARE, so a stuck prober loop must not walk a healthy modem
	// to the reboot rung in a minute. A second call inside the window is refused
	// out loud rather than silently ignored.
	let again = null;
	d.context_failed('wan', 'probe', (err, res) => { again = err ?? res; });

	eq(climbed, 1, 'failed: a second call inside the window does not climb again');
	eq(again.throttled, true, 'failed: ...and the caller is told, not ignored');
	ok(again.retry_in > 0, 'failed: with how long to wait');

	// once the window has passed it counts again
	d.contexts.wan._failed_at -= 100;
	d.context_failed('wan', 'probe', (err, res) => null);
	eq(climbed, 2, 'failed: past the window it climbs once more');

	// The rate limit guards HARDWARE, so it must survive the very thing it
	// guards against causing: a rung that re-enumerates the modem tears the
	// contexts down (detach_modem keeps the entry, clears ctx) and the 30 s
	// retry re-binds them. A rebuild that dropped `_failed_at` reset the limit
	// on every recovery action — so a looping prober climbed the ladder as fast
	// as it could call. Found by audit, 2026-09-08.
	d.contexts.wan._failed_at -= 5;      // still well inside the window
	let stamp = d.contexts.wan._failed_at;

	// `ctx = null` with the entry kept is exactly the state detach_modem leaves
	// behind (daemon.uc: "centry.ctx = null" in the loop over self.contexts),
	// and it is what makes hotplug's rebind loop pick the context up again.
	// Modelled directly because detach_modem is a local, not part of the API.
	d.contexts.wan.ctx = null;
	d.hotplug('add', 'cdc-wdm0');

	ok(d.contexts.wan.ctx != null, 'failed: the context was re-bound');
	eq(d.contexts.wan._failed_at, stamp,
		'failed: the rate limit survives a modem detach + re-bind');

	// ...and so does the marker that says a cleared autostart is OUR doing.
	// Losing it let the next `registered` read our own down as an operator
	// ifdown and park the interface — reachable after a SIM block or a
	// hold-expiry give-up followed by a re-enumeration.
	//
	// It lives OUTSIDE the entry now, keyed by interface, because a reload
	// that cannot resolve an interface's modem produces no entry at all
	// (config.uc "references unknown modem") — and a carry-over has nothing
	// to carry from when there was no previous entry. Found by a full review,
	// 2026-09-19.
	d._our_downs.wan = 4711;
	d.contexts.wan.reconnect_on_register = true;

	d.contexts.wan.ctx = null;
	d.hotplug('add', 'cdc-wdm0');

	eq(d._our_downs.wan, 4711,
		'failed: our-down survives the re-bind, stamp and all');
	eq(d.contexts.wan.reconnect_on_register, true,
		'failed: and so does the give-up re-arm');

	// The limit has to follow a RELOAD. It is the knob an operator raises to
	// contain a prober stuck in a loop, and one that needs a daemon restart to
	// take effect is no use in exactly that moment — the daemon reload path
	// updates hold_max through a setter it has to remember, and this one was
	// not on that list. Read from globals in apply_config instead, which cannot
	// be forgotten. Found by audit, 2026-09-08.
	d.apply_config(config.parse({ network: {
		globals: { '.type': 'wwand_globals', failed_min_gap: '300' },
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0',
		       device: 'l3a', apn: 'a', pdp_type: 'ipv4' },
	} }));

	eq(d.failed_min_gap, 300, 'failed: a reload changes the rate limit');

	d.contexts.wan.wanted = true;
	d.contexts.wan._failed_at = time() - 60;   // past the OLD 30s, inside the new
	climbed = 0;

	let late = null;
	d.context_failed('wan', 'probe', (err, res) => { late = err ?? res; });

	eq(climbed, 0, 'failed: ...and the new value is what the next call is judged by');
	eq(late.throttled, true, 'failed: the caller is told the raised limit applies');

	// an unknown interface is an error, not a silent no-op
    let bad = null;
	d.context_failed('nosuch', 'probe', (err, res) => { bad = err ?? res; });
	eq(bad.error, 'no_such_context', 'failed: an unknown context is refused by name');

	// watchcat hands its script the interface as configured there: `@wan`
	// (netifd's alias form) or the L3 device — it refuses a bare logical
	// name (ddimension/wwand#71)
	d.modems.m0.netdev = 'wwand0';
	eq([ d.resolve_context('@wan'), d.resolve_context('wwand0') ], [ 'wan', 'wan' ],
		'resolve: the alias form and the L3 device name the same context');
	eq([ d.resolve_context('@'), d.resolve_context('@nosuch'), d.resolve_context('wwand9') ],
		[ null, null, null ], 'resolve: an empty or unknown alias and an unknown device are no context');

	// `@name` is an interface alias only, never a section; a section wins
	// over a device of its own name; a device two contexts share names none
	d.contexts.sec = { cfg: { interface: 'logical', modem: 'm0' } };
	eq([ d.resolve_context('@logical'), d.resolve_context('@sec') ], [ 'sec', null ],
		'resolve: the alias form resolves the interface, not a section of that name');
	eq(d.resolve_context('sec'), 'sec', 'resolve: a section name still wins');
	eq(d.resolve_context('wwand0'), null,
		'resolve: a device two contexts share is ambiguous — refused, not the first one');
	delete d.contexts.sec;
})();

// --- the outage state must survive EVERY rebuild, not just the normal one -----
//
// start_modem builds a fresh entry on each hotplug re-add and each 30 s
// waiting-modem retry, and there are THREE places it does so: the two early
// returns (device owned by another stack, control protocol unidentifiable) and
// the normal one. Only the normal one carried the outage markers.
//
// The unknown-protocol return is reachable exactly when it costs most. A device
// that re-appears after the ladder pulsed its reset spends a moment with its
// node present and no driver bound yet — which IS that path — so the rebuild
// --- hotplug 'remove' must enter the vanish state ----------------------------
//
// The remove branch only detached the modem: it set neither control_note nor
// waiting_since nor `vanished`, so the tick's re-check and the vanish
// escalation stayed disarmed and the modem was waited on passively forever. On
// NCM this is the ONLY removal path — no on_gone is wired there — so the
// recovery that the NR7101 incident produced could never fire at all.
//
// And the bound contexts were never told. Dropping `centry.ctx` releases only
// the daemon's HANDLE; the context object lives on with its monitor timers
// armed and its clients alive, polling a hub that was just closed.
// Found by a full review, 2026-09-19.
{
	let ctl = { device: '/dev/cdc-wdm0', protocol: 'qmi',
	            driver: 'qmi_wwan', netdev: 'wwan0' };
	let lost = [];
	let parsed2 = config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
		wwan0: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'web' },
	} });

	let d2 = daemon_mod.create({
		timing: { sync_retry: 1, settle: 1, sim_settle: 1, card_poll: 1,
		          reg_timeout: 500, backoff_min: 40, backoff_max: 60 },
		deps: {
			log: () => null,
			load_qmi: () => ({
				// ONE sequence for both objects: the order is the point. A
				// context told AFTER its modem was stopped is told too late —
				// its clients are already talking to a closed hub.
				modem: { create: () => ({ id: 'm0', start: () => null,
					stop: () => { push(lost, 'stop'); },
					note_connect_success: () => null,
					note_connect_failure: () => null, datapath: {} }) },
				context: { create: (o) => ({
					state: 'CONNECTED', config: o.config, modem: o.modem,
					modem_event: (ev) => push(lost, ev),
				}) },
			}),
			emit_event: () => null, kick_interface: () => null,
			renew_interface: () => null, down_interface: () => null,
			iface_status: (i, cb) => cb({ up: false }),
			datapath_fx: null, read_config: () => parsed2,
			resolve_control: () => ctl,
			resolve_netdev: () => null,
			learn_device: () => null, learn_modem_path: () => null,
		},
	});

	d2.apply_config(parsed2);
	d2.modems.m0._had_modem = true;

	ok(d2.modems.m0.modem != null, 'remove: the modem is running before the unplug');

	ctl = null;
	d2.hotplug('remove', 'cdc-wdm0');

	eq(d2.modems.m0.modem, null, 'remove: the modem object is dropped');
	ok(match(d2.modems.m0.control_note ?? '', /waiting for modem/),
		'remove: ...and the wait is REPORTED, not silent');
	ok(d2.modems.m0.waiting_since != null, 'remove: the outage clock starts');
	eq(d2.modems.m0.vanished, true,
		'remove: flagged as a vanish, which is what arms the escalation');
	eq(lost, [ 'lost', 'stop' ],
		'remove: the context is told BEFORE the modem stops, not after');
	eq(d2.contexts.wwan0.ctx, null,
		'remove: ...and the daemon then drops its handle to it');
}

// --- a control device without its netdev yet waits for it --------------------
//
// A PCIe/MHI modem re-enumerating after a reset announces its control device
// first and its netdev a moment later (T99W175, 2026-11-08). Started in
// between, the modem got no datapath netdev, the netdev kept its kernel name,
// and netifd's interface stayed down until wwand was restarted.
{
	let ctl = { device: '/dev/wwan0mbim0', protocol: 'qmi', driver: 'mhi_wwan_mbim', netdev: null };
	let nd = null;
	let created = [];
	let parsed = config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/wwan0mbim0' },
		wwan0: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'web' },
	} });

	let d = daemon_mod.create({
		timing: { sync_retry: 1, settle: 1, sim_settle: 1, card_poll: 1,
		          reg_timeout: 500, backoff_min: 40, backoff_max: 60 },
		deps: {
			log: () => null,
			load_qmi: () => ({
				modem: { create: (o) => {
					push(created, o.datapath?.netdev);
					return { id: 'm0', start: () => null, stop: () => null,
						note_connect_success: () => null, note_connect_failure: () => null,
						datapath: {} };
				} },
				context: { create: (o) => ({ state: 'IDLE', config: o.config, modem: o.modem,
					modem_event: () => null }) },
			}),
			emit_event: () => null, kick_interface: () => null,
			renew_interface: () => null, down_interface: () => null,
			iface_status: (i, cb) => cb({ up: false }),
			datapath_fx: null, read_config: () => parsed,
			resolve_control: () => ({ ...ctl, netdev: nd }),
			resolve_netdev: () => nd,
			learn_device: () => null, learn_modem_path: () => null,
		},
	});

	d.apply_config(parsed);

	eq([ d.modems.m0.modem, created ], [ null, [] ],
		'netdev race: a control device without its netdev does not start the modem');
	ok(match(d.modems.m0.control_note ?? '', /network interface not present yet/),
		'netdev race: ...and says what it waits for');

	nd = 'wwan0';
	d.hotplug('add', 'wwan0');

	eq(created, [ 'wwan0' ], 'netdev race: the netdev\'s hotplug starts it, with the netdev');
	eq(d.modems.m0.netdev, 'wwan0', 'netdev race: ...which the entry records for the rename');
	eq(d.modems.m0._netdev_since, null, 'netdev race: ...and the wait is over');

	// a modem that really has none is started after the window, as before
	nd = null;
	created = [];
	d.hotplug('remove', 'wwan0mbim0');
	d.hotplug('add', 'wwan0mbim0');
	eq(created, [], 'netdev race: waiting again after a re-enumeration');
	d.modems.m0._netdev_since = time() - 60;
	d.hotplug('add', 'wwan0mbim0');
	eq(created, [ null ], 'netdev race: past the window it starts without one');

	// the tick retries a netdev wait at its own bound, with no hotplug owed
	created = [];
	d.hotplug('remove', 'wwan0mbim0');
	d.hotplug('add', 'wwan0mbim0');
	d.modems.m0._netdev_since = time() - 20;
	d.modems.m0._waiting_logged = time() - 16;
	d._tick();
	eq(created, [ null ], 'netdev race: the waiting tick ends the wait after NETDEV_SETTLE, not after 30 s');

	// a control device that left takes its window with it
	created = [];
	d.hotplug('remove', 'wwan0mbim0');
	d.hotplug('add', 'wwan0mbim0');
	d.modems.m0._netdev_since = time() - 60;
	let saved = ctl;
	ctl = { device: null, protocol: null, netdev: null };
	d.hotplug('add', 'something');
	eq(d.modems.m0._netdev_since, null, 'netdev race: the control device leaving ends the wait');
	ctl = saved;
	d.hotplug('add', 'wwan0mbim0');
	eq(created, [], 'netdev race: ...so its return waits afresh');
	d.shutdown?.();
}

// --- a modem a firmware reset would strand is told so at creation ----------------
//
// mtk_t7xx without an ACPI _RST never brings the FM350-GL back from a firmware
// reset (J3455 box, 2026-11-30). The bus read at bind decides it
// (hwops.firmware_reset_strands), and the backend gets the reason, which turns
// its reset into a radio cycle (test_modem_mbim "strands: …").
{
	let bus = { bus: 'pci', bdf: '0000:04:00.0', driver: 'mtk_t7xx', reset_method: [ 'bus' ] };
	let made = [];
	let parsed = config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/wwan0mbim0' },
	} });
	let mk = () => daemon_mod.create({
		timing: { sync_retry: 1, settle: 1, sim_settle: 1, card_poll: 1,
		          reg_timeout: 500, backoff_min: 40, backoff_max: 60 },
		deps: {
			log: () => null,
			load_mbim: () => ({
				modem: { create: (o) => { push(made, o.reset_strands);
					return { id: 'm0', start: () => null, stop: () => null,
						note_connect_success: () => null, note_connect_failure: () => null,
						datapath: {} }; } },
				context: { create: (o) => ({ state: 'IDLE', config: o.config, modem: o.modem,
					modem_event: () => null }) },
			}),
			load_qmi: () => null,
			emit_event: () => null, kick_interface: () => null,
			renew_interface: () => null, down_interface: () => null,
			iface_status: (i, cb) => cb({ up: false }),
			datapath_fx: null, read_config: () => parsed,
			resolve_control: () => ({ device: '/dev/wwan0mbim0', protocol: 'mbim',
				driver: 'mhi_wwan_mbim', netdev: 'wwan0' }),
			resolve_netdev: () => 'wwan0',
			learn_device: () => null, learn_modem_path: () => null,
			bus_of: (dev) => bus,
		},
	});

	let d = mk();
	d.apply_config(parsed);
	eq(d.modems.m0.bus?.bdf, '0000:04:00.0', 'strands: the bus is recorded at bind');
	ok(index(made[0] ?? '', 'no ACPI _RST') >= 0, 'strands: a t7xx without ACPI _RST gets the reason');
	eq(d.status().modems.m0.bus?.driver, 'mtk_t7xx', 'strands: status shows the bus');
	d.shutdown?.();

	for (let b in [ { bus: 'pci', bdf: '0000:04:00.0', driver: 'mtk_t7xx', reset_method: [ 'acpi', 'bus' ] },
	                { bus: 'pci', bdf: '0000:01:00.0', driver: 'mhi-pci-generic', reset_method: [ 'bus' ] },
	                { bus: 'usb', path: '1-1' } ]) {
		bus = b; made = [];
		d = mk();
		d.apply_config(parsed);
		eq(made, [ null ], sprintf('strands: %s %s keeps its firmware reset', b.bus, b.driver ?? ''));
		d.shutdown?.();
	}
}

// --- modem_sim_auth: validated here, run by the modem's backend ----------------
{
	let calls = [];
	let d = daemon_mod.create({ timing: TIMING, deps: { log: () => null } });
	let R = '00112233445566778899AABBCCDDEEFF', A = 'ffeeddccbbaa99887766554433221100';
	let got = null;

	d.modems = { m0: { cfg: {}, modem: { stop: () => null,
		sim_auth: (r, a, nn, cb) => { push(calls, [ r, a, nn ]); cb(null, { res: 'aa' }); } } },
	             m1: { cfg: {}, modem: { stop: () => null } } };

	d.modem_sim_auth('m0', { rand: R, autn: A }, (e, r) => got = e ?? r);
	eq([ got, calls[0] ], [ { res: 'aa' }, [ lc(R), A, null ] ], 'sim_auth: AKA by default, hex normalised');

	d.modem_sim_auth('m0', { type: 'akap', rand: R, autn: A, network_name: 'WLAN' }, (e, r) => got = e ?? r);
	eq(calls[1][2], 'WLAN', "sim_auth: AKA' passes the network name");

	for (let bad in [ { rand: 'zz', autn: A }, { rand: R }, { rand: R + '00', autn: A } ]) {
		d.modem_sim_auth('m0', bad, (e, r) => got = e ?? r);
		eq(got.error, 'invalid_challenge', sprintf('sim_auth: refused %J', bad));
	}
	d.modem_sim_auth('m0', { type: 'akap', rand: R, autn: A }, (e, r) => got = e ?? r);
	eq(got.error, 'invalid_network_name', "sim_auth: AKA' without a network name is refused");
	d.modem_sim_auth('m0', { type: 'gsm', rand: R, autn: A }, (e, r) => got = e ?? r);
	eq(got.error, 'invalid_type', 'sim_auth: an unknown type is refused');
	d.modem_sim_auth('m1', { rand: R, autn: A }, (e, r) => got = e ?? r);
	eq(got.error, 'unsupported_on_backend', 'sim_auth: a backend without it says so');
	eq(length(calls), 2, 'sim_auth: nothing refused reached the modem');
}

// --- modem_usb_profile: printable text through, the answer back --------------
{
	let sent = [];
	let d = daemon_mod.create({ timing: TIMING, deps: { log: () => null } });
	let got = null;

	d.modems = { m0: { cfg: {}, modem: { stop: () => null,
		usb_profile: (t, cb) => { push(sent, t); cb(null, 'OK'); } } },
	             m1: { cfg: {}, modem: { stop: () => null } } };

	d.modem_usb_profile('m0', 'AT+X?', (e, r) => got = e ?? r);
	eq([ got, sent ], [ { response: 'OK' }, [ 'AT+X?' ] ], 'usb profile: the text goes through, the answer comes back');

	for (let bad in [ '', 'AT\r\nX', 12, sprintf('%0300d', 0) ]) {
		d.modem_usb_profile('m0', bad, (e, r) => got = e ?? r);
		eq(got.error, 'invalid_command', sprintf('usb profile: refused %J', bad));
	}
	d.modem_usb_profile('m1', 'AT+X?', (e, r) => got = e ?? r);
	eq(got.error, 'unsupported_on_backend', 'usb profile: a backend without it says so');
	eq(length(sent), 1, 'usb profile: nothing refused reached the modem');
}

// --- host_shutdown: every modem that can hear it, bounded --------------------
{
	let timers = [];
	let d = daemon_mod.create({ timing: TIMING, deps: { log: () => null,
		hw_timer: (ms, fn) => { let t = { ms: ms, fn: fn }; t.cancel = () => t.cancelled = true; push(timers, t); return t; } } });
	let later = null, got = null;

	d.modems = {
		a: { cfg: {}, modem: { stop: () => null, host_shutdown: (cb) => cb(null, { notified: true }) } },
		b: { cfg: {}, modem: { stop: () => null, host_shutdown: (cb) => later = cb } },
		c: { cfg: {}, modem: { stop: () => null } },
	};
	d.host_shutdown((e, r) => got = r);
	eq(got, null, 'host shutdown: waits for a modem still answering');
	eq(timers[0]?.ms, 1500, 'host shutdown: ...for 1.5 s at most');
	timers[0].fn();
	eq(got, { modems: { a: { notified: true }, b: { notified: false, error: 'timeout' } } },
		'host shutdown: a modem that does not answer is reported, not waited on; one without the service is not asked');
	later(null, { notified: true });
	eq(got.modems.b.error, 'timeout', 'host shutdown: a late answer does not answer twice');

	d.modems = {};
	got = null;
	d.host_shutdown((e, r) => got = r);
	eq(got, { modems: {} }, 'host shutdown: no modem, an immediate answer');
}

// --- a rebuild keeps the plugin options ------------------------------------------
//
// `ext` (plugins.uc) is stamped by reload only. start_modem rebuilds the entry
// on every hotplug re-add, and carry_over did not carry it: after a modem reset
// the plugin saw the modem as unconfigured until the next reload — a remote SIM
// session ended on its own (HW-found on 245, 2026-09-27).
{
	let ctl = { device: '/dev/cdc-wdm0', protocol: 'qmi', driver: 'qmi_wwan', netdev: 'wwan0' };
	let parsed3 = config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', rsim: 'reader1' },
	} }, { ext_options: [ 'rsim' ] });
	let d4 = daemon_mod.create({
		timing: { sync_retry: 1, settle: 1, sim_settle: 1, card_poll: 1,
		          reg_timeout: 500, backoff_min: 40, backoff_max: 60 },
		deps: {
			log: () => null,
			load_qmi: () => ({
				modem: { create: () => ({ id: 'm0', start: () => null, stop: () => null,
					note_connect_success: () => null, note_connect_failure: () => null, datapath: {} }) },
				context: { create: (o) => ({ state: 'IDLE', config: o.config, modem: o.modem, modem_event: () => null }) },
			}),
			emit_event: () => null, kick_interface: () => null,
			renew_interface: () => null, down_interface: () => null,
			iface_status: (i, cb) => cb({ up: false }),
			datapath_fx: null, read_config: () => parsed3,
			resolve_control: () => ctl, resolve_netdev: () => null,
			learn_device: () => null, learn_modem_path: () => null,
		},
	});

	d4.apply_config(parsed3);
	eq(d4.modems.m0.ext, { rsim: 'reader1' }, 'ext: the plugin options after the config is applied');

	ctl = null;
	d4.hotplug('remove', 'cdc-wdm0');
	ctl = { device: '/dev/cdc-wdm0', protocol: 'qmi', driver: 'qmi_wwan', netdev: 'wwan0' };
	d4.hotplug('add', 'cdc-wdm0');

	ok(d4.modems.m0.modem != null, 'ext: the modem is back after the re-add');
	eq(d4.modems.m0.ext, { rsim: 'reader1' }, 'ext: ...and keeps its plugin options across the rebuild');
}


// wiped `_had_modem` and the outage clock, the next tick classified the wait as
// a cold boot, and the reboot rung could never be reached. The reboot rung is
// the one that actually recovered the NR7101. Found by audit, 2026-09-07.
{
	let ctl = null;
	let logs = [];
	let parsed = config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
	} });

	let d = daemon_mod.create({
		timing: { sync_retry: 1, settle: 1, sim_settle: 1, card_poll: 1,
		          reg_timeout: 500, backoff_min: 40, backoff_max: 60 },
		deps: {
			log: (lvl, msg) => push(logs, msg),
			load_qmi: () => ({ modem: { create: () => ({ id: 'm', start: () => null,
				stop: () => null, note_connect_success: () => null,
				note_connect_failure: () => null, datapath: {} }) },
				context: { create: (o) => ({ state: 'IDLE', config: o.config, modem: o.modem,
					// part of the context contract (context.uc:1282); the
					// daemon tells a bound context when its modem is removed
					modem_event: () => null }) } }),
			emit_event: () => null, kick_interface: () => null,
			renew_interface: () => null, down_interface: () => null,
			iface_status: (i, cb) => cb({ up: false }),
			datapath_fx: null, read_config: () => parsed,
			resolve_control: () => ctl,
			resolve_netdev: () => null,
			learn_device: () => null, learn_modem_path: () => null,
		},
	});

	// the modem was there and running, then vanished: this is the state the
	// ladder reads
	d.apply_config(parsed);
	d.modems.m0._had_modem = true;
	d.modems.m0.vanished = true;
	d.modems.m0.waiting_since = 111;
	d.modems.m0._vanish_rung = 1;
	// ...and what it had identified itself as, which an NCM modem needs back
	// when it refuses AT+CGMI/CGMM after a re-enumeration (wwand#32)
	d.modems.m0._ident = { manufacturer: 'Fibocom Wireless Inc.', model: 'FM350-GL',
	                       imei: '353165094409590' };
	d.modems.m0.bus = { bus: 'pci', bdf: '0000:04:00.0', driver: 'mtk_t7xx', reset_method: [ 'bus' ] };

	// it comes back mid-enumeration: the node is there, no driver bound yet.
	// Driven through hotplug, which is how the real retry re-runs start_modem —
	// apply_config short-circuits on an unchanged config signature and would
	// have tested nothing.
	ctl = { device: '/dev/cdc-wdm0', unknown: true, driver: null, protocol: null };
	d.hotplug('add', 'cdc-wdm0');

	ok(match(d.modems.m0.control_note ?? '', /unknown control protocol/),
		'rebuild: the unidentifiable device is reported, not driven');
	eq(d.modems.m0._had_modem, true,
		'rebuild: ...and the unknown-protocol path still knows the modem WAS running');
	eq(d.modems.m0.waiting_since, 111, 'rebuild: the outage clock is not restarted');
	eq(d.modems.m0._vanish_rung, 1, 'rebuild: the rung already climbed is not forgotten');
	eq(d.modems.m0.vanished, true, 'rebuild: still flagged as a vanish, not a cold boot');
	eq(d.modems.m0._ident?.manufacturer, 'Fibocom Wireless Inc.',
		'rebuild: the identity the hardware gave us survives the rebuild');
	eq(d.modems.m0._ident?.imei, '353165094409590',
		'rebuild: ...including the imei that cross-checks it');
	eq(d.modems.m0.bus?.bdf, '0000:04:00.0',
		'rebuild: ...and the bus read while the device was there');
}

// --- a modem that vanished must climb the ladder, not wait forever ------------
//
// Measured on a Zyxel NR7101 (2026-09-07): the modem disconnected during
// operation and was still gone 13 hours later, with wwand logging "waiting for
// hotplug" every 30 s and touching nothing. The recovery ladder could not help
// — it hangs off the modem object that detach destroys, and counts CONNECTION
// attempts, of which there are none without a modem.
//
// Both rungs were measured on that board: the reset GPIO does work (line high
// -> USB disconnect in under 5 s, low -> re-enumeration in ~10 s) but did NOT
// revive the modem from that hung state; only a reboot did. So the reset comes
// first and the reboot must stay reachable.
(function() {
	const T = { vanish_reset_after: 120, vanish_reboot_after: 900 };
	let v = (o) => daemon_mod.vanish_action(o, 1000, T);

	// a cold boot is NOT a vanish: `vanished` is set only by modem_removed, and
	// is deliberately not persisted — after a restart we cannot know the modem
	// was ever there, and a boot-time wait must never reboot the router
	eq(v({ waiting_since: 0, _vanish_rung: 0 }), null,
		'vanish: a boot-time wait escalates to nothing');
	// waiting_since must be NONZERO here, or this proves nothing: the guard
	// rejects a falsy timestamp too, so with `waiting_since: 0` the assertion
	// stayed green with the `entry.modem` test removed altogether. Caught by
	// audit (2026-09-07) — a test can agree with the code and still describe
	// nothing, which is the failure mode docs/gotchas.md warns about.
	eq(v({ vanished: true, modem: {}, waiting_since: 50 }), null,
		'vanish: a modem that is back escalates to nothing, however long it was gone');
	eq(v({ vanished: true }), null, 'vanish: no waiting_since, no action');

	// below the first threshold nothing happens — a modem may re-enumerate on
	// its own, and pulsing reset at second one would fight that
	eq(v({ vanished: true, waiting_since: 950 }), null,
		'vanish: 50s gone is too early to touch anything');


	eq(v({ vanished: true, waiting_since: 880 }), 'reset',
		'vanish: past the first threshold -> reset the modem');
	eq(v({ vanished: true, waiting_since: 880, _vanish_rung: 1 }), null,
		'vanish: the reset fires once, not every tick');

	// the expensive rung, and the reason it exists: on that board the reset was
	// not enough
	eq(v({ vanished: true, waiting_since: 50, _vanish_rung: 1 }), 'reboot',
		'vanish: still gone much later -> reboot');
	eq(v({ vanished: true, waiting_since: 50, _vanish_rung: 2 }), null,
		'vanish: and the reboot fires once');

	// `failreboot 0` disables ONLY the reboot — same gate as the ladder's final
	// rung, so a headless box can log forever without restarting under itself
	eq(v({ vanished: true, waiting_since: 50, _vanish_rung: 1, cfg: { failreboot: '0' } }), 'none',
		'vanish: failreboot 0 reaches the rung but declines to reboot');
	eq(v({ vanished: true, waiting_since: 50, _vanish_rung: 1, cfg: { failreboot: '5' } }), 'reboot',
		'vanish: a positive failreboot still reboots');
})();

// `mux_id 'auto'` AND MORE THAN ONE CONTEXT — the case where demoting would be
// the wrong kindness.
//
// One auto channel on a modem that turns out to have no QMAP can safely become
// a plain raw-IP parent: that interface still works. TWO cannot. A raw-IP
// parent carries ONE session, so demoting there would bring interface A up and
// leave B dead with no error naming the reason — the daemon would have chosen
// which of two configured APNs survives. That is a real configuration error
// (two APNs on a modem that cannot mux) and has to be reported as one, so the
// permission to demote is withheld and the datapath fails loudly instead.
let am_opts = {};
let am_qmi = {
	modem: { create: (o) => { am_opts[o.id] = o; return { start: () => null, stop: () => null }; } },
	context: { create: (o) => ({ state: 'IDLE', down: (cb) => cb ? cb() : null }) },
};
let am_daemon = () => daemon_mod.create({ timing: TIMING, deps: {
	log: (l, m) => null,
	load_qmi: () => am_qmi,
} });

am_daemon().apply_config(config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
	a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a', mux_id: 'auto' },
} }));
eq(am_opts.m0?.datapath?.mux_auto, true,
	'automux-demote: a lone auto channel may be given up');
eq(length(am_opts.m0?.datapath?.mux_links ?? []), 1,
	'automux-demote: and one channel is still requested first');

am_opts = {};
am_daemon().apply_config(config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
	a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a', mux_id: 'auto' },
	b:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3b', apn: 'b', mux_id: 'auto' },
} }));
eq(am_opts.m0?.datapath?.mux_auto, false,
	'automux-demote: two contexts — no demotion, one parent cannot carry both');
eq(length(am_opts.m0?.datapath?.mux_links ?? []), 2,
	'automux-demote: both channels are requested');

// MBIM ASKS FOR NO CHANNEL AT ALL in the lone-auto case, where QMI asks for one
// and gives it back if the modem cannot carry it. The difference is the
// hardware: untagged traffic on a cdc_mbim parent already IS IPS session 0
// (cdc_mbim.c:262-270, Linux 6.18.41), so taking a session id buys nothing and
// costs an 802.1q tag on every frame in both directions plus a sub-device to
// route through. QMAP has no session 0 to fall back on, which is why the
// allocator numbers from 1 and why only MBIM can spend that 1.
let am_mbim = {
	modem: { create: (o) => { am_opts[o.id] = o; return { start: () => null, stop: () => null }; } },
	context: { create: (o) => ({ state: 'IDLE', down: (cb) => cb ? cb() : null }) },
};
let am_mbim_daemon = () => daemon_mod.create({ timing: TIMING, deps: {
	log: (l, m) => null,
	load_mbim: () => am_mbim,
	load_qmi: () => am_qmi,
} });

am_opts = {};
am_mbim_daemon().apply_config(config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'mbim' },
	a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a', mux_id: 'auto' },
} }));
eq(length(am_opts.m0?.datapath?.mux_links ?? []), 0,
	'automux-mbim: a lone auto channel asks for no session — untagged on the parent');

// two contexts still need a tag each: one untagged parent carries one session.
am_opts = {};
am_mbim_daemon().apply_config(config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'mbim' },
	a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a', mux_id: 'auto' },
	b:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3b', apn: 'b', mux_id: 'auto' },
} }));
eq(length(am_opts.m0?.datapath?.mux_links ?? []), 2,
	'automux-mbim: two contexts still take a session each');

// ...and a PINNED channel is the operator asking for a tagged session. It is
// not auto, so it is not demotable, and it keeps the number it was given.
am_opts = {};
am_mbim_daemon().apply_config(config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'mbim' },
	a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a', mux_id: '1' },
} }));
eq(length(am_opts.m0?.datapath?.mux_links ?? []), 1,
	'automux-mbim: a pinned session 1 stays a tagged session 1');
eq(am_opts.m0?.datapath?.mux_links?.[0]?.id, 1, 'automux-mbim: ...with its number intact');

// THE PARENT'S NAME FOLLOWS THE SAME DECISION.
//
// A muxed modem leaves its parent on the kernel name because the mux CHILD
// takes the stable wwandN. For a demotable modem that reasoning may turn out to
// be void — no channel is built — and the interface would then sit on `wwan0`.
// An interface whose device name depends on which modem is plugged in is the
// exact instability stable L3 names exist to remove, so a demotable modem is
// named as if unmuxed. If the channel IS built, netlink.setup() moves the
// parent out of the child's way (the displacement it already does for a config
// that switches into muxing).
am_opts = {};
let am1 = am_daemon();
am1.apply_config(config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
	a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a', mux_id: 'auto' },
} }));
// the name the interface pinned: an explicit `option device` is honoured on a
// muxed context too (wwandN is only what wwand suggests when nobody said
// otherwise), and a demotable modem has to answer the same in BOTH outcomes or
// the device name would still move with the modem
eq(am1.modems.m0?.l3_name, 'l3a',
	'automux-name: a demotable modem renames its parent to the pinned name');

am_opts = {};
let am2 = am_daemon();
am2.apply_config(config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
	a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a', mux_id: 'auto' },
	b:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3b', apn: 'b', mux_id: 'auto' },
} }));
eq(am2.modems.m0?.l3_name, false,
	'automux-name: two channels are not demotable, so the children own the naming');

// a pinned channel is never demoted, so the parent keeps its kernel name —
// unchanged from before `auto` existed
am_opts = {};
let am3 = am_daemon();
am3.apply_config(config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
	a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a', mux_id: '1' },
} }));
eq(am3.modems.m0?.l3_name, false,
	'automux-name: a pinned channel leaves the parent on its kernel name');

// ONE READER PER MODEM.
//
// This block used to pin the opposite rule. ugps had a single `config gps`
// section and a single `gps` ubus object, so on a two-modem box only one modem
// could ever have a position, and the daemon had to pick which and tell the
// other one why. wwand reads the NMEA port itself now, so both modems get
// their own reader and neither is told about the other. The arbitration is
// gone because its cause is gone, not because it stopped mattering.
(function() {
	let started = [], stopped = [];
	let hooks = {};
	let fake = {
		modem: { create: (o) => {
			hooks[o.id] = o.deps.on_event;
			return { id: o.id, state: 'READY', config: { gnss: true },
			         gps_tty: sprintf('/dev/ttyUSB%s', substr(o.id, 1)),
			         start: () => null, stop: () => null,
			         note_connect_success: () => null };
		} },
		context: { create: (o) => ({ state: 'IDLE', down: (cb) => cb ? cb() : null,
		                             modem_event: () => null }) },
	};

	let d = daemon_mod.create({ timing: TIMING, deps: {
		log: () => null,
		load_qmi: () => fake,
		gps_start: (ref, port, opts) => { push(started, [ ref, port ]); return { started: true }; },
		gps_stop: (ref) => { push(stopped, ref); return true; },
		gps_snapshot: (ref) => ({ latitude: 52.0 + length(ref), longitude: 8.5, running: true }),
		gps_status: (modem, snap) => ({ modem: modem.id, port: modem.gps_tty,
		                                reading: snap != null, ...(snap ?? {}) }),
	} });

	d.apply_config(config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi', gnss: '1' },
		m1: { '.type': 'wwand_modem', device: '/dev/mock1', protocol: 'qmi', gnss: '1' },
		a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
		b:  { '.type': 'interface', proto: 'wwand', modem: 'm1', device: 'l3b', apn: 'b' },
	} }));

	hooks.m0(d.modems.m0.modem, 'registered', {});
	hooks.m1(d.modems.m1.modem, 'registered', {});

	eq(started, [ [ 'm0', '/dev/ttyUSB0' ], [ 'm1', '/dev/ttyUSB1' ] ],
		'gps: BOTH modems get a reader, on their own port');

	let got0 = null, got1 = null;
	d.modem_gps('m0', (e, r) => { got0 = r; });
	d.modem_gps('m1', (e, r) => { got1 = r; });

	eq(got0?.port, '/dev/ttyUSB0', 'gps: each modem answers with its own port');
	eq(got1?.port, '/dev/ttyUSB1', 'gps: ...and the other with the other');
	eq(got0?.reading, true, 'gps: and with its own reader, not a shared one');
	eq(got1?.reading, true, 'gps: which the second modem has too — it could not before');

	// A MODEM LEAVING STOPS ITS OWN READER and touches no other.
	stopped = [];
	d.apply_config(config.parse({ network: {
		m1: { '.type': 'wwand_modem', device: '/dev/mock1', protocol: 'qmi', gnss: '1' },
		b:  { '.type': 'interface', proto: 'wwand', modem: 'm1', device: 'l3b', apn: 'b' },
	} }));

	eq(stopped, [ 'm0' ], 'gps: dropping a modem stops ITS reader, and only its');

	// THE HARDWARE VANISHING IS THE OTHER WAY A MODEM GOES, and it is a
	// different code path from a config reload — only the second had the
	// release. A device that disappears would otherwise hold its port open for
	// the life of the daemon.
	stopped = [];
	hooks.m1(d.modems.m1.modem, 'removed', {});
	eq(stopped, [ 'm1' ], 'gps: a vanished device releases its port too');
})();

// NO wwand-gps INSTALLED is an answer, not a crash.
(function() {
	let fake = {
		modem: { create: (o) => ({ id: o.id, state: 'READY', config: { gnss: true },
		                           gps_tty: '/dev/ttyUSB3', start: () => null, stop: () => null }) },
		context: { create: (o) => ({ state: 'IDLE', down: (cb) => cb ? cb() : null }) },
	};

	// gps_status returns null exactly when wwand.gps could not be loaded
	let d = daemon_mod.create({ timing: TIMING, deps: {
		log: () => null, load_qmi: () => fake,
		gps_status: () => null, gps_snapshot: () => null,
	} });

	d.apply_config(config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi', gnss: '1' },
		a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
	} }));

	let got = null;
	d.modem_gps('m0', (e, r) => { got = e ?? r; });

	eq(got?.error, 'package_not_installed', 'gps: a missing wwand-gps says so');
})();


// A CONTROL NOTE THE BACKEND SET HAS TO REACH STATUS.
//
// `control_note` exists on two objects: the daemon's modem entry (package not
// installed, device owned by another interface) and the modem the backend
// built. Only the first was ever published, so modem_mbim's "radio disabled by
// the hardware switch" existed and nobody could see it — and status/LuCI is the
// only place that note matters. Raised by Codex review, 2026-09-20.
(function() {
	let made = null;
	let fake = {
		modem: { create: (o) => { made = { id: o.id, state: 'READY', config: o.config,
		                                   start: () => null, stop: () => null }; return made; } },
		context: { create: (o) => ({ state: 'IDLE', down: (cb) => cb ? cb() : null }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: { log: () => null, load_qmi: () => fake } });

	d.apply_config(config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
	} }));

	eq(d.status().modems.m0.control_note, null, 'control note: none to start with');

	made.control_note = 'radio disabled by the hardware switch';
	eq(d.status().modems.m0.control_note, 'radio disabled by the hardware switch',
		'control note: a backend note reaches status');

	// ...and a daemon-level note still wins, because it describes a modem that
	// is not running at all — there is then no backend worth quoting.
	d.modems.m0.control_note = 'wwand-qmi package not installed';
	eq(d.status().modems.m0.control_note, 'wwand-qmi package not installed',
		'control note: the daemon-level note takes precedence');
})();

// A DEMOTABLE MODEM WHOSE NAME IS ALREADY TAKEN IS NOT AN ERROR.
//
// The stable name is asked for up front because the auto channel may turn out
// not to exist. When it DOES exist, the mux child takes that name and the
// parent keeping its kernel name is the correct outcome — so the rename losing
// the race is one of two expected results, not a failure. Reported at error
// level it meant a healthy muxed modem logged a daemon.err on every start
// (HW-observed on an NR7101, 2026-09-11: "cannot rename netdev wwan0 to
// wwand0: name already in use", once per restart, with the datapath up and
// QMAP v5 negotiated).
(function() {
	let lines = [];
	let fx = {
		link_set: (dev, o) => true,
		exists: (p) => true,          // the wanted name is always taken
	};
	let d = daemon_mod.create({ timing: TIMING, deps: {
		log: (l, m) => push(lines, l + ':' + m),
		datapath_fx: fx,
		resolve_netdev: (cfg, dev) => 'wwan0',
		load_qmi: () => am_qmi,
	} });

	d.apply_config(config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a', mux_id: 'auto' },
	} }));

	let errs = filter(lines, (l) => index(l, 'err:') == 0 && index(l, 'rename') >= 0);
	eq(length(errs), 0, 'rename-taken: a demotable modem does not log an error');

	let notes = filter(lines, (l) => index(l, 'is taken') >= 0);
	eq(length(notes), 1, 'rename-taken: it says the mux child has the name');

	// ...and a modem that is NOT demotable still reports a real conflict
	lines = [];
	let d2 = daemon_mod.create({ timing: TIMING, deps: {
		log: (l, m) => push(lines, l + ':' + m),
		datapath_fx: fx,
		resolve_netdev: (cfg, dev) => 'wwan0',
		load_qmi: () => am_qmi,
	} });

	d2.apply_config(config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
	} }));

	ok(length(filter(lines, (l) => index(l, 'err:') == 0 && index(l, 'cannot rename') >= 0)) == 1,
		'rename-taken: an unmuxed modem still reports the clash as an error');
})();

// ...BUT AN MBIM MODEM THAT ALREADY KNOWS IT WILL RUN UNTAGGED TAKES THE NAME
// BACK, because there is not going to be a mux child.
//
// Coming from a tagged config the old vlan child still holds the stable name at
// this moment; setup() prunes it a second later, after the rename has been
// skipped, and nothing retries. The parent then keeps a raw kernel name that
// depends on USB enumeration order — the instability stable names exist to
// remove — and the next unchanged reload is a no-op, so it stays. HW-reproduced
// on the GL-X3000/RM520N (2026-09-20).
//
// Deleting a network device on a name match alone is not something to get
// wrong, so ownership is PROVEN, not assumed: stacked on this parent, DEVTYPE
// vlan, and the VLAN id this modem's own config asked for.
(function() {
	let mk = (files, deleted) => {
		let lines = [];
		let renamed = [];
		let d = daemon_mod.create({ timing: TIMING, deps: {
			log: (l, m) => push(lines, l + ':' + m),
			datapath_fx: {
				// the name is taken until the device is deleted — the whole
				// point of the reclaim is what happens after that
				exists: (p) => (p == '/sys/class/net/l3a')
					? !length(filter(deleted, (x) => x == 'l3a'))
					: exists(files, p),
				read: (p) => files[p],
				link_del: (dev) => { push(deleted, dev); return true; },
				link_set: (dev, o) => { push(renamed, dev + '->' + (o.rename ?? '')); return true; },
			},
			resolve_netdev: (cfg, dev) => 'wwan1',
			load_mbim: () => am_qmi,
			load_qmi: () => am_qmi,
		} });

		d.apply_config(config.parse({ network: {
			m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'mbim' },
			a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a', mux_id: 'auto' },
		} }));

		return { lines: lines, renamed: renamed };
	};

	// our own leftover: stacked on wwan1, a vlan, VID 1 (the channel the
	// allocator handed this modem's lone auto context)
	let mine = {};
	mine['/sys/class/net/l3a/lower_wwan1'] = '';
	mine['/sys/class/net/l3a/uevent'] = 'DEVTYPE=vlan\nINTERFACE=l3a\n';
	mine['/proc/net/vlan/l3a'] = 'l3a  VID: 1\t REORDER_HDR: 1  dev->priv_flags: 81021\n';

	let del1 = [];
	let r1 = mk(mine, del1);
	eq(del1, [ 'l3a' ], 'reclaim: our own leftover vlan child is removed');
	eq(r1.renamed, [ 'wwan1->l3a' ], 'reclaim: ...and the parent then takes the name');
	ok(length(filter(r1.lines, (l) => index(l, 'netifd still holds a device record') >= 0)) == 1,
		'reclaim: ...and the operator is told netifd needs a restart, not a reload');

	// NOT ours: same name, same parent, but a macvlan. An operator's own device
	// on this modem is not wwand's to delete.
	let foreign = { ...mine };
	foreign['/sys/class/net/l3a/uevent'] = 'DEVTYPE=macvlan\nINTERFACE=l3a\n';
	delete foreign['/proc/net/vlan/l3a'];

	let del2 = [];
	let r2 = mk(foreign, del2);
	eq(del2, [], 'reclaim: a macvlan of the same name is left alone');
	eq(r2.renamed, [], 'reclaim: ...and the parent keeps its kernel name');

	// NOT ours: a vlan on this parent carrying a DIFFERENT session id
	let othervid = { ...mine };
	othervid['/proc/net/vlan/l3a'] = 'l3a  VID: 7\t REORDER_HDR: 1\n';

	let del3 = [];
	mk(othervid, del3);
	eq(del3, [], 'reclaim: a vlan with another session id is left alone');

	// NOT ours: a vlan of that name stacked on somebody else's parent
	let elsewhere = { ...mine };
	delete elsewhere['/sys/class/net/l3a/lower_wwan1'];
	elsewhere['/sys/class/net/l3a/lower_eth0'] = '';

	let del4 = [];
	mk(elsewhere, del4);
	eq(del4, [], 'reclaim: a vlan on another parent is left alone');
})();

// THE QMI CASE: a config that dropped its mux altogether (mux_id 1 -> 0) finds
// the old QMAP child holding the stable name. It is ours on the datapath
// prune's own proof — its iflink is this parent's ifindex — so it goes, and
// the parent takes the name. A child of another parent, or any configured
// channel, leaves it alone.
(function() {
	let last_modem = null;
	let mk = (files, deleted, mux_id) => {
		let renamed = [];
		let d = daemon_mod.create({ timing: TIMING, deps: {
			log: () => null,
			datapath_fx: {
				exists: (p) => (p == '/sys/class/net/l3q')
					? !length(filter(deleted, (x) => x == 'l3q'))
					: exists(files, p),
				read: (p) => files[p],
				link_del: (dev) => { push(deleted, dev); return true; },
				link_set: (dev, o) => { push(renamed, dev + '->' + (o.rename ?? '')); return true; },
			},
			resolve_netdev: (cfg, dev) => 'wwan0',
			load_qmi: () => am_qmi,
		} });

		d.apply_config(config.parse({ network: {
			m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
			q:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3q', apn: 'a',
			      ...(mux_id != null ? { mux_id: mux_id } : {}) },
		} }));

		last_modem = d.modems.m0?.modem;
		return renamed;
	};

	let child = {};
	child['/sys/class/net/wwan0/ifindex'] = '7\n';
	child['/sys/class/net/l3q/iflink'] = '7\n';

	let del1 = [];
	eq([ mk(child, del1, '0'), del1 ], [ [ 'wwan0->l3q' ], [ 'l3q' ] ],
	   'qmi reclaim: no channel configured — our old QMAP child goes and the parent takes the name');
	ok(last_modem?._pending_init_reset != null,
	   'qmi reclaim: ...and the modem, which still carries the muxed session state, is reset once at init');
	ok(type(last_modem?.on_init_reset_taken) == 'function',
	   'qmi reclaim: ...the debt kept until an init actually takes it');

	let other = { ...child };
	other['/sys/class/net/l3q/iflink'] = '9\n';

	let del2 = [];
	eq([ mk(other, del2, '0'), del2 ], [ [], [] ], 'qmi reclaim: a device on another parent is left alone');
	eq(last_modem?._pending_init_reset, null, 'qmi reclaim: no leftover of ours — no reset');

	let del3 = [];
	mk(child, del3, '1');
	eq(del3, [], 'qmi reclaim: a configured channel keeps its child');
})();

// ...and a pinned channel beside an auto one is not demotable either: the
// modem needs QMAP for the pinned one regardless.
am_opts = {};
am_daemon().apply_config(config.parse({ network: {
	m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
	a:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a', mux_id: 'auto' },
	b:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3b', apn: 'b', mux_id: '4' },
} }));
eq(am_opts.m0?.datapath?.mux_auto, false,
	'automux-demote: a pinned sibling keeps the modem on the muxed path');

// --- netifd holds the interface down while the session is connected ---------
// The renew the daemon sends into that is thrown away: interface_renew()
// returns -1 for IFS_DOWN and IFS_TEARDOWN before it ever reaches the proto
// handler (netifd interface.c:1380-1386, 2026.07.08~6088f7b3), and our renew is
// fire-and-forget, so nothing says so. The interface then stays down with a
// CONNECTED context behind it — for as long as the modem stays registered,
// because the path that kicks needs a MODEM transition to fire and a modem that
// never moved never gives one.
//
// This is deliberately NOT part of the big integration chain above. Driving it
// there means going through the monitor's settings refresh, which holds a
// ten-second cooldown (context_monitor_qmi.uc, REFRESH_MIN_MS) and a reconnect
// gated by `failed_min_gap` — so the test would be measuring timers. Here the
// context event is handed to the daemon directly and the decision is all that
// is left.
(() => {
	let calls = [];
	let netifd = { up: false, autostart: true, pending: false,
	               'ipv4-address': [ { address: '10.11.12.99' } ] };
	let on_event;
	let deferred = false, parked = [];
	let answer = () => { let q = parked; parked = []; for (let cb in q) cb(netifd); };

	let fake = {
		modem: { create: (o) => ({ id: o.id, state: 'READY', config: o.config,
		                           start: () => null, stop: () => null,
		                           note_connect_success: () => null }) },
		context: { create: (o) => {
			on_event = o.deps.on_event;

			let ctx = { state: 'CONNECTED', name: o.name, modem: o.modem,
			            settings: { ipv4: { addr: '10.11.12.99' } },
			            down: (cb) => cb ? cb() : null };
			return ctx;
		} },
	};

	let d = daemon_mod.create({ timing: TIMING, deps: {
		log: () => null,
		load_qmi: () => fake,
		kick_interface:  (i) => push(calls, 'kick:'  + i),
		renew_interface: (i) => push(calls, 'renew:' + i),
		down_interface:  (i) => push(calls, 'down:'  + i),
		// synchronous by default; `deferred` parks the callback so a test can
		// run code BETWEEN the probe going out and its answer coming back —
		// which is what the shipped dep does (a deferred ubus call) and what a
		// synchronous fixture can never show.
		iface_status: (i, cb) => deferred ? push(parked, cb) : cb(netifd),
	} });

	d.apply_config(config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0',
		       device: 'l3', apn: 'a', pdp_type: 'ipv4' },
	} }));

	let entry = d.contexts.wan;
	ok(entry != null && on_event != null, 'netifd-down: context and event hook wired');
	entry.wanted = true;

	// (1) down, autostart still set: kicked up, and NOT renewed
	on_event(entry.ctx, 'settings', entry.ctx.settings);
	eq(calls, [ 'kick:wan' ], 'netifd down + connected session -> kicked, not renewed');

	// ...and the signature goes with it. It described what was pushed to an
	// interface that is not holding it any more; setup will push the lot again.
	eq(entry._applied_sig, null, 'netifd down: the stale applied-signature is dropped');

	// (2) operator ifdown: autostart cleared, and the record its teardown left
	// (context_down's operator branch). That is intent, so nothing is kicked
	// and the context stops wanting the interface.
	calls = [];
	netifd.autostart = false;
	d._admin_downs.wan = true;
	on_event(entry.ctx, 'settings', entry.ctx.settings);
	eq(calls, [], 'administratively down -> not kicked up');
	eq(entry.wanted, false, 'administratively down -> the context stops wanting it');

	// (2b) the same cleared autostart WITHOUT that record is nobody's intent —
	// a down of ours whose marker went with a restarted daemon (HW-seen on
	// the NR7101, 2026-09-27): kicked up, still wanted
	calls = [];
	entry.wanted = true;
	delete d._admin_downs.wan;
	d._admin_record_trusted = true;     // a start that could have recorded it
	on_event(entry.ctx, 'settings', entry.ctx.settings);
	eq(calls, [ 'kick:wan' ], 'autostart cleared without an operator record -> kicked up');
	ok(entry.wanted != false, '...and still wanted');

	// (3) counter-proof for (1): with netifd holding the interface UP and the
	// same address, the renew is skipped as before — the new branch has not
	// swallowed the idempotence guard it sits in front of.
	calls = [];
	entry.wanted = true;
	netifd.autostart = true;
	netifd.up = true;
	entry._applied_sig = sprintf('%J', entry.ctx.settings);
	on_event(entry.ctx, 'settings', entry.ctx.settings);
	eq(calls, [], 'interface up and address unchanged -> still skipped');

	// (4) and an up interface whose address moved still renews
	calls = [];
	entry.ctx.settings = { ipv4: { addr: '10.11.12.200' } };
	on_event(entry.ctx, 'settings', entry.ctx.settings);
	eq(calls, [ 'renew:wan' ], 'interface up and address changed -> renewed');

	// (5) `auto 0` waits for an ifup even with the session connected
	calls = [];
	netifd.up = false;
	entry.cfg.auto = false;
	on_event(entry.ctx, 'settings', entry.ctx.settings);
	eq(calls, [], 'auto=0 -> a down interface is left dormant');

	// (6) THE v6 COMPARISON IS ON THE PREFIX, not the whole address.
	//
	// The question this guard asks is "is netifd still holding what we pushed",
	// and the host half is not part of that answer: some firmware hands back
	// different low 64 bits on every settings read while prefix, gateway and DNS
	// stay put (RG502Q — context_common.keep_stable_v6 exists for exactly that,
	// so the MONITOR already compared this way), and netifd can re-derive the
	// identifier itself from an interface token. Comparing the literal address
	// answered "changed" for an interface that had changed nothing.
	entry.cfg.auto = true;
	netifd.up = true;

	let v6 = (netifd_addr, session_addr) => {
		calls = [];
		netifd['ipv6-address'] = [ { address: netifd_addr } ];
		entry.ctx.settings = { ipv4: { addr: '10.11.12.99' },
		                       ipv6: { addr: session_addr, plen: 64 } };
		entry._applied_sig = sprintf('%J', entry.ctx.settings);
		on_event(entry.ctx, 'settings', entry.ctx.settings);
		return calls;
	};

	eq(v6('2a01:59d:b810:6d53:8d47:418:76aa:2f8f', '2a01:59d:b810:6d53::1'), [],
		'v6: same /64, different host part -> still skipped');
	eq(v6('2a01:59d:b810:6d54::1', '2a01:59d:b810:6d53::1'), [ 'renew:wan' ],
		'v6: a different /64 -> renewed');

	// (7) v4 is still half of the idempotence test. A v6 prefix that matches
	// says nothing about the v4 address, and on a v4-only context both v6
	// values are absent — so a guard that asks only the v6 question answers
	// "unchanged" for every v4-only interface there is, whatever netifd holds.
	calls = [];
	netifd['ipv6-address'] = [];
	netifd['ipv4-address'] = [ { address: '10.11.12.7' } ];
	entry.ctx.settings = { ipv4: { addr: '10.11.12.99' } };
	entry._applied_sig = sprintf('%J', entry.ctx.settings);
	on_event(entry.ctx, 'settings', entry.ctx.settings);
	eq(calls, [ 'renew:wan' ], 'v4 moved under an unchanged signature -> still renewed');

	// (8) THE PROBE IS DEFERRED, and the world moves while it is out.
	//
	// The `up` handler calls renew_iface() and clears `_kick_after_connect` on
	// the next line, so a callback that reads the live flag finds it false and
	// kicks on top of the kick that handler is already arranging. The flag has
	// to be sampled when the probe goes out.
	calls = [];
	deferred = true;
	netifd.up = false;
	netifd['ipv4-address'] = [ { address: '10.11.12.99' } ];
	entry._applied_sig = null;
	entry._kick_after_connect = true;

	on_event(entry.ctx, 'settings', entry.ctx.settings);
	entry._kick_after_connect = false;   // exactly what the `up` handler does
	answer();

	// it still renews (harmlessly — netifd drops that one, and the `up` handler's
	// own kick follows); what it must not do is add a second kick.
	eq(filter(calls, (c) => substr(c, 0, 5) == 'kick:'), [],
		'connect-first: the probe does not kick behind the up handler');

	// (9) one probe in flight per context: two settings events landing together
	// must not both kick the same interface.
	calls = [];
	entry._kick_after_connect = false;
	on_event(entry.ctx, 'settings', entry.ctx.settings);
	on_event(entry.ctx, 'settings', entry.ctx.settings);
	answer();
	eq(calls, [ 'kick:wan' ], 'two settings events in flight -> one kick');

	// (10) and a context retired while the probe is out is not acted on. A
	// reload that cannot resolve an interface's modem deletes the entry
	// (stop_context), and kicking an interface on behalf of a context the
	// daemon has already dropped is how a torn-down interface comes back up.
	calls = [];
	on_event(entry.ctx, 'settings', entry.ctx.settings);
	delete d.contexts.wan;
	answer();
	eq(calls, [], 'context retired while the probe was out -> nothing kicked');

	// (11) a lost probe must not silence the interface for good. Nothing here
	// can cancel an outstanding ubus request, so the in-flight latch carries
	// WHEN it went out and expires; a plain flag would be cleared in a callback
	// that never comes.
	d.contexts.wan = entry;
	calls = [];
	parked = [];
	entry._renew_probe = { at: time() };
	on_event(entry.ctx, 'settings', entry.ctx.settings);
	eq(length(parked), 0, 'a probe already in flight is not duplicated');

	entry._renew_probe = { at: time() - 60 };   // older than PROBE_STALE_S
	on_event(entry.ctx, 'settings', entry.ctx.settings);
	eq(length(parked), 1, 'a probe that never answered stops blocking later renews');

	// (12) the connection generation. The same entry and the same ctx object
	// survive a reconnect and the state is CONNECTED again at the end of it, so
	// an answer about the PREVIOUS session passes every identity check there
	// is. On a connect-first backend that reconnect arms its own kick, and this
	// stale answer would add a second one.
	calls = [];
	parked = [];
	// ...and clear the latch the case above deliberately left standing, or this
	// probe is never sent and the absence below proves nothing.
	entry._renew_probe = null;

	on_event(entry.ctx, 'settings', entry.ctx.settings);
	eq(length(parked), 1, 'the probe this case is about was actually sent');

	on_event(entry.ctx, 'up', {});      // the reconnect: a new generation

	// The `up` handler must get a probe of its OWN out. That renew is how the
	// new session's addresses reach netifd, so a latch still held by the old
	// connection's probe would not merely delay it — netifd would keep the
	// previous session's settings until the next refresh came round. (This
	// assertion is the one that would have caught the earlier version of this
	// test, whose comment claimed to drop a probe that was never sent.)
	eq(length(parked), 2, 'the reconnect sends its own probe, not blocked by the old one');

	let stale = parked[0];
	parked = [];
	stale(netifd);
	eq(filter(calls, (c) => substr(c, 0, 5) == 'kick:'), [],
		'an answer about the previous connection is not acted on');

	// (13) the expiry lets a SECOND probe out while the first is still live,
	// and both will eventually answer. A latch that only records "a probe
	// exists" cannot tell them apart: the superseded one acts on its own stale
	// answer, and clears the live probe's latch on the way out — which is the
	// double action the latch exists to prevent, one step removed.
	calls = [];
	parked = [];
	entry._renew_probe = null;
	netifd.up = false;

	on_event(entry.ctx, 'settings', entry.ctx.settings);
	entry._renew_probe.at -= 60;        // the first probe is now overdue
	on_event(entry.ctx, 'settings', entry.ctx.settings);
	eq(length(parked), 2, 'an overdue probe does not stop the next one');

	let live = entry._renew_probe;

	parked[0](netifd);                  // the superseded answer comes back
	eq(filter(calls, (c) => substr(c, 0, 5) == 'kick:'), [],
		'a superseded answer is not acted on');
	ok(entry._renew_probe === live, '...and does not clear the live probe');

	parked[1](netifd);                  // the current one
	eq(filter(calls, (c) => substr(c, 0, 5) == 'kick:'), [ 'kick:wan' ],
		'the current answer still acts, exactly once');

	// (14) the connect-first kick asks netifd too, and a reload can retire
	// the context while that probe is out: the removed or reconfigured
	// interface must not be kicked on the old entry's behalf.
	calls = [];
	parked = [];
	entry._renew_probe = null;
	entry._kick_after_connect = true;
	on_event(entry.ctx, 'up', {});
	ok(length(parked) >= 1, 'connect-first: the kick waits for a status probe');
	d.contexts.wan = { ...entry };      // a reload built a new entry
	answer();
	eq(filter(calls, (c) => substr(c, 0, 5) == 'kick:'), [],
		'connect-first: a context retired while its kick probe was out is not kicked');
	d.contexts.wan = entry;
})();


// --- reboot_router: the executor runs, and its absence is loud, not silent ------
{
	let ran = [], errs = [];
	let mk = (fx) => daemon_mod.create({
		timing: { reboot_delay: 5 },
		deps: { log: (l, m) => { if (l == 'err') push(errs, m); }, recovery_fx: fx,
		        read_config: () => ({}), resolve_netdev: () => null,
		        learn_device: () => null, learn_modem_path: () => null },
	});

	let d1 = mk({ run: (argv) => push(ran, argv) });
	d1.apply_config(config.parse({ network: {} }));
	eq(d1._reboot_router('test'), true, 'reboot_router: with an executor it schedules the reboot');
	uloop.timer(30, () => uloop.end()); uloop.run();
	eq(ran, [ [ 'reboot' ] ], 'reboot_router: ...and the executor is actually called');

	let d2 = mk(null);
	d2.apply_config(config.parse({ network: {} }));
	eq(d2._reboot_router('test'), false, 'reboot_router: without an executor it reports failure');
	ok(length(filter(errs, (m) => index(m, 'cannot reboot') >= 0)),
	   'reboot_router: ...loudly, instead of the old silent no-op after "rebooting"');
	d1.shutdown?.(); d2.shutdown?.();
}


// --- a vanished modem: power where the board can switch it, else the reset ------
// Measured on an NR7101 (2026-09-25): a modem gone from the USB bus came back from
// neither a reset pulse nor a warm reboot, only from removing its supply.
{
	let run = (has_power, cfg_extra) => {
		let calls = [];
		let ctl = { device: '/dev/cdc-wdm0', protocol: 'qmi', driver: 'qmi_wwan', netdev: 'wwan0' };
		let parsed3 = config.parse({ network: {
			m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0', ...(cfg_extra ?? {}) },
			wwan0: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'web' },
		} });
		let d3 = daemon_mod.create({
			timing: { sync_retry: 1, settle: 1, sim_settle: 1, card_poll: 1,
			          reg_timeout: 500, backoff_min: 40, backoff_max: 60 },
			deps: {
				log: () => null,
				board: { id: 'zyxel,nr7101', has_power: has_power,
				         profile: { reset_gpio: 'gpio515', power_gpio: has_power ? 'lte_power' : null },
				         init: () => null, leds: () => null, bars: () => 0,
				         reset_pulse: (g) => { push(calls, 'reset ' + g); return true; },
				         power_cycle: () => { push(calls, 'power'); return true; } },
				load_qmi: () => ({
					modem: { create: () => ({ id: 'm0', start: () => null, stop: () => null,
						note_connect_success: () => null, note_connect_failure: () => null,
						datapath: {} }) },
					context: { create: (o) => ({ state: 'CONNECTED', config: o.config,
						modem: o.modem, modem_event: () => null }) },
				}),
				emit_event: () => null, kick_interface: () => null,
				renew_interface: () => null, down_interface: () => null,
				iface_status: (i, cb) => cb({ up: false }),
				datapath_fx: null, read_config: () => parsed3,
				resolve_control: () => ctl, resolve_netdev: () => null,
				learn_device: () => null, learn_modem_path: () => null,
			},
		});
		d3.apply_config(parsed3);
		d3.modems.m0._had_modem = true;
		ctl = null;
		d3.hotplug('remove', 'cdc-wdm0');
		d3.modems.m0.waiting_since = time() - 300;   // past the 120 s reset rung
		d3._tick();
		d3.shutdown?.();
		return calls;
	};

	eq(run(true), [ 'power' ],
	   'vanish: a board that can switch the supply power-cycles the vanished modem');
	eq(run(false), [ 'reset gpio515' ],
	   'vanish: stock NR7101 (no exported supply) keeps the reset pulse');
	eq(run(true, { reset_gpio: 'gpio7' }), [ 'reset gpio7' ],
	   'vanish: an explicit per-modem reset_gpio is honoured over the board supply');
}

// --- the LED state carries the generation a `tech` panel lights --------------
// 5G NSA is the case worth pinning: NAS lists only the LTE anchor, so the
// generation has to come from the modem's rat_fine (DSD), which the tick reads
// (board.uc generation; ddimension/wwand#77).
{
	let seen = [];
	let ctl = { device: '/dev/cdc-wdm0', protocol: 'qmi', driver: 'qmi_wwan', netdev: 'wwan0' };
	let parsed4 = config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' },
		wwan0: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'web' },
	} });
	let d4 = daemon_mod.create({
		timing: { sync_retry: 1, settle: 1, sim_settle: 1, card_poll: 1,
		          reg_timeout: 500, backoff_min: 40, backoff_max: 60 },
		deps: {
			log: () => null,
			board: { id: 'test,tech', has_power: false, profile: {},
			         init: () => null, bars: () => 4, generation: board_mod.generation,
			         leds: (st) => push(seen, st),
			         reset_pulse: () => false, power_cycle: () => false },
			load_qmi: () => ({
				modem: { create: () => ({ id: 'm0', start: () => null, stop: () => null,
					note_connect_success: () => null, note_connect_failure: () => null,
					state: 'READY', datapath: {},
					reg: { registration: 'registered', radio_ifs: [ 8 ] },
					rat_fine: { rat: 'nr5g', mode: 'nsa' } }) },
				context: { create: (o) => ({ state: 'CONNECTED', config: o.config,
					modem: o.modem, modem_event: () => null, down: (cb) => cb?.() }) },
			}),
			emit_event: () => null, kick_interface: () => null,
			renew_interface: () => null, down_interface: () => null,
			iface_status: (i, cb) => cb({ up: false }),
			datapath_fx: null, read_config: () => parsed4,
			resolve_control: () => ctl, resolve_netdev: () => null,
			learn_device: () => null, learn_modem_path: () => null,
		},
	});
	d4.apply_config(parsed4);
	d4._tick();
	d4.shutdown?.();

	let last = seen[length(seen) - 1];
	eq(last?.gen, '5g', 'leds: 5G NSA reaches the panel as 5g, not as its LTE anchor');
	eq(last?.lte, true, 'leds: ...while the LTE-labelled `mobile` LED still sees LTE');
}

// --- the automatic unarmed pulse needs the modem's OWN line -----------------
//
// The recovery ladder may pulse a reset line on a modem that never answered
// (recovery.unarmed_reset_line). It must only ever be the line assigned to that
// modem in its own section: with a single configured modem the board default
// would otherwise be used, and that one modem can be a USB backup stick while
// the built-in modem (whose line the board names) is switched off — the pulse
// would reset the wrong modem.
(function() {
	let lines = {};
	let mk = () => daemon_mod.create({
		timing: TIMING,
		deps: {
			transport_open: () => null,
			load_qmi: () => ({
				modem: { create: (o) => {
					lines[o.id] = o.recovery?.reset_line;
					return { start: () => null, stop: () => null };
				} },
				context: { create: (o) => ({ state: 'IDLE', up: (cb) => cb?.(null, {}),
				                             down: (cb) => cb?.(), attach: () => null,
				                             detach: () => null }) },
			}),
			board: { profile: { reset_gpio: 'gpio515' }, has_power: false,
			         reset_pulse: () => true, power_cycle: () => false, leds: () => null,
			         init: () => null, bars: () => 0 },
			log: () => null, emit_event: () => null, kick_interface: () => null,
			renew_interface: () => null, down_interface: () => null,
			iface_status: (iface, cb) => cb({ up: false }), datapath_fx: dpfx,
			read_config: () => ({}), resolve_modem_device: (cfg) => cfg.device,
			resolve_netdev: () => 'wwan0', learn_device: () => null, learn_modem_path: () => null,
		},
	});

	let d1 = mk();

	d1.apply_config(config.parse({ network: {
		backup: { '.type': 'wwand_modem', device: '/dev/mock0' },
		wanA: { '.type': 'interface', proto: 'wwand', modem: 'backup' },
	} }));
	ok(type(lines.backup) == 'function', 'own line: the ladder is handed the question');
	eq(lines.backup?.(), null,
		'own line: a single modem without reset_gpio gets no automatic pulse, not the board\'s line');
	d1.shutdown();

	let d2 = mk();

	d2.apply_config(config.parse({ network: {
		builtin: { '.type': 'wwand_modem', device: '/dev/mock0', reset_gpio: 'gpio515' },
		wanA: { '.type': 'interface', proto: 'wwand', modem: 'builtin' },
	} }));
	eq(lines.builtin?.(), 'gpio515', 'own line: the modem\'s assigned reset_gpio is the one pulsed');
	d2.shutdown();
})();

// A GIVE-UP OUTLIVES A DAEMON RESTART. wwand downs an interface it gave up
// on (reconnect-hold expiry) and re-arms it when the modem registers again —
// a mark that lived on the context entry only, so a restart inside the outage
// (a package upgrade) lost it and the interface, autostart cleared by our own
// down, was read as an operator ifdown and never came back (HW-seen on 245,
// 2026-09-27). Kept in a state file, per interface; an operator ifdown still
// clears it.
(() => {
	let fx = fakefx.create();
	let FILE = '/tmp/test-giveups.json';
	let fake = {
		modem: { create: (o) => ({ id: o.id, state: 'READY', config: o.config,
		                           start: () => null, stop: () => null }) },
		context: { create: (o) => {
			let c;

			c = { state: 'CONNECTED', name: o.name, modem: o.modem, config: o.config,
			      down: (cb) => { c.state = 'IDLE'; return cb ? cb() : null; },
			      up: (cb) => cb(null) };
			return c;
		} },
	};
	let cfg = config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
	} });
	let mk = () => {
		let d = daemon_mod.create({ timing: TIMING,
			deps: { log: () => null, load_qmi: () => fake, datapath_fx: fx, giveups_file: FILE } });

		d.apply_config(cfg);
		return d;
	};

	let d1 = mk();

	eq(d1.contexts.wan.reconnect_on_register, false, 'give-up file: nothing given up at first');

	d1.contexts.wan._holdexpiry = true;
	d1.context_down('wan', () => null);
	eq(d1.contexts.wan.reconnect_on_register, true, 'give-up file: a hold expiry gives the interface up, re-armable');
	ok(index(fx.files[FILE] ?? '', '"wan"') >= 0, 'give-up file: ...and it is written down');
	d1.shutdown();

	// the restart
	let d2 = mk();

	eq(d2.contexts.wan.reconnect_on_register, true, 'give-up file: a restarted daemon still re-arms it on registration');

	// an operator ifdown (a plain down, no hold expiry) clears it, there too
	d2.contexts.wan.ctx.state = 'CONNECTED';
	d2.context_down('wan', () => null);
	eq(d2.contexts.wan.reconnect_on_register, false, 'give-up file: an operator ifdown clears the give-up');
	eq(index(fx.files[FILE] ?? '', '"wan"'), -1, 'give-up file: ...in the file as well');
	d2.shutdown();

	let d3 = mk();

	eq(d3.contexts.wan.reconnect_on_register, false, 'give-up file: ...so the next restart leaves it down');
	d3.shutdown();
})();

// A SETUP PENDING ON A RUNNING ACTIVATION IS NOT ORPHANED. After a modem
// reset netifd's setup waits in the queue; READY releases it into an
// activation WHILE the registered handler's status probe is out, so the probe
// answers `pending` for a context that is already dialling. Resetting that
// (down, kick) cut into the activation on every plain bring-up (deborah-3,
// 2026-10-04). Only a context still IDLE behind a pending setup is an orphan.
(() => {
	let hooks = {}, calls = [], the_ctx = null, during_probe = null;
	let st = { up: false, pending: true, autostart: true, errors: [] };
	let fake = {
		modem: { create: (o) => {
			hooks[o.id] = o.deps.on_event;
			return { id: o.id, state: 'READY', config: o.config, start: () => null, stop: () => null,
			         note_connect_success: () => null };
		} },
		context: { create: (o) => (the_ctx = { state: 'IDLE', name: o.name, modem: o.modem,
		                             config: o.config, down: (cb) => cb ? cb() : null,
		                             up: (cb) => null, modem_event: () => null }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: {
		log: () => null, load_qmi: () => fake,
		giveups_file: '/tmp/test-giveups-pend.json', admin_downs_file: '/tmp/test-admin-downs-pend.json',
		kick_interface: (i) => push(calls, 'kick:' + i),
		down_interface: (i) => push(calls, 'down:' + i),
		// what happens between the probe going out and its answer
		iface_status: (i, cb) => { during_probe?.(); cb(st); },
	} });

	d.apply_config(config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3p', apn: 'a' },
	} }));
	d.contexts.wan.wanted = true;

	for (let state in [ 'PREPARING', 'ACTIVATING', 'CONNECTED' ]) {
		calls = [];
		the_ctx.state = 'IDLE';
		during_probe = () => { the_ctx.state = state; };
		hooks.m0(d.modems.m0.modem, 'registered', {});
		eq(calls, [], sprintf('pending setup, context %s by the time the probe answers: no reset, no kick', state));
	}

	// counter-proof: still IDLE when the probe answers — the orphan is reset
	calls = [];
	the_ctx.state = 'IDLE';
	during_probe = null;
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq(calls, [ 'down:wan', 'kick:wan' ], 'pending setup + idle context: the orphan is reset and kicked');
	d.shutdown();
})();

// GNSS SOURCE: the modem's NMEA port when it has one, else QMI LOC — asked
// for on registration, with the modem object (LOC rides its extra_client).
// modem_location is the short view over the same reader.
(() => {
	let hooks = {}, calls = [], the_modem = null, snap = null;
	let fake = {
		modem: { create: (o) => {
			hooks[o.id] = o.deps.on_event;
			return (the_modem = { id: o.id, state: 'READY', config: o.config, start: () => null,
			                      stop: () => null, note_connect_success: () => null });
		} },
		context: { create: (o) => ({ state: 'IDLE', name: o.name, modem: o.modem, config: o.config,
		                             down: (cb) => cb ? cb() : null, up: (cb) => null,
		                             modem_event: () => null }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: {
		log: () => null, load_qmi: () => fake,
		giveups_file: '/tmp/test-giveups-gnss.json', admin_downs_file: '/tmp/test-admin-downs-gnss.json',
		gps_start: (ref, port, o) => push(calls, [ 'port', ref, port ]),
		gps_start_loc: (ref, m, o) => push(calls, [ 'loc', ref, m === the_modem ]),
		gps_status: (m, sn) => ({ modem: m.id }),
		gps_snapshot: (ref) => snap,
	} });

	d.apply_config(config.parse({ network: {
		m0: { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi', gnss: '1' },
	} }));

	eq(d.modem_location('m0'), { error: 'no_fix' }, 'gnss: no fix yet');

	the_modem.gps_tty = '/dev/ttyUSB1';
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq(calls, [ [ 'port', 'm0', '/dev/ttyUSB1' ] ], 'gnss: a modem with an NMEA port reads the port');

	calls = [];
	the_modem.gps_tty = null;
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq(calls, [ [ 'loc', 'm0', true ] ], 'gnss: no port — QMI LOC, handed the modem itself');

	snap = { valid: true, latitude: 52.1, longitude: 8.9, elevation: 102.9, source: 'qmi_loc' };
	let loc = d.modem_location('m0');
	eq([ loc.latitude, loc.altitude, loc.source ], [ 52.1, 102.9, 'qmi_loc' ],
	   'gnss: modem_location is the short view over the reader');

	calls = [];
	the_modem.config = { ...the_modem.config, gnss: false };
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq([ calls, d.modem_location('m0').error ], [ [], 'location_disabled' ],
	   'gnss: off — neither source, and modem_location says why');
	d.shutdown();
})();

// NETIFD CANNOT CLAIM THE DEVICE (a stale parent record from when the name was
// a mux child): kicking repeats the failed claim, so the daemon takes the
// device detour instead — on DEVICE_CLAIM_FAILED and nothing else, once per
// DETOUR_MIN_S per interface — and kicks after it.
(() => {
	let hooks = {}, calls = [];
	let st = { up: false, pending: false, autostart: true,
	           errors: [ { subsystem: 'interface', code: 'DEVICE_CLAIM_FAILED' } ] };
	let fake = {
		modem: { create: (o) => {
			hooks[o.id] = o.deps.on_event;
			return { id: o.id, state: 'READY', config: o.config, start: () => null, stop: () => null,
			         note_connect_success: () => null };
		} },
		context: { create: (o) => ({ state: 'IDLE', name: o.name, modem: o.modem, config: o.config,
		                             down: (cb) => cb ? cb() : null, up: (cb) => null,
		                             modem_event: () => null }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: {
		log: () => null, load_qmi: () => fake,
		giveups_file: '/tmp/test-giveups-detour.json', admin_downs_file: '/tmp/test-admin-downs-detour.json',
		kick_interface: (i) => push(calls, 'kick:' + i),
		down_interface: (i) => push(calls, 'down:' + i),
		netifd_device_detour: (i, cb) => { push(calls, 'detour:' + i); cb(null); },
		iface_status: (i, cb) => cb(st),
	} });

	d.apply_config(config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'wwand0', apn: 'a' },
	} }));
	d.contexts.wan.wanted = true;

	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq(calls, [ 'detour:wan', 'kick:wan' ], 'claim failed: the device detour, then the kick');

	calls = [];
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq(calls, [ 'kick:wan' ], 'claim failed again within DETOUR_MIN_S: no second detour, a plain kick');

	// counter-proof: a down interface WITHOUT that error is kicked, no detour
	calls = [];
	st.errors = [];
	d.contexts.wan._detour_at = null;
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq(calls, [ 'kick:wan' ], 'no DEVICE_CLAIM_FAILED: kicked as ever, no detour');
	d.shutdown();
})();

// THE BACKEND GOES AFTER ITS SESSIONS. A reload that changes a modem stops its
// contexts — STOP_NETWORK, client release — and only then the modem, whose
// stop closes the channel those travel on; the new backend for the same
// device starts after that. Done together, STOP was never answered and the
// session stayed in the modem (RG650E on 245, 2026-10-05).
(() => {
	let order = [], downs = [], created = 0;
	let fake = {
		modem: { create: (o) => {
			let id = ++created;

			push(order, 'create:' + id);
			return { id: o.id, state: 'READY', config: o.config, start: () => null,
			         stop: () => push(order, 'stop:' + id), note_connect_success: () => null };
		} },
		context: { create: (o) => ({ state: 'CONNECTED', name: o.name, modem: o.modem, config: o.config,
		                             down: (cb) => { push(order, 'ctx-down'); push(downs, cb); },
		                             up: (cb) => null, modem_event: () => null }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: {
		log: () => null, load_qmi: () => fake,
		giveups_file: '/tmp/test-giveups-retire.json', admin_downs_file: '/tmp/test-admin-downs-retire.json',
	} });
	let net = (mux) => config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'wwand0', apn: 'a', mux_id: mux },
	} });

	d.apply_config(net('1'));
	order = [];

	d.apply_config(net('0'));
	eq(order, [ 'ctx-down' ], 'retire: the session is stopped first — the old backend stays, no new one yet');
	ok(d._retiring.m0 != null, 'retire: ...the modem is retiring');

	downs[0]();
	eq(order, [ 'ctx-down', 'stop:1', 'create:2' ], 'retire: its teardown done, THEN the backend stops and the new one starts');
	ok(d.contexts.wan?.ctx != null, 'retire: ...and the context is bound to the new modem');
	eq(d._retiring.m0, null, 'retire: nothing left retiring');

	// an idle context has nothing to stop: the old order, at once
	d.contexts.wan.ctx.state = 'IDLE';
	order = [];
	d.apply_config(net('1'));
	eq(order, [ 'stop:2', 'create:3' ], 'retire: no active session — stopped and restarted at once');

	// a plugin's option set in the same reload as a change that retires the
	// modem: the modem starts after that reload's step 4, so its entry must
	// take the options from the config it starts with
	d.contexts.wan.ctx.state = 'CONNECTED';
	downs = [];
	let net_ext = (mux, feat) => config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi', feat: feat },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'wwand0', apn: 'a', mux_id: mux },
	} }, { ext_options: [ 'feat' ] });
	d.apply_config(net_ext('0', '1'));
	ok(d._retiring.m0 != null, 'retire ext: the modem is retiring');
	downs[0]();
	eq(d.modems.m0?.ext, { feat: '1' }, 'retire ext: the restarted entry carries the option of that reload');
	d.shutdown();
})();

// WHO CLEARED AUTOSTART, after a restart. The in-memory _our_downs marker is
// gone, so netifd's evidence decides: a `wwand` error on the interface is the
// shim's failed setup (a block, or a reset of ours) — brought back; an ifdown
// recorded by context_down, or a cleared autostart with no wwand error, is
// the operator's — left alone (HW-seen on 245, 2026-09-27: autostart false,
// errors [RADIO_HELD], parked as "administratively down" after a restart).
(() => {
	let fx = fakefx.create();
	let FILE = '/tmp/test-admin-downs.json';
	let hooks = {}, calls = [], st = null;
	let fake = {
		modem: { create: (o) => {
			hooks[o.id] = o.deps.on_event;
			return { id: o.id, state: 'READY', config: o.config, start: () => null, stop: () => null,
			         note_connect_success: () => null };
		} },
		context: { create: (o) => ({ state: 'IDLE', name: o.name, modem: o.modem, config: o.config,
		                             down: (cb) => cb ? cb() : null, up: (cb) => cb(null),
		                             modem_event: () => null }) },
	};
	let cfg = config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
	} });
	let before_probe = null;
	let mk = () => {
		let d = daemon_mod.create({ timing: TIMING, deps: {
			log: () => null, load_qmi: () => fake, datapath_fx: fx,
			giveups_file: '/tmp/test-giveups3.json', admin_downs_file: FILE,
			kick_interface: (i) => push(calls, 'kick:' + i),
			down_interface: (i) => push(calls, 'down:' + i),
			// before_probe: what happens between one status probe and the next
			iface_status: (i, cb) => { before_probe?.(); cb(st); },
		} });

		d.apply_config(cfg);
		return d;
	};
	let kicks = () => filter(calls, (c) => c == 'kick:wan');

	// THE FIRST START SINCE BOOT, OR SINCE AN UPGRADE FROM A VERSION THAT
	// RECORDED NOTHING (v1.6.8): no file, so no record can vouch — an
	// operator ifdown of the old version would read as nobody's. The former
	// guess stands for this start: no wwand error = the operator's.
	st = { up: false, pending: false, autostart: false, errors: [] };

	let d = mk();

	ok(!d._admin_record_trusted, 'first start: no record file yet, not trusted');
	ok(fx.files[FILE] != null, 'first start: ...and written, so the next start can trust it');
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq([ kicks(), d.contexts.wan.wanted ], [ [], false ],
	   'first start (an upgrade): cleared autostart, no wwand error — the operator\'s, left alone');
	d.shutdown();

	// ...AND ON THE SECOND START TOO. The first one wrote its record, which
	// the second trusts — so what the guess found has to be in it, or the
	// second start after an upgrade undid the ifdown the first had honoured
	calls = [];
	d = mk();
	ok(d._admin_record_trusted, 'second start: the record the first one wrote is trusted');
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq([ kicks(), d.contexts.wan.wanted ], [ [], false ],
	   'second start after an upgrade: the guessed operator ifdown is still left alone');
	d.shutdown();

	// a restart before the first start's modem ever registered: the guess
	// is made at the first apply_config already, for every interface, not
	// only when a registration asks
	calls = [];
	delete fx.files[FILE];
	d = mk();
	d.shutdown();
	d = mk();
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq([ kicks(), d.contexts.wan.wanted ], [ [], false ],
	   'second start, the first one never registered: the guessed operator ifdown is still left alone');
	d.shutdown();

	// the cases below are later starts that recorded nothing
	fx.files[FILE] = '[]';
	calls = [];
	st = { up: false, pending: false, autostart: false, errors: [ { subsystem: 'wwand', code: 'RADIO_HELD' } ] };
	d = mk();

	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq(kicks(), [ 'kick:wan' ], 'restart: a shim error explains the cleared autostart — brought back up');
	d.shutdown();

	calls = [];
	st = { up: false, pending: false, autostart: false, errors: [] };
	d = mk();
	hooks.m0(d.modems.m0.modem, 'registered', {});
	// no record, no error: not the operator's — the NR7101 case (242,
	// 2026-09-27: both interfaces parked after a restart, nobody had run ifdown)
	eq([ kicks(), d.contexts.wan.wanted ], [ [ 'kick:wan' ], true ],
	   'restart: autostart cleared with no operator record — brought back up');

	// the operator's ifdown after a failed setup: the error stays (netifd
	// clears none on a down), the record is what tells
	d.contexts.wan.ctx.state = 'CONNECTED';
	d.context_down('wan', () => null);
	ok(index(fx.files[FILE] ?? '', '"wan"') >= 0, 'operator ifdown: recorded, in the file');
	d.shutdown();

	calls = [];
	st = { up: false, pending: false, autostart: false, errors: [ { subsystem: 'wwand', code: 'CONNECT_FAILED' } ] };
	d = mk();
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq(kicks(), [], 'restart: a recorded operator ifdown wins over a stale shim error');

	d.context_up('wan', () => null);
	eq(index(fx.files[FILE] ?? '', '"wan"'), -1, 'ifup: the operator down is over, in the file too');
	d.shutdown();

	// errors of another subsystem are netifd's own, not the shim's
	calls = [];
	st = { up: false, pending: false, autostart: false, errors: [ { subsystem: 'interface', code: 'NO_DEVICE' } ] };
	d = mk();
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq(kicks(), [ 'kick:wan' ], 'restart: netifd\'s own error, no operator record — brought back up too');
	d.shutdown();

	// AN IFDOWN ON ITS WAY: netifd has cleared autostart, the teardown's
	// context_down (the record) lands while wwand looks a second time. The
	// first look alone would have undone the operator's ifdown.
	calls = [];
	st = { up: false, pending: false, autostart: false, errors: [] };
	d = mk();
	let probes = 0;

	before_probe = () => { if (++probes == 2) d.context_down('wan', () => null); };
	hooks.m0(d.modems.m0.modem, 'registered', {});
	before_probe = null;
	eq([ probes, kicks(), d.contexts.wan.wanted ], [ 2, [], false ],
	   'an unrecorded ifdown is looked at twice, and the record that arrives in between wins');
	d.shutdown();

	// the teardown of OUR OWN down reaching context_down after the modem has
	// gone (no context left): not the operator's, not recorded
	calls = [];
	st = { up: false, pending: false, autostart: true, errors: [] };
	fx.files[FILE] = '[]';
	d = mk();
	d._our_downs.wan = time();
	d.contexts.wan.ctx = null;
	d.context_down('wan', () => null);
	ok(!d._admin_downs.wan && index(fx.files[FILE] ?? '', '"wan"') < 0,
	   'context_down without a context, for a down of ours: not recorded as the operator\'s');
	d.shutdown();

	// 'auto 0' and down: not kicked, and not wanted either — a SIM change's
	// reconnect and the low-power decision read `wanted`
	calls = [];
	st = { up: false, pending: false, autostart: false, errors: [] };
	d = daemon_mod.create({ timing: TIMING, deps: {
		log: () => null, load_qmi: () => fake, datapath_fx: fx,
		giveups_file: '/tmp/test-giveups3.json', admin_downs_file: FILE,
		kick_interface: (i) => push(calls, 'kick:' + i),
		iface_status: (i, cb) => cb(st),
	} });
	d.apply_config(config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a', auto: '0' },
	} }));
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq([ kicks(), d.contexts.wan.wanted ], [ [], false ], 'auto 0, down: not kicked, not wanted');

	// ...but an `auto 0` interface the operator HAD brought up, which wwand
	// then gave up on (a hold expiry): its down is ours, and the give-up's
	// re-arm is what brings it back — `auto 0` is about boot, not about this
	calls = [];
	d.contexts.wan.wanted = true;
	d.contexts.wan._holdexpiry = true;
	d.context_down('wan', () => null);
	eq(d.contexts.wan.reconnect_on_register, true, 'auto 0, given up: re-armable');
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq([ kicks(), d.contexts.wan.wanted ], [ [ 'kick:wan' ], true ],
	   'auto 0, wwand\'s own give-up: kicked back up on registration, still wanted');
	d.shutdown();

	// AN IFUP ANSWERS A DOWN OF OURS, also one that finds the modem gone. Our
	// down (a hold expiry), the modem vanishes, the operator runs ifup
	// (modem_absent) and then ifdown within the marker's window: that ifdown
	// is the operator's and must be recorded — kept, the marker sent it down
	// context_down's our_down branch and the interface came back with the modem
	calls = [];
	fx.files[FILE] = '[]';
	d = mk();
	d._our_downs.wan = time();
	d.contexts.wan.ctx = null;
	let uerr = null;
	d.context_up('wan', (e) => { uerr = e; });
	eq(uerr?.error, 'modem_absent', 'ifup with the modem gone: modem_absent');
	d.context_down('wan', () => null);
	ok(d._admin_downs.wan && index(fx.files[FILE] ?? '', '"wan"') >= 0,
	   'our down, modem gone, ifup, ifdown: the ifdown is recorded as the operator\'s');
	d.shutdown();

	// THE RECORD IS REPLACED WHOLE (write_atomic), never truncated in place:
	// a later start trusts what it finds there
	calls = [];
	fx.files[FILE] = '[]';
	fx.actions = [];
	d = mk();
	d.contexts.wan.ctx.state = 'CONNECTED';
	d.context_down('wan', () => null);
	d.contexts.wan.ctx.state = 'CONNECTED';
	d.context_up('wan', () => null);
	d.contexts.wan._holdexpiry = true;
	d.context_down('wan', () => null);
	let wrote = (verb, f) => length(filter(fx.actions, (a) => index(a, verb + ' ' + f + ' ') == 0));
	eq([ wrote('write_atomic', FILE) > 0, wrote('write', FILE) ], [ true, 0 ],
	   'admin_downs: replaced whole, never written in place');
	eq([ wrote('write_atomic', '/tmp/test-giveups3.json') > 0, wrote('write', '/tmp/test-giveups3.json') ],
	   [ true, 0 ], 'giveups: replaced whole, never written in place');
	d.shutdown();

	// THE SHIM'S APPEND SURVIVES THE DAEMON'S NEXT WRITE. Its teardown could
	// not reach the daemon (slow, or on its way out) and appended the name;
	// the daemon then writes its own set — and must not write the
	// operator's ifdown away with it.
	let cfg2 = config.parse({ network: {
		m0:   { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
		wan2: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3b', apn: 'b' },
	} });
	calls = [];
	fx.files[FILE] = '[]';
	st = { up: false, pending: false, autostart: false, errors: [] };
	d = mk();
	d.apply_config(cfg2);
	fx.files[FILE] += '"wan2"\n';               // the shim, while this daemon runs
	d.contexts.wan.ctx.state = 'CONNECTED';
	d.context_down('wan', () => null);          // the daemon's own write
	ok(index(fx.files[FILE], '"wan"') >= 0 && index(fx.files[FILE], '"wan2"') >= 0,
	   'shim append: the daemon\'s write keeps the name the shim appended');
	ok(match(fx.files[FILE], /^\[[^\]]*"wan2"[^\]]*\]/) != null,
	   '...inside its own record, trusted by the next start');

	// ...and the appended name counts at once, not only after a write
	fx.files[FILE] = '[]\n"wan2"\n';
	delete d._admin_downs.wan2;
	d.contexts.wan2.ctx.state = 'IDLE';
	d.contexts.wan2.wanted = true;
	hooks.m0(d.modems.m0.modem, 'registered', {});
	ok(index(calls, 'kick:wan2') < 0 && d.contexts.wan2.wanted == false,
	   'shim append while the daemon runs: honoured at the next registration');
	d.shutdown();

	// ...AND ONE THAT LANDS BETWEEN THE DAEMON'S READ AND ITS RENAME: the
	// append goes to the file the rename replaces. The shim appends under
	// the lock the daemon holds across its read-merge-write, so it waits
	// and lands after the rename.
	fx.files[FILE] = '[]';
	d = mk();
	d.apply_config(cfg2);
	fx.before_rename = (path) => {
		if (path != FILE)
			return;

		fx.before_rename = null;
		fx.when_unlocked(replace(FILE, /\.json$/, '') + '.lock',
			() => fx.files[FILE] = (fx.files[FILE] ?? '') + '"wan2"\n');
	};
	d.contexts.wan.ctx.state = 'CONNECTED';
	d.context_down('wan', () => null);
	fx.before_rename = null;
	ok(index(fx.files[FILE], '"wan"') >= 0 && index(fx.files[FILE], '"wan2"') >= 0,
	   'shim append during the daemon\'s write: waits for the lock and is not lost');
	d.shutdown();

	// A RECORD IS TRUSTED ONLY WHOLE. Empty, torn, or the shim's appends
	// alone: read for the names, but "nothing recorded" is not believed —
	// trusted, it would revive every ifdown whose record went with the rest
	// of the file. (Interfaces up: the untrusted start's own guess is not
	// what is read here.)
	st = { up: true, pending: false, autostart: true, errors: [] };

	for (let c in [
		[ '',                    false, false, 'an empty file' ],
		[ '[ "wan", "wa',        false, true,  'a torn one' ],
		[ '"wan"\n',             false, true,  'the shim\'s appends alone' ],
		[ '[ "x" ]\n"wan"\n',    true,  true,  'the daemon\'s record with an append' ],
	]) {
		fx.files[FILE] = c[0];
		d = mk();
		eq([ d._admin_record_trusted, !!d._admin_downs.wan ], [ c[1], c[2] ],
		   sprintf('admin_downs: %s is %s', c[3], c[1] ? 'trusted' : 'read but not trusted'));
		d.shutdown();
	}
})();

// THE SECOND LOOK AT AN UNRECORDED DOWN IS ONE TIMER PER ENTRY, AND IT DIES
// WITH THE DAEMON'S INTEREST IN THE ENTRY. All three sites that ask for it
// (a registration, a settings event, a connect-first up) end in a kick; one
// timer each was one kick per event, and a timer outliving stop_local kicked
// from a daemon on its way out. Driven through a real loop with a short
// window, since the timer is the thing under test.
(() => {
	let fx = fakefx.create({ files: { '/tmp/test-admin-confirm.json': '[]' } });
	let calls = [], probes = 0, hook = null, ctxs = [];
	let netifd = { up: false, pending: false, autostart: false, errors: [] };
	let fake = {
		modem: { create: (o) => {
			hook = o.deps.on_event;
			return { id: o.id, state: 'READY', config: o.config, start: () => null, stop: () => null,
			         note_connect_success: () => null };
		} },
		context: { create: (o) => {
			let ctx = { state: 'CONNECTED', name: o.name, modem: o.modem, config: o.config,
			            settings: { ipv4: { addr: '10.11.12.99' } },
			            on_event: o.deps.on_event,
			            down: (cb) => cb ? cb() : null, up: (cb) => null, modem_event: () => null };
			push(ctxs, ctx);
			return ctx;
		} },
	};
	let mk = () => {
		calls = []; probes = 0;

		let d = daemon_mod.create({ timing: { ...TIMING, unrecorded_confirm_ms: 40 }, deps: {
			log: () => null, load_qmi: () => fake, datapath_fx: fx,
			giveups_file: '/tmp/test-giveups-confirm.json', admin_downs_file: '/tmp/test-admin-confirm.json',
			kick_interface:  (i) => push(calls, 'kick:' + i),
			renew_interface: (i) => push(calls, 'renew:' + i),
			down_interface:  (i) => push(calls, 'down:' + i),
			iface_status: (i, cb) => { probes++; cb(netifd); },
		} });

		d.apply_config(config.parse({ network: {
			m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
			wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3', apn: 'a', pdp_type: 'ipv4' },
		} }));
		d.contexts.wan.wanted = true;
		return d;
	};
	let spin = (ms) => { uloop.timer(ms, () => uloop.end()); uloop.run(); };
	let kicks = () => filter(calls, (c) => c == 'kick:wan');
	let ev = (d, what) => d.contexts.wan.ctx.on_event(d.contexts.wan.ctx, what, d.contexts.wan.ctx.settings);

	// the three sites, each armed and then stopped: no probe, no kick after
	let sites = {
		registration: (d) => { d.contexts.wan.ctx.state = 'IDLE'; hook(d.modems.m0.modem, 'registered', {}); },
		settings: (d) => ev(d, 'settings'),
		'connect-first': (d) => { d.contexts.wan._kick_after_connect = true; ev(d, 'up'); },
	};

	for (let site, arm in sites) {
		let d = mk();

		arm(d);
		ok(d.contexts.wan._confirm_timer != null, sprintf('confirm (%s): a second look is armed', site));

		let before = probes;

		d.stop_local();
		spin(120);
		eq([ probes - before, kicks() ], [ 0, [] ], sprintf('confirm (%s): stop_local cancels it — no probe, no kick', site));
		d.shutdown();
	}

	// ...and a reload (stop_context) and a shutdown cancel it too
	{
		let d = mk();
		ev(d, 'settings');
		d.shutdown();
		let before = probes;
		spin(120);
		eq([ probes - before, kicks() ], [ 0, [] ], 'confirm: shutdown cancels it');

		d = mk();
		ev(d, 'settings');
		let old = d.contexts.wan;
		d.apply_config(config.parse({ network: {
			m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
			wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3', apn: 'b', pdp_type: 'ipv4' },
		} }));
		ok(old._confirm_timer == null && old._confirm == null, 'confirm: a reload (stop_context) cancels the replaced entry\'s look');
		d.shutdown();
	}

	// a burst of settings events for one down: one look, one kick
	{
		let d = mk();

		let before = probes;

		ev(d, 'settings'); ev(d, 'settings'); ev(d, 'settings');
		spin(120);
		eq(kicks(), [ 'kick:wan' ], 'confirm: three settings events for one down — one kick');
		// three renew probes, and ONE second look
		eq(probes - before, 4, 'confirm: ...and one second look, not three');
		d.shutdown();
	}

	// THE SHIPPED WINDOW OUTLASTS netifd's SIGTERM->SIGKILL second before a
	// teardown can even start (proto-ext.c:780-788, netifd
	// 2026.07.08~6088f7b3): 2.3 s after the first look nothing is kicked yet
	{
		let d = mk();

		d.timing = { ...d.timing };
		delete d.timing.unrecorded_confirm_ms;
		ev(d, 'settings');
		spin(2300);
		eq(kicks(), [], 'confirm: the default window is longer than netifd\'s kill timeout plus a teardown start');
		d.shutdown();
	}

	// CONNECT-FIRST: the second look asks what the renew site asks — the
	// session still this one, and netifd not bringing it up by itself
	{
		let d = mk();

		d.contexts.wan._kick_after_connect = true;
		ev(d, 'up');
		netifd.pending = true;                      // netifd is setting it up now
		spin(120);
		eq(kicks(), [], 'connect-first: an interface netifd is bringing up is left to it');
		netifd.pending = false;

		d.contexts.wan._kick_after_connect = true;
		ev(d, 'up');
		d.contexts.wan.ctx.state = 'IDLE';          // the session went meanwhile
		spin(120);
		eq(kicks(), [], 'connect-first: a session that is gone is not kicked for');

		d.contexts.wan.ctx.state = 'CONNECTED';
		d.contexts.wan._kick_after_connect = true;
		ev(d, 'up');
		d.contexts.wan._conn_seq++;                 // ...or replaced by a newer one
		spin(120);
		eq(kicks(), [], 'connect-first: a superseded session is not kicked for');

		d.contexts.wan._kick_after_connect = true;
		ev(d, 'up');
		spin(120);
		eq(kicks(), [ 'kick:wan' ], 'connect-first: ...and the plain case still kicks');
		d.shutdown();
	}
})();

// write_atomic on a real filesystem: the content lands, the temporary does
// not stay behind
(() => {
	let fx = netlink_mod.default_fx(() => null);
	let p = '/tmp/wwand-test-write-atomic.json';

	let leftovers = () => length(glob(p + '.tmp*') ?? []);

	// what an earlier run (or a counter-proof of one) left behind
	for (let f in (glob(p + '*') ?? []))
		unlink(f);

	ok(fx.write_atomic(p, '[ "wan" ]') && fx.read(p) == '[ "wan" ]' && !leftovers(),
	   'write_atomic: replaces the file, no temporary left');
	ok(fx.write_atomic(p, '[]') && fx.read(p) == '[]', 'write_atomic: ...again over an existing one');
	ok(!fx.write_atomic('/nonexistent-dir/x.json', '[]'), 'write_atomic: false when it cannot write');

	// a write that fails half-way (a full tmpfs) leaves no temporary behind,
	// and each write has a temporary of its own
	let real = fx.write, tmps = [];

	fx.write = (path, data) => { push(tmps, path); real(path, 'half'); return false; };
	ok(!fx.write_atomic(p, '[ "x" ]') && fx.read(p) == '[]' && !leftovers(),
	   'write_atomic: a failed write leaves the old file and no temporary');
	fx.write_atomic(p, '[ "y" ]');
	ok(length(tmps) == 2 && tmps[0] != tmps[1], 'write_atomic: each write has a temporary of its own');
	fx.write = real;

	for (let f in (glob(p + '*') ?? []))
		unlink(f);

	// THE SHIM'S APPEND AND THE DAEMON'S LOCK EXCLUDE EACH OTHER: the append
	// block of the shim itself, run while default_fx holds the lock, waits
	// until it is released — then lands
	let dir = '/tmp/wwand-test-shimlock';
	let shim = readfile('../files/wwand-proto.sh') ?? '';
	let block = match(shim, /\n\t\t(\(\n[^\n]*\n[^\n]*admin_downs\.json\n\t\t\) 9>>\/tmp\/wwand\/state\/admin_downs\.lock)\n/);

	ok(block != null, 'shim lock: the teardown appends inside a flock block');

	if (block) {
		system(sprintf('rm -rf %s; mkdir -p %s', dir, dir));

		let sh = replace(replace(block[1], /\/tmp\/wwand\/state/g, dir), /\$interface/g, 'wanX');
		writefile(dir + '/append.sh', sh + '\n');

		let unlock = fx.lock(dir + '/admin_downs.lock');
		let rc = system(sprintf('timeout 1 sh %s/append.sh', dir));

		ok(unlock != null && rc != 0 && readfile(dir + '/admin_downs.json') == null,
		   'shim lock: the shim\'s append waits while the daemon holds the lock');
		unlock?.();
		rc = system(sprintf('timeout 2 sh %s/append.sh', dir));
		eq([ rc, readfile(dir + '/admin_downs.json') ], [ 0, '"wanX"\n' ],
		   'shim lock: ...and lands once it is released');
		system(sprintf('rm -rf %s', dir));
	}
})();

// THE OPERATOR'S IFDOWN AROUND A BLOCK. After the shim blocked a setup
// (sim_blocked), an ifdown is the operator's, not ours: it must not be
// swallowed as our down and revived at the next registration. And an ifdown
// with no context to take down (modem absent) is recorded all the same —
// the WAITING_MODEM error left on the interface is no evidence of ours.
(() => {
	let fx = fakefx.create();
	let hooks = {}, calls = [], st = null;
	let fake = {
		modem: { create: (o) => {
			hooks[o.id] = o.deps.on_event;
			return { id: o.id, state: 'READY', config: o.config, start: () => null, stop: () => null,
			         note_connect_success: () => null };
		} },
		context: { create: (o) => ({ state: 'IDLE', name: o.name, modem: o.modem, config: o.config,
		                             down: (cb) => cb ? cb() : null, up: (cb) => cb(null),
		                             modem_event: () => null }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: {
		log: () => null, load_qmi: () => fake, datapath_fx: fx,
		giveups_file: '/tmp/test-giveups-op.json', admin_downs_file: '/tmp/test-admin-op.json',
		kick_interface: (i) => push(calls, 'kick:' + i),
		down_interface: (i) => push(calls, 'down:' + i),
		iface_status: (i, cb) => cb(st),
	} });

	d.apply_config(config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
	} }));

	d.modems.m0.modem.state = 'SIM_BLOCKED';
	d.context_up('wan', () => null);    // answered sim_blocked: the shim blocks
	d.context_down('wan', () => null);  // ...and the operator stops it
	d.modems.m0.modem.state = 'READY';
	st = { up: false, pending: false, autostart: false, errors: [ { subsystem: 'wwand', code: 'PIN_FAILED' } ] };
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq(filter(calls, (c) => c == 'kick:wan'), [], 'block then ifdown: the operator\'s down stands');

	// modem absent: an up answered modem_absent still ends the operator's
	// down, and an ifdown with no context to take down is recorded anyway
	d.contexts.wan.ctx = null;
	d.context_up('wan', () => null);
	eq(index(fx.files['/tmp/test-admin-op.json'] ?? '', '"wan"'), -1,
	   'ifup answered modem_absent: the operator record is gone');
	d.context_down('wan', () => null);
	ok(index(fx.files['/tmp/test-admin-op.json'] ?? '', '"wan"') >= 0,
	   'ifdown without a context: recorded as the operator\'s');

	// ...as does one for an interface the daemon has no context for
	d.context_down('lte9', () => null);
	ok(index(fx.files['/tmp/test-admin-op.json'] ?? '', '"lte9"') >= 0, 'ifdown of an unknown interface: recorded');
	d.context_up('lte9', () => null);
	eq(index(fx.files['/tmp/test-admin-op.json'] ?? '', '"lte9"'), -1, '...and cleared by its ifup');
	d.shutdown();
})();

// A CHANGED wwand_sim, LIVE. The running modem gets the list and matches its
// card again — a new override takes effect, a deleted one stops — and a modem
// held at SIM_BLOCKED is restarted, the override may carry its PIN.
(() => {
	let made = 0, reapplied = 0, downs = 0;
	let fake = {
		modem: { create: (o) => { made++; return { id: o.id, state: 'READY', config: o.config,
		                                           info: { iccid: '89882390000064624748', imsi: '901280001430235' },
		                                           reapply_sim: (cb) => { reapplied++; cb(false); },
		                                           start: () => null, stop: () => null }; } },
		context: { create: (o) => ({ state: 'IDLE', down: (cb) => { downs++; return cb ? cb() : null; },
		                             up: (cb) => cb(null), modem_event: () => null }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: { log: () => null, load_qmi: () => fake } });
	let base = {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
	};
	let with_sim = (apn) => config.parse({ network: { ...base,
		s1: { '.type': 'wwand_sim', iccid: '89882390000064624748', apn: apn } } });

	d.apply_config(config.parse({ network: base }));
	d.apply_config(with_sim('one'));
	eq(d.modems.m0.modem.active_sim?.apn, 'one', 'live wwand_sim: a new override matches the card in use');
	reapplied = 0; downs = 0;
	d.contexts.wan.wanted = true;
	d.contexts.wan.ctx.state = 'CONNECTED';
	d.apply_config(with_sim('two'));
	eq(d.modems.m0.modem.active_sim?.apn, 'two', 'live wwand_sim: an edit takes effect');
	eq([ reapplied, downs ], [ 1, 1 ],
	   'live wwand_sim: ...applied like a card re-read (attach profile) and the session re-dialled');

	// an override for another card changes nothing for this one
	reapplied = 0; downs = 0;
	d.apply_config(config.parse({ network: { ...base,
		s1: { '.type': 'wwand_sim', iccid: '89882390000064624748', apn: 'two' },
		s2: { '.type': 'wwand_sim', iccid: '89490200001844967110', apn: 'other' } } }));
	eq([ reapplied, downs, d.modems.m0.modem.active_sim?.apn ], [ 0, 0, 'two' ],
	   'live wwand_sim: an override for another card touches nothing');

	// a label is not a setting: naming the card in use re-dials nothing (#44)
	reapplied = 0; downs = 0;
	d.apply_config(config.parse({ network: { ...base,
		s1: { '.type': 'wwand_sim', iccid: '89882390000064624748', apn: 'two', name: 'Work' } } }));
	eq([ reapplied, downs ], [ 0, 0 ], 'sim name: naming the card in use applies nothing and re-dials nothing');
	eq(d.status().modems.m0.sim_name, 'Work', 'sim name: the modem status shows the card by its name');
	eq(filter(d.sim_inventory().cards, (c) => c.iccid == '89882390000064624748')[0]?.name, 'Work',
	   'sim name: ...and so does the SIM inventory');
	eq([ d.sim_name_of('89882390000064624748'), d.sim_name_of('89882390000064624748F'), d.sim_name_of('1234567') ],
	   [ 'Work', 'Work', null ], 'sim name: the slot list finds it by the normalised ICCID, and nothing for another card');
	eq(d.sim_name_of('89882390000064624748', null, 'm0'), 'Work', 'sim name: ...and through the modem\'s own list');

	// matched by IMSI, as the modem matches it
	d.apply_config(config.parse({ network: { ...base,
		s1: { '.type': 'wwand_sim', iccid: '89882390000064624748', apn: 'two', name: 'Work' },
		s2: { '.type': 'wwand_sim', imsi: '262010000000001', name: 'Travel' } } }));
	eq(d.sim_name_of('89490000000000000001', '262010000000001', 'm0'), 'Travel',
	   'sim name: a section matched by IMSI names its card too');
	d.contexts.wan.ctx.state = 'IDLE';
	d.apply_config(config.parse({ network: base }));
	eq(d.modems.m0.modem.active_sim, null, 'live wwand_sim: a deleted one stops');

	// a new section that holds only a name is no override to apply
	reapplied = 0;
	d.apply_config(config.parse({ network: { ...base,
		s1: { '.type': 'wwand_sim', iccid: '89882390000064624748', name: 'Work' } } }));
	eq(reapplied, 0, 'sim name: a name-only section applies nothing to the card');
	d.apply_config(config.parse({ network: base }));
	eq(made, 1, 'live wwand_sim: ...all without a modem restart');

	d.modems.m0.modem.state = 'SIM_BLOCKED';
	d.apply_config(with_sim('three'));
	eq(made, 2, 'live wwand_sim: a modem waiting at SIM_BLOCKED is restarted (the override may carry its PIN)');
	d.shutdown();
})();

// A PINCODE EDIT, LIVE. Only the SIM step reads it: on a running modem it is
// handed over without a restart or a re-dial (a PIN change from LuCI writes it
// back, and that must not bounce the WAN) — but a modem AT its SIM step is
// restarted, because in SIM_UNLOCK the old PIN may be on its way to the card.
(() => {
	let made = 0, reapplied = 0, downs = 0;
	let fake = {
		modem: { create: (o) => { made++; return { id: o.id, state: 'READY', config: o.config,
		                                           info: { iccid: '89882390000064624748', imsi: '901280001430235' },
		                                           reapply_sim: (cb) => { reapplied++; cb(false); },
		                                           start: () => null, stop: () => null }; } },
		context: { create: (o) => ({ state: 'CONNECTED', down: (cb) => { downs++; return cb ? cb() : null; },
		                             up: (cb) => cb(null), modem_event: () => null }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: { log: () => null, load_qmi: () => fake } });
	let net = (mpin, spin) => config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi', pincode: mpin },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
		s1:  { '.type': 'wwand_sim', iccid: '89882390000064624748', apn: 'a', pincode: spin },
	} });

	d.apply_config(net('1234', '1111'));
	// the fake does no card read: match its card as the SIM step would
	d.modems.m0.modem.active_sim = d.modems.m0.modem.config.sims[0];
	d.contexts.wan.wanted = true;
	d.apply_config(net('5678', '1111'));
	eq([ made, downs ], [ 1, 0 ], 'live pincode: a modem PIN edit restarts nothing and re-dials nothing');
	eq(d.modems.m0.modem.config.pincode, '5678', 'live pincode: ...the running modem has the new one');

	d.apply_config(net('5678', '2222'));
	eq([ made, reapplied, downs ], [ 1, 0, 0 ], 'live pincode: a per-SIM PIN edit neither restarts nor re-applies');
	eq(d.modems.m0.modem.active_sim?.pincode, '2222', 'live pincode: ...and the matched override carries it');

	d.modems.m0.modem.state = 'SIM_UNLOCK';
	d.apply_config(net('9999', '2222'));
	eq(made, 2, 'live pincode: a modem in SIM_UNLOCK is restarted (the old PIN may be on its way)');
	d.shutdown();
})();

// A RELOAD WHILE AN ANSWER IS OUT. Neither the activation nor netifd's status
// probe can be cancelled, so both can land after a reload replaced the
// context. The registration probe must not kick or start the new context on
// its predecessor's status, and a late sim_blocked must not write a give-up
// — persisted — for an interface whose current context never gave up.
(() => {
	let fx = fakefx.create();
	let FILE = '/tmp/test-giveups-stale.json';
	let hooks = {}, calls = [], parked = [], upcb = null;
	let fake = {
		modem: { create: (o) => {
			hooks[o.id] = o.deps.on_event;
			return { id: o.id, state: 'READY', config: o.config, start: () => null, stop: () => null,
			         note_connect_success: () => null };
		} },
		context: { create: (o) => ({ state: 'IDLE', name: o.name, modem: o.modem, config: o.config,
		                             down: (cb) => cb ? cb() : null, up: (cb) => { upcb = cb; },
		                             modem_event: () => null }) },
	};
	let net = (apn) => config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: apn },
	} });
	// a start after one that wrote its record: the first start's one look
	// at every interface (seed_admin_record) is not what this is about
	fx.files['/tmp/test-admin-stale.json'] = '[]';

	let d = daemon_mod.create({ timing: TIMING, deps: {
		log: () => null, load_qmi: () => fake, datapath_fx: fx,
		giveups_file: FILE, admin_downs_file: '/tmp/test-admin-stale.json',
		kick_interface: (i) => push(calls, 'kick:' + i),
		down_interface: (i) => push(calls, 'down:' + i),
		iface_status: (i, cb) => push(parked, cb),
	} });

	d.apply_config(net('a'));
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq(length(parked), 1, 'stale probe: the registration asks netifd');

	d.apply_config(net('b'));           // the context is rebuilt meanwhile
	for (let cb in parked)
		cb({ up: false, pending: false, autostart: true });
	eq(calls, [], 'stale probe: an answer for the retired context kicks nothing');

	let got = null;

	d.context_up('wan', (e) => { got = e; });
	ok(upcb != null, 'stale answer: the activation is out');
	d.apply_config(net('c'));           // replaced while it runs
	upcb({ error: 'sim_blocked' });
	eq(got?.error, 'sim_blocked', 'stale answer: netifd still gets its answer');
	eq([ d.contexts.wan.reconnect_on_register, index(fx.files[FILE] ?? '', '"wan"') ], [ false, -1 ],
	   'stale answer: no give-up written for the new context, nor persisted');
	d.shutdown();
})();

// ...and what the mark is FOR: after the restart the modem registers, netifd
// has the interface down with autostart cleared (our own down), and the
// interface is kicked back up — not read as an operator ifdown. The previous
// version restored the flag but started the context wanted, so the ready
// path parked it (found by audit, 2026-09-27). Also: the teardown netifd runs
// after a down WE issued keeps the give-up; a removed interface loses its mark.
(() => {
	let fx = fakefx.create();
	let FILE = '/tmp/test-giveups2.json';
	let hooks = {}, calls = [];

	fx.files[FILE] = '[ "wan" ]';

	let fake = {
		modem: { create: (o) => {
			hooks[o.id] = o.deps.on_event;
			return { id: o.id, state: 'READY', config: o.config, start: () => null, stop: () => null,
			         note_connect_success: () => null };
		} },
		context: { create: (o) => ({ state: 'IDLE', name: o.name, modem: o.modem, config: o.config,
		                             down: (cb) => cb ? cb() : null, up: (cb) => cb(null),
		                             modem_event: () => null }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: {
		log: () => null, load_qmi: () => fake, datapath_fx: fx, giveups_file: FILE,
		kick_interface: (i) => push(calls, 'kick:' + i),
		down_interface: (i) => push(calls, 'down:' + i),
		iface_status: (i, cb) => cb({ up: false, autostart: false }),
	} });

	d.apply_config(config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
	} }));

	eq([ d.contexts.wan.wanted, d.contexts.wan.reconnect_on_register ], [ false, true ],
	   'give-up restored: not wanted until the modem is back, re-armable');

	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq(calls, [ 'kick:wan' ], 'give-up restored: the registration kicks it back up (our own down, not an ifdown)');
	eq(d.contexts.wan.wanted, true, 'give-up restored: ...and it is wanted again');

	// a SIM block: we mark our down and down it; netifd's teardown comes back
	// through context_down and must not undo the give-up
	d.contexts.wan.ctx.state = 'CONNECTED';
	hooks.m0(d.modems.m0.modem, 'sim_blocked', {});
	d.context_down('wan', () => null);
	eq(d.contexts.wan.reconnect_on_register, true, 'SIM block: the teardown of our own down keeps the give-up');
	ok(index(fx.files[FILE] ?? '', '"wan"') >= 0, 'SIM block: ...in the file too');

	// an operator's ifup ends the give-up; a later ifdown is theirs, even
	// inside our marker's window — it is not brought back
	calls = [];
	d.context_up('wan', () => null);
	eq(d.contexts.wan.reconnect_on_register, false, 'ifup: the give-up is over');
	eq(index(fx.files[FILE] ?? '', '"wan"'), -1, 'ifup: ...in the file too');
	d.contexts.wan.ctx.state = 'CONNECTED';
	d.context_down('wan', () => null);
	eq([ d.contexts.wan.wanted, d.contexts.wan.reconnect_on_register ], [ false, false ],
	   'ifup then ifdown within the window: the operator\'s down, not re-armed');
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq(filter(calls, (c) => c == 'kick:wan'), [], '...and the next registration does not bring it back');

	// An eSIM profile switch: the modem is without a card for a moment
	// (SIM_BLOCKED), and netifd's own restart of the interface lands in that
	// window. context_up answers sim_blocked, the shim BLOCKS the restart
	// (proto_block_restart: autostart off) — and once the new profile
	// registers, the interface has to come back by itself.
	calls = [];
	d.modems.m0.modem.state = 'SIM_BLOCKED';
	hooks.m0(d.modems.m0.modem, 'sim_blocked', { reason: 'no_sim' });
	d.contexts.wan.ctx.state = 'IDLE';

	let upr = null;

	d.context_up('wan', (e) => { upr = e; });
	eq(upr?.error, 'sim_blocked', 'profile switch: a setup during the switch is answered sim_blocked (the shim blocks)');
	eq([ d.contexts.wan.wanted, d.contexts.wan.reconnect_on_register ], [ false, true ],
	   'profile switch: ...and the daemon notes that block as its own give-up');

	d.modems.m0.modem.state = 'READY';
	calls = [];
	hooks.m0(d.modems.m0.modem, 'registered', {});
	eq(filter(calls, (c) => c == 'kick:wan'), [ 'kick:wan' ],
	   'profile switch: the new profile registered — the blocked interface is brought back up');
	d.shutdown();
})();

// The same card whose IMSI only now became readable is not a new card: after
// a card change the IMSI is cleared and a slow card is read again until it
// has one — "ICCID/" then "ICCID/IMSI" must not drop the session that came up
// on the first read (found by audit, 2026-09-27). A different card still does.
(() => {
	let hooks = {}, downs = 0;
	let fake = {
		modem: { create: (o) => {
			hooks[o.id] = o.deps.on_event;
			return { id: o.id, state: 'READY', config: o.config, start: () => null, stop: () => null,
			         note_connect_success: () => null };
		} },
		context: { create: (o) => ({ state: 'CONNECTED', name: o.name, modem: o.modem, config: o.config,
		                             down: (cb) => { downs++; return cb ? cb() : null; }, up: (cb) => cb(null),
		                             modem_event: () => null }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: { log: () => null, load_qmi: () => fake,
		iface_status: (i, cb) => cb({ up: true, autostart: true }) } });

	d.apply_config(config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
	} }));
	d.contexts.wan.wanted = true;

	let m = d.modems.m0.modem;

	hooks.m0(m, 'sim_refresh', { iccid: '8949000000000000001', imsi: '262010000000001' });
	hooks.m0(m, 'sim_refresh', { iccid: '8988000000000000002', imsi: null });
	let after_change = downs;

	ok(after_change > 0, 'identity: a new card drops the session');
	hooks.m0(m, 'sim_refresh', { iccid: '8988000000000000002', imsi: '901280000000002' });
	eq(downs, after_change, 'identity: its IMSI read a moment later is not another change');

	// ...but the same ICCID with ANOTHER IMSI is a new subscription (an
	// IMSI-switching applet), also when a read without the IMSI came between
	d.contexts.wan.ctx.state = 'CONNECTED';
	d.contexts.wan.wanted = true;
	hooks.m0(m, 'sim_refresh', { iccid: '8988000000000000002', imsi: null });
	eq(downs, after_change, 'identity: a read without the IMSI changes nothing');
	hooks.m0(m, 'sim_refresh', { iccid: '8988000000000000002', imsi: '901280000000003' });
	ok(downs > after_change, 'identity: another IMSI behind the same ICCID drops the session');
	d.shutdown();
})();

// A NEW wwand_sim DOES NOT RESTART THE MODEM. The SIM overrides ride on the
// modem's config and were part of its reload signature, so adding one — by
// hand, or wwand-rsim keeping a lender's settings — restarted every modem:
// connections dropped, and on an MBIM modem the QMI passthrough a plugin was
// asking for at that moment (HW-seen on the GL-X3000, 2026-09-27). They are
// handed to the running modem instead.
(() => {
	let made = 0;
	let fake = {
		modem: { create: (o) => { made++; return { id: o.id, state: 'READY', config: o.config,
		                                           start: () => null, stop: () => null }; } },
		context: { create: (o) => ({ state: 'IDLE', down: (cb) => cb ? cb() : null, up: (cb) => cb(null),
		                             modem_event: () => null }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: { log: () => null, load_qmi: () => fake } });
	let net = {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', apn: 'a' },
	};

	d.apply_config(config.parse({ network: net }));
	let m = d.modems.m0.modem;

	d.apply_config(config.parse({ network: { ...net,
		s1: { '.type': 'wwand_sim', iccid: '89882390000064624748', apn: 'apn.global-m2m.net' } } }));

	eq([ made, d.modems.m0.modem === m ], [ 1, true ], 'new wwand_sim: the modem keeps running (no restart)');
	eq(d.modems.m0.modem.config.sims?.[0]?.apn, 'apn.global-m2m.net', 'new wwand_sim: ...and has it for its next card read');
	d.shutdown();
})();

// REMOTE SIM SUPPORT, from the services the modem lists: QMI UIM Remote
// (0x32 = 50) natively, or over the QMI-over-MBIM passthrough — never from
// the model. HW: RG650E lists 50(1.5) (yes), E392 does not (no), 245,
// 2026-09-28.
{
	let mods = {};
	let fake = {
		modem: { create: (o) => (mods[o.id] = { id: o.id, state: 'READY', config: o.config,
		                                        start: () => null, stop: () => null }) },
		context: { create: (o) => ({ state: 'IDLE', down: (cb) => cb ? cb() : null, up: (cb) => cb(null),
		                             modem_event: () => null }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: { log: () => null, load_qmi: () => fake, load_mbim: () => fake } });

	d.apply_config(config.parse({ network: {
		q:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		mb: { '.type': 'wwand_modem', device: '/dev/mock1', protocol: 'mbim' },
	} }));

	let rs = (n) => d.status().modems[n].remote_sim;

	eq(rs('q')?.supported, null, 'remote SIM: QMI services not read yet — unknown, not no');
	mods.q.services = { '1': {}, '50': { major: 1, minor: 5 } };
	eq(rs('q'), { supported: true, via: 'qmi' }, 'remote SIM: UIM Remote listed over QMI — yes');
	mods.q.services = { '1': {}, '26': {} };
	eq(rs('q')?.supported, false, 'remote SIM: not listed — no');

	eq(rs('mb')?.supported, null, 'remote SIM: MBIM before its passthrough is up — unknown');
	mods.mb.pt = { services: { '3': true, '50': true } };
	eq(rs('mb'), { supported: true, via: 'mbim-passthrough' }, 'remote SIM: MBIM, UIM Remote over the passthrough — yes');
	mods.mb.pt = { services: { '3': true } };
	eq(rs('mb')?.supported, false, 'remote SIM: the passthrough without UIM Remote — no');
	mods.mb.pt = null;
	mods.mb._pt_failed = true;
	eq(rs('mb')?.supported, false, 'remote SIM: no passthrough on this MBIM modem — no');

	// ...but on a Quectel "not listed" is usually "switched off": the service
	// is registered only when an EFS item enables it, read at boot (RG502Q-EA,
	// EG06-E: listed only after 00 -> 01 and a reset, 2026-10-24). The tick asks
	// once; the reason then says which it is.
	let sent = [], answer = null;
	mods.q.services = { '1': {}, '26': {} };
	mods.q.info = { manufacturer: 'Quectel' };
	mods.q.at = { send: (cmd, cb) => { push(sent, cmd); cb(answer.err, answer.res); } };
	mods.mb.info = { manufacturer: 'Quectel' };
	mods.mb.at = mods.q.at;
	mods.q.services = null;
	d._tick();
	eq(length(sent), 0, 'remote SIM switch: no service list (QMI not read, MBIM passthrough failed) — not asked');
	mods.q.services = { '1': {}, '26': {} };

	answer = { err: null, res: { lines: [ '+QNVFR: 00' ] } };
	d._tick();
	eq(length(sent), 1, 'remote SIM switch: a Quectel that does not list UIM Remote is asked once');
	ok(index(sent[0], 'uim_remote_service_enable') > 0, 'remote SIM switch: ...for the EFS enable item');
	eq([ rs('q')?.supported, rs('q')?.switch ], [ false, 'off' ], 'remote SIM switch: 00 — off');
	ok(index(rs('q')?.reason ?? '', 'switched off in the modem firmware') >= 0, 'remote SIM switch: ...and the reason says so, with the remedy');
	d._tick();
	eq(length(sent), 1, 'remote SIM switch: ...and not again');

	delete mods.q.uim_remote_switch;
	answer = { err: { error: 'ERROR' }, res: null };
	d._tick();
	eq(rs('q')?.switch, 'unset', 'remote SIM switch: ERROR — the item does not exist, the firmware default (off)');

	delete mods.q.uim_remote_switch;
	delete mods.q._uimrmt_tries;
	answer = { err: { error: 'cme', code: '14' }, res: null };
	d._tick();
	eq(rs('q')?.switch, null, 'remote SIM switch: SIM busy (CME 14) is not an unset item');
	answer = { err: { error: 'cme', code: '4' }, res: null };
	d._tick(); d._tick();
	eq([ rs('q')?.switch, mods.q._uimrmt_tries ], [ null, 3 ], 'remote SIM switch: another CME says nothing about it — not asked again');

	delete mods.q._uimrmt_tries;
	answer = { err: null, res: { lines: [ '+QNVFR:' ] } };
	d._tick();
	answer = { err: null, res: { lines: [ '+QNVFR: FF' ] } };
	d._tick();
	eq(rs('q')?.switch, null, 'remote SIM switch: an empty or unknown value is neither off nor on');

	delete mods.q.uim_remote_switch;
	delete mods.q._uimrmt_tries;
	answer = { err: null, res: { lines: [ '+QNVFR: 01' ] } };
	d._tick();
	ok(rs('q')?.switch == 'on' && index(rs('q').reason, 'needs a reset') > 0,
		'remote SIM switch: 01 but not listed — on, and read at boot: needs a reset');

	delete mods.q.uim_remote_switch;
	delete mods.q._uimrmt_tries;
	answer = { err: { error: 'timeout' }, res: null };
	d._tick(); d._tick(); d._tick(); d._tick();
	eq([ mods.q.uim_remote_switch, length(sent) ], [ null, 10 ],
		'remote SIM switch: a port that does not answer is tried three times, then left alone');

	sent = [];
	delete mods.q._uimrmt_tries;
	mods.q.services = { '1': {}, '50': {} };
	d._tick();
	eq(length(sent), 0, 'remote SIM switch: a modem that lists UIM Remote is not asked');
	mods.q.services = { '1': {} };
	mods.q.info = { manufacturer: 'Sierra Wireless' };
	d._tick();
	eq([ length(sent), rs('q')?.reason ], [ 0, 'the modem offers no QMI UIM Remote service' ],
		'remote SIM switch: another vendor is not asked, and keeps the plain reason');
	d.shutdown();
}

// --- a QRTR modem is present once DMS is on the bus (ddimension/wwand#46) ---------
//
// QRTR has no device node and no hotplug, and its socket opens whether or not
// a modem is there. So presence is the probe's answer: no DMS on the bus, the
// modem WAITS like a missing cdc-wdm (no hub whose every request would fail
// and climb the recovery ladder), and the tick brings it up once DMS shows.
{
	let node = null, made = [];
	let fake = {
		modem: { create: (o) => (push(made, o), { id: o.id, state: 'INIT', config: o.config,
			start: () => null, stop: () => null }) },
		context: { create: (o) => ({ state: 'IDLE', name: o.name, modem: o.modem }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: {
		log: () => null, load_qmi: () => fake,
		qrtr_probe: (cfg) => node,
	} });

	d.apply_config(config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: 'qrtr', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'mhi_hwip0', apn: 'a' },
	} }));

	eq([ d.modems.m0.modem, length(made) ], [ null, 0 ], 'qrtr: no DMS on the bus -> no modem built');
	ok(match(d.modems.m0.control_note ?? '', /waiting for modem \(no QMI service on the QRTR bus\)/),
		'qrtr: ...it waits, and says why');

	node = 1;
	d.modems.m0._waiting_logged = 0;
	d._tick();
	ok(d.modems.m0.modem != null && made[0]?.device == 'qrtr', 'qrtr: DMS on the bus -> the tick builds it on device qrtr');
	eq(d.modems.m0.control_note, null, 'qrtr: ...and the wait note is gone');
	d.shutdown();
}

// --- ...and without the MHI QRTR driver it says what to install ---------------
//
// kmod-qrtr-mhi is opt-in (ddimension/openwrt-repo#7): a box upgraded from a
// wwand-mhi that pulled it in loses it, and "no QMI service" would then read
// like a modem still booting, forever.
{
	let d = daemon_mod.create({ timing: TIMING, deps: {
		log: () => null, load_qmi: () => null,
		qrtr_probe: (cfg) => null,
		qrtr_channel_missing: () => true,
	} });

	d.apply_config(config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: 'qrtr', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'mhi_hwip0', apn: 'a' },
	} }));

	ok(match(d.modems.m0.control_note ?? '', /no QRTR channel driver on the MHI bus: kmod-qrtr-mhi not installed or not loaded/),
		'qrtr: no channel driver -> the wait note names the package');
	d.shutdown();
}

// --- a live APN change re-programs the attach profile (deborah-3) ------------
//
// The attach profile belongs to the modem and is programmed at its init; a
// changed APN, PDP type or login on a running modem's interface must reach it
// without a restart. Anything else on the interface (mtu) must not.
{
	let reapplied = 0;
	let fake = {
		modem: { create: (o) => ({ id: o.id, state: 'READY', config: o.config,
			start: () => null, stop: () => null, reapply_sim: () => reapplied++ }) },
		context: { create: (o) => ({ state: 'IDLE', name: o.name, modem: o.modem,
			down: (cb) => cb ? cb() : null }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: { log: () => null, load_qmi: () => fake } });
	let net = (iface) => config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', ...iface },
	} });

	d.apply_config(net({ apn: 'web' }));
	eq(reapplied, 0, 'live attach: nothing on the first load');

	d.apply_config(net({ apn: 'internet.telekom' }));
	eq(reapplied, 1, 'live attach: a changed APN re-programs the attach profile');

	d.apply_config(net({ apn: 'internet.telekom', pdp_type: 'ipv4' }));
	eq(reapplied, 2, 'live attach: ...so does a changed PDP type');

	d.apply_config(net({ apn: 'internet.telekom', pdp_type: 'ipv4', mtu: '1400' }));
	eq(reapplied, 2, 'live attach: an unrelated option does not');
	d.shutdown();
}

// --- deborah-3 (MC7710): never stop a live session for our own reset, and an
// unanswered dial frees the modem's data service with one radio cycle ------
{
	let ctx_ev = null, downs = 0, reattaches = 0, reattach_cb = null;
	let the_ctx = null;
	let fake = {
		modem: { create: (o) => {
			let m = { id: o.id, state: 'READY', config: o.config,
				start: () => null, stop: () => null, note_connect_failure: () => null,
				reattach: (cb) => { reattaches++; reattach_cb = cb; } };

			// the flag handling of modem_common with_sessions_released, no
			// sessions to stop (the one context failed its dial)
			m.with_sessions_released = (reason, fn, cb) => {
				m._reattaching = true;
				fn((e, r) => { m._reattaching = false; cb(e, r, [], []); });
			};
			return m;
		} },
		context: { create: (o) => (ctx_ev = o.deps.on_event,
			the_ctx = { state: 'CONNECTED', name: o.name, modem: o.modem,
			            down: (cb) => { downs++; cb ? cb() : null; },
			            up: (cb) => cb ? cb(null) : null }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: { log: () => null, load_qmi: () => fake } });
	d.apply_config(config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'a' },
	} }));

	// A: the reset's down reaches context_down while the context is connected
	d.contexts.wan._reset_pending = true;
	let res = null;
	d.context_down('wan', (e, r) => { res = [ e, r ]; });
	eq([ downs, res?.[0], d.contexts.wan._reset_pending ], [ 0, null, false ],
		'reset of a pending setup: a connected session is kept, not stopped');

	// ...an IDLE one is torn down as before (the orphaned-setup case)
	the_ctx.state = 'IDLE';
	d.contexts.wan._reset_pending = true;
	d.context_down('wan', () => null);
	eq(downs, 1, 'reset of a pending setup: an idle context still goes down');

	// B: an unanswered START_NETWORK cycles the radio once per 10 min
	let fail = (err) => ctx_ev(the_ctx, 'error', { stage: 'start_network', err: err });
	d.contexts.wan.wanted = true;
	fail({ error: 'timeout' });
	eq(reattaches, 1, 'unanswered dial: one radio cycle at once');
	eq([ the_ctx.modem._reattaching, d.contexts.wan.hold_timer == null ], [ true, true ],
		'unanswered dial: the reconnect waits for the radio cycle');
	reattach_cb(null, { ok: true });
	eq([ the_ctx.modem._reattaching, d.contexts.wan.hold_timer != null ], [ false, true ],
		'unanswered dial: ...and starts when it ends');
	fail({ error: 'timeout' });
	eq(reattaches, 1, 'unanswered dial: ...not again within 10 min');

	d.modems.m0._wds_bounce_at = null;
	fail({ error: 'qmi', code: 14 });
	eq(reattaches, 1, 'a dial the modem REFUSED does not cycle the radio');
	d.shutdown();
}

// --- a modem parked on a configuration error stays parked on hotplug --------
// make_fail parks it in ABSENT with `config_error` set (#66). The hotplug
// add path restarts AT-less ABSENT modems (the NCM tty-arrival cue); an
// unrelated device arriving must not un-park this one, while an ordinary
// backoff-waiting modem is still restarted.
{
	let hp = daemon_mod.create({ timing: TIMING, deps: { log: (l, m) => null } });
	let starts = { parked: 0, waiting: 0 };
	hp.autosetup = false;
	hp.modems = {
		parked: { cfg: {}, modem: { state: 'ABSENT', config_error: 'configuration error in datapath: x',
		                            start: () => starts.parked++ } },
		waiting: { cfg: {}, modem: { state: 'ABSENT', start: () => starts.waiting++ } },
	};
	hp.contexts = {};
	hp.hotplug('add', 'ttyUSB9');
	eq(starts.parked, 0, 'hotplug: a modem parked on a config error is not restarted');
	eq(starts.waiting, 1, 'hotplug: ...an ordinary ABSENT modem still is');
}

// THE TRANSMIT WATCHDOG, READ ON THE TICK. The daemon samples the kernel's
// tx_timeout count of each modem's data netdev, reports it in status(), and
// hands a stall that lasts tx_stall_timeout to the modem's zero-rx recovery
// (ddimension/wwand#72: the modem stopped taking packets and the link froze
// until a manual restart).
{
	let fx = fakefx.create({ files: {} });
	let now = 0, n = 4, trips = [];
	let fake = {
		modem: { create: (o) => ({
			id: o.id, state: 'READY', config: o.config, start: () => null, stop: () => null,
			datapath: { parent: 'wwq0' }, counters: { proto_errors: 0 },
			trip_zero_rx: (why) => push(trips, why),
		}) },
		context: { create: (o) => ({ state: 'CONNECTED', name: o.name, modem: o.modem, config: o.config,
			down: (cb) => cb ? cb() : null, up: (cb) => null, modem_event: () => null }) },
	};
	let mkd = (opts) => {
		let d = daemon_mod.create({ timing: { ...TIMING, mono: () => now, tx_queue_stats: (dev) => (dev == 'wwq0') ? { timeouts: n, tx_packets: 500 } : null },
			deps: { log: () => null, load_qmi: () => fake, datapath_fx: fx,
				giveups_file: '/tmp/test-giveups-txs.json', admin_downs_file: '/tmp/test-admin-txs.json',
				kick_interface: () => null, renew_interface: () => null, down_interface: () => null,
				iface_status: (i, cb) => cb({ up: false, pending: false, autostart: false, errors: [] }) } });

		d.apply_config(config.parse({ network: {
			m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi', ...opts },
			wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3', apn: 'a', pdp_type: 'ipv4' },
		} }));
		return d;
	};

	let d = mkd({});
	d._tick();
	eq(d.status().modems.m0.tx_stall, { netdev: 'wwq0', timeouts: 0, stalled_s: null },
	   'tx stall: status reports the watched netdev, timeouts before the watch not counted');

	for (now = 10; now <= 130; now += 10) {
		n++;
		d._tick();
	}
	now = 130;
	eq(d.status().modems.m0.tx_stall?.stalled_s, 120, 'tx stall: status shows how long the queue has been stuck');
	eq(trips, [ 'tx stall' ], 'tx stall: 120 s (the default) hands it to the modem recovery, once');
	d.shutdown();

	trips = []; now = 0; n = 0;
	d = mkd({ tx_stall_timeout: '0' });
	for (now = 10; now <= 300; now += 10) {
		n++;
		d._tick();
	}
	eq(trips, [], 'tx stall: tx_stall_timeout 0 only watches');
	eq(d.status().modems.m0.tx_stall?.timeouts, 30, 'tx stall: ...and still counts');
	d.shutdown();
	unlink('/tmp/test-giveups-txs.json');
	unlink('/tmp/test-admin-txs.json');
}

// --- deps.sim_bring: a plugin takes the next step towards a card ----------------
// (wwand-rsim lending a card the modem does not run on): the step an
// ICCID-bound interface takes, the slot first, not forced
(() => {
	let A = '89490200001022832490', B = '89882390001598474352';
	let ops = [], pd = null;
	let fake = {
		modem: { create: (o) => ({
			id: o.id, state: 'READY', config: o.config,
			info: { iccid: A }, active_slot: 1,
			slots: [ { physical: 1, iccid: A, active: true }, { physical: 2, iccid: B, active: false } ],
			start: () => null, stop: () => null, set_opmode: (mode, cb) => cb(null),
		}) },
		context: { create: (o) => ({ state: 'IDLE', down: (cb) => cb ? cb() : null, status: () => ({ state: 'IDLE' }) }) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: { log: () => null, load_qmi: () => fake,
		giveups_file: '/tmp/test-giveups-bring.json', admin_downs_file: '/tmp/test-admin-bring.json',
		plugins: [ { name: 'cap', options: [], mod: { create: (dd) => { pd = dd; return {}; } } } ] } });

	d.modem_sim_switch_slot = (mn, slot, cb, opts) => {
		push(ops, sprintf('slot:%s:%d:%s', mn, slot, opts?.force ? 'force' : '-'));
		cb(null, { slot: slot });
	};
	d.apply_config(config.parse({ network: {
		m0:  { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a' },
	} }));
	d.esim_guard('m0', 'enable');   // loads the plugins
	ok(type(pd?.sim_bring) == 'function', 'sim_bring: a plugin dep');

	let got = null;
	pd.sim_bring('m0', B + 'F', (e, p) => { got = [ e, p?.action, p?.slot ]; });
	eq(got, [ null, 'slot', 2 ], 'sim_bring: the card in another slot -> that slot is switched to');
	eq(ops, [ 'slot:m0:2:-' ], 'sim_bring: ...not forced (an ICCID-bound interface or an eIM guard can still say no)');

	d.modems.m0.modem.info.iccid = B;
	d.modems.m0.modem.active_slot = 2;
	pd.sim_bring('m0', B, (e, p) => { got = [ e, p?.action ]; });
	eq(got, [ null, 'ok' ], 'sim_bring: the modem runs it -> ok');
	pd.sim_bring('m0', '89000000000000000001', (e, p) => { got = [ e, p?.action ]; });
	eq(got, [ null, 'refuse' ], 'sim_bring: a card never seen here -> refuse');
	d.shutdown();
	unlink('/tmp/test-giveups-bring.json');
	unlink('/tmp/test-admin-bring.json');
})();

// --- ICCID-bound interfaces (option iccid) ----------------------------------
// The card is the connection's: an ifup on a modem running another card
// switches to it and dials once it is in use; another bound interface using
// the modem keeps it (first come wins); a card change under a bound interface
// takes it down rather than re-dialling it on the wrong subscription.
(() => {
	let A = '89490200001022832490', B = '89882390001598474352';
	let ops = [], evs = {}, modem;
	let fake = {
		modem: { create: (o) => (evs[o.id] = o.deps?.on_event, modem = {
			id: o.id, state: 'READY', config: o.config,
			info: { iccid: A }, active_slot: 1,
			slots: [ { physical: 1, iccid: A, active: true }, { physical: 2, iccid: B, active: false } ],
			start: () => null, stop: () => null,
			set_opmode: (mode, cb) => cb(null),
		}) },
		context: { create: (o) => ({
			state: 'IDLE', name: o.name, modem: o.modem,
			up: function(cb) { push(ops, 'dial:' + o.name); this.state = 'CONNECTED'; cb(null); },
			down: function(cb) { this.state = 'IDLE'; cb ? cb() : null; },
			status: function() { return { state: this.state }; },
		}) },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: { log: () => null, load_qmi: () => fake,
		giveups_file: '/tmp/test-giveups-iccid.json', admin_downs_file: '/tmp/test-admin-iccid.json',
		down_interface: (i) => push(ops, 'down:' + i) } });
	let real_switch = d.modem_sim_switch_slot;

	d.modem_sim_switch_slot = (mn, slot, cb, opts) => {
		push(ops, sprintf('slot:%s:%d:%s', mn, slot, opts?.for_interface ?? '-'));
		cb(null, { slot: slot });
	};
	d.apply_config(config.parse({ network: {
		m0:   { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		home: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', iccid: A },
		away: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3b', iccid: B + 'F', auto: '0' },
		any:  { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3c' },
	} }));

	let up = (n) => { let r = {}; d.context_up(n, (e, res) => { r.err = e; r.res = res; }); return r; };
	let siminv_holder = (dd) => sim_inv.bind_holder(dd.contexts, 'home', 'm0', A);

	eq(d.contexts.away.cfg.iccid, B, 'iccid: normalised on parse (the trailing F a modem prints)');
	eq(d.modems.m0.modem.bound_iccid(), { iccid: A, interface: 'home' },
	   'iccid: the bring-up asserts the slot of the auto interface\'s card');
	d._admin_downs.home = true;
	eq(d.modems.m0.modem.bound_iccid(), null, 'iccid: ...not of one the operator took down');
	delete d._admin_downs.home;

	ops = [];
	eq(up('home').err, null, 'iccid: the card in use — dialled as any interface');
	eq(ops, [ 'dial:home' ], 'iccid: ...with no switch');
	eq(d.status().contexts.home.sim, { want: A, state: 'ok', reason: null }, 'iccid: status says the card is in use');

	ops = [];
	let r = up('away');
	eq([ r.err?.error, ops ], [ 'sim_in_use', [] ], 'iccid: another bound interface up on its card keeps the modem');
	ok(index(r.err?.detail ?? '', 'interface home,') >= 0, 'iccid: ...and the refusal names it');
	eq(d.contexts.away.wanted, false, 'iccid: the refused interface is not wanted (no kick on the next registration)');

	// an unbound interface takes whatever card the modem runs
	ops = [];
	eq(up('any').err, null, 'iccid: an unbound interface is not held off');

	// the operator's own slot switch would pull the card from under home
	let sw = null;
	real_switch('m0', 2, (e) => sw = e);
	eq(sw?.error, 'sim_in_use', 'iccid: a manual slot switch under a bound interface is refused');
	eq(d.sim_bound_user('m0', { force: true }), null, 'iccid: ...unless forced');

	// home goes down: away may switch now
	d.contexts.home.ctx.state = 'IDLE';
	d.contexts.any.ctx.state = 'IDLE';
	ops = [];
	r = up('away');
	eq([ r.err?.error, ops ], [ 'sim_switching', [ 'slot:m0:2:away' ] ],
	   'iccid: an ifup switches to the slot that holds its card, and waits');
	eq(d.status().contexts.away.sim.state, 'switching', 'iccid: status says the switch is under way');

	ops = [];
	r = up('home');
	eq(r.err?.error, 'sim_in_use', 'iccid: a switch under way holds the modem as well');

	// ...until its interface is taken down: the down ends the switch
	d.context_down('away', () => null);
	eq(d.contexts.away._sim_switch, null, 'iccid: an ifdown ends the switch it started');
	eq(siminv_holder(d), null, 'iccid: ...and nothing holds the modem any more');
	up('away');

	// a two-step switch: the slot comes up on the profile that eUICC had
	// enabled, not the wanted one — a step on the way, not a card change
	evs.m0(modem, 'sim_refresh', { iccid: A, imsi: '262' });
	ops = [];
	evs.m0(modem, 'sim_refresh', { iccid: '89011111111111111111', imsi: '999' });
	eq([ filter(ops, (o) => index(o, 'down:') == 0), d.contexts.away.wanted,
	     d.contexts.away._sim_switch != null, d.status().contexts.away.sim.state ],
	   [ [], true, true, 'switching' ],
	   'iccid: another card read during its own switch does not take the interface down');

	// the card came up and the modem registered: the next setup dials
	modem.info.iccid = B;
	modem.active_slot = 2;
	ops = [];
	eq(up('away').err, null, 'iccid: once the modem runs the card, the ifup dials');
	eq([ ops, d.contexts.away._sim_switch, d.status().contexts.away.sim.state ], [ [ 'dial:away' ], null, 'ok' ],
	   'iccid: ...and the switch is over');

	// the card changes under it (the operator, a card's own IPA): down, not re-dialled
	d.contexts.away.wanted = true;
	ops = [];
	modem.info.iccid = A;
	evs.m0(modem, 'sim_refresh', { iccid: B, imsi: '901' });
	evs.m0(modem, 'sim_refresh', { iccid: A, imsi: '262' });
	eq(filter(ops, (o) => index(o, 'down:') == 0 || o == 'dial:away'), [ 'down:away' ],
	   'iccid: a card change under a bound interface takes it down (an unbound one re-dials)');
	eq([ d.contexts.away.wanted, d.status().contexts.away.sim.state ], [ false, 'released' ],
	   'iccid: ...and it stays down until the next ifup');

	// a card nowhere to be found
	d.apply_config(config.parse({ network: {
		m0:   { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		home: { '.type': 'interface', proto: 'wwand', modem: 'm0', device: 'l3a', iccid: '89000000000000000001' },
	} }));
	r = up('home');
	eq(r.err?.error, 'sim_not_here', 'iccid: a card never seen is refused');

	d.shutdown();
	unlink('/tmp/test-giveups-iccid.json');
	unlink('/tmp/test-admin-iccid.json');
})();

// --- an interface still up on a REBUILT device is reset, not adopted
// netifd holds it without a bound device, so a modem restart that took the mux
// child away leaves it up; adopting it re-sends the same addresses, which
// netifd reads as unchanged and never puts back on the new device
// (ddimension/wwand#90). A session that survived (same ifindex) is adopted.
(() => {
	let evs = [], ups = 0, hook = null, ctx_ev = null;
	let fx = fakefx.create();
	let fake = {
		modem: { create: (o) => {
			hook = o.deps.on_event;
			return { id: o.id, state: 'READY', config: o.config, start: () => null, stop: () => null,
			         note_connect_success: () => null };
		} },
		context: { create: (o) => {
			ctx_ev = o.deps.on_event;
			return { state: 'IDLE', name: o.name, modem: o.modem, config: o.config,
			         down: (cb) => cb ? cb() : null, up: (cb) => { ups++; },
			         modem_event: () => null };
		} },
	};
	let d = daemon_mod.create({ timing: TIMING, deps: {
		log: () => null, load_qmi: () => fake, datapath_fx: fx,
		resolve_modem_device: (cfg) => cfg.device,
		resolve_netdev: () => 'wwan0',
		kick_interface: (i) => push(evs, 'kick ' + i),
		down_interface: (i) => push(evs, 'down ' + i),
		renew_interface: () => null,
		iface_status: (i, cb) => cb({ up: true, pending: false, autostart: true }),
	} });

	d.apply_config(config.parse({ network: {
		m0:   { '.type': 'wwand_modem', device: '/dev/mock0', protocol: 'qmi' },
		wan6: { '.type': 'interface', proto: 'wwand', modem: 'm0', apn: 'a', pdp_type: 'ipv6' },
	} }));
	d.contexts.wan6.wanted = true;

	fx.files['/sys/class/net/wwand0/ifindex'] = '7\n';
	ctx_ev(d.contexts.wan6.ctx, 'up', {});
	eq(d.contexts.wan6._up_ifindex, '7', 'rebuilt device: the up records the ifindex its addresses live on');

	// same device (a wwand restart, a registration blip): adopted in place
	ups = 0;
	hook(d.modems.m0.modem, 'registered', {});
	ok(ups >= 1 && length(evs) == 0, 'rebuilt device: an unchanged device is adopted, no down or kick');

	// a device that cannot be read is no evidence either way: adopted
	d.contexts.wan6.ctx.state = 'IDLE';
	d.contexts.wan6.retry_timer?.cancel();
	d.contexts.wan6.retry_timer = null;
	fx.files['/sys/class/net/wwand0/ifindex'] = '';
	evs = []; ups = 0;
	hook(d.modems.m0.modem, 'registered', {});
	ok(ups >= 1 && length(evs) == 0, 'rebuilt device: an unreadable ifindex is inconclusive, adopted, not reset');

	// the modem restarted, its mux child is a new device
	d.contexts.wan6.ctx.state = 'IDLE';
	d.contexts.wan6.retry_timer?.cancel();
	d.contexts.wan6.retry_timer = null;
	fx.files['/sys/class/net/wwand0/ifindex'] = '9\n';
	evs = []; ups = 0;
	hook(d.modems.m0.modem, 'registered', {});
	eq(evs, [ 'down wan6', 'kick wan6' ],
		'rebuilt device: the still-up interface is reset (down, then setup) so netifd re-applies its addresses');
	ok(d._our_downs.wan6 != null, 'rebuilt device: the reset is marked as ours, not read as an ifdown');
	d.shutdown();
})();

// --- raw QMI / MBIM (wwandctl qmi / mbim): validated, sent, answered as hex ---
(() => {
	let d = daemon_mod.create({ deps: { log: () => null } });
	let r = {};
	let reqs = [], released = [];
	let answer = null;
	let qmi_m = {
		extra_client: (s, cb) => cb(null, { service: s.service,
			request_raw: (id, payload, cb2, opts) => { push(reqs, [ s.service, id, hexenc(payload), opts ]); answer(cb2); } }),
		extra_release: (c) => push(released, c.service),
	};
	let mbim_args = null;
	let mbim_m = { mbim_raw: (a, cb) => { mbim_args = a; cb(null, { status: 0, status_name: 'Success', info: "\x01\xff" }); } };

	d.modems = { q: { modem: qmi_m }, n: { modem: {} }, b: { modem: mbim_m } };

	let qraw = (ref, a) => { let o = null; d.modem_qmi_raw(ref, a, (e, res) => { o = e ?? res; }); return o; };

	eq(map([ { service: 0, message: 1 }, { service: 256, message: 1 }, { service: '3', message: 1 } ],
		(a) => qraw('q', a)?.error), [ 'invalid_service', 'invalid_service', 'invalid_service' ],
		'qmi raw: CTL, a service past one byte, and a non-number are refused');
	eq(qraw('q', { service: 3, message: 0x10000 })?.error, 'invalid_message', 'qmi raw: a message id past u16 is refused');
	eq(map([ 'abc', 'zz' ], (p) => qraw('q', { service: 3, message: 1, payload: p })?.error),
		[ 'invalid_payload', 'invalid_payload' ], 'qmi raw: a payload that is no whole bytes of hex is refused');
	eq(qraw('n', { service: 3, message: 1 })?.error, 'unsupported', 'qmi raw: a modem with no QMI channel says so');
	eq(length(reqs), 0, 'qmi raw: nothing invalid reached the modem');

	answer = (cb) => cb({ error: 'qmi', result: 1, code: 26 }, { _result: { result: 1, error: 26 } },
		hexdec('02040001001a00' + '1001007f'));
	r = qraw('q', { service: 3, message: 0x24, payload: '010100ff', timeout: 999999 });
	eq([ reqs[0][0], reqs[0][1], reqs[0][2] ], [ 3, 0x24, '010100ff' ], 'qmi raw: service, message and payload reach the client');
	eq([ reqs[0][3].timeout, reqs[0][3].no_recovery ], [ 120000, true ], 'qmi raw: the timeout is capped, the request is outside recovery');
	eq(r, { result: 1, error_code: 26, payload: '02040001001a001001007f',
	        tlvs: [ { type: 2, value: '01001a00' }, { type: 0x10, value: '7f' } ] },
		'qmi raw: a refusal is an answer, with its code and TLVs');
	eq(released, [ 3 ], 'qmi raw: the client is given back after the answer');

	answer = (cb) => cb({ error: 'timeout' }, null);
	eq(qraw('q', { service: 11, message: 1 })?.error, 'timeout', 'qmi raw: no answer is the error');
	eq([ reqs[1][3].timeout, released ], [ 10000, [ 3, 11 ] ], 'qmi raw: default 10 s, and released on a timeout too');

	// the modem's teardown destroys the client and pays the pending request
	// `cancelled` from inside its own release loop: releasing it again from
	// the callback would send a second RELEASE_CID for the same CID
	answer = (cb) => null;
	let held = null;
	qmi_m.extra_client = (s, cb) => {
		held = { service: s.service, destroyed: false,
			request_raw: (id, payload, cb2) => { held.cb = cb2; } };
		cb(null, held);
	};
	qraw('q', { service: 3, message: 1 });
	held.destroyed = true;
	held.cb({ error: 'cancelled' }, null);
	eq(released, [ 3, 11 ], 'qmi raw: a client the teardown destroyed is not released a second time');

	let mraw = (ref, a) => { let o = null; d.modem_mbim_raw(ref, a, (e, res) => { o = e ?? res; }); return o; };

	eq([ mraw('b', { type: 'get', cid: 1 })?.error, mraw('b', { cid: 0 })?.error, mraw('b', { cid: 1, info: 'x' })?.error ],
		[ 'invalid_type', 'invalid_cid', 'invalid_info' ], 'mbim raw: type, cid and info are checked');
	eq(mraw('b', { cid: 0x80000000 })?.error, 'invalid_cid', 'mbim raw: a cid past int32, which ubus cannot carry, is refused');
	eq(mraw('q', { cid: 1 })?.error, 'unsupported', 'mbim raw: a modem with no MBIM channel says so');
	eq(mraw('b', { service: 'basic_connect', cid: 2, info: '0aff' }), { status: 0, status_name: 'Success', info: '01ff' },
		'mbim raw: the answer comes back as hex');
	eq([ mbim_args.kind, hexenc(mbim_args.info), mbim_args.timeout ], [ 'query', '0aff', 10000 ],
		'mbim raw: query by default, the buffer as bytes, the default timeout');
	d.modems = {};
	d.shutdown();
})();

done('test_daemon');
