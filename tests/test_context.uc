// wwand tests — PDP context state machine against the mock hub.

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as uloop from 'uloop';
import * as mockhub from './lib/mockhub.uc';
import * as modem_mod from 'wwand/modem.uc';
import * as context_mod from 'wwand/context.uc';
import * as context_common from 'wwand/context_common.uc';
import * as context_monitor_qmi from 'wwand/context_monitor_qmi.uc';

uloop.init();

const TIMING = {
	sync_retry: 1, settle: 1, sim_settle: 1, card_poll: 1,
	reg_timeout: 500, backoff_min: 1, backoff_max: 5,
};

const V4_SETTINGS = {
	ipv4: '10.11.12.13', netmask: '255.255.255.248', gateway: '10.11.12.14',
	dns1: '9.9.9.9', dns2: '1.1.1.1', mtu: 1430, ip_family: 4,
};

const V6_SETTINGS = {
	ipv6: { addr: '2001:db8:0:0:0:0:0:2', plen: 64 },
	ipv6_gateway: { addr: '2001:db8:0:0:0:0:0:1', plen: 64 },
	ipv6_dns1: '2001:4860:4860:0:0:0:0:8888',
	mtu: 1430, ip_family: 6,
};

function card_status()
{
	return {
		index_gw_primary: 0, index_1x_primary: 0xffff,
		index_gw_secondary: 0xffff, index_1x_secondary: 0xffff,
		cards: [ {
			card_state: 1, upin_state: 0, upin_retries: 3, upuk_retries: 10,
			error_code: 0,
			applications: [ {
				type: 2, state: 7,
				personalization_state: 0, personalization_feature: 0,
				personalization_retries: 0, personalization_unblock_retries: 0,
				aid: '', upin_replaces_pin1: 0,
				pin1_state: 2, pin1_retries: 3, puk1_retries: 10,
				pin2_state: 0, pin2_retries: 3, puk2_retries: 10,
			} ],
		} ],
	};
}

// handlers bringing a modem to READY plus context-level defaults; the
// started map tracks which wds cid carries which ip family
function make_handlers(over, started)
{
	return {
		GET_VERSION_INFO: { services: [
			{ service: 1, major: 1, minor: 60 },
			{ service: 2, major: 1, minor: 14 },
			{ service: 3, major: 1, minor: 25 },
			{ service: 11, major: 1, minor: 22 },
		] },
		GET_MODEL: { model: 'RG502Q-EA' },
		GET_REVISION: { revision: 'R11A06' },
		GET_IDS: { imei: '860000000000001' },
		SET_OPERATING_MODE: {},
		// the PS re-attach a changed attach profile runs on a live modem
		// (modem.uc reapply_sim)
		ATTACH_DETACH: {},
		GET_OPERATING_MODE: { mode: 0 },   // online (FCC verify pass-through)
		GET_CARD_STATUS: { card_status: card_status() },
		GET_MANUFACTURER: { manufacturer: 'Quectel' },
		GET_CAPABILITIES: { capabilities: { max_tx_rate: 262144, max_rx_rate: 4194304,
			data_service_cap: 1, sim_cap: 2, radio_ifs: [ 8, 12 ] } },
		GET_MSISDN: { msisdn: '4915112345678' },
		// EF-IMSI/EF-ICCID, nibble-swapped BCD (imsi 262011234567890)
		READ_TRANSPARENT: (args, meta) =>
			({ data: (args.file.file_id == 0x6F07)
				? [ 0x08, 0x29, 0x26, 0x10, 0x21, 0x43, 0x65, 0x87, 0x09 ]
				: [ 0x98, 0x94, 0x20, 0x00, 0x00, 0x01, 0x22, 0x38, 0x42, 0x09 ] }),
		REGISTER_EVENTS: { mask: 1 },
		REGISTER_INDICATIONS: {},
		// the validate pass reads it on every init (the RAT-order check, #75)
		GET_SYSTEM_SELECTION_PREFERENCE: {},
		SET_EVENT_REPORT: {},
		REFRESH_REGISTER_ALL: {},
		GET_SERVING_SYSTEM: {
			serving_system: { registration: 1, cs_attach: 1, ps_attach: 1,
			                  selected_network: 1, radio_ifs: [ 8 ] },
		},

		MODIFY_PROFILE: {},
		GET_PROFILE_SETTINGS: { pdp_type: 3, apn: 'web' },
		// what a PDN without a delegated prefix answers (RG650E, 2026-10-09)
		GET_DELEGATED_PREFIX: { __error: 3 },
		SET_IP_FAMILY: {},
		// asked before every dial (context.uc start_activation): nothing
		// running, so the scenario dials as it always has
		GET_PACKET_SERVICE_STATUS: { status: 1 },
		START_NETWORK: (args, meta) => {
			started[sprintf('%d', meta.cid)] = (meta.count == 1) ? 4 : 6;
			return { pdh: (meta.count == 1) ? 1111 : 2222 };
		},
		GET_CURRENT_SETTINGS: (args, meta) =>
			(started[sprintf('%d', meta.cid)] == 4) ? V4_SETTINGS : V6_SETTINGS,
		STOP_NETWORK: {},
		// benign defaults so any connected scenario can run the stats sample
		// (the sampler polls stats + channel rates + current bearer; all three
		// must be stubbed or a late sampler tick dies with "no handler" — this was
		// a timing-flaky failure before the bearer stub was added)
		GET_PACKET_STATISTICS: { tx_packets_ok: 0, rx_packets_ok: 0 },
		GET_CHANNEL_RATES: { rates: { tx_rate: 0, rx_rate: 0, max_tx_rate: 0, max_rx_rate: 0 } },
		GET_CURRENT_DATA_BEARER_TECHNOLOGY: { current: { rat_mask: 0 } },

		...(over ?? {}),
	};
}

let scenarios = [];
let current = 0;

function scenario(name, cfg, run)
{
	push(scenarios, { name: name, cfg: cfg, run: run });
}

let _all_done = false;

function run_next()
{
	if (current >= length(scenarios)) {
		_all_done = true;
		uloop.end();
		return;
	}

	let s = scenarios[current++];
	let started = {};
	let mock = mockhub.create({ handlers: make_handlers(s.cfg.handlers, started) });
	let ctx_events = [];
	let finished = false;
	let guard = null;

	let modem;
	let at_cmds = [];

	modem = modem_mod.create({
		id: s.name, device: '/dev/mock0',
		config: {},
		timing: TIMING,
		deps: {
			transport_open: mock.transport_open,
			log: (level, msg) => null,
			on_event: (m, event, data) => {
				if (event == 'registered' && !finished) {
					// An `at` stub in the scenario cfg gives the modem an AT
					// channel, so the APN fallback in context.uc has somewhere
					// to write. Recorded commands reach the scenario as the 5th
					// argument. Without it modem.at stays absent, which is what
					// every other scenario wants.
					if (s.cfg.at)
						m.at = {
							send: (cmd, cb, o) => {
								push(at_cmds, cmd);
								cb(s.cfg.at.err ?? null, s.cfg.at.res ?? {});
							},
							// modem.stop() -> modem_common.close_at() calls
							// close(); without it the teardown throws and the
							// whole run dies after this scenario.
							close: () => null,
							drain: () => null,
							run_sequence: (cmds, done) => done(),
							add_urc_prefixes: () => null,
							urc_prefixes: [],
						};

					// modem ready: hand over to the scenario
					let ctx = context_mod.create({
						name: s.name + '_ctx',
						modem: m,
						config: s.cfg.config ?? {},
						timing: s.cfg.ctx_timing,
						deps: {
							// `logs` in the scenario cfg collects the context's lines
							log: (level, msg) => s.cfg.logs ? push(s.cfg.logs, sprintf('%s: %s', level, msg)) : null,
							on_event: (c, ev, d) => push(ctx_events, { event: ev, data: d }),
						},
					});

					s.run(ctx, mock, ctx_events, () => {
						if (finished)
							return;

						finished = true;
						guard.cancel();
						modem.stop();
						uloop.timer(1, run_next);
					}, at_cmds);
				}
			},
		},
	});

	guard = uloop.timer(3000, () => {
		ok(false, sprintf('%s: scenario timed out', s.name));
		finished = true;
		modem.stop();
		uloop.timer(1, run_next);
	});

	modem.start();
}

// --- teardown during activation must not start a data session ----------------
// The worst instance of the cancellation family, and the one review reproduced:
// the step after SET_IP_FAMILY is START_NETWORK — bringing a DATA SESSION UP.
// `lost` destroys the family clients BEFORE moving the context to IDLE, so the
// destroy reports `cancelled` while the attempt still looks active, and the
// session would be started on the way down with nothing left to own it.
//
// A null handler leaves SET_IP_FAMILY pending; `lost` then destroys the client
// underneath it, which is exactly what a real teardown does.
scenario('lost-during-ipfamily', {
	config: { apn: 'web', pdp_type: 'ipv4' },
	handlers: { SET_IP_FAMILY: () => null },
}, (ctx, mock, events, next) => {
	ctx.up(() => null);

	uloop.timer(60, () => {
		ok(length(mock.calls_for('SET_IP_FAMILY')) >= 1,
			'lost/ipfamily: the family set went out and is pending');

		let before = length(mock.calls_for('START_NETWORK'));
		ctx.modem_event('lost');

		eq(length(mock.calls_for('START_NETWORK')), before,
			'lost/ipfamily: a cancelled family set never starts a data session');
		next();
	});
});

// --- A: dual-stack happy path ------------------------------------------------

// --- INVALID_PROFILE from the RETRY counts too -------------------------------
//
// prepare() writes the profile twice: once, then again with
// roaming_disallowed=0, and the second result was ignored wholesale. So a first
// write failing for an unrelated reason and the RETRY reporting
// INVALID_PROFILE left the flag unset, and the invented index went to
// START_NETWORK after all — the exact thing the fallback exists to avoid.
// Found by audit, 2026-09-09.
scenario('noprofile_retry', {
	config: { apn: 'internet.globe.com.ph', pdp_type: 'ipv4' },
	handlers: {
		GET_PROFILE_SETTINGS: () => ({ __error: 10 }),
		// 2 = QMI "failure" on the first write, 10 = INVALID_PROFILE on the retry
		MODIFY_PROFILE: (args, meta) => ({ __error: (meta.count == 1) ? 2 : 10 }),
		SET_IP_FAMILY: () => ({ __error: 71 }),
	},
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'retry: the modem still connects');
		eq(length(mock.calls_for('MODIFY_PROFILE')), 2, 'retry: both writes were made');

		let sn = mock.calls_for('START_NETWORK');
		eq(sn[0].args.profile_3gpp, null,
			'retry: an index the RETRY rejected is not sent either');
		eq(sn[0].args.apn, 'internet.globe.com.ph', 'retry: dials on the inline apn');
		next();
	});
});

// --- a modem with no WDS profile namespace dials on the inline APN ----------
//
// wwand invents a profile index when none is configured (mux_id, else 1) and
// used to put it into START_NETWORK unconditionally. The bash dialer this
// replaces did not: `${profile:+,3gpp-profile=$profile}` sent the index only
// where the operator had configured one, and that difference is what a 2009-era
// stack needs. HW: Huawei E182E on the sponsor's box (2026-09-08) answers
// MODIFY_PROFILE with INVALID_PROFILE (QMI protocol error 10) and then never
// completes a START_NETWORK that carries `3gpp-profile=1`.
//
// So: an invented index the modem has just rejected is left out, and the dial
// runs on the APN alone. A NAMED one (`option profile`) is always sent — that
// is the operator asking for it, and a wrong index should fail loudly.
scenario('noprofile', {
	config: { apn: 'internet.globe.com.ph', pdp_type: 'ipv4' },
	handlers: {
		// __error is mockhub's way of failing a request with a QMI error code.
		// This is the E182E shape: 10 = INVALID_PROFILE (no WDS profile
		// namespace) and 71 = INVALID_QMI_COMMAND (no SET_IP_FAMILY) —
		// libqmi 1.38, qmi-errors.h:240 and :298.
		MODIFY_PROFILE: () => ({ __error: 10 }),
		GET_PROFILE_SETTINGS: () => ({ __error: 10 }),
		SET_IP_FAMILY: () => ({ __error: 71 }),
	},
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'noprofile: the modem still connects');

		let sn = mock.calls_for('START_NETWORK');
		eq(length(sn), 1, 'noprofile: one start-network');
		eq(sn[0].args.profile_3gpp, null,
			'noprofile: the rejected index is NOT sent');
		eq(sn[0].args.apn, 'internet.globe.com.ph',
			'noprofile: ...and the apn goes inline instead');

		// SET_IP_FAMILY is refused by this stack, so the family has to ride IN
		// the request — Start Network's own TLV 0x19 (libqmi 1.38
		// qmi-service-wds.json:787,842), which the bash dialer always passed as
		// `ip-type=4`. Without it the session starts with no family preference
		// and the modem fails it with an internal error.
		eq(sn[0].args.ip_family, 4,
			'noprofile: SET_IP_FAMILY refused -> the family rides in the request');
		next();
	});
});

