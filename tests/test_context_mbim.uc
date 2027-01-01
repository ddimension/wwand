// wwand tests — MBIM modem + context integration against the MBIM mock hub.
//
// The MBIM counterpart to test_context.uc (QMI): drives modem_mbim through the
// real OPEN -> CAPS -> SUBSCRIBER -> REGISTER -> PACKET_SERVICE bring-up to
// READY and exercises the context lifecycle + the loss/liveness backstops added
// for cdc_mbim, where the netdev carrier does not follow the session:
//   s1  connect + IP decode; PACKET_STATISTICS sampling; unsolicited
//       CONNECT-deactivate -> down/disconnected; reconnect in place;
//       REGISTER deregister -> modem 'deregistered' + context 'suspend'.
//   s2  zero-rx watchdog: stalled received packets -> 'zero_rx'.

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as uloop from 'uloop';
import * as struct from 'struct';
import * as fs from 'fs';
import * as mbim_mockhub from './lib/mbim_mockhub.uc';
import * as modem_mbim from 'wwand/modem_mbim.uc';
import * as context_mbim from 'wwand/context_mbim.uc';
import * as bc from 'wwand/codec/mbim_schema/basic_connect.uc';

uloop.init();

function p32(v) { return struct.pack('<I', v); }

// a valid IP_CONFIGURATION InformationBuffer (1 IPv4 /30, gateway, 2 DNS) in the
// real count+offset layout. encode_info can't produce count+offset arrays (it
// only ever encodes request buffers in production), so hand it to the mock raw.
function build_ipcfg() {
	let fixedlen = 4 * 15;
	let v4addr_off = fixedlen;
	let v4addr = p32(30) + chr(192, 0, 2, 112);
	let gw_off = v4addr_off + length(v4addr);
	let gw = chr(192, 0, 2, 113);
	let dns_off = gw_off + length(gw);
	let dns = chr(192, 0, 2, 210) + chr(192, 0, 2, 211);

	let fixed =
		p32(0) +               // session_id
		p32(1) + p32(0) +      // v4 avail, v6 avail
		p32(1) +               // v4 count
		p32(v4addr_off) +      // v4 addr offset
		p32(0) + p32(0) +      // v6 count, v6 addr offset
		p32(gw_off) +          // v4 gw ref
		p32(0) +               // v6 gw ref
		p32(2) +               // v4 dns count
		p32(dns_off) +         // v4 dns offset
		p32(0) + p32(0) +      // v6 dns count, offset
		p32(1500) + p32(0);    // v4 mtu, v6 mtu

	return fixed + v4addr + gw + dns;
}

// the same buffer with an IPv6 /64 instead, so the interface identifier can be
// varied between queries. `iid` is the last two bytes of the address.
function build_ipcfg6(iid) {
	let fixedlen = 4 * 15;
	let v6addr_off = fixedlen;
	let v6addr = p32(64) + chr(0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0,
		0, 0, 0, 0, 0, 0, (iid >> 8) & 0xff, iid & 0xff);
	let gw6_off = v6addr_off + length(v6addr);
	let gw6 = chr(0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1);
	let dns6_off = gw6_off + length(gw6);
	let dns6 = chr(0x20, 0x01, 0x48, 0x60, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x88, 0x88);

	let fixed =
		p32(0) +               // session_id
		p32(0) + p32(1) +      // v4 avail, v6 avail
		p32(0) + p32(0) +      // v4 count, v4 addr offset
		p32(1) +               // v6 count
		p32(v6addr_off) +      // v6 addr offset
		p32(0) +               // v4 gw ref
		p32(gw6_off) +         // v6 gw ref
		p32(0) + p32(0) +      // v4 dns count, offset
		p32(1) +               // v6 dns count
		p32(dns6_off) +        // v6 dns offset
		p32(0) + p32(1500);    // v4 mtu, v6 mtu

	return fixed + v6addr + gw6 + dns6;
}