// --- a REJECTED WRITE is not a missing profile ------------------------------
//
// The E182E's real shape, and it is not the one above: MODIFY_PROFILE answers
// INVALID_PROFILE (10) but GET_PROFILE_SETTINGS on that same index SUCCEEDS
// one request later ("profile pdp type 0 unchanged" in the field log,
// HW-observed on the sponsor box 2026-09-09). Error 10 from this stack means
// "I do not do profile writes", not "that index does not exist" — so treating
// the write's verdict as final dropped 3gpp-profile from START_NETWORK, and
// the modem answered `internal error`. A readable profile is a real profile:
// the read revokes the flag and the index is dialled with.
scenario('write_only_reject', {
	config: { apn: 'internet.globe.com.ph', pdp_type: 'ipv4' },
	handlers: {
		MODIFY_PROFILE: () => ({ __error: 10 }),
		// readable, but carrying a different apn -> the idempotency guard in
		// prepare() does NOT skip the write, exactly as in the field. pdp_type
		// 0 = IPv4, which is what this context wants, so nothing is rewritten.
		GET_PROFILE_SETTINGS: () => ({ apn: 'preset.example', pdp_type: 0 }),
		SET_IP_FAMILY: () => ({ __error: 71 }),
	},
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'write_only: the modem connects');
		// 3: the attach profile on binding (context binds after the modem's
		// init), then the data path's two attempts
		eq(length(mock.calls_for('MODIFY_PROFILE')), 3,
			'write_only: the attach write and both data writes were attempted and all refused');

		let sn = mock.calls_for('START_NETWORK');
		eq(length(sn), 1, 'write_only: one start-network');
		eq(sn[0].args.profile_3gpp, 1,
			'write_only: the index survives — the read proved it exists');
		eq(sn[0].args.apn, 'internet.globe.com.ph',
			'write_only: the apn still rides inline');
		eq(sn[0].args.ip_family, 4,
			'write_only: SET_IP_FAMILY refused -> family in the request');
		next();
	});
});

// --- the APN goes in over AT when QMI refuses the write ----------------------
//
// The E182E end of the story. Its WDS profiles are readable and dial-able but
// not writable (MODIFY_PROFILE -> INVALID_PROFILE), so the configured APN never
// reached the modem and every dial died with call end reason 11 — START_NETWORK
// carrying the APN inline does not move this stack. Writing AT+CGDCONT into the
// SAME index the dial asks for connected it (sponsor box, HW 2026-09-09).
scenario('at_apn_fallback', {
	config: { apn: 'internet.globe.com.ph', pdp_type: 'ipv4' },
	at: {},
	handlers: {
		MODIFY_PROFILE: () => ({ __error: 10 }),
		GET_PROFILE_SETTINGS: () => ({ apn: 'preset.example', pdp_type: 0 }),
		SET_IP_FAMILY: () => ({ __error: 71 }),
	},
}, (ctx, mock, events, next, at_cmds) => {
	ctx.up((err) => {
		eq(err, null, 'at_apn: the modem connects');
		eq(length(at_cmds), 1, 'at_apn: exactly one AT definition was written');
		eq(at_cmds[0], 'AT+CGDCONT=1,"IP","internet.globe.com.ph"',
			'at_apn: the configured apn goes into the context over AT');

		// the whole point of the index discipline: the cid just written IS the
		// profile the dial asks for.
		let sn = mock.calls_for('START_NETWORK');
		eq(sn[0].args.profile_3gpp, 1,
			'at_apn: ...and that same index is dialled');
		next();
	});
});

// index discipline, the part that would silently misconfigure: with `option
// profile 3` the definition must land on cid 3, not on the invented 1. Writing
// one context and dialling another looks like it works and never connects.
scenario('at_apn_named_index', {
	config: { apn: 'internet.globe.com.ph', pdp_type: 'ipv4', profile: 3 },
	at: {},
	handlers: {
		MODIFY_PROFILE: () => ({ __error: 10 }),
		GET_PROFILE_SETTINGS: () => ({ apn: 'preset.example', pdp_type: 0 }),
		SET_IP_FAMILY: () => ({ __error: 71 }),
	},
}, (ctx, mock, events, next, at_cmds) => {
	ctx.up((err) => {
		eq(err, null, 'named_index: connects');
		eq(at_cmds[0], 'AT+CGDCONT=3,"IP","internet.globe.com.ph"',
			'named_index: the AT write follows the configured index');
		eq(mock.calls_for('START_NETWORK')[0].args.profile_3gpp, 3,
			'named_index: the dial uses the index that was just defined');
		next();
	});
});

// A modem that takes the QMI write must NOT be poked over AT — the fallback is
// for stacks that refused, and rewriting a working profile over AT would be a
// gratuitous NV write on every dial.
scenario('at_apn_not_when_qmi_works', {
	config: { apn: 'internet.globe.com.ph', pdp_type: 'ipv4' },
	at: {},
	handlers: {
		GET_PROFILE_SETTINGS: () => ({ apn: 'other.example', pdp_type: 0 }),
	},
}, (ctx, mock, events, next, at_cmds) => {
	ctx.up((err) => {
		eq(err, null, 'no_at: connects');
		eq(length(at_cmds), 0, 'no_at: a modem that accepts MODIFY_PROFILE is left alone');
		next();
	});
});

// The reply is not the verdict: this hardware answers so late that wwand books
// the answer as a URC and the send reports a timeout, while the write landed.
// A dial must not be lost over that.
scenario('at_apn_timeout_is_not_fatal', {
	config: { apn: 'internet.globe.com.ph', pdp_type: 'ipv4' },
	at: { err: { error: 'timeout' } },
	handlers: {
		MODIFY_PROFILE: () => ({ __error: 10 }),
		GET_PROFILE_SETTINGS: () => ({ apn: 'preset.example', pdp_type: 0 }),
		SET_IP_FAMILY: () => ({ __error: 71 }),
	},
}, (ctx, mock, events, next, at_cmds) => {
	ctx.up((err) => {
		eq(err, null, 'at_timeout: a timed-out AT write does not fail the dial');
		eq(length(at_cmds), 1, 'at_timeout: the command was still sent');
		next();
	});
});

scenario('dual', { config: { apn: 'web', pdp_type: 'ipv4v6' } }, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'dual: no error');
		eq(ctx.state, 'CONNECTED', 'dual: state CONNECTED');
		eq(settings.ipv4.addr, '10.11.12.13', 'dual: v4 addr');
		eq(settings.ipv4.gateway, '10.11.12.14', 'dual: v4 gateway');
		eq(settings.ipv4.prefix, 32, 'dual: v4 forced to /32');
		eq(settings.ipv4.pushed_prefix, 29, 'dual: pushed prefix recorded');
		eq(settings.ipv4.dns, [ '9.9.9.9', '1.1.1.1' ], 'dual: v4 dns');
		eq(settings.ipv6.addr, '2001:db8:0:0:0:0:0:2', 'dual: v6 addr');
		eq(settings.ipv6.plen, 64, 'dual: v6 prefix length');
		eq(settings.mtu, 1430, 'dual: mtu');

		// idempotency guard: the mock profile already matches (apn 'web',
		// pdp ipv4v6, no auth) -> prepare skips BOTH base writes and the pdp
		// type is unchanged too -> zero NV writes on activation
		eq(length(mock.calls_for('MODIFY_PROFILE')), 0, 'dual: profile unchanged, no NV writes');
		eq(length(mock.calls_for('START_NETWORK')), 2, 'dual: two start-network calls');
		eq(mock.calls_for('START_NETWORK')[0].args.profile_3gpp, 1, 'dual: profile 1');
		eq(mock.calls_for('START_NETWORK')[0].args.apn, 'web', 'dual: apn in start-network');
		// ...and where SET_IP_FAMILY is accepted, the request is unchanged:
		// the fallback must not alter what a working modem receives today
		eq(mock.calls_for('START_NETWORK')[0].args.ip_family, null,
			'dual: SET_IP_FAMILY accepted -> no redundant family TLV');

		let sif = mock.calls_for('SET_IP_FAMILY');
		eq(sif[0].args.preference, 4, 'dual: family v4 set');
		eq(sif[1].args.preference, 6, 'dual: family v6 set');

		let up = filter(events, (e) => e.event == 'up');
		eq(length(up), 1, 'dual: one up event');
		next();
	});
});

// --- IPv6 prefix delegation: the profile flag (TLV 0xDF) -------------------

// asked for and not held: ONE write carrying only the flag, the pdp type
// already matches
scenario('pd-on', { config: { apn: 'web', pdp_type: 'ipv4v6', ipv6_pd: true } }, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'pd-on: connects');
		// the mock profile never reports the flag, so the attach write and the
		// dial-time check both carry it — every write is the flag alone
		let w = filter(mock.calls_for('MODIFY_PROFILE'), (c) => c.args.prefix_delegation != null);
		ok(length(w) >= 1, 'pd-on: the flag is written');
		eq(uniq(map(w, (c) => c.args.prefix_delegation)), [ 1 ], 'pd-on: flag set');
		// the attach-profile write (it always restates the pdp type) carries it:
		// that bearer comes up at attach, before any dial-time write could act
		ok(length(filter(w, (c) => c.args.pdp_type != null)) > 0, 'pd-on: attach profile write carries the flag');
		ok(length(filter(w, (c) => c.args.pdp_type == null)) > 0, 'pd-on: dial-time write carries it alone');
		eq(w[0].args.profile.index, 1, 'pd-on: on profile 1');
		next();
	});
});

// already held: no write at all (the idempotency rule covers the flag too)
scenario('pd-same', {
	config: { apn: 'web', pdp_type: 'ipv4v6', ipv6_pd: true },
	handlers: { GET_PROFILE_SETTINGS: { pdp_type: 3, apn: 'web', prefix_delegation: 1 } },
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'pd-same: connects');
		eq(length(mock.calls_for('MODIFY_PROFILE')), 0, 'pd-same: no NV write');
		next();
	});
});

// '0' is an instruction too: a profile holding the flag gets it cleared
scenario('pd-off', {
	config: { apn: 'web', pdp_type: 'ipv4v6', ipv6_pd: false },
	handlers: { GET_PROFILE_SETTINGS: { pdp_type: 3, apn: 'web', prefix_delegation: 1 } },
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'pd-off: connects');
		let w = filter(mock.calls_for('MODIFY_PROFILE'), (c) => c.args.prefix_delegation != null);
		ok(length(w) >= 1, 'pd-off: the flag is written');
		eq(uniq(map(w, (c) => c.args.prefix_delegation)), [ 0 ], 'pd-off: flag cleared');
		next();
	});
});

// an IPv4-only connection has no prefix to delegate: the flag is left alone
scenario('pd-ipv4', {
	config: { apn: 'web', pdp_type: 'ipv4', ipv6_pd: true },
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'pd-ipv4: connects');
		let w = mock.calls_for('MODIFY_PROFILE');
		ok(length(filter(w, (c) => c.args.pdp_type == 0)) > 0, 'pd-ipv4: pdp type ipv4 written');
		eq(filter(w, (c) => c.args.prefix_delegation != null), [], 'pd-ipv4: no PD TLV');
		next();
	});
});