function base_handlers(extra) {
	let h = {
		DEVICE_CAPS: {
			device_type: 1, cellular_class: 1, voice_class: 1, sim_class: 2,
			data_class: 0x3f, sms_caps: 0, control_caps: 0, max_sessions: 8,
			custom_data_class: '', device_id: '359072060000000',
			firmware_info: 'EG06ELAR04A20M4G', hardware_info: 'EG06-E',
		},
		SUBSCRIBER_READY_STATUS: {
			ready_state: bc.READY_STATE_INITIALIZED,
			subscriber_id: '262011234567890', sim_iccid: '89490200001022832490',
			ready_info: 0, telephone_numbers_count: 0,
		},
		// init reads the radio state before registering; these suites are not
		// about the radio, so answer "already on" and no write follows
		RADIO_STATE: {
			hw_radio_state: bc.RADIO_STATE_ON, sw_radio_state: bc.RADIO_STATE_ON,
		},
		REGISTER_STATE: {
			nw_error: 0, register_state: bc.REGISTER_STATE_HOME, register_mode: 1,
			available_data_classes: 0x20, current_cellular_class: 1,
			provider_id: '26201', provider_name: 'Telekom.de',
			roaming_text: '', registration_flag: 0,
		},
		PACKET_SERVICE: {
			nw_error: 0, packet_service_state: bc.PACKET_SERVICE_STATE_ATTACHED,
			highest_available_data_class: 0x20,
		},
		CONNECT: (args) => (args.activation_command == bc.ACTIVATION_CMD_ACTIVATE)
			? { session_id: args.session_id, activation_state: bc.ACTIVATION_ACTIVATED,
			    voice_call_state: 0, ip_type: args.ip_type,
			    context_type: bc.CONTEXT_TYPE_INTERNET, nw_error: 0 }
			: { session_id: args.session_id, activation_state: bc.ACTIVATION_DEACTIVATED,
			    voice_call_state: 0, ip_type: 0,
			    context_type: bc.CONTEXT_TYPE_INTERNET, nw_error: 0 },
		IP_CONFIGURATION: { __raw: build_ipcfg() },
	};

	for (let k, v in (extra ?? {}))
		h[k] = v;

	return h;
}

function last_event(arr, name) {
	let r = null;
	for (let e in arr)
		if (e.event == name) r = e;
	return r;
}

function any_event(arr, name, from) {
	for (let i = from ?? 0; i < length(arr); i++)
		if (arr[i].event == name) return true;
	return false;
}

// --- scenario 1: lifecycle + loss paths -------------------------------------

let scenario_flow = {
	name: 's1_flow',
	ctx_timing: { stats_interval: 5 },   // sample fast; default zero-rx won't trip
	handlers: () => {
		let n = 0;   // increasing rx packets -> no zero-rx trip
		return base_handlers({
			PACKET_STATISTICS: () => ({
				in_octets: 1000, out_octets: 500,
				in_packets: (++n) * 100, out_packets: n * 50,
				in_errors: 0, out_errors: 0, in_discards: 0, out_discards: 0,
			}),
		});
	},
	run: (env) => {
		let ctx = env.ctx, mock = env.mock;
		let step_loss, step_reconnect, step_suspend;

		// unsolicited CONNECT deactivation -> the context must tear down
		step_loss = () => {
			mock.indicate('CONNECT', { session_id: 0, activation_state: bc.ACTIVATION_DEACTIVATED,
			                           voice_call_state: 0, ip_type: 0,
			                           context_type: bc.CONTEXT_TYPE_INTERNET, nw_error: 0 });

			uloop.timer(20, () => {
				eq(ctx.state, 'IDLE', 'CONNECT-deactivate indication -> context IDLE');
				let d = last_event(env.cevents, 'down');
				ok(d && d.data?.reason == 'disconnected', 'context emitted down/disconnected');
				step_reconnect();
			});
		};

		// the daemon would retry after a disconnect — the context reconnects
		step_reconnect = () => {
			ctx.up((err) => {
				eq(err, null, 'context reconnects after drop');
				eq(ctx.state, 'CONNECTED', 'reconnected CONNECTED');
				step_suspend();
			});
		};

		// registration loss -> modem 'deregistered' + context 'suspend'
		step_suspend = () => {
			let from = length(env.cevents);

			mock.indicate('REGISTER_STATE', { nw_error: 0, register_state: 0, register_mode: 0,
			                                  available_data_classes: 0, current_cellular_class: 0,
			                                  provider_id: '', provider_name: '', roaming_text: '',
			                                  registration_flag: 0 });

			uloop.timer(20, () => {
				ok(any_event(env.mevents, 'deregistered'), 'REGISTER_STATE deregister -> modem deregistered');
				ok(any_event(env.cevents, 'suspend', from), 'registration loss -> context suspend');
				env.finish();
			});
		};

		ok(true, 'modem reached READY (OPEN->CAPS->SUBSCRIBER->REGISTER->PACKET_SERVICE)');
		eq(env.modem.info.imsi, '262011234567890', 'subscriber id read from SUBSCRIBER_READY');

		ctx.up((err, settings) => {
			eq(err, null, 'context up succeeds');
			eq(ctx.state, 'CONNECTED', 'context CONNECTED');
			eq(settings?.ipv4?.addr, '192.0.2.112', 'ipv4 address decoded from IP_CONFIGURATION');
			eq(settings?.ipv4?.gateway, '192.0.2.113', 'ipv4 gateway decoded');
			eq(settings?.ipv4?.dns, [ '192.0.2.210', '192.0.2.211' ], 'ipv4 dns decoded');

			// the stats watchdog samples PACKET_STATISTICS while connected
			uloop.timer(15, () => {
				ok(length(mock.calls_for('PACKET_STATISTICS')) > 0, 'PACKET_STATISTICS sampled while connected');
				ok(ctx.status()?.stats?.rx_packets != null, 'stats surfaced on status');
				step_loss();
			});
		});
	},
};

// --- scenario 2: zero-rx watchdog -------------------------------------------

let s2_tx = 50;
let scenario_zero_rx = {
	name: 's2_zero_rx',
	ctx_timing: { stats_interval: 5, zero_rx_ms: 8 },
	handlers: () => base_handlers({
		// constant rx packets while tx climbs -> sent, unanswered: a stall the
		// watchdog must catch (a frozen tx too would be an idle link, #112)
		PACKET_STATISTICS: () => ({
			in_octets: 1000, out_octets: 500, in_packets: 100, out_packets: s2_tx++,
			in_errors: 0, out_errors: 0, in_discards: 0, out_discards: 0,
		}),
	}),
	run: (env) => {
		env.ctx.up((err) => {
			eq(err, null, 'zero-rx: context connected');

			uloop.timer(80, () => {
				ok(any_event(env.cevents, 'zero_rx'), 'stalled rx packets -> zero_rx tripped');
				env.finish();
			});
		});
	},
};

// --- scenario 2b: a modem that counts nothing --------------------------------
//
// A Huawei ME906s answers PACKET_STATISTICS with every counter at zero while
// its netdev carries traffic (2026-11-18). Read alone, that froze the watchdog
// at 0 and would have reset a working modem. The kernel's counters stand in:
// rising, they keep the watchdog quiet and are what `stats` publishes; frozen
// too, the trip still comes, and names its source.
const NET_ROOT = sprintf('%s/wwand-test-net-%d', getenv('TMPDIR') ?? '/tmp', time());

function net_write(dev, rx_packets, tx_packets) {
	let d = sprintf('%s/%s/statistics', NET_ROOT, dev);

	tx_packets ??= 7;
	system(sprintf("mkdir -p '%s'", d));

	for (let f, v in { rx_packets: rx_packets, tx_packets: tx_packets, rx_bytes: rx_packets * 100,
	                   tx_bytes: tx_packets * 100, rx_errors: 0, tx_errors: 0, rx_dropped: 0, tx_dropped: 0 })
		fs.writefile(sprintf('%s/%s', d, f), sprintf('%d\n', v));
}

const ZERO_STATS = {
	in_octets: 0, out_octets: 0, in_packets: 0, out_packets: 0,
	in_errors: 0, out_errors: 0, in_discards: 0, out_discards: 0,
};

let scenario_zero_counters = {
	name: 's2b_zero_counters',
	ctx_timing: { stats_interval: 5, zero_rx_ms: 30 },
	net_root: NET_ROOT,
	handlers: () => base_handlers({ PACKET_STATISTICS: ZERO_STATS }),
	run: (env) => {
		env.modem.netdev = 'wwtest0';
		net_write('wwtest0', 1);

		let rx = 1;
		let tick;
		tick = uloop.interval(4, () => net_write('wwtest0', ++rx));

		env.ctx.up((err) => {
			eq(err, null, 'zero counters: context connected');

			// At least 90 ms of rising rx, then until the context has sampled
			// the netdev (bounded): a fixed 90 ms window failed on a loaded
			// runner before the first stats poll had landed.
			let waited1 = 0;
			let poll1;
			poll1 = uloop.interval(10, () => {
				waited1 += 10;
				if (waited1 < 90 || (!(env.ctx.stats?.rx_packets > 1) && waited1 < 3000))
					return;
				poll1.cancel();
				tick.cancel();
				ok(!any_event(env.cevents, 'zero_rx'), 'zero counters: rising netdev rx keeps the watchdog quiet');
				eq(env.ctx.stats?.source, 'netdev', 'zero counters: stats come from the netdev');
				ok(env.ctx.stats?.rx_packets > 1, 'zero counters: ...with its numbers, not the modem zeros');

				// the counter-check: the netdev's rx stops while it still sends
				// -> a real stall trips
				let tx = 7;
				tick = uloop.interval(4, () => net_write('wwtest0', rx, ++tx));
				// Wait for the event, bounded, rather than for a fixed window:
				// the watchdog needs zero_rx_ms of stalled samples, and a busy
				// CI runner stretches 30 ms of timers well past 120 ms.
				let waited = 0;
				let poll;
				poll = uloop.interval(10, () => {
					waited += 10;
					if (!any_event(env.cevents, 'zero_rx') && waited < 3000)
						return;
					poll.cancel();
					tick.cancel();
					ok(any_event(env.cevents, 'zero_rx'), 'zero counters: a netdev whose rx froze while it sends still trips zero-rx');
					system(sprintf("rm -rf '%s'", NET_ROOT));
					env.finish();
				});
			});
		});
	},
};