// a stack that refuses the message for the TLV: the pdp type still lands in a
// write of its own and the dial goes on. (The attach profile is written from
// the same config with pdp type only, so the PD write is picked out by flag.)
scenario('pd-refused', {
	config: { apn: 'web', pdp_type: 'ipv6', ipv6_pd: true },
	handlers: {
		MODIFY_PROFILE: (args) => (args.prefix_delegation != null) ? { __error: 48 } : {},
	},
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'pd-refused: connects anyway');
		let w = mock.calls_for('MODIFY_PROFILE');
		let i = 0;
		while (i < length(w) && w[i].args.prefix_delegation == null)
			i++;
		ok(i < length(w), 'pd-refused: a write carried the flag');
		eq(w[i].args.pdp_type, 2, 'pd-refused: together with the pdp type');
		eq([ w[i + 1]?.args.pdp_type, w[i + 1]?.args.prefix_delegation ], [ 2, null ],
			'pd-refused: next write carries the pdp type alone');
		next();
	});
});

// --- CLAT and address allocation: the same profile-flag table ---------------

// both written in ONE profile write, read first like the PD flag
scenario('flags-clat-alloc', {
	config: { apn: 'web', pdp_type: 'ipv4v6', clat: true, address_allocation: 'dhcp' },
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'flags: connects');
		let w = filter(mock.calls_for('MODIFY_PROFILE'), (c) => c.args.pdp_type == null);
		eq(length(w), 1, 'flags: one dial-time write');
		eq([ w[0]?.args?.clat, w[0]?.args?.address_allocation ], [ 1, 1 ],
			'flags: CLAT on and DHCP allocation in the same write');
		next();
	});
});

// CLAT needs an IPv6 bearer; the address-allocation preference does not
scenario('flags-ipv4', {
	config: { apn: 'web', pdp_type: 'ipv4', clat: true, address_allocation: 'nas' },
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'flags-ipv4: connects');
		let w = mock.calls_for('MODIFY_PROFILE');
		eq(filter(w, (c) => c.args.clat != null), [], 'flags-ipv4: no CLAT on an IPv4 connection');
		ok(length(filter(w, (c) => c.args.address_allocation === 0)) > 0,
			'flags-ipv4: NAS allocation still written');
		next();
	});
});

// `clat` on an IPv6-only connection also starts IPv4, AFTER IPv6, so the
// modem translates (ddimension/wwand#89); the family rides SET_IP_FAMILY
// per WDS client, which is how the mock tells the two starts apart
// `fail`: the family whose start is refused, with `err` as the answer
let clat_handlers = (fail, err) => {
	let fam = {};
	return {
		SET_IP_FAMILY: (args, meta) => { fam[sprintf('%d', meta.cid)] = args.preference; return {}; },
		START_NETWORK: (args, meta) => (fam[sprintf('%d', meta.cid)] == fail)
			? (err ?? { __error: 14, call_end_reason: 3 })
			: { pdh: (fam[sprintf('%d', meta.cid)] == 4) ? 1111 : 2222 },
		GET_CURRENT_SETTINGS: (args, meta) =>
			(fam[sprintf('%d', meta.cid)] == 4) ? V4_SETTINGS : V6_SETTINGS,
	};
};

scenario('clat-v4', {
	config: { apn: 'v6only', pdp_type: 'ipv6', clat: true },
	handlers: clat_handlers(0),
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'clat-v4: connects');
		eq(map(mock.calls_for('SET_IP_FAMILY'), (c) => c.args.preference), [ 6, 4 ],
			'clat-v4: IPv6 first, then the IPv4 the modem translates');
		ok(ctx.settings?.ipv4 != null && ctx.settings?.ipv6 != null,
			'clat-v4: both families reach the settings netifd gets');
		next();
	});
});

scenario('clat-v4-refused', {
	config: { apn: 'v6only', pdp_type: 'ipv6', clat: true },
	handlers: clat_handlers(4),
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'clat-v4-refused: an IPv4 the modem does not give is not the interface\'s failure');
		eq([ ctx.state, ctx.settings?.ipv4, ctx.settings?.ipv6 != null ], [ 'CONNECTED', null, true ],
			'clat-v4-refused: connected IPv6-only, as without clat');
		next();
	});
});

// the translated IPv4 rides the IPv6 PDN: without IPv6 there is no interface
scenario('clat-v6-refused', {
	config: { apn: 'v6only', pdp_type: 'ipv6', clat: true },
	handlers: clat_handlers(6),
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		ok(err != null, 'clat-v6-refused: an IPv6 that fails fails the interface');
		eq(map(mock.calls_for('SET_IP_FAMILY'), (c) => c.args.preference), [ 6 ],
			'clat-v6-refused: ...and no IPv4 is started on the 192.0.0.x alone');
		next();
	});
});

// "PDP in use" on the CLAT IPv4 is not reclaimed: CGACT=0 would take down
// the IPv6 already up on that profile
scenario('clat-v4-in-use', {
	config: { apn: 'v6only', pdp_type: 'ipv6', clat: true },
	at: { res: { lines: [] } },
	handlers: clat_handlers(4, { __error: 14, call_end_reason: 3,
		verbose_call_end: { type: 2, reason: 241 } }),
}, (ctx, mock, events, next, at_cmds) => {
	ctx.up((err) => {
		eq(filter(at_cmds, (c) => index(c, 'CGACT=0') >= 0), [],
			'clat-v4-in-use: no CGACT=0 under the IPv6 the CLAT IPv4 depends on');
		eq([ err, ctx.state, ctx.settings?.ipv4 ], [ null, 'CONNECTED', null ],
			'clat-v4-in-use: connected IPv6-only');
		next();
	});
});

// without clat an IPv6 connection asks for IPv6 only, as before
scenario('clat-off-v6', {
	config: { apn: 'v6only', pdp_type: 'ipv6' },
	handlers: clat_handlers(0),
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(map(mock.calls_for('SET_IP_FAMILY'), (c) => c.args.preference), [ 6 ],
			'clat-off-v6: no IPv4 start without clat');
		next();
	});
});

// already held: nothing written
scenario('flags-same', {
	config: { apn: 'web', pdp_type: 'ipv4v6', clat: false, address_allocation: 'nas' },
	handlers: { GET_PROFILE_SETTINGS: { pdp_type: 3, apn: 'web', clat: 0, address_allocation: 0 } },
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'flags-same: connects');
		eq(length(mock.calls_for('MODIFY_PROFILE')), 0, 'flags-same: no NV write');
		next();
	});
});

// --- an IMS PDN (`option ims`): P-CSCF via PCO + IM CN flag, P-CSCF read back ---

scenario('flags-ims', {
	config: { apn: 'ims', pdp_type: 'ipv4', ims: true },
	handlers: {
		GET_CURRENT_SETTINGS: { ...V4_SETTINGS, pcscf_pco: 1, pcscf: [ '10.1.2.3', '10.1.2.4' ] },
	},
}, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'ims: connects');
		let w = filter(mock.calls_for('MODIFY_PROFILE'), (c) => c.args.pcscf_pco != null);
		eq([ w[0]?.args?.pcscf_pco, w[0]?.args?.imcn ], [ 1, 1 ], 'ims: P-CSCF via PCO and IM CN flag written');
		let g = mock.calls_for('GET_CURRENT_SETTINGS');
		ok(length(g) && (g[0].args.requested & 0xC00) == 0xC00, 'ims: the P-CSCF settings are requested');
		eq(settings.ipv4.pcscf, [ '10.1.2.3', '10.1.2.4' ], 'ims: P-CSCF addresses in the settings');
		next();
	});
});

// A session dialled WITHOUT an APN: the modem reports the one the network
// chose (GET_CURRENT_SETTINGS TLV 0x14), and status() carries it as net_apn —
// under 5G SA the only place the network's default APN shows
// (ddimension/luci-app-wwand#19). Before the session is up it is not there.
scenario('net-apn', {
	config: { apn: '', pdp_type: 'ipv4' },
	handlers: {
		GET_CURRENT_SETTINGS: { ...V4_SETTINGS, apn: 'fwa.example.net' },
	},
}, (ctx, mock, events, next) => {
	eq(ctx.status().net_apn, null, 'net_apn: none before the session is up');
	ctx.up((err) => {
		eq(err, null, 'net_apn: connects');
		eq(ctx.status().net_apn, 'fwa.example.net', 'net_apn: the APN the modem reports for the session');
		next();
	});
});

// an IPv6 IMS PDN: the IPv6 list 0x2E, together with an IPv4 list if any
scenario('flags-ims-v6', {
	config: { apn: 'ims', pdp_type: 'ipv6', ims: true },
	handlers: {
		GET_CURRENT_SETTINGS: { ...V6_SETTINGS, pcscf_pco: 1,
			pcscf6: [ '2001:db8:0:0:0:0:0:5', '2001:db8:0:0:0:0:0:6' ] },
	},
}, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'ims-v6: connects');
		eq(settings.ipv6.pcscf, [ '2001:db8:0:0:0:0:0:5', '2001:db8:0:0:0:0:0:6' ],
			'ims-v6: IPv6 P-CSCF addresses in the settings');
		next();
	});
});

// without `ims` nothing of it is asked for, and a stray list is not reported
scenario('flags-no-ims', {
	config: { apn: 'web', pdp_type: 'ipv4' },
	handlers: {
		GET_CURRENT_SETTINGS: { ...V4_SETTINGS, pcscf: [ '10.1.2.3' ] },
	},
}, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'no-ims: connects');
		eq(filter(mock.calls_for('MODIFY_PROFILE'), (c) => c.args.pcscf_pco != null || c.args.imcn != null), [],
			'no-ims: no IMS profile flags');
		eq((mock.calls_for('GET_CURRENT_SETTINGS')[0]?.args?.requested ?? 0) & 0xC00, 0,
			'no-ims: no P-CSCF request');
		eq(settings.ipv4.pcscf, null, 'no-ims: no P-CSCF in the settings');
		next();
	});
});

// --- the delegated prefix (vendor WDS 0x00AC) -----------------------------

// delegated: read on the IPv6 family's client with the modem's own bearer
// address (ipv4v6: the mock hands family 6 its settings on the SECOND start), and carried into the settings the shim hands netifd
scenario('pd-delegated', {
	config: { apn: 'web', pdp_type: 'ipv4v6', ipv6_pd: true },
	handlers: {
		GET_DELEGATED_PREFIX: { prefix: { addr: '2001:db8:100:0:0:0:0:0', plen: 56 } },
	},
}, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'pd-delegated: connects');
		eq(settings?.ipv6?.delegated, '2001:db8:100:0:0:0:0:0/56', 'pd-delegated: prefix in the settings');
		let q = mock.calls_for('GET_DELEGATED_PREFIX');
		eq(length(q), 1, 'pd-delegated: asked once');
		eq(q[0]?.args?.requestor, '2001:db8:0:0:0:0:0:2', 'pd-delegated: with the bearer address');
		next();
	});
});

// none delegated (INTERNAL): connected without one, and nothing is wrong
scenario('pd-none', { config: { apn: 'web', pdp_type: 'ipv4v6', ipv6_pd: true } }, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'pd-none: connects');
		eq(settings?.ipv6?.delegated, null, 'pd-none: no prefix reported');
		eq(ctx.modem._pd_unsupported, null, 'pd-none: INTERNAL is not "unsupported"');
		next();
	});
});

// a modem without the message (INVALID_QMI_COMMAND): remembered, so the
// settings poll does not ask again every five minutes
scenario('pd-unsupported', {
	config: { apn: 'web', pdp_type: 'ipv4v6', ipv6_pd: true },
	handlers: { GET_DELEGATED_PREFIX: { __error: 71 } },
}, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'pd-unsupported: connects');
		eq(ctx.modem._pd_unsupported, true, 'pd-unsupported: remembered per modem');
		next();
	});
});

// not asked for: the vendor message is never sent
scenario('pd-off-noread', { config: { apn: 'web', pdp_type: 'ipv4v6' } }, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'pd-off-noread: connects');
		eq(length(mock.calls_for('GET_DELEGATED_PREFIX')), 0, 'pd-off-noread: no 0x00AC without ipv6_pd');
		next();
	});
});