// --- scenario 3: re-randomized IPv6 interface id must not renumber ----------
//
// Some firmware hands back a different low 64 bits on every IP_CONFIGURATION
// query while prefix/gateway/DNS stay put (RG502Q). The refresh compared the
// whole settings object with a flat %J, so every one of those read as a change
// and renewed the interface — every 60 s in production, long enough to break
// anything holding a v6 connection. The QMI monitor has guarded this since its
// keep_stable_v6 (now context_common), and the MBIM comment claimed parity
// with it while having none. Found by a full review, 2026-09-19.

let scenario_v6_iid = {
	name: 's3_v6_iid_stable',
	ctx_timing: { stats_interval: 5 },
	ctx_config: { apn: 'internet', pdp_type: 'ipv6' },
	handlers: () => base_handlers({
		// a new interface identifier on every query after the first
		IP_CONFIGURATION: (args, meta) =>
			({ __raw: build_ipcfg6(meta.count <= 1 ? 0x0002 : 0x1000 + meta.count) }),
		PACKET_STATISTICS: (args, meta) => ({
			in_octets: 1000 * meta.count, out_octets: 500 * meta.count,
			in_packets: 100 * meta.count, out_packets: 50 * meta.count,
			in_errors: 0, out_errors: 0, in_discards: 0, out_discards: 0,
		}),
	}),
	run: (env) => {
		env.ctx.up((err, settings) => {
			eq(err, null, 'v6-iid: context connected');
			eq(settings?.ipv6?.addr, '2001:db8:0:0:0:0:0:2', 'v6-iid: initial address');

			let from = length(env.cevents);

			// let several stats ticks run — each re-queries IP_CONFIGURATION
			uloop.timer(60, () => {
				ok(env.mock.counts.IP_CONFIGURATION > 1,
					'v6-iid: the settings really were re-queried');
				eq(length(filter(env.cevents, (e, i) => e.event == 'settings' && i >= from)), 0,
					'v6-iid: a same-prefix identifier change emits no settings renew');
				eq(env.ctx.status()?.settings?.ipv6?.addr, '2001:db8:0:0:0:0:0:2',
					'v6-iid: the address netifd configured is kept');
				env.finish();
			});
		});
	},
};

// --- scenario 4: a refused activation names its reason -----------------------
//
// _fail builds the LuCI-visible `last_error`, and every caller passes it
// { stage, err: <the real error> } — while it read error/status off the OUTER
// object, which has neither. So text and code were null for every MBIM status
// and every timeout, which is exactly the case the field exists to explain.
// Found by a full review, 2026-09-19.

let scenario_fail_reason = {
	name: 's4_fail_reason',
	ctx_timing: { stats_interval: 5 },
	handlers: () => base_handlers({
		// MBIM_STATUS_FAILURE on the activation
		CONNECT: (args) => (args.activation_command == bc.ACTIVATION_CMD_ACTIVATE)
			? { __error: 1 }
			: { session_id: args.session_id, activation_state: bc.ACTIVATION_DEACTIVATED,
			    voice_call_state: 0, ip_type: 0,
			    context_type: bc.CONTEXT_TYPE_INTERNET, nw_error: 0 },
	}),
	run: (env) => {
		env.ctx.up((err) => {
			ok(err != null, 'fail-reason: the refused activation is reported');

			let le = env.ctx.status()?.last_error;

			eq(le?.stage, 'connect', 'fail-reason: the stage is named');
			eq(le?.text, 'mbim', 'fail-reason: ...and so is the error, not null');
			eq(le?.code, 1, 'fail-reason: ...and the MBIM status that came with it');
			env.finish();
		});
	},
};