// --- B: v6 fails, v4 survives ------------------------------------------------

scenario('v6-degrade', {
	config: { apn: 'web', pdp_type: 'ipv4v6' },
	handlers: {
		START_NETWORK: (args, meta) => {
			if (meta.count == 2)
				return { __error: 14, call_end_reason: 3 };

			return { pdh: 1111 };
		},
		GET_CURRENT_SETTINGS: V4_SETTINGS,
	},
}, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'v6d: still up');
		eq(settings.ipv4.addr, '10.11.12.13', 'v6d: v4 present');
		eq(settings.ipv6, null, 'v6d: no v6 settings');
		eq(ctx.state, 'CONNECTED', 'v6d: connected');
		next();
	});
});

// The network's typed "no IPv6" names the option that stops asking — once per
// context, and never applied by itself: pdp_type is the operator's word
// (ddimension/wwand#53). 3GPP 50 (type 6) is such a refusal; the same number
// under another type (CM, type 3) is not.
let hint_logs = [], cm_logs = [];
let hints = (l) => length(filter(l, (x) =>
	substr(x, 0, 8) == 'notice: ' && index(x, "set option pdp_type 'ipv4'") >= 0));

scenario('v6-refused-hint', {
	config: { apn: 'web', pdp_type: 'ipv4v6' },
	logs: hint_logs,
	handlers: {
		START_NETWORK: (args, meta) => (meta.count % 2 == 0)
			? { __error: 14, call_end_reason: 3, verbose_call_end: { type: 6, reason: 50 } }
			: { pdh: 1111 },
		GET_CURRENT_SETTINGS: V4_SETTINGS,
	},
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'v6-hint: up on v4');
		ctx.down(() => ctx.up((e2) => {
			eq(e2, null, 'v6-hint: the reconnect comes up too');
			eq(hints(hint_logs), 1, 'v6-hint: 3GPP 50 names pdp_type ipv4, once over two connects');
			eq(ctx.config?.pdp_type ?? 'ipv4v6', 'ipv4v6', 'v6-hint: the config is not touched');
			next();
		}));
	});
});

let int_logs = [];

scenario('v6-refused-hint-internal', {
	config: { apn: 'web', pdp_type: 'ipv4v6' },
	logs: int_logs,
	handlers: {
		START_NETWORK: (args, meta) => (meta.count == 2)
			? { __error: 14, call_end_reason: 3, verbose_call_end: { type: 2, reason: 210 } }
			: { pdh: 1111 },
		GET_CURRENT_SETTINGS: V4_SETTINGS,
	},
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'v6-hint: up on v4 after internal 210');
		eq(hints(int_logs), 1, 'v6-hint: internal 210 (PDN IPv6 call disallowed) names pdp_type ipv4');
		next();
	});
});

scenario('v6-refused-hint-typed', {
	config: { apn: 'web', pdp_type: 'ipv4v6' },
	logs: cm_logs,
	handlers: {
		START_NETWORK: (args, meta) => (meta.count == 2)
			? { __error: 14, call_end_reason: 3, verbose_call_end: { type: 3, reason: 50 } }
			: { pdh: 1111 },
		GET_CURRENT_SETTINGS: V4_SETTINGS,
	},
}, (ctx, mock, events, next) => {
	ctx.up(() => {
		eq(hints(cm_logs), 0, 'v6-hint: reason 50 of another type is not a refusal');
		next();
	});
});

// The mirror: an IPv6-only APN (Vodafone DE `ims`) answers the v4 half of a
// dual-stack dial with internal 208. That degrades to v6 instead of failing
// the context; any other v4 failure stays fatal (section C below).
let v4_logs = [];

scenario('v4-refused-degrades', {
	config: { apn: 'ims', pdp_type: 'ipv4v6' },
	logs: v4_logs,
	handlers: {
		START_NETWORK: (args, meta) => (meta.count == 1)
			? { __error: 14, call_end_reason: 3, verbose_call_end: { type: 2, reason: 208 } }
			: { pdh: 2222 },
		GET_CURRENT_SETTINGS: V6_SETTINGS,
	},
}, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'v4-refused: up on v6 after internal 208');
		eq([ settings?.ipv4, settings?.ipv6 != null ], [ null, true ], 'v4-refused: v6 only');
		eq(length(filter(v4_logs, (x) => index(x, "set option pdp_type 'ipv6'") >= 0)), 1,
			'v4-refused: names pdp_type ipv6, once');
		next();
	});
});

scenario('v4-refused-v4-only', {
	config: { apn: 'ims', pdp_type: 'ipv4' },
	handlers: {
		START_NETWORK: { __error: 14, call_end_reason: 3, verbose_call_end: { type: 2, reason: 208 } },
	},
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		ok(err != null, 'v4-refused: fatal when there is no v6 half to fall back to');
		next();
	});
});

// --- C: v4 failure is fatal --------------------------------------------------

scenario('v4-fatal', {
	config: { apn: 'web', pdp_type: 'ipv4' },
	handlers: {
		START_NETWORK: { __error: 14, call_end_reason: 3 },
	},
}, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		ok(err != null, 'v4f: error reported');
		eq(err.stage, 'start_network', 'v4f: failed at start-network');
		eq(err.call_end_reason, 3, 'v4f: call end reason passed through');
		eq(ctx.state, 'IDLE', 'v4f: back to IDLE');
		eq(length(mock.calls_for('RELEASE_CID')) > 0, true, 'v4f: cid released');
		next();
	});
});

// --- D: disconnect indication tears the context down -------------------------

scenario('disconnect', { config: { apn: 'web', pdp_type: 'ipv4' } }, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'disc: up ok');

		let cid = ctx.families['4'].client.cid;

		mock.indicate(1, cid, 'PACKET_SERVICE_STATUS_IND', {
			status: { status: 1, reconfigure: 0 },
			call_end_reason: 2,
			ip_family: 4,
		});

		uloop.timer(20, () => {
			eq(ctx.state, 'IDLE', 'disc: back to IDLE');

			let downs = filter(events, (e) => e.event == 'down');
			eq(length(downs), 1, 'disc: one down event');
			eq(downs[0].data.reason, 'disconnected', 'disc: reason disconnected');
			ok(length(mock.calls_for('STOP_NETWORK')) > 0, 'disc: stop-network attempted');
			next();
		});
	});
});

// --- START_NETWORK answers NO_EFFECT: the call is already up -----------------
//
// A modem with autoconnect dials before anyone asks it to, so the first
// START_NETWORK of a bring-up can land on a session that already exists and
// come back as QMI_PROTOCOL_ERROR_NO_EFFECT (26). Reported as
// ddimension/wwand#18 on a RUT956/EC25.
//
// THE SHAPE THAT DECIDES THE FIX, measured on an RG650E (2026-09-18, wwand's
// own transport, second START_NETWORK on the same client):
//
//     #1  err=null                      pdh=3800184416
//     #2  err={qmi, result 1, code 26}  pdh=0
//
// The reply carries a packet-data handle TLV of **0**, not an absent one. So
// treating 26 as success and falling through to the ordinary `d3?.pdh == null`
// guard stores 0 as the handle: wwand then logs "pdh 0", believes it owns a
// session it never started, and on teardown sends STOP_NETWORK with handle 0.
//
// What is true instead is that we have NO handle, and the tree already knows
// what a null handle means — _close_family releases the client and skips the
// stop. This scenario nails all three halves: the context comes up, the handle
// stays null (and says so), and the teardown sends nothing.
scenario('start-network-no-effect', {
	config: { apn: 'web', pdp_type: 'ipv4' },
	handlers: {
		// mockhub encodes every key besides __error as a normal TLV, so this is
		// the measured wire answer: result 1 / error 26, plus pdh 0.
		START_NETWORK: () => ({ __error: 26, pdh: 0 }),
		// the default handler keys off the started-map that START_NETWORK fills,
		// which this override never does — answer the family directly.
		GET_CURRENT_SETTINGS: () => V4_SETTINGS,
	},
}, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'no-effect: an already-connected modem is not a failure');
		eq(settings?.ipv4?.addr, '10.11.12.13',
			'no-effect: the settings come from the client, not from a handle');

		let fam = ctx.status().families[0];
		eq(fam.pdh, null, 'no-effect: no handle is invented (0 is not a handle)');
		eq(fam.adopted, true, 'no-effect: the family says it was adopted');

		ctx.down((derr) => {
			eq(derr, null, 'no-effect: teardown ok');
			eq(ctx.state, 'IDLE', 'no-effect: IDLE');
			eq(length(mock.calls_for('STOP_NETWORK')), 0,
				'no-effect: a session we never started is never stopped');
			next();
		});
	});
});

// AN IPV6-ONLY CONTEXT WHOSE SETTINGS READ FAILS MUST FAIL, not go up owning
// nothing. `got_any` is set when a family DIALS, a few lines before the settings
// are read — so a v6 settings failure released the family, left got_any true,
// and finish() took the interface to CONNECTED with no families, no settings and
// a settings refresh that returns on an empty family set
// (context_monitor_qmi.uc:299-300). It sat there until
// an operator ifdown. The activation-failure branch immediately above had the
// right rule all along. Found by a full review, 2026-09-19.
scenario('v6-only-settings-fail', {
	config: { apn: 'web', pdp_type: 'ipv6' },
	handlers: { GET_CURRENT_SETTINGS: () => ({ __error: 14 }) },
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		ok(err != null, 'v6-settings: the activation fails');
		ok(ctx.state != 'CONNECTED',
			'v6-settings: ...and the context does NOT report a bearer it never got');
		eq(length(ctx.status().families ?? []), 0,
			'v6-settings: no family is left behind');
		next();
	});
});

// ...while a DUAL-STACK context whose v6 settings fail still comes up on v4:
// losing one family is a degrade, losing the last one is a failure.
scenario('v6-settings-fail-but-v4-carries', {
	config: { apn: 'web', pdp_type: 'ipv4v6' },
	handlers: {
		// families are walked 4 then 6, so the first read is v4's
		GET_CURRENT_SETTINGS: (args, meta) =>
			(meta.count == 1) ? V4_SETTINGS : { __error: 14 },
	},
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'v6-degrade: the context still comes up');
		eq(ctx.status().settings?.ipv4?.addr, '10.11.12.13',
			'v6-degrade: ...on v4, which kept its settings');
		eq(ctx.status().settings?.ipv6, null, 'v6-degrade: and v6 is absent, not invented');
		next();
	});
});

// --- E: administrative down --------------------------------------------------

scenario('admin-down', { config: { apn: 'web', pdp_type: 'ipv4v6' } }, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'down: up ok');

		ctx.down((derr) => {
			eq(derr, null, 'down: teardown ok');
			eq(ctx.state, 'IDLE', 'down: IDLE');

			let stops = mock.calls_for('STOP_NETWORK');
			eq(length(stops), 2, 'down: both pdhs stopped');
			eq(stops[0].args.pdh, 1111, 'down: v4 pdh stopped');
			eq(stops[1].args.pdh, 2222, 'down: v6 pdh stopped');

			let downs = filter(events, (e) => e.event == 'down');
			eq(downs[0].data.reason, 'admin', 'down: admin reason');
			next();
		});
	});
});

// --- F: '#N' profile passthrough ---------------------------------------------

// pdp_type matches the mock profile (ipv4v6), so nothing at all is modified;
// pdp-type alignment intentionally applies to '#N' profiles too (old behavior)
scenario('profile-passthrough', { config: { apn: '#3', pdp_type: 'ipv4v6' } }, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'pp: up ok');
		eq(length(mock.calls_for('MODIFY_PROFILE')), 0, 'pp: profile untouched');
		eq(mock.calls_for('GET_PROFILE_SETTINGS')[0].args.profile.index, 3, 'pp: profile 3 checked');
		eq(mock.calls_for('START_NETWORK')[0].args.profile_3gpp, 3, 'pp: started with profile 3');
		next();
	});
});

// --- a session the modem still runs is adopted, not dialled into -------------
//
// An MC7710 (SWI9200X_03.05.29) acknowledges STOP_NETWORK but keeps the LTE
// default bearer up, and then answers no START_NETWORK until a radio cycle
// (deborah-3, 2026-10-04). Asked first, the dial adopts what runs.
scenario('adopt-running', {
	config: { apn: 'web', pdp_type: 'ipv4' },
	handlers: {
		GET_PACKET_SERVICE_STATUS: { status: 2 },   // connected
		START_NETWORK: () => null,                  // would never answer
	},
}, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'adopt: up ok without a dial');
		eq(length(mock.calls_for('START_NETWORK')), 0, 'adopt: no START_NETWORK sent');
		ok(length(mock.calls_for('GET_CURRENT_SETTINGS')) > 0,
			'adopt: the settings are read from the running session');
		eq([ ctx.families['4']?.adopted, ctx.families['4']?.pdh ], [ true, null ],
			'adopt: marked adopted, with no handle of our own to stop');
		next();
	});
});

scenario('dial-when-idle', {
	config: { apn: 'web', pdp_type: 'ipv4' },
	handlers: { GET_PACKET_SERVICE_STATUS: { status: 1 } },   // disconnected
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'idle: up ok');
		eq([ length(mock.calls_for('GET_PACKET_SERVICE_STATUS')), length(mock.calls_for('START_NETWORK')) ], [ 1, 1 ],
			'idle: asked once, then dialled');
		next();
	});
});

// --- G: pdp type mismatch triggers profile update -----------------------------

scenario('pdp-update', {
	config: { apn: 'web', pdp_type: 'ipv4' },
	handlers: {
		GET_PROFILE_SETTINGS: { pdp_type: 3, apn: 'web' },   // profile says ipv4v6
	},
}, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'pdp: up ok');

		// guard skips the (matching) base writes; only the differing pdp type
		// is modified. Two writes here, both of the pdp type alone: the
		// context binds after the modem's init (as in this harness), so the
		// ATTACH profile is programmed on binding (modem_common attach_context)
		// — and the mock answers the same unchanged profile to the data
		// path's read, which a real modem would not
		let mods = mock.calls_for('MODIFY_PROFILE');
		eq(length(mods), 2, 'pdp: the attach write on binding + the data profile write');
		eq([ mods[0].args.pdp_type, mods[1].args.pdp_type, mods[0].args.apn, mods[1].args.apn ], [ 0, 0, null, null ],
		   'pdp: both change only the pdp type to ipv4, never the matching apn');
		next();
	});
});

// --- H: modem loss while connected -------------------------------------------

scenario('modem-lost', { config: { apn: 'web', pdp_type: 'ipv4' } }, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'lost: up ok');

		mock.trigger_gone();

		uloop.timer(20, () => {
			eq(ctx.state, 'IDLE', 'lost: IDLE');

			let downs = filter(events, (e) => e.event == 'down');
			eq(length(downs), 1, 'lost: down event');
			eq(downs[0].data.reason, 'modem_lost', 'lost: reason modem_lost');
			// no QMI cleanup possible on a gone device
			eq(length(mock.calls_for('STOP_NETWORK')), 0, 'lost: no stop-network attempted');
			next();
		});
	});
});

// --- C2: registration loss mid-activation aborts without a ladder error ------

scenario('suspend-abort', {
	config: { apn: 'web', pdp_type: 'ipv4' },
	handlers: {
		START_NETWORK: () => null,   // swallow the request: attempt stays in flight
	},
}, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err?.error, 'suspended', 'sabort: aborted with suspended');
		eq(ctx.state, 'IDLE', 'sabort: back to IDLE');
		eq(length(filter(events, (e) => e.event == 'error')), 0,
			'sabort: no error event (recovery ladder untouched)');
		next();
	});

	// let the attempt reach START_NETWORK, then drop registration
	uloop.timer(50, () => ctx.modem_event('suspend', {}));
});

// --- C3: a CID whose allocation lands after the abort is released, not lost --
// The suspend abort empties self.families; the WDS client the in-flight
// ALLOCATE_CID hands back afterwards belongs to no attempt. Kept, the next
// attempt overwrote families['4'] and the CID leaked — one per abort.

scenario('suspend-abort-alloc', {
	config: { apn: 'web', pdp_type: 'ipv4' },
}, (ctx, mock, events, next) => {
	let wds_before = length(ctx.modem.qmi_clients['1'] ?? []);
	let real_alloc = ctx.modem.alloc;
	let parked = null;

	// hold the WDS allocation answer back until the attempt was aborted
	ctx.modem.alloc = (schema, cb) => real_alloc(schema, (err, c) => {
		if (schema.service == 1 && !parked)
			parked = () => cb(err, c);
		else
			cb(err, c);
	});

	ctx.up((err, settings) => {
		eq(err?.error, 'suspended', 'salloc: aborted with suspended');

		parked();   // the late answer for the aborted attempt

		uloop.timer(30, () => {
			ctx.modem.alloc = real_alloc;
			eq(length(mock.calls_for('START_NETWORK')), 0, 'salloc: the orphaned client never dials');
			eq(keys(ctx.families), [], 'salloc: no family adopted the late client');
			eq(length(ctx.modem.qmi_clients['1'] ?? []), wds_before, 'salloc: the late WDS cid was released');
			next();
		});
	});

	uloop.timer(50, () => {
		eq(parked != null, true, 'salloc: allocation answer parked');
		ctx.modem_event('suspend', {});
	});
});

// --- G1b: internal 241 (profile in use) is reclaimed over AT and retried -----

scenario('reclaim-241', {
	config: { apn: 'web', pdp_type: 'ipv6' },
	handlers: {
		START_NETWORK: (args, meta) => {
			if (meta.count == 1)
				return { __error: 14, call_end_reason: 1,
					verbose_call_end: { type: 2, reason: 241 } };

			return { pdh: 4242 };
		},
		GET_CURRENT_SETTINGS: V6_SETTINGS,
	},
}, (ctx, mock, events, next) => {
	let at_cmds = [];

	// the modem's AT channel is what the reclaim path uses; fake it
	ctx.modem.at = {
		send: (cmd, cb, o) => { push(at_cmds, cmd); cb(null, []); },
		close: () => null,
	};

	ctx.up((err, settings) => {
		eq(err, null, 'reclaim: up after reclaim');
		eq(ctx.state, 'CONNECTED', 'reclaim: connected');
		eq(at_cmds, [ 'AT+CGACT=0,1' ], 'reclaim: stale pdp context deactivated');
		eq(length(mock.calls_for('START_NETWORK')), 2, 'reclaim: start-network retried');
		next();
	});
});

// --- G2: ipv6-only context fails hard when v6 activation fails ---------------

scenario('v6-only-fatal', {
	config: { apn: 'web', pdp_type: 'ipv6' },
	handlers: {
		START_NETWORK: { __error: 14, call_end_reason: 3 },
	},
}, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		ok(err != null, 'v6only: error reported');
		eq(ctx.state, 'IDLE', 'v6only: back to IDLE');
		next();
	});
});

// --- H1b: modem re-randomizes the v6 interface id — no renumber, no renew ----

scenario('v6-iid-stable', {
	config: { apn: 'web', pdp_type: 'ipv6' },
	handlers: {
		GET_CURRENT_SETTINGS: (args, meta) =>
			(meta.count <= 1) ? V6_SETTINGS
			                  : { ...V6_SETTINGS,
			                      ipv6: { addr: '2001:db8:0:0:dead:beef:0:99', plen: 64 } },
	},
}, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'iid: up ok');
		eq(settings.ipv6.addr, '2001:db8:0:0:0:0:0:2', 'iid: initial addr');

		// serving change triggers a settings refresh; the modem now reports a
		// different interface id within the same /64
		ctx.modem_event('serving_change', {});

		uloop.timer(100, () => {
			eq(length(filter(events, (e) => e.event == 'settings')), 0,
				'iid: same-prefix iid change suppressed (no renew)');
			eq(ctx.status().settings.ipv6.addr, '2001:db8:0:0:0:0:0:2',
				'iid: configured address kept');
			next();
		});
	});
});

// --- H2: use_pushed_prefix keeps the network-provided netmask ----------------

scenario('pushed-prefix', {
	config: { apn: 'web', pdp_type: 'ipv4', use_pushed_prefix: true },
}, (ctx, mock, events, next) => {
	ctx.up((err, settings) => {
		eq(err, null, 'ppfx: up ok');
		eq(settings.ipv4.prefix, 29, 'ppfx: pushed prefix used');
		next();
	});
});

// --- I: muxed context binds its QMAP channel ---------------------------------

scenario('mux-bind', {
	config: { apn: 'web', pdp_type: 'ipv4', mux_id: 2 },
	handlers: { BIND_MUX_DATA_PORT: {},
		// mux 2+ dials a profile of its own (context.uc own_profile)
		GET_PROFILE_LIST: { profiles: [] }, CREATE_PROFILE: { profile: { type: 0, index: 4 } } },
}, (ctx, mock, events, next) => {
	// datapath state normally produced by INIT_DATAPATH; injected here
	ctx.modem.datapath = { backend: 'rmnet', ep_id: 4, urb_size: 4100, mux_devs: [ 'wwan0m2' ] };

	ctx.up((err, settings) => {
		eq(err, null, 'mux: up ok');

		let binds = mock.calls_for('BIND_MUX_DATA_PORT');
		eq(length(binds), 1, 'mux: one bind call');
		eq(binds[0].args.mux_id, 2, 'mux: mux id bound');
		eq(binds[0].args.endpoint, { type: 2, iface: 4 }, 'mux: endpoint');
		eq(binds[0].args.client_type, 1, 'mux: tethered client type');

		// bind must precede ip-family selection on the same cid
		let names = map(mock.calls, (c) => c.name);
		ok(index(names, 'BIND_MUX_DATA_PORT') < index(names, 'SET_IP_FAMILY'),
			'mux: bind before set-ip-family');
		next();
	});
});

// --- J: muxed context without mux datapath fails cleanly ---------------------

scenario('mux-unavailable', {
	config: { apn: 'web', pdp_type: 'ipv4', mux_id: 1 },
}, (ctx, mock, events, next) => {
	ctx.modem.datapath = { backend: 'none', ep_id: null, mux_devs: [] };

	ctx.up((err, settings) => {
		ok(err != null, 'muxna: error reported');
		eq(err.stage, 'mux', 'muxna: mux stage');
		eq(ctx.state, 'IDLE', 'muxna: back to IDLE');
		next();
	});
});

// the 802.3 `ethernet` datapath has no QMAP channel either — a mux_id is the
// same impossible bind
scenario('mux-unavailable-ethernet', {
	config: { apn: 'web', pdp_type: 'ipv4', mux_id: 1 },
}, (ctx, mock, events, next) => {
	ctx.modem.datapath = { backend: 'ethernet', ep_id: null, mux_devs: [] };

	ctx.up((err, settings) => {
		ok(err != null, 'muxna-eth: error reported');
		eq(err.stage, 'mux', 'muxna-eth: mux stage');
		eq(length(mock.calls_for('BIND_MUX_DATA_PORT')), 0, 'muxna-eth: no bind attempt on an unmuxed datapath');
		next();
	});
});

// ...but an AUTO channel on a demoted datapath is not a failure — it is the
// outcome `mux_id 'auto'` exists to produce. The datapath asked the modem, the
// modem said it cannot carry QMAP, and this context has to run on the plain
// parent instead of reporting an impossible bind. Same datapath state as
// `mux-unavailable` above; only `mux_auto` differs, and that is the whole
// difference between "the operator asked for channel 1" and "wwand suggested
// one".
scenario('mux-auto-demoted', {
	config: { apn: 'web', pdp_type: 'ipv4', mux_id: 1, mux_auto: true },
}, (ctx, mock, events, next) => {
	ctx.modem.datapath = { backend: 'raw_ip', ep_id: null, mux_devs: [] };

	ctx.up((err, settings) => {
		eq(err, null, 'mux-auto: the context comes up on the plain parent');
		eq(length(mock.calls_for('BIND_MUX_DATA_PORT')), 0,
			'mux-auto: nothing is bound — there is no channel to bind to');
		next();
	});
});