// --- runner -----------------------------------------------------------------

// --- scenario 5: a refused settings refresh is not a protocol error ---------
//
// An RM520N (MBIMEx 3.0) answered IP_CONFIGURATION at connect and Failure to
// every periodic refresh after it, traffic flowing throughout. Each refusal
// was counted toward the recovery ladder's protocol-error ceiling and reset by
// the next success: a sawtooth in proto_errors (ddimension/wwand#51). The
// counter is sampled when the NEXT statistics query arrives, i.e. after the
// previous refusal was handled and before any success could reset it.
let s5_modem = null, s5_seen = [];
let scenario_refresh_refused = {
	name: 's5_refresh_refused',
	ctx_timing: { stats_interval: 5 },
	handlers: () => base_handlers({
		IP_CONFIGURATION: (args, meta) =>
			(meta.count <= 1) ? { __raw: build_ipcfg() } : { __error: 2 },
		PACKET_STATISTICS: (args, meta) => {
			if (s5_modem)
				push(s5_seen, s5_modem.counters?.proto_errors ?? 0);

			return {
				in_octets: 1000 * meta.count, out_octets: 500 * meta.count,
				in_packets: 100 * meta.count, out_packets: 50 * meta.count,
				in_errors: 0, out_errors: 0, in_discards: 0, out_discards: 0,
			};
		},
	}),
	run: (env) => {
		s5_modem = env.modem;
		env.ctx.up((err, settings) => {
			eq(err, null, 'refresh-refused: context connected');

			uloop.timer(80, () => {
				ok(env.mock.counts.IP_CONFIGURATION > 2, 'refresh-refused: the refresh really was refused repeatedly');
				// the first sample predates the first refresh (bring-up's own refusals)
				eq(max(...slice(s5_seen, 1)), 0, 'refresh-refused: no refusal reached the protocol-error counter');
				eq([ env.ctx.state, env.ctx.status()?.settings?.ipv4?.addr ], [ 'CONNECTED', settings?.ipv4?.addr ],
					'refresh-refused: the session and its settings stand');
				env.finish();
			});
		});
	},
};

// --- scenario 6: a session the previous daemon left up is adopted -----------
//
// A wwand restart keeps the modem's sessions; the FM350-GL then answers the
// new daemon's ACTIVATE with OperationNotAllowed (28) instead of the live
// state, and that was retried until the ladder cycled the radio (J3455,
// 2026-12-13). The query that follows must adopt an active session — one
// ACTIVATE, no DEACTIVATE — and leave a refused one a failure with its 28.
let s6_connect = (active) => (args, meta) => {
	if (meta.kind == 'query')
		return { session_id: args.session_id,
		         activation_state: active ? bc.ACTIVATION_ACTIVATED : bc.ACTIVATION_DEACTIVATED,
		         voice_call_state: 0, ip_type: 1,
		         context_type: bc.CONTEXT_TYPE_INTERNET, nw_error: 0 };

	return (args.activation_command == bc.ACTIVATION_CMD_ACTIVATE)
		? { __error: 28 }
		: { session_id: args.session_id, activation_state: bc.ACTIVATION_DEACTIVATED,
		    voice_call_state: 0, ip_type: 0,
		    context_type: bc.CONTEXT_TYPE_INTERNET, nw_error: 0 };
};

let s6_calls = (mock, kind) => length(filter(mock.calls, (c) => c.name == 'CONNECT' && c.kind == kind));

let scenario_adopt_live = {
	name: 's6_adopt_live',
	handlers: () => base_handlers({ CONNECT: s6_connect(true) }),
	run: (env) => {
		env.ctx.up((err, settings) => {
			eq(err, null, 'adopt: a session already active on the modem is taken over');
			eq(env.ctx.state, 'CONNECTED', 'adopt: ...and the context is CONNECTED');
			eq(settings?.ipv4?.addr, '192.0.2.112', 'adopt: ...with the modem\'s IP configuration');
			eq([ s6_calls(env.mock, 'set'), s6_calls(env.mock, 'query') ], [ 1, 1 ],
				'adopt: one ACTIVATE, one query, no DEACTIVATE');
			env.finish();
		});
	},
};