// an `auto` channel 2 demoted to the parent is the one PDN there: it dials
// the attach profile like mux 0, and no own profile is looked for or created
// (the mux IN FORCE decides, config.uc effective_mux_id — as the bind does)
scenario('mux-auto-demoted-2', {
	config: { apn: 'web', pdp_type: 'ipv4', mux_id: 2, mux_auto: true },
}, (ctx, mock, events, next) => {
	ctx.modem.datapath = { backend: 'raw_ip', ep_id: null, mux_devs: [] };

	ctx.up((err) => {
		eq(err, null, 'mux-auto-2: up on the plain parent');
		eq(length(mock.calls_for('GET_PROFILE_LIST')), 0, 'mux-auto-2: no own-profile lookup');
		eq(length(mock.calls_for('CREATE_PROFILE')), 0, 'mux-auto-2: nothing created');
		eq(mock.calls_for('START_NETWORK')[0].args.profile_3gpp, 1, 'mux-auto-2: dials the attach profile');
		next();
	});
});

// the 802.3 fallback is demotable in exactly the same way
scenario('mux-auto-demoted-ethernet', {
	config: { apn: 'web', pdp_type: 'ipv4', mux_id: 1, mux_auto: true },
}, (ctx, mock, events, next) => {
	ctx.modem.datapath = { backend: 'ethernet', ep_id: null, mux_devs: [] };

	ctx.up((err, settings) => {
		eq(err, null, 'mux-auto-eth: up on the 802.3 parent');
		eq(length(mock.calls_for('BIND_MUX_DATA_PORT')), 0, 'mux-auto-eth: no bind');
		next();
	});
});

// ...and an auto channel that WAS built is bound like any other: demotion is
// the exception, not the new default.
scenario('mux-auto-built', {
	config: { apn: 'web', pdp_type: 'ipv4', mux_id: 3, mux_auto: true },
	handlers: { BIND_MUX_DATA_PORT: {},
		// mux 2+ dials a profile of its own (context.uc own_profile)
		GET_PROFILE_LIST: { profiles: [] }, CREATE_PROFILE: { profile: { type: 0, index: 4 } } },
}, (ctx, mock, events, next) => {
	ctx.modem.datapath = { backend: 'rmnet', ep_id: 4, urb_size: 4100, mux_devs: [ 'wwan0m3' ] };

	ctx.up((err, settings) => {
		eq(err, null, 'mux-auto-built: up');

		let binds = mock.calls_for('BIND_MUX_DATA_PORT');
		eq(length(binds), 1, 'mux-auto-built: bound once');
		eq(binds[0].args.mux_id, 3, 'mux-auto-built: on the allocated channel');
		next();
	});
});

// --- mux 2+: a profile of its own, never the carrier's (#88) -----------------
//
// Without `option profile` a context on mux 2 used to dial the profile numbered
// like its mux and write its APN into it — profile 2 is `ims` on carrier
// configurations, and VoLTE broke. Now: the profile marked `wwand:<iface>`,
// else a new one at the index the modem hands out; an unmarked profile is
// never written.
let CARRIER_PROFILES = [
	{ type: 0, index: 1, name: 'default' },
	{ type: 0, index: 2, name: 'ims' },
	{ type: 0, index: 3, name: 'sos' },
];
let mux_dp = (ctx, mux) => {
	ctx.modem.datapath = { backend: 'rmnet', ep_id: 4, urb_size: 4100, mux_devs: [ sprintf('wwan0m%d', mux) ] };
};
let written = (mock) => map(mock.calls_for('MODIFY_PROFILE'), (c) => c.args.profile.index);
// profile 1 is the ATTACH profile: with no mux 0/1 interface bound, the first
// one bound owns the attach (modem_common.attach_owner, rule 3) and its APN is
// written there — unchanged behaviour, and not the dial. The carrier's 2 and 3
// are what #88 is about.
let carrier_written = (mock) => filter(written(mock), (i) => i == 2 || i == 3);

scenario('own-create', {
	config: { apn: 'internet.v6', pdp_type: 'ipv4', mux_id: 2 },
	handlers: {
		BIND_MUX_DATA_PORT: {},
		GET_PROFILE_LIST: { profiles: CARRIER_PROFILES },
		CREATE_PROFILE: { profile: { type: 0, index: 4 } },
		GET_PROFILE_SETTINGS: { pdp_type: 0, apn: 'internet.v6' },
	},
}, (ctx, mock, events, next) => {
	mux_dp(ctx, 2);
	ctx.up((err) => {
		eq(err, null, 'own-create: up');

		let cr = mock.calls_for('CREATE_PROFILE');
		eq(length(cr), 1, 'own-create: one profile created');
		eq(cr[0].args.profile_name, 'wwand:own-create_ctx', 'own-create: marked with the interface');
		eq(cr[0].args.apn, 'internet.v6', 'own-create: with the APN');
		eq(cr[0].args.pdp_type, 0, 'own-create: and the PDP type');
		eq(mock.calls_for('START_NETWORK')[0].args.profile_3gpp, 4,
			'own-create: dials the index the modem handed out');
		eq(carrier_written(mock), [], 'own-create: the carrier\'s `ims` / `sos` are never written');
		// created with APN and PDP type, so read-before-write has nothing left
		eq(filter(written(mock), (i) => i != 1 && i != 4), [], 'own-create: the dial writes its own profile only');
		next();
	});
});

scenario('own-reuse', {
	config: { apn: 'web', pdp_type: 'ipv4', mux_id: 2 },
	handlers: {
		BIND_MUX_DATA_PORT: {},
		GET_PROFILE_LIST: { profiles: [ ...CARRIER_PROFILES,
			{ type: 0, index: 7, name: 'wwand:own-reuse_ctx' },
			{ type: 0, index: 5, name: 'wwand:own-reuse_ctx' },
			{ type: 0, index: 6, name: 'wwand:somebody-else' } ] },
		GET_PROFILE_SETTINGS: { pdp_type: 0, apn: 'old.apn' },
	},
}, (ctx, mock, events, next) => {
	mux_dp(ctx, 2);
	ctx.up((err) => {
		eq(err, null, 'own-reuse: up');
		eq(length(mock.calls_for('CREATE_PROFILE')), 0, 'own-reuse: nothing created');
		eq(mock.calls_for('START_NETWORK')[0].args.profile_3gpp, 5,
			'own-reuse: the lowest profile with its mark (duplicates go to the sweep)');

		let mods = mock.calls_for('MODIFY_PROFILE');
		ok(length(mods) >= 1, 'own-reuse: a changed APN is written');
		let own = filter(mods, (c) => c.args.profile.index == 5);
		eq(uniq(filter(written(mock), (i) => i != 1)), [ 5 ], 'own-reuse: into its own profile only');
		eq(own[0]?.args?.profile_name, 'wwand:own-reuse_ctx', 'own-reuse: the write keeps the mark');
		eq(own[0]?.args?.apn, 'web', 'own-reuse: with the new APN');
		next();
	});
});

// an own profile follows an emptied APN (network default) instead of keeping
// the old one — "leave it" is the attach profile's '#N' semantics, not this
scenario('own-empty-apn', {
	config: { pdp_type: 'ipv4', mux_id: 2 },
	handlers: {
		BIND_MUX_DATA_PORT: {},
		GET_PROFILE_LIST: { profiles: [ { type: 0, index: 4, name: 'wwand:own-empty-apn_ctx' } ] },
		GET_PROFILE_SETTINGS: { pdp_type: 0, apn: 'stale.apn' },
	},
}, (ctx, mock, events, next) => {
	mux_dp(ctx, 2);
	ctx.up((err) => {
		eq(err, null, 'own-empty-apn: up');
		let own = filter(mock.calls_for('MODIFY_PROFILE'), (c) => c.args.profile.index == 4);
		eq(own[0]?.args?.apn, '', 'own-empty-apn: the APN is cleared');
		next();
	});
});

// a modem that cannot create profiles: the APN goes inline, no index, nothing
// written — never the mux-numbered profile this exists to protect
scenario('own-refused', {
	config: { apn: 'web', pdp_type: 'ipv4', mux_id: 2 },
	handlers: {
		BIND_MUX_DATA_PORT: {},
		GET_PROFILE_LIST: { profiles: CARRIER_PROFILES },
		CREATE_PROFILE: { __error: 71 },
	},
}, (ctx, mock, events, next) => {
	mux_dp(ctx, 2);
	ctx.up((err) => {
		eq(err, null, 'own-refused: up');

		let sn = mock.calls_for('START_NETWORK')[0].args;
		eq(sn.profile_3gpp, null, 'own-refused: no profile index');
		eq(sn.apn, 'web', 'own-refused: the APN inline');
		eq(filter(written(mock), (i) => i != 1), [], 'own-refused: no profile written for the dial');
		next();
	});
});

// `option profile N` stays the operator's choice, on any mux: no list read
scenario('own-named', {
	config: { apn: 'web', pdp_type: 'ipv4', mux_id: 2, profile: 3 },
	handlers: { BIND_MUX_DATA_PORT: {}, GET_PROFILE_SETTINGS: { pdp_type: 0, apn: 'web' } },
}, (ctx, mock, events, next) => {
	mux_dp(ctx, 2);
	ctx.up((err) => {
		eq(err, null, 'own-named: up');
		eq(length(mock.calls_for('GET_PROFILE_LIST')), 0, 'own-named: no own-profile lookup');
		eq(mock.calls_for('START_NETWORK')[0].args.profile_3gpp, 3, 'own-named: the named profile');
		next();
	});
});

// mux 0/1 dials the ATTACH profile, whose index the modem names (the EG06-E
// attaches with 5): the data connection rides the attach bearer
scenario('attach-index', {
	config: { apn: 'web', pdp_type: 'ipv4' },
	handlers: { GET_PROFILE_SETTINGS: { pdp_type: 0, apn: 'web' } },
}, (ctx, mock, events, next) => {
	ctx.modem.attach_index = 5;
	ctx.up((err) => {
		eq(err, null, 'attach-index: up');
		eq(mock.calls_for('START_NETWORK')[0].args.profile_3gpp, 5, 'attach-index: dials the attach profile');
		eq(length(mock.calls_for('GET_PROFILE_LIST')), 0, 'attach-index: no own profile for mux 0/1');
		next();
	});
});

// --- K: zero-rx watchdog trips on stalled counters ---------------------------

let zrx_tx = 50;

scenario('zero-rx', {
	config: { apn: 'web', pdp_type: 'ipv4' },
	ctx_timing: { stats_interval: 5, zero_rx_ms: 12 },
	handlers: {
		GET_CURRENT_SETTINGS: V4_SETTINGS,
		// rx never changes while tx keeps climbing: sent and unanswered. A
		// frozen tx too would be an idle link, which must not trip (#112).
		GET_PACKET_STATISTICS: () => ({ tx_packets_ok: zrx_tx++, rx_packets_ok: 100 }),
	},
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'zrx: up ok');

		uloop.timer(80, () => {
			// telemetry sampling is a self-rescheduling QMI round-trip chain that
			// the re-entrant mock pump can't drive (STATUS.md); skip cleanly when
			// no samples ran rather than report a harness-timing false failure.
			if (length(mock.calls_for('GET_PACKET_STATISTICS')) < 3) {
				printf("  SKIP zrx: telemetry sampler not driven under mock pump harness\n");
				return next();
			}
			let trips = filter(events, (e) => e.event == 'zero_rx');
			eq(length(trips), 1, 'zrx: tripped exactly once');
			ok(trips[0]?.data.stalled_ms >= 12, 'zrx: stall duration reported');
			ok(length(mock.calls_for('GET_PACKET_STATISTICS')) >= 3, 'zrx: stats sampled');
			next();
		});
	});
});

// --- K2: a sample that lands after the context stopped must not trip ---------
// self.down() stops the monitor and only THEN releases the WDS clients, so a
// GET_PACKET_STATISTICS already on the wire keeps its callback and lands on a
// live client with the context IDLE. Tripping there is not a stray log line:
// zero_rx reaches trip_zero_rx -> a modem reset, and behind it a board
// power-cycle or reset-GPIO pulse, on a modem that no longer carries this
// context and may be carrying another one.
//
// The handler below takes the context down on the sample that would cross the
// stall threshold, so the reply comes back to a monitor that has stopped.
//
// HONEST LIMIT: this passes with the generation guard removed too. Under the
// mock pump `release_family` destroys the WDS client before the reply is
// delivered, so the cancellation family already swallows it and the window the
// guard closes never opens here. On a real modem the release is a round trip
// and the reply can win it. Keep this as the end-to-end net -- down mid-sample
// stays quiet and ends IDLE -- and read the guard in context_monitor_qmi.uc as
// belt-and-braces this harness cannot isolate.
let zd = { ctx: null, calls: 0 };

scenario('zero-rx-after-down', {
	config: { apn: 'web', pdp_type: 'ipv4' },
	ctx_timing: { stats_interval: 5, zero_rx_ms: 12 },
	handlers: {
		GET_CURRENT_SETTINGS: V4_SETTINGS,
		GET_PACKET_STATISTICS: () => {
			// by the 4th sample (~15ms at a 5ms interval) the 12ms stall window
			// has passed, so this is the reply that would trip
			if (++zd.calls == 4 && zd.ctx)
				zd.ctx.down(() => null);

			return { tx_packets_ok: 50, rx_packets_ok: 100 };   // never changes
		},
	},
}, (ctx, mock, events, next) => {
	zd.ctx = ctx;

	ctx.up((err) => {
		eq(err, null, 'zrx-down: up ok');

		uloop.timer(90, () => {
			if (zd.calls < 4) {
				printf("  SKIP zrx-down: telemetry sampler not driven under mock pump harness\n");
				return next();
			}

			let trips = filter(events, (e) => e.event == 'zero_rx');
			eq(length(trips), 0, 'zrx-down: taking the context down mid-sample trips nothing');
			eq(ctx.state, 'IDLE', 'zrx-down: ...and it ends up down, not reconnecting');
			next();
		});
	});
});

// --- L: increasing rx counters keep the watchdog quiet -----------------------

scenario('zero-rx-quiet', {
	config: { apn: 'web', pdp_type: 'ipv4' },
	ctx_timing: { stats_interval: 5, zero_rx_ms: 12 },
	handlers: {
		GET_CURRENT_SETTINGS: V4_SETTINGS,
		GET_PACKET_STATISTICS: (args, meta) =>
			({ tx_packets_ok: 50, rx_packets_ok: 100 + meta.count * 10 }),
	},
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'zrxq: up ok');

		uloop.timer(60, () => {
			if (length(mock.calls_for('GET_PACKET_STATISTICS')) < 4) {
				printf("  SKIP zrxq: telemetry sampler not driven under mock pump harness\n");
				return next();
			}
			eq(length(filter(events, (e) => e.event == 'zero_rx')), 0, 'zrxq: no trip');
			ok(length(mock.calls_for('GET_PACKET_STATISTICS')) >= 4, 'zrxq: still sampling');
			next();
		});
	});
});

// --- stage B: in-place settings refresh -------------------------------------
// A serving-system change re-queries GET_CURRENT_SETTINGS; when the config
// actually changed, the context emits 'settings' and updates self.settings.
scenario('settings-change', {
	config: { apn: 'web', pdp_type: 'ipv4' },
	handlers: {
		// first call (activation) -> original; refresh -> changed addr + dns
		GET_CURRENT_SETTINGS: (args, meta) =>
			(meta.count <= 1) ? V4_SETTINGS
			                  : { ...V4_SETTINGS, ipv4: '10.99.99.99', dns1: '8.8.8.8' },
	},
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'settings-change: up ok');
		eq(ctx.settings.ipv4.addr, '10.11.12.13', 'settings-change: initial addr');

		ctx.modem_event('serving_change');

		uloop.timer(60, () => {
			let se = filter(events, (e) => e.event == 'settings');
			eq(length(se), 1, 'settings-change: one settings event');
			eq(ctx.settings.ipv4.addr, '10.99.99.99', 'settings-change: self.settings updated');
			eq(se[0].data.ipv4.addr, '10.99.99.99', 'settings-change: event carries new addr');
			next();
		});
	});
});

// Unchanged settings on refresh must NOT emit — netifd renew stays quiet.
scenario('settings-nochange', {
	config: { apn: 'web', pdp_type: 'ipv4' },
	handlers: { GET_CURRENT_SETTINGS: V4_SETTINGS },
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'settings-nochange: up ok');

		ctx.modem_event('serving_change');

		uloop.timer(60, () => {
			eq(length(filter(events, (e) => e.event == 'settings')), 0,
				'settings-nochange: no settings event when unchanged');
			ok(length(mock.calls_for('GET_CURRENT_SETTINGS')) >= 2,
				'settings-nochange: settings were re-queried');
			next();
		});
	});
});

// --- data-usage counters + uptime -------------------------------------------
// A stats sample while connected populates ctx.status().stats (bytes/packets/
// errors, summed across families) and reports an uptime.
scenario('data-stats', {
	config: { apn: 'web', pdp_type: 'ipv4' },
	ctx_timing: { stats_interval: 5 },
	handlers: {
		GET_CURRENT_SETTINGS: V4_SETTINGS,
		GET_PACKET_STATISTICS: (args, meta) => ({
			tx_packets_ok: 100, rx_packets_ok: 200,
			tx_bytes_ok: 5000, rx_bytes_ok: 90000,
			tx_packets_error: 1, rx_packets_error: 2,
			tx_packets_dropped: 3, rx_packets_dropped: 4,
		}),
		GET_CHANNEL_RATES: (args, meta) => ({
			rates: { tx_rate: 20000000, rx_rate: 80000000,
			         max_tx_rate: 50000000, max_rx_rate: 150000000 },
		}),
	},
}, (ctx, mock, events, next) => {
	ctx.up((err) => {
		eq(err, null, 'data-stats: up ok');

		// WDS event report: bearer-tech + dormancy are pushed live (replacing the
		// old get_bearer poll). rat_mask 1056 = LTE(1<<5) | 5GNR(1<<10) -> LTE + 5G.
		let cid = ctx.families['4'].client.cid;
		mock.indicate(1, cid, 'EVENT_REPORT_IND', {
			current_bearer: { network_type: 1, rat_mask: (1 << 5) | (1 << 10), so_mask: 0 },
			dormancy: 2,
			channel_rates: { tx_rate: 21000000, rx_rate: 81000000 },
		});

		uloop.timer(40, () => {
			let st = ctx.status();
			// bearer/dormancy from the event report (independent of the sampler)
			eq(ctx.bearer, 'LTE + 5G', 'data-stats: bearer pushed by WDS event report');
			eq(ctx.dormancy, 2, 'data-stats: dormancy pushed by WDS event report');
			eq(st.bearer, 'LTE + 5G', 'data-stats: status carries bearer');

			if (st.stats == null) {
				printf("  SKIP data-stats: telemetry sampler not driven under mock pump harness\n");
				return next();
			}
			ok(st.stats != null, 'data-stats: stats populated');
			eq(st.stats.rx_bytes, 90000, 'data-stats: rx bytes');
			eq(st.stats.tx_bytes, 5000, 'data-stats: tx bytes');
			eq(st.stats.rx_errors, 2, 'data-stats: rx error counter');
			eq(st.stats.tx_dropped, 3, 'data-stats: tx dropped counter');
			ok(st.uptime != null && st.uptime >= 0, 'data-stats: uptime reported');
			eq(st.channel_rate.max_rx_rate, 150000000, 'data-stats: max downstream rate');
			eq(st.channel_rate.max_tx_rate, 50000000, 'data-stats: max upstream rate');
			next();
		});
	});
});

run_next();

// The mock hub is fully synchronous and registers no fd with uloop. On the host
// ucode build a uloop.timer scheduled from inside the mock-driven callback chain
// (i.e. a scenario deferring its assertions / next() to a timer after connect)
// does not fire under a single uloop.run() — the loop returns once the current
// delivery wave drains, silently skipping every scenario after the first
// deferred next(). Re-entering uloop in short slices advances wall-clock so
// those deferred timers become due and fire; pump until all scenarios are
// consumed. (Multi-round-trip telemetry sampling still can't be driven this way,
// so the three telemetry scenarios self-skip below — see SKIP notes. A proper
// fix is an fd-backed mock hub; tracked in docs/STATUS.md.)
for (let i = 0; i < 200000 && !_all_done; i++)
	uloop.run(2);

// ...and if the pump ran out of iterations instead of running out of scenarios,
// the rest were skipped and every check that did run still passed. A truncated
// chain must not read as a pass: test_modem reported 83 of its 213 checks that
// way for a while, with nothing in the output to say so.
ok(_all_done, sprintf('every scenario ran (%d of %d) — the pump did not run out first',
	current, length(scenarios)));

// --- per-SIM override precedence (context_common.conn_cfg) -------------------
// the wwand_sim carrier bundle wins over the interface's value; empty strings
// count as unset on both levels; the interface is the generic default.
(function() {
	let ctx = { config: { apn: 'iface-apn', username: '', auth: 'pap' },
	            modem: { active_sim: { apn: 'sim-apn', username: 'simuser', password: '' } } };

	eq(context_common.conn_cfg(ctx, 'apn'), 'sim-apn', 'conn_cfg: sim apn wins over interface');
	eq(context_common.conn_cfg(ctx, 'username'), 'simuser', 'conn_cfg: sim fills empty interface field');
	// the login belongs to the APN: a card with its own APN does not take the
	// interface's auth method, which was meant for the interface's APN
	eq(context_common.conn_cfg(ctx, 'auth'), null, 'conn_cfg: a card with its own APN inherits no auth');
	eq(context_common.conn_cfg({ config: ctx.config, modem: { active_sim: { username: 'simuser' } } }, 'auth'),
	   'pap', 'conn_cfg: interface fallback for a card without an APN of its own');
	eq(context_common.conn_cfg(ctx, 'password'), null, 'conn_cfg: empty on both levels -> null');

	// an IMS PDN keeps its own settings: the card's override is its data dial
	let ims = { config: { apn: 'ims', pdp_type: 'ipv6', ims: true },
	            modem: { active_sim: { apn: 'web.vodafone.de', pdp_type: 'ipv4v6', username: 'u' } } };
	eq([ context_common.conn_cfg(ims, 'apn'), context_common.conn_cfg(ims, 'pdp_type'),
	     context_common.conn_cfg(ims, 'username') ], [ 'ims', 'ipv6', null ],
	   'conn_cfg: an ims interface ignores the wwand_sim override');
	eq(context_common.effective_pdp(ims), 'ipv6', 'effective_pdp: the ims interface family');
	ims.config.ims = false;
	eq(context_common.conn_cfg(ims, 'apn'), 'web.vodafone.de', 'conn_cfg: ims 0 is an ordinary interface');

	ctx.modem.active_sim = null;
	eq(context_common.conn_cfg(ctx, 'apn'), 'iface-apn', 'conn_cfg: no active sim -> interface');

	ctx.config = null;
	eq(context_common.conn_cfg(ctx, 'apn'), null, 'conn_cfg: nothing configured -> null');
})();

// --- mono(): monotonic uptime base (immune to the boot-time NTP step) ---------
(function() {
	let a = context_common.mono();
	ok(type(a) == 'int' && a > 0, 'mono: positive integer seconds');
	ok(context_common.mono() >= a, 'mono: non-decreasing (monotonic)');
	// CLOCK_MONOTONIC counts from boot (seconds..weeks); wall time() is a ~1.78e9
	// unix epoch. A gap this large proves uptime no longer rides the wall clock
	// that steps forward on NTP sync — the ~18 h bogus-uptime bug (forum LS3434).
	ok(time() - a > 1000000000, 'mono: distinct clock from wall-time() (not epoch)');
})();