let scenario_adopt_refused = {
	name: 's6_adopt_refused',
	handlers: () => base_handlers({ CONNECT: s6_connect(false) }),
	run: (env) => {
		env.ctx.up((err) => {
			ok(err != null, 'adopt: a 28 on a session that is not active stays a failure');
			eq(env.ctx.status()?.last_error?.code, 28, 'adopt: ...reported with its status');
			eq(s6_calls(env.mock, 'query'), 1, 'adopt: ...after one query');
			env.finish();
		});
	},
};

let scenarios = [ scenario_flow, scenario_zero_rx, scenario_zero_counters, scenario_v6_iid, scenario_fail_reason, scenario_refresh_refused, scenario_adopt_live, scenario_adopt_refused ];
let current = 0;

function run_next() {
	if (current >= length(scenarios)) {
		uloop.end();
		return;
	}

	let s = scenarios[current++];
	let mock = mbim_mockhub.create({ schema: bc, handlers: s.handlers() });
	let cevents = [], mevents = [];
	let ctx = null, modem = null, guard = null, finished = false;

	let finish = () => {
		if (finished)
			return;

		finished = true;
		if (guard) guard.cancel();
		modem.stop();
		uloop.timer(1, run_next);
	};

	modem = modem_mbim.create({
		id: s.name, device: '/dev/mock0',
		config: { apn: 'internet.t-d1.de', mux_id: 0 },
		timing: { settle: 1, reg_timeout: 500, backoff_min: 1, backoff_max: 5, at_drain: 1 },
		at: { fx: { read: () => null, glob: () => [] } },   // no AT tty in tests
		deps: {
			transport_open: mock.transport_open,
			log: () => null,
			on_event: (m, event, data) => {
				push(mevents, { event: event, data: data });

				if (event == 'registered' && !ctx) {
					ctx = context_mbim.create({
						name: 'wan', modem: m,
						config: s.ctx_config ?? { apn: 'internet.t-d1.de', mux_id: 0 },
						timing: s.ctx_timing,
						net_root: s.net_root,
						deps: {
							log: () => null,
							on_event: (c, ev, d) => push(cevents, { event: ev, data: d }),
						},
					});

					s.run({ ctx: ctx, mock: mock, modem: m,
					        cevents: cevents, mevents: mevents, finish: finish });
				}
			},
		},
	});

	guard = uloop.timer(3000, () => { ok(false, s.name + ': timed out'); finish(); });
	modem.start();
}

run_next();
uloop.run();

// A scenario chain that DIES reports success: mockhub die()s on a message no
// handler covers, that exception leaves the uloop callback, uloop.run() returns
// early — and the summary still reads "0 failures" because no check ever
// failed. test_modem ran 83 of its 213 checks that way for a while, with
// nothing in the output to say so. The count is the only thing that knows.
ok(current == length(scenarios),
	sprintf('every scenario ran (%d of %d) — a chain that ends early is not a pass',
		current, length(scenarios)));

// --- which session goes on the wire ------------------------------------------
// The number the config allocated is not always the number the modem is told.
// On MBIM a lone `auto` channel resolves to session 0 — the untagged parent —
// and dialling the allocated 1 there brings the session up, gets netifd an
// address, and moves nothing: the modem tags session 1 and no device is
// listening for that tag. HW-seen on the GL-X3000/RM520N (2026-09-20).
(() => {
	let ws = (cfg, dp) => context_mbim.create({
		name: 'wan', modem: { datapath: dp, attach_context: () => null },
		config: cfg,
		deps: { log: () => null, on_event: () => null },
	}).wire_session();

	let auto1 = { apn: 'a', mux_id: 1, muxed: true, mux_auto: true };

	eq(ws(auto1, { backend: 'untagged' }), 0,
		'wire session: an auto channel on an untagged parent dials session 0');
	eq(ws(auto1, { backend: 'vlan' }), 1,
		'wire session: ...and dials its own channel when the parent is tagged');

	// a PINNED channel is the operator asking for that session, and keeps it
	eq(ws({ apn: 'a', mux_id: 1, muxed: true, mux_auto: false }, { backend: 'untagged' }), 1,
		'wire session: a pinned channel is never demoted');

	// the datapath's own remap still wins over both
	eq(ws(auto1, { backend: 'vlan', map_ids: { '1': 7 } }), 7,
		'wire session: a datapath remap is applied on top');

	// no datapath yet (bring-up race): keep the configured intent rather than
	// demoting on the absence of evidence — the same rule effective_mux_id has
	eq(ws(auto1, null), 1, 'wire session: no datapath yet -> the configured channel');
})();

done('test_context_mbim');