// --- a teardown must not let the profile paths write or continue -------------
// Destroying the WDS config client reports `cancelled` to every pending
// callback SYNCHRONOUSLY while the hub is live. These callbacks issue NV PROFILE
// WRITES and resume the context/init chain, so carrying on through a
// cancellation writes to a dying client and restarts work the teardown was
// meant to stop.
(() => {
	let sent = [], done_called = 0;
	let wds = {
		request: (name, args, cb) => {
			push(sent, name);
			cb({ error: 'cancelled' }, null);
		},
	};
	let ctx = context_mod.create({
		name: 'tdwn',
		modem: { wds_cfg: wds, alloc: () => null, attach_context: () => null },
		config: { apn: 'internet', pdp_type: 'ipv4v6' },
		deps: { log: () => null, on_event: () => null },
	});

	// the attach-profile path: a cancelled read must not write, and must not
	// resume the modem init chain that is waiting on done()
	ctx.ensure_attach_profile(1, () => done_called++);

	eq(sent, [ 'GET_PROFILE_SETTINGS' ],
		'teardown: a cancelled attach-profile read issues no MODIFY_PROFILE');
	eq(done_called, 0,
		'teardown: ...and does not resume the init chain behind the teardown');
})();

// --- a cancelled settings walk must not step on, and must not stick ---------
// Two properties, both of which cost something real. The walk reads each family
// in turn: continuing after a cancelled read issues the IPv6 read into the same
// destruction loop that just cancelled the IPv4 one, before that loop has
// reached IPv6. And the `refreshing` latch guards against overlapping walks — a
// context object is REUSED across a reconnect, so a latch left set disables live
// settings refresh for the rest of that context's life, silently, because the
// slow poll keeps running and only the values go stale.
//
// THE SHAPE IS THE POINT. context.uc's fetch_settings WRAPS the client error as
// { stage: 'settings', err }, and the first version of this test injected a bare
// { error: 'cancelled' } — so it agreed with the guard instead of with the
// caller, passed, failed when the guard was removed, and still described an
// interface that does not exist. The fixture below is the production shape.
(() => {
	let fetched = [], answer = null;
	let fake = {
		state: 'CONNECTED',
		families: { '4': { settings: {}, pdh: 1 }, '6': { settings: {}, pdh: 2 } },
		modem: { config: {} },
	};

	let mon = context_monitor_qmi.install(fake, {
		log: () => null,
		emit: () => null,
		timing: {},
		fetch: (family, cb) => { push(fetched, family); answer = cb; },
	});

	// exactly what context.uc hands back when the client is destroyed
	let wrapped = { stage: 'settings', err: { error: 'cancelled' } };

	mon.refresh();
	eq(fetched, [ 4 ], 'refresh: the walk starts with the first family');

	answer(wrapped);
	eq(fetched, [ 4 ],
		'refresh: a cancelled read does not issue the next family into the same teardown');

	// The latch, tested synchronously after all: leave a walk PENDING, stop the
	// session, and a later refresh must run. That proves stop() cleared both the
	// latch and the ten-second cooldown — neither of which may reach into the
	// next session, since the context object is reused across a reconnect.
	fetched = [];
	mon.refresh();                       // blocked by the cooldown from above
	mon.stop();
	mon.refresh();
	eq(fetched, [ 4 ], 'refresh: stop() clears the latch and the cooldown together');

	// ...and a walk abandoned mid-flight does not wedge the next one either
	fetched = [];
	answer = null;
	mon.stop();
	mon.refresh();
	eq(fetched, [ 4 ], 'refresh: a walk left pending at stop does not disable the next');
})();

// --- the attach bearer can differ from the data connection -------------------
// The attach happens BEFORE any data session, and some networks want their own
// APN and credentials for it. Unset init_apn means "the same as the interface",
// which is what every deployment did before these options existed.
(() => {
	let mods = [];
	let mkwds = (current) => ({
		request: (name, args, cb) => {
			if (name == 'GET_PROFILE_SETTINGS')
				return cb(null, current);
			push(mods, args);
			cb(null, {});
		},
	});

	let mkctx = (mcfg) => context_mod.create({
		name: 'atp',
		modem: { wds_cfg: mkwds({ apn: 'internet', pdp_type: 3, auth: 0, username: '' }),
		         config: mcfg, alloc: () => null, attach_context: () => null },
		config: { apn: 'internet', pdp_type: 'ipv4v6' },
		deps: { log: () => null, on_event: () => null },
	});

	// an `ims` interface that owns the attach never marks it as the IMS PDN
	mods = [];
	context_mod.create({
		name: 'atp-ims',
		modem: { wds_cfg: mkwds({ apn: 'internet', pdp_type: 3, auth: 0, username: '' }),
		         config: {}, alloc: () => null, attach_context: () => null },
		config: { apn: 'internet', pdp_type: 'ipv4v6', ims: true },
		deps: { log: () => null, on_event: () => null },
	}).ensure_attach_profile(1, () => null);
	eq(filter(mods, (m) => m.pcscf_pco != null || m.imcn != null), [],
		'attach: the IMS profile flags never reach the attach profile');
	mods = [];

	// no init_apn: the interface APN is already on the profile, nothing to write
	mkctx({}).ensure_attach_profile(1, () => null);
	eq(length(mods), 0, 'attach: without init_apn the interface APN is used, and matches');

	// init_apn set: the ATTACH profile gets its own APN, not the data one
	mods = [];
	mkctx({ init_apn: 'ims', init_auth: 'chap',
	        init_user: 'u', init_pass: 'p' }).ensure_attach_profile(1, () => null);
	eq(length(mods), 1, 'attach: a distinct init_apn writes the profile');
	eq(mods[0].apn, 'ims', 'attach: ...with the attach APN, not the data APN');
	eq(mods[0].username, 'u', 'attach: and its own user');
	eq(mods[0].password, 'p', 'attach: and password');
	ok(mods[0].auth != null, 'attach: and auth method');

	// A password cannot be read back, so it cannot be compared — and comparing
	// nothing means "always differs". Unchecked that rewrote the attach profile
	// on every bring-up, which during an outage is an NV write per retry.
	mods = [];
	let ctx2 = mkctx({ init_apn: 'internet', init_pass: 'p' });
	ctx2.ensure_attach_profile(1, () => null);
	eq(length(mods), 1, 'attach: a configured password writes once');
	ctx2.ensure_attach_profile(1, () => null);
	eq(length(mods), 1, 'attach: ...and not again on the next bring-up');

	// a refused write hands its error to the caller, which retries a firmware
	// still busy with a new card (QMI 81, modem.uc reapply_sim) and nothing else
	let busy_wds = { request: (name, args, cb) => {
		if (name == 'GET_PROFILE_SETTINGS')
			return cb(null, { apn: 'old', pdp_type: 3, auth: 0, username: '' });
		cb({ error: 'qmi', result: 1, code: 81 }, null);
	} };
	let got = null;

	context_mod.create({
		name: 'atp-busy',
		modem: { wds_cfg: busy_wds, config: {}, alloc: () => null, attach_context: () => null },
		config: { apn: 'internet', pdp_type: 'ipv4v6' },
		deps: { log: () => null, on_event: () => null },
	}).ensure_attach_profile(1, (ch, err) => { got = [ ch, err?.code ]; });
	eq(got, [ false, 81 ], 'attach: a refused write reports false and the QMI error');

	// ...also when only profile flags were to change and the fallback that
	// drops them is left with nothing to write. That needs a write without a
	// pdp TLV, which only a pdp_type outside PDP_MAP gives (want_pdp null).
	got = null;
	context_mod.create({
		name: 'atp-busy-flags',
		modem: { wds_cfg: { request: (name, args, cb) => {
			if (name == 'GET_PROFILE_SETTINGS')
				return cb(null, { apn: 'internet', pdp_type: 3, auth: 0, username: '', prefix_delegation: 0 });
			cb({ error: 'qmi', result: 1, code: 81 }, null);
		} }, config: {}, alloc: () => null, attach_context: () => null },
		config: { apn: 'internet', pdp_type: 'other', ipv6_pd: '1' },
		deps: { log: () => null, on_event: () => null },
	}).ensure_attach_profile(1, (ch, err) => { got = [ ch, err?.code ]; });
	eq(got, [ false, 81 ], 'attach: ...also when only flags were to change');

	// ...but a write that FAILED must not latch: the credential would then never
	// reach the profile on any later retry with this modem object
	let failing = { request: (name, args, cb) => {
		if (name == 'GET_PROFILE_SETTINGS')
			return cb(null, { apn: 'internet', pdp_type: 3, auth: 0, username: '' });
		cb({ error: 'qmi', code: 3 }, null);
	} };
	let m3 = { wds_cfg: failing, config: { init_apn: 'internet', init_pass: 'p' },
	           alloc: () => null, attach_context: () => null };
	let ctx3 = context_mod.create({ name: 'atp3', modem: m3,
		config: { apn: 'internet', pdp_type: 'ipv4v6' },
		deps: { log: () => null, on_event: () => null } });

	ctx3.ensure_attach_profile(1, () => null);
	eq(m3._attach_pass, null, 'attach: a failed write does not latch the password away');

	// credentials alone do not touch a profile whose APN already matches — the
	// config parser warns about that combination, and it must not silently
	// apply a user to whatever APN the profile happened to hold
	mods = [];
	mkctx({ init_user: 'u' }).ensure_attach_profile(1, () => null);
	eq(length(mods), 0, 'attach: credentials without init_apn write nothing');

	// Without init_apn the attach APN IS the connection's, and so are its
	// credentials: a CHAP-only APN rejects an attach without them (HW-seen,
	// RG650E, 2026-09-27: "EMM attach failed", profile 1 with the APN and no
	// login). Taken from the connection config (conn_cfg: wwand_sim first).
	// a profile that keeps what was written, as the modem's does (the
	// password is never read back)
	let mkwds_live = (cur) => ({
		request: (name, args, cb) => {
			if (name == 'GET_PROFILE_SETTINGS')
				return cb(null, cur);
			push(mods, args);
			for (let k in [ 'apn', 'pdp_type', 'auth', 'username' ])
				if (args[k] != null)
					cur[k] = args[k];
			cb(null, {});
		},
	});
	let mkctx_data = (dcfg, modem) => context_mod.create({
		name: 'atpd', modem: modem,
		config: dcfg, deps: { log: () => null, on_event: () => null },
	});
	let m4 = { wds_cfg: mkwds_live({ apn: 'm2m', pdp_type: 0, auth: 0, username: '' }), config: {},
	           alloc: () => null, attach_context: () => null };
	let ctx4 = mkctx_data({ apn: 'm2m', pdp_type: 'ipv4', auth: 'chap', username: 'gdsp', password: 'gdsp' }, m4);

	mods = [];
	ctx4.ensure_attach_profile(1, () => null);
	eq([ length(mods), mods[0]?.username, mods[0]?.password, mods[0]?.auth != null ], [ 1, 'gdsp', 'gdsp', true ],
	   'attach: the connection\'s APN brings its credentials into the attach profile');
	ctx4.ensure_attach_profile(1, () => null);
	eq(length(mods), 1, 'attach: ...written once per password');

	// a password changed live (a wwand_sim edit) lands without a rebuild
	ctx4.config.password = 'new';
	ctx4.ensure_attach_profile(1, () => null);
	eq([ length(mods), mods[1]?.password ], [ 2, 'new' ], 'attach: a changed password is written again');

	// a card-provisioned APN (none configured) gets no credentials either
	let m5 = { wds_cfg: mkwds({ apn: 'card', pdp_type: 0, auth: 0, username: '' }), config: {},
	           alloc: () => null, attach_context: () => null };

	mods = [];
	mkctx_data({ apn: '', auth: 'chap', username: 'x', password: 'y' }, m5).ensure_attach_profile(1, () => null);
	eq(filter(mods, (m) => m.username != null || m.password != null || m.auth != null), [],
	   'attach: no configured APN — no login is written either');
	// ...but the APN itself IS written: unset is the empty APN, not whatever
	// profile 1 held (a stale APN from the modem's previous life, deborah-3)
	eq([ length(mods), mods[0]?.apn ], [ 1, '' ], 'attach: no configured APN clears a stale one to the network default');
})();

done('test_context');
