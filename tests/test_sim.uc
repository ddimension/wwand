// wwand tests — SIM PIN unlock state machine (sim.uc) against mock UIM/DMS
// clients. This is the most safety-critical logic in the tree (a wrong branch
// burns the last PIN retry and PUK-locks the card), so every pin_block_reason
// branch and both transports are driven explicitly.

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as uloop from 'uloop';
import * as sim from 'wwand/sim.uc';
import * as sim_plmn from 'wwand/sim_plmn.uc';
import * as uimmod from 'wwand/codec/schema/uim.uc';

uloop.init();

// --- mock plumbing -----------------------------------------------------------

// mock QMI client: handlers[name] is either a function (args, cb) or a canned
// { __err, data } / plain-data reply. Every request name is appended to `calls`.
function mkclient(handlers, calls)
{
	let self;   // forward-declare: the literal's methods capture `self`

	self = {
		_ind: {},
		request: function(name, args, cb, opts) {
			push(calls, name);

			let h = handlers[name];

			if (type(h) == 'function')
				return h(args, cb);

			if (h?.__err)
				return cb(h.__err, h.data);

			cb(null, h ?? {});
		},
		on: function(ev, cb) { self._ind[ev] = cb; },
	};

	return self;
}

function card(app_state, pin1_retries, upin_replaces, perso_state)
{
	return { cards: [ {
		card_state: uimmod.CARD_STATE_PRESENT,
		upin_retries: 9,
		applications: [ {
			type: uimmod.APP_TYPE_USIM,
			state: app_state,
			upin_replaces_pin1: upin_replaces ? 1 : 0,
			personalization_state: perso_state ?? 0,
			pin1_state: 2, pin1_retries: pin1_retries ?? 3,
		} ],
	} ] };
}

const T = { sim_settle: 1, card_poll: 1 };

let scenarios = [];
let idx = 0;
let all_done = false;

function scenario(name, fn) { push(scenarios, { name: name, fn: fn }); }

function run_next()
{
	if (idx >= length(scenarios)) {
		all_done = true;
		uloop.end();
		return;
	}

	let s = scenarios[idx++];
	s.fn(() => uloop.timer(1, run_next));
}

// --- unlock via UIM ----------------------------------------------------------

scenario('uim: ready card', (next) => {
	let calls = [];
	let m = { timing: T, config: {}, uim: mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_READY, 3) },
	}, calls) };

	sim.unlock(m, (err, st) => {
		eq(err, null, 'uim-ready: no error');
		eq(st.status, 'ready', 'uim-ready: status');
		eq(st.pin1_retries, 3, 'uim-ready: retries reported');
		next();
	});
});

scenario('uim: pin verify ok (indication)', (next) => {
	let calls = [];
	let uim;
	uim = mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_PIN1_OR_UPIN_PIN_REQUIRED, 3) },
		REGISTER_EVENTS: {},
		VERIFY_PIN: (args, cb) => {
			eq(args.info.pin, '1234', 'uim-verify: configured PIN sent');
			cb(null, {});
			// readiness indication arrives right after the verify reply
			uim._ind.CARD_STATUS_IND({ card_status: card(uimmod.APP_STATE_READY, 3) });
		},
	}, calls);

	let m = { timing: T, config: { pincode: '1234' }, uim: uim };

	sim.unlock(m, (err, st) => {
		eq(err, null, 'uim-verify: no error');
		eq(st.status, 'ready', 'uim-verify: ready after indication');
		next();
	});
});

// A CARD POLL MUST NOT OUTLIVE ITS SESSION. The retry re-enters unlock_uim,
// which re-reads modem.uim at entry — and teardown nulls it (modem.uc:1707). An
// unplug or a config reload inside the up-to-10 s poll window therefore
// dereferenced null, and a throw inside a uloop callback ends the program: the
// next timer never runs and uloop.run() does not return (measured 2026-09-19).
// Found by a full review, 2026-09-19.
scenario('uim: a poll retry does not outlive the modem', (next) => {
	let calls = [];
	let m = { timing: T, config: {}, _gen: 1, uim: mkclient({
		// no application: the "card still initializing" retry path
		GET_CARD_STATUS: { card_status: { cards: [] } },
	}, calls) };

	let answered = false;

	// mkclient answers synchronously, so the first retry is already armed when
	// unlock() returns — tear down right here, with no timer to race.
	sim.unlock(m, (err) => { answered = true; });

	m._gen = 2;
	m.uim = null;

	// well past two poll intervals: nothing must fire into the dead session
	uloop.timer((T.card_poll ?? 1) * 4 + 30, () => {
		let n = length(filter(calls, (c) => c == 'GET_CARD_STATUS'));

		eq(n, 1, 'poll-teardown: the retry does not run after the session ended');
		eq(answered, false, 'poll-teardown: ...and nothing answers into the void');
		next();
	});
});

// THE CARD-READY WATCH IS INSTALLED ONCE PER CLIENT. client.on is append-only
// with no removal, so registering it per PIN verify left a closure behind for
// every re-unlock over the life of one client — an eSIM or slot switch
// re-verifies, and every old handler then ran on every indication. Found by a
// full review, 2026-09-19.
scenario('uim: the readiness watch is not re-registered per verify', (next) => {
	let calls = [];
	let hooks = 0;
	let uim;

	uim = mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_PIN1_OR_UPIN_PIN_REQUIRED, 3) },
		REGISTER_EVENTS: {},
		VERIFY_PIN: (args, cb) => {
			cb(null, {});
			uim._ind.CARD_STATUS_IND({ card_status: card(uimmod.APP_STATE_READY, 3) });
		},
	}, calls);

	// count registrations of the readiness watch on this client
	let real_on = uim.on;
	uim.on = (ev, fn) => { if (ev == 'CARD_STATUS_IND') hooks++; return real_on(ev, fn); };

	let m = { timing: T, config: { pincode: '1234' }, uim: uim };

	sim.unlock(m, (e1) => {
		eq(e1, null, 'watch-once: first unlock ok');

		sim.unlock(m, (e2) => {
			eq(e2, null, 'watch-once: second unlock ok');

			sim.unlock(m, (e3) => {
				eq(e3, null, 'watch-once: third unlock ok');
				eq(hooks, 1,
					'watch-once: three verifies on one client register ONE handler');
				next();
			});
		});
	});
});

// A SETTLE WAIT MUST NOT REPORT INTO A SESSION THAT ENDED. `uim` is captured
// before the wait, so the re-check would go to a DESTROYED client — which
// answers `cancelled`, and that was reported as unlock_not_confirmed, i.e. a
// failure the init ladder acts on. Raised by review, 2026-09-19.
scenario('uim: a settle wait reports cancellation, not a failed unlock', (next) => {
	let calls = [];
	let uim;

	uim = mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_PIN1_OR_UPIN_PIN_REQUIRED, 3) },
		REGISTER_EVENTS: {},
		VERIFY_PIN: {},          // accepted, but no readiness indication follows
	}, calls);

	let m = { timing: T, config: { pincode: '1234' }, _gen: 1, uim: uim };

	sim.unlock(m, (err) => {
		eq(err?.error, 'cancelled',
			'settle-teardown: the caller is told the session ended...');
		ok(err?.error != 'unlock_not_confirmed',
			'settle-teardown: ...not that the card refused the PIN');
		next();
	});

	// torn down while the settle wait is pending
	m._gen = 2;
	m.uim = null;
});

// A CANCELLED REQUEST IS NOT AN ANSWER ABOUT THE CARD. Teardown completes
// everything in flight with `cancelled`, and each of these callbacks used to
// translate that into a statement it had no basis for. The two dangerous ones:
// a "refused PIN" enters the TERMINAL sim-blocked path, where make_fail's
// cancellation exemption never applies, and DMS "no pin needed" advances the
// init chain for a modem that is gone. Raised by review, 2026-09-19.
scenario('uim: a cancelled VERIFY_PIN is not a refused PIN', (next) => {
	let calls = [];
	let m = { timing: T, config: { pincode: '1234' }, _gen: 1, uim: mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_PIN1_OR_UPIN_PIN_REQUIRED, 3) },
		REGISTER_EVENTS: {},
		VERIFY_PIN: { __err: { error: 'cancelled' } },
	}, calls) };

	sim.unlock(m, (err) => {
		eq(err?.error, 'cancelled', 'verify-cancelled: reported as a cancellation');
		eq(err?.blocked, null, 'verify-cancelled: ...and NOT as a blocked SIM');
		next();
	});
});

scenario('dms: a cancelled pin status is not "no pin needed"', (next) => {
	let calls = [];
	let m = { timing: T, config: {}, _gen: 1, dms: mkclient({
		GET_PIN_STATUS: { __err: { error: 'cancelled' } },
	}, calls) };

	sim.unlock(m, (err, st) => {
		eq(err?.error, 'cancelled', 'dms-cancelled: reported as a cancellation');
		eq(st, null, 'dms-cancelled: ...and the init chain is not told the card is fine');
		next();
	});
});

scenario('uim: a cancelled card read is not a card_status failure', (next) => {
	let calls = [];
	let m = { timing: T, config: {}, _gen: 1, uim: mkclient({
		GET_CARD_STATUS: { __err: { error: 'cancelled' } },
	}, calls) };

	sim.unlock(m, (err) => {
		eq(err?.error, 'cancelled', 'read-cancelled: reported as a cancellation');
		next();
	});
});

scenario('uim: low retries block auto-entry', (next) => {
	let calls = [];
	let m = { timing: T, config: { pincode: '1234' }, uim: mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_PIN1_OR_UPIN_PIN_REQUIRED, 1) },
	}, calls) };

	sim.unlock(m, (err) => {
		eq(err.blocked, true, 'uim-low: blocked');
		eq(err.reason, 'pin_retries_low', 'uim-low: precautionary reason');
		eq(err.retries, 1, 'uim-low: retries surfaced');
		ok(index(calls, 'VERIFY_PIN') < 0, 'uim-low: VERIFY_PIN never sent');
		next();
	});
});

scenario('uim: zero retries -> puk needed', (next) => {
	let calls = [];
	let m = { timing: T, config: { pincode: '1234' }, uim: mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_PIN1_OR_UPIN_PIN_REQUIRED, 0) },
	}, calls) };

	sim.unlock(m, (err) => {
		eq(err.reason, 'retries_exhausted', 'uim-zero: PUK-needed reason');
		ok(index(calls, 'VERIFY_PIN') < 0, 'uim-zero: VERIFY_PIN never sent');
		next();
	});
});

scenario('uim: manual force releases the low-retry block', (next) => {
	let calls = [];
	let uim;
	uim = mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_PIN1_OR_UPIN_PIN_REQUIRED, 1) },
		REGISTER_EVENTS: {},
		VERIFY_PIN: (args, cb) => {
			cb(null, {});
			uim._ind.CARD_STATUS_IND({ card_status: card(uimmod.APP_STATE_READY, 1) });
		},
	}, calls);

	let m = { timing: T, config: { pincode: '1234' }, pin_force: true, uim: uim };

	sim.unlock(m, (err, st) => {
		eq(err, null, 'uim-force: no error');
		ok(index(calls, 'VERIFY_PIN') >= 0, 'uim-force: VERIFY_PIN sent past the block');
		next();
	});
});

scenario('uim: pin required but none configured', (next) => {
	let m = { timing: T, config: {}, uim: mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_PIN1_OR_UPIN_PIN_REQUIRED, 3) },
	}, []) };

	sim.unlock(m, (err) => {
		eq(err.reason, 'pin_required_no_pin', 'uim-nopin: blocked with reason');
		next();
	});
});

scenario('uim: verify failure surfaces remaining retries', (next) => {
	let m = { timing: T, config: { pincode: '9999' }, uim: mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_PIN1_OR_UPIN_PIN_REQUIRED, 3) },
		REGISTER_EVENTS: {},
		VERIFY_PIN: { __err: { error: 'qmi', code: 12 }, data: { retries: { verify: 2 } } },
	}, []) };

	sim.unlock(m, (err) => {
		eq(err.reason, 'verify_failed', 'uim-badpin: verify_failed');
		eq(err.retries, 2, 'uim-badpin: remaining retries from the reply');
		next();
	});
});

scenario('uim: per-SIM override pincode wins', (next) => {
	let sent = null;
	let uim;
	uim = mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_PIN1_OR_UPIN_PIN_REQUIRED, 3) },
		REGISTER_EVENTS: {},
		VERIFY_PIN: (args, cb) => {
			sent = args.info.pin;
			cb(null, {});
			uim._ind.CARD_STATUS_IND({ card_status: card(uimmod.APP_STATE_READY, 3) });
		},
	}, []);

	let m = { timing: T, config: { pincode: '0000' },
	          active_sim: { pincode: '4321' }, uim: uim };

	sim.unlock(m, (err) => {
		eq(sent, '4321', 'uim-override: wwand_sim pincode used over the modem default');
		next();
	});
});

scenario('uim: no sim after poll exhaustion', (next) => {
	let m = { timing: T, config: {}, uim: mkclient({
		GET_CARD_STATUS: { card_status: { cards: [] } },
	}, []) };

	sim.unlock(m, (err) => {
		eq(err.blocked, true, 'uim-nosim: blocked');
		eq(err.reason, 'no_sim', 'uim-nosim: reason');
		// the verdict is remembered so EF reads stop asking an empty slot
		eq(m._no_card, true, 'uim-nosim: empty slot recorded on the modem');

		// ...and read_ef honours it without touching the UIM at all
		let asked = 0;
		let m2 = { _no_card: true, log_fn: () => null,
			uim: { request: (...a) => { asked++; } } };
		let got = 'unset';

		sim_plmn.read_ef(m2, { file_id: 0x6F60, path: '' }, (v) => got = v);
		eq(asked, 0, 'uim-nosim: read_ef sends nothing on an empty slot');
		eq(got, null, 'uim-nosim: read_ef answers null');

		next();
	});
});

scenario('uim: a present card clears the empty-slot flag', (next) => {
	let m = { timing: T, config: { pincode: '' }, _no_card: true, uim: mkclient({
		GET_CARD_STATUS: { card_status: { cards: [
			{ card_state: uimmod.CARD_STATE_PRESENT, applications: [
				{ type: uimmod.APP_TYPE_USIM, state: uimmod.APP_STATE_READY,
				  pin1_state: 4, pin1_retries: 0 } ] } ] } },
	}, []) };

	sim.unlock(m, () => {
		eq(m._no_card, false, 'uim-card: flag cleared once a card is seen again');
		next();
	});
});

// CHECK_PERSONALIZATION_STATE without an active perso lock (Huawei E392 quirk:
// QMI reports state 4 persistently while AT says READY) -> treat as ready.
scenario('uim: check-perso, no active lock -> ready', (next) => {
	let m = { timing: T, config: {}, uim: mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_CHECK_PERSONALIZATION_STATE,
			3, false, uimmod.PERSO_STATE_READY) },
	}, []) };

	sim.unlock(m, (err, st) => {
		eq(err, null, 'uim-perso-ok: no error');
		eq(st.status, 'ready', 'uim-perso-ok: ready after poll exhaustion');
		next();
	});
});

// CHECK_PERSONALIZATION_STATE with an active perso lock -> honest block.
scenario('uim: check-perso, code required -> blocked', (next) => {
	let m = { timing: T, config: {}, uim: mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_CHECK_PERSONALIZATION_STATE,
			3, false, uimmod.PERSO_STATE_CODE_REQUIRED) },
	}, []) };

	sim.unlock(m, (err) => {
		eq(err.blocked, true, 'uim-perso-lock: blocked');
		eq(err.reason, 'personalization', 'uim-perso-lock: reason');
		eq(err.perso_state, uimmod.PERSO_STATE_CODE_REQUIRED, 'uim-perso-lock: perso_state reported');
		next();
	});
});

// --- unlock via legacy DMS ---------------------------------------------------

scenario('dms: verified pin -> ready', (next) => {
	let m = { timing: T, config: {}, dms: mkclient({
		GET_PIN_STATUS: { pin1: { status: 2, verify_retries: 3 } },
	}, []) };

	sim.unlock(m, (err, st) => {
		eq(st.status, 'ready', 'dms-ready: status');
		next();
	});
});

scenario('dms: verify no-effect means no pin needed', (next) => {
	let m = { timing: T, config: { pincode: '1234' }, dms: mkclient({
		GET_PIN_STATUS: { pin1: { status: 1, verify_retries: 3 } },
		VERIFY_PIN: { __err: { error: 'qmi', code: 26 } },
	}, []) };

	sim.unlock(m, (err, st) => {
		eq(st.status, 'no_pin_needed', 'dms-noeffect: mapped to no_pin_needed');
		next();
	});
});

scenario('dms: low retries block (dms threshold)', (next) => {
	let calls = [];
	let m = { timing: T, config: { pincode: '1234' }, dms: mkclient({
		GET_PIN_STATUS: { pin1: { status: 1, verify_retries: 1 } },
	}, calls) };

	sim.unlock(m, (err) => {
		eq(err.reason, 'pin_retries_low', 'dms-low: blocked');
		ok(index(calls, 'VERIFY_PIN') < 0, 'dms-low: VERIFY_PIN never sent');
		next();
	});
});

scenario('dms: successful verify settles to ready', (next) => {
	let m = { timing: T, config: { pincode: '1234' }, dms: mkclient({
		GET_PIN_STATUS: { pin1: { status: 1, verify_retries: 3 } },
		VERIFY_PIN: {},
	}, []) };

	sim.unlock(m, (err, st) => {
		eq(st.status, 'ready', 'dms-verify: ready after settle');
		next();
	});
});

// --- set_pin_lock ------------------------------------------------------------

scenario('pinlock: idempotent short-circuit', (next) => {
	let calls = [];
	let m = { timing: T, config: {}, uim: mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_READY, 3) },   // pin1_state 2 = enabled
	}, calls) };

	sim.set_pin_lock(m, true, '1234', (err, res) => {
		eq(err, null, 'pinlock-idem: no error');
		eq(res.already, true, 'pinlock-idem: already in requested state');
		ok(index(calls, 'SET_PIN_PROTECTION') < 0, 'pinlock-idem: no NV write');
		next();
	});
});

scenario('pinlock: transport rejection falls through, pin error stops', (next) => {
	let calls = [];
	let m = { timing: T, config: {},
		uim: mkclient({
			GET_CARD_STATUS: { __err: { error: 'qmi', code: 94 } },
			SET_PIN_PROTECTION: { __err: { error: 'qmi', code: 94 } },   // NotSupported -> next
		}, calls),
		dms: mkclient({
			SET_PIN_PROTECTION: { __err: { error: 'qmi', code: 12 },     // IncorrectPin -> STOP
			                      data: { retries: { verify: 2 } } },
		}, calls),
		at: { send: (cmd, cb) => { push(calls, 'AT'); cb(null, {}); } },
	};

	sim.set_pin_lock(m, true, '1234', (err) => {
		ok(err != null, 'pinlock-chain: pin error surfaces');
		eq(err.retries, 2, 'pinlock-chain: retries surfaced');
		ok(index(calls, 'AT') < 0, 'pinlock-chain: AT never tried after a real PIN error');
		next();
	});
});

scenario('pinlock: blocked pin refuses up front', (next) => {
	let calls = [];
	let m = { timing: T, config: {}, uim: mkclient({
		GET_CARD_STATUS: { card_status: { cards: [ { card_state: uimmod.CARD_STATE_PRESENT,
			applications: [ { type: uimmod.APP_TYPE_USIM, state: uimmod.APP_STATE_READY,
			                  pin1_state: 4, pin1_retries: 0 } ] } ] } },
	}, calls) };

	sim.set_pin_lock(m, false, '1234', (err) => {
		eq(err.error, 'pin_blocked', 'pinlock-blocked: refused');
		ok(index(calls, 'SET_PIN_PROTECTION') < 0, 'pinlock-blocked: nothing written');
		next();
	});
});

// A TIMEOUT IS NOT A TRANSPORT REJECTION. It is the one error that proves
// nothing: the request may well have reached the card and only the answer
// failed to come back. The guard used to read `(err.error != 'qmi') || …`,
// which turned every non-QMI error into "the PIN was never touched" — so one
// LuCI click on a slow stack replayed the same PIN over UIM, DMS and AT+CLCK
// and could burn all three verify attempts, PUK-locking the card the user was
// trying to unlock. unblock_puk (sim.uc:548) has had the right rule all along.
// Found by a full review, 2026-09-19.
scenario('pinlock: a timeout is terminal, not a fall-through', (next) => {
	let calls = [];
	let m = { timing: T, config: {},
		uim: mkclient({
			// card() hardcodes pin1_state 2 = ENABLED, so disabling is the
			// real operation here; asking to enable would short-circuit.
			GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_READY, 3) },
			SET_PIN_PROTECTION: { __err: { error: 'timeout' } },
		}, calls),
		dms: mkclient({
			SET_PIN_PROTECTION: {},   // would succeed — must never be reached
		}, calls),
		at: { send: (cmd, cb) => { push(calls, 'AT'); cb(null, {}); } },
	};

	sim.set_pin_lock(m, false, '1234', (err) => {
		ok(err != null, 'pinlock-timeout: the timeout surfaces as the result');
		eq(err?.error, 'timeout', 'pinlock-timeout: ...unchanged, not remapped');
		eq(length(filter(calls, (c) => c == 'SET_PIN_PROTECTION')), 1,
			'pinlock-timeout: the PIN is sent ONCE — no second transport retries it');
		ok(index(calls, 'AT') < 0, 'pinlock-timeout: and AT+CLCK is never reached');
		next();
	});
});

// ...while a genuine QMI reject code still falls through, which is the whole
// point of the chain: those codes mean the request never reached the card.
scenario('pinlock: a qmi reject code still falls through to AT', (next) => {
	let calls = [];
	let m = { timing: T, config: {},
		uim: mkclient({
			GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_READY, 3) },
			SET_PIN_PROTECTION: { __err: { error: 'qmi', code: 94 } },   // NotSupported
		}, calls),
		at: { send: (cmd, cb) => { push(calls, 'AT'); cb(null, {}); } },
	};

	sim.set_pin_lock(m, false, '1234', (err) => {
		eq(err, null, 'pinlock-reject: the AT fallback completes it');
		ok(index(calls, 'AT') >= 0, 'pinlock-reject: ...because AT+CLCK was reached');
		next();
	});
});

// a send failure is the same class as a timeout: the frame may be on the wire.
scenario('pinlock: a send failure is terminal too', (next) => {
	let calls = [];
	let m = { timing: T, config: {},
		uim: mkclient({
			GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_READY, 3) },
			SET_PIN_PROTECTION: { __err: { error: 'send' } },
		}, calls),
		at: { send: (cmd, cb) => { push(calls, 'AT'); cb(null, {}); } },
	};

	sim.set_pin_lock(m, false, '1234', (err) => {
		eq(err?.error, 'send', 'pinlock-send: surfaces, does not fall through');
		ok(index(calls, 'AT') < 0, 'pinlock-send: AT+CLCK never reached');
		next();
	});
});

// A PIN typed by hand costs an attempt when it is wrong. With one left, a typo
// PUK-locks the card — so the guard of the automatic entry applies, unless the
// caller insists (force).
scenario('pinlock: one attempt left refuses, force goes through', (next) => {
	let calls = [];
	let m = { timing: T, config: {}, uim: mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_READY, 1) },
		SET_PIN_PROTECTION: {},
	}, calls) };

	sim.set_pin_lock(m, false, '1234', (err) => {
		eq(err?.error, 'low_retries', 'pinlock-low: refused');
		eq(err?.retries, 1, 'pinlock-low: the attempts left are reported');
		ok(index(calls, 'SET_PIN_PROTECTION') < 0, 'pinlock-low: nothing sent');

		sim.set_pin_lock(m, false, '1234', (err2) => {
			eq(err2, null, 'pinlock-low: force sends it');
			ok(index(calls, 'SET_PIN_PROTECTION') >= 0, 'pinlock-low: ...once');
			next();
		}, { force: true });
	});
});

// a request that is already satisfied sends nothing, so the guard has nothing
// to protect and must not turn it into a failure
scenario('pinlock: already in the state wins over the retry guard', (next) => {
	let m = { timing: T, config: {}, uim: mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_READY, 1) },   // enabled
	}, []) };

	sim.set_pin_lock(m, true, '1234', (err, res) => {
		eq(err, null, 'pinlock-already-low: no error');
		eq(res?.already, true, 'pinlock-already-low: already');
		next();
	});
});

// native MBIM without the passthrough: the PIN set carries ENABLE/DISABLE
scenario('pinlock: native MBIM when there is no QMI', (next) => {
	let seen = [];
	let m = { timing: T, config: {},
		mbim_pin: { lock: (enable, pin, cb) => { push(seen, [ enable, pin ]); cb(null, {}); } },
		at: { send: (cmd, cb) => { push(seen, 'AT'); cb(null, {}); } },
	};

	sim.set_pin_lock(m, false, '1234', (err) => {
		eq(err, null, 'pinlock-mbim: done');
		eq(seen, [ [ false, '1234' ] ], 'pinlock-mbim: MBIM DISABLE, AT not reached');
		next();
	});
});

// the guard's fallback on a native MBIM modem is the snapshot of its bring-up:
// a failed attempt must lower it, or the guard sees two on a card with one
scenario('pinchange: a failed MBIM attempt lowers the snapshot the guard reads', (next) => {
	let m = { timing: T, config: {}, pin1: { state: 2, retries: 2, enabled: true },
		mbim_pin: { change: (o, n, cb) => cb({ status: 'wrong pin' }) },
	};

	sim.change_pin(m, '1234', '5678', (err) => {
		ok(err != null, 'pinchange-mbim: the wrong PIN surfaces');
		eq(m.pin1.retries, 1, 'pinchange-mbim: the snapshot drops to 1');

		sim.change_pin(m, '1234', '5678', (err2) => {
			eq(err2?.error, 'low_retries', 'pinchange-mbim: the next try needs force');
			next();
		});
	});
});

// native MBIM asks the card live (PIN List): a disabled PIN refuses a change and
// answers a disable as done, sending nothing — on the ME906s both used to go to
// the card with the typed PIN (2026-11-19)
scenario('pin ops: native MBIM reads the PIN state live', (next) => {
	let sent = [];
	let m = { timing: T, config: {},
		mbim_pin: {
			status: (cb) => cb({ state: 3, retries: 3 }),
			change: (o, n, cb) => { push(sent, 'change'); cb(null, {}); },
			lock:   (e, p, cb) => { push(sent, 'lock'); cb(null, {}); },
		},
	};

	sim.change_pin(m, '1234', '5678', (err) => {
		eq(err?.error, 'pin_disabled', 'mbim-live: a change on a disabled PIN is refused');

		sim.set_pin_lock(m, false, '1234', (err2, res) => {
			eq(res?.already, true, 'mbim-live: a disable on a disabled PIN is done already');
			eq(sent, [], 'mbim-live: nothing reached the card');
			next();
		});
	});
});

// --- change_pin ----------------------------------------------------------------

scenario('pinchange: UIM carries old and new PIN', (next) => {
	let calls = [], sent;
	let m = { timing: T, config: {}, uim: mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_READY, 3) },
		CHANGE_PIN: (args, cb) => { sent = args.info; cb(null, {}); },
	}, calls) };

	sim.change_pin(m, '1234', '5678', (err, res) => {
		eq(err, null, 'pinchange: done');
		eq(res?.via, 'uim', 'pinchange: via UIM');
		eq(sent?.old_pin, '1234', 'pinchange: old PIN sent');
		eq(sent?.new_pin, '5678', 'pinchange: new PIN sent');
		eq(sent?.pin_id, uimmod.PIN_ID_PIN1, 'pinchange: PIN1');
		next();
	});
});

// the card refuses CHANGE CHV on a disabled PIN; nothing is sent for it
scenario('pinchange: a disabled PIN is refused before anything is sent', (next) => {
	let calls = [];
	let c = card(uimmod.APP_STATE_READY, 3);

	c.cards[0].applications[0].pin1_state = 3;

	let m = { timing: T, config: {}, uim: mkclient({ GET_CARD_STATUS: { card_status: c } }, calls) };

	sim.change_pin(m, '1234', '5678', (err) => {
		eq(err?.error, 'pin_disabled', 'pinchange-disabled: refused');
		ok(index(calls, 'CHANGE_PIN') < 0, 'pinchange-disabled: nothing sent');
		next();
	});
});

scenario('pinchange: one attempt left refuses', (next) => {
	let calls = [];
	let m = { timing: T, config: {}, uim: mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_READY, 1) },
	}, calls) };

	sim.change_pin(m, '1234', '5678', (err) => {
		eq(err?.error, 'low_retries', 'pinchange-low: refused');
		ok(index(calls, 'CHANGE_PIN') < 0, 'pinchange-low: nothing sent');
		next();
	});
});

// a QMI reject falls through to DMS; a wrong old PIN there stops the chain —
// AT+CPWD must not spend a second attempt on it
scenario('pinchange: reject falls through, a wrong PIN stops', (next) => {
	let calls = [];
	let m = { timing: T, config: {},
		uim: mkclient({
			GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_READY, 3) },
			CHANGE_PIN: { __err: { error: 'qmi', code: 94 } },
		}, calls),
		dms: mkclient({
			CHANGE_PIN: { __err: { error: 'qmi', code: 12 }, data: { retries: { verify: 2 } } },
		}, calls),
		at: { send: (cmd, cb) => { push(calls, 'AT'); cb(null, {}); } },
	};

	sim.change_pin(m, '1234', '5678', (err) => {
		eq(err?.retries, 2, 'pinchange-chain: retries surfaced');
		eq(length(filter(calls, (c) => c == 'CHANGE_PIN')), 2, 'pinchange-chain: UIM, then DMS');
		ok(index(calls, 'AT') < 0, 'pinchange-chain: AT never tried after a real PIN error');
		next();
	});
});

scenario('pinchange: AT+CPWD when there is nothing else', (next) => {
	let sent = [];
	let m = { timing: T, config: {}, at: { send: (cmd, cb) => { push(sent, cmd); cb(null, {}); } } };

	sim.change_pin(m, '1234', '5678', (err, res) => {
		eq(err, null, 'pinchange-at: done');
		eq(sent[0], 'AT+CPWD="SC","1234","5678"', 'pinchange-at: 27.007 syntax');
		eq(res?.via, 'at', 'pinchange-at: via AT');
		next();
	});
});

// --- write_user_plmn via AT+CPOL/CPLS ----------------------------------------

// a mock AT channel: records every command; answers AT+CPOL? with two existing
// records (so the writer must clear them), everything else OK.
function mock_at(sent)
{
	return {
		send: (cmd, cb, o) => {
			push(sent, cmd);
			if (match(cmd, /^AT\+CPOL\?$/))
				return uloop.timer(1, () => cb(null, { lines: [
					'+CPOL: 1,2,"26202",1,0,1,1', '+CPOL: 2,2,"26203",0,0,0,1', 'OK' ] }));
			uloop.timer(1, () => cb(null, { lines: [ 'OK' ] }));
		},
	};
}

// The READ path must ask for the NUMERIC format before dumping the list. Left to
// its default the modem answers with long alphanumeric NAMES, and every entry
// reaches the UI as {mcc: null, mnc: null} with only the AcT flags — the column
// of blanks reported from a Fibocom FM350-GL (ddimension/luci-app-wwand#9).
function mock_at_named(sent, numeric)
{
	return {
		send: (cmd, cb, o) => {
			push(sent, cmd);
			if (match(cmd, /^AT\+CPOL\?$/))
				return uloop.timer(1, () => cb(null, { lines: numeric
					? [ '+CPOL: 1,2,"26202",1,0,1,1,0', 'OK' ]
					: [ '+CPOL: 1,0,"Telekom.de",1,0,1,1,0', 'OK' ] }));
			uloop.timer(1, () => cb(null, { lines: [ 'OK' ] }));
		},
	};
}

// EF 6F60 over AT+CRSM is tried BEFORE AT+CPOL, because the EF holds numeric
// PLMN ids while CPOL renders them through the modem's operator-name table —
// and an FM350-GL accepts AT+CPOL=,2 and still answers with names for the
// entries it has a name for (ddimension/luci-app-wwand#9).
function mock_at_crsm(sent, opts)
{
	return {
		send: (cmd, cb, o) => {
			push(sent, cmd);
			// GET RESPONSE: TS 51.011 header, bytes 2..3 = file size (0x000A = 10)
			if (match(cmd, /^AT\+CRSM=192,28512/))
				return uloop.timer(1, () => cb(null, { lines: opts.getresp
					? [ '+CRSM: 144,0,"0000000A6F60040011FF"', 'OK' ] : [ 'ERROR' ] }));
			// READ BINARY: two 5-byte records, 26201 (E-UTRAN) and 26203 (GSM+UTRAN)
			if (match(cmd, /^AT\+CRSM=176,28512/))
				return uloop.timer(1, () => cb(null, { lines: opts.ef
					? [ '+CRSM: 144,0,"62F210400062F2304080"', 'OK' ] : [ 'ERROR' ] }));
			if (match(cmd, /^AT\+CPOL\?$/))
				return uloop.timer(1, () => cb(null, { lines: [
					'+CPOL: 1,0,"vodafone UK",1,0,1,0,0', 'OK' ] }));
			uloop.timer(1, () => cb(null, { lines: [ 'OK' ] }));
		},
	};
}

scenario('plmn read: EF 6F60 over CRSM wins over the name-rendering CPOL', (next) => {
	let sent = [];
	let m = { at: mock_at_crsm(sent, { getresp: true, ef: true }), uim: null };

	sim.read_plmn_lists(m, (res) => {
		ok(index(sent, 'AT+CRSM=192,28512,0,0,15') >= 0, 'plmn read: asks the file size first');
		ok(index(sent, 'AT+CRSM=176,28512,0,0,10') >= 0,
			'plmn read: ...and reads exactly that many bytes, not a guess');
		eq(length(res?.user ?? []), 2, 'plmn read: both records decoded');
		eq(res.user[0].mcc, '262', 'plmn read: a real mcc from the EF');
		eq(res.user[0].mnc, '01', 'plmn read: ...and mnc');
		ok(index(sent, 'AT+CPOL?') < 0, 'plmn read: CPOL is not even asked once the EF answered');
		next();
	});
});

scenario('plmn read: no GET RESPONSE -> a generous read, still the EF', (next) => {
	let sent = [];
	let m = { at: mock_at_crsm(sent, { getresp: false, ef: true }), uim: null };

	sim.read_plmn_lists(m, (res) => {
		ok(index(sent, 'AT+CRSM=176,28512,0,0,250') >= 0,
			'plmn read: falls back to a length that covers 50 records');
		eq(res?.user?.[0]?.mcc, '262', 'plmn read: the EF still answers');
		next();
	});
});

scenario('plmn read: no EF access at all -> CPOL, as before', (next) => {
	let sent = [];
	let m = { at: mock_at_crsm(sent, { getresp: false, ef: false }), uim: null };

	sim.read_plmn_lists(m, (res) => {
		ok(index(sent, 'AT+CPOL?') >= 0, 'plmn read: CPOL is still the last resort');
		eq(length(res?.user ?? []), 1, 'plmn read: and its entry survives');
		next();
	});
});

scenario('plmn read: asks for the numeric format before reading the list', (next) => {
	let sent = [];
	let m = { at: mock_at_named(sent, true), uim: null };

	sim.read_plmn_lists(m, (res) => {
		// CPOL is the LAST resort now, so CPLS=0 is no longer the first command —
		// it is still sent, and still before the CPOL exchange it prepares
		ok(index(sent, 'AT+CPLS=0') >= 0 && index(sent, 'AT+CPLS=0') < index(sent, 'AT+CPOL?'),
			'plmn read: still selects the user-controlled list before using CPOL');
		ok(index(sent, 'AT+CPOL=,2') >= 0, 'plmn read: requests the numeric format');
		// index() returns -1 when absent, and -1 is less than any real position —
		// so the ordering alone would pass with the command missing entirely
		ok(index(sent, 'AT+CPOL=,2') >= 0 &&
		   index(sent, 'AT+CPOL=,2') < index(sent, 'AT+CPOL?'),
			'plmn read: ...BEFORE the read, or the answer is already formatted');
		eq(res?.user?.[0]?.mcc, '262', 'plmn read: the operator actually has an mcc');
		eq(res?.user?.[0]?.mnc, '02', 'plmn read: ...and an mnc');
		eq(res?.user?.[0]?.name, null, 'plmn read: a numeric record needs no name — the id is the identity');
		next();
	});
});

scenario('plmn read: firmware that ignores the format request is still read', (next) => {
	let sent = [];
	let m = { at: mock_at_named(sent, false), uim: null };

	// the entry has no numeric id to recover — but the AcT flags still arrive and
	// the read must not fail, because a name-only answer is a firmware choice,
	// not an error
	sim.read_plmn_lists(m, (res) => {
		eq(res?.user != null, true, 'plmn read: a name-only answer still yields a list');
		eq(res?.user?.[0]?.mcc, null, 'plmn read: no plmn id in a name');
		// and the NAME is carried, because for an alphanumeric record it is the
		// only identity the modem has — two FM350-GLs have no EF 6F60 at all,
		// so this list is the modem's own operator table
		eq(res?.user?.[0]?.name, 'Telekom.de', 'plmn read: the operator name reaches the caller');
		eq(res?.user?.[0]?.eutran, true, 'plmn read: the AcT flags survive it');
		next();
	});
});

scenario('plmn write: CPLS + clear existing + write new list (AT+CPOL)', (next) => {
	let sent = [];
	// uim: null -> read-back returns nulls, but the AT write sequence still runs
	let m = { at: mock_at(sent), uim: null };

	sim.write_user_plmn(m, [
		{ mcc: '262', mnc: '01', gsm: true, utran: true, eutran: true, ngran: false },
		{ mcc: '262', mnc: '03', gsm: false, utran: false, eutran: true, ngran: true },
	], (err, res) => {
		eq(err, null, 'plmn write: no error');
		eq(res.written, 2, 'plmn write: two records written');
		// selected the user list first
		eq(sent[0], 'AT+CPLS=0', 'plmn write: selects the user-controlled list');
		ok(index(sent, 'AT+CPOL?') >= 0, 'plmn write: reads current records');
		// cleared the two existing records, highest index first (2 then 1)
		ok(index(sent, 'AT+CPOL=2') < index(sent, 'AT+CPOL=1'), 'plmn write: deletes high index before low');
		// wrote the new list at explicit indices with the full 5-field AcT set
		// (GSM,GSM-compact,UTRAN,E-UTRAN,NG-RAN) — the arity the mock accepts first
		ok(index(sent, 'AT+CPOL=1,2,"26201",1,0,1,1,0') >= 0, 'plmn write: record 1 (5 AcT fields, NG-RAN 0)');
		ok(index(sent, 'AT+CPOL=2,2,"26203",0,0,0,1,1') >= 0, 'plmn write: record 2 (NG-RAN 1)');
		next();
	});
});

// arity fallback: a modem that rejects the 5-field form but accepts 4 fields
scenario('plmn write: AcT arity falls back 5 -> 4 on ERROR', (next) => {
	let sent = [];
	let at = {
		send: (cmd, cb, o) => {
			push(sent, cmd);
			// reject any 5-field CPOL write (two commas after the last needed one)
			if (match(cmd, /^AT\+CPOL=[0-9]+,2,"[0-9]+",[0-9],[0-9],[0-9],[0-9],[0-9]$/))
				return uloop.timer(1, () => cb({ error: 'ERROR' }));
			if (match(cmd, /^AT\+CPOL\?$/))
				return uloop.timer(1, () => cb(null, { lines: [ 'OK' ] }));
			uloop.timer(1, () => cb(null, { lines: [ 'OK' ] }));
		},
	};
	sim.write_user_plmn({ at: at, uim: null },
		[ { mcc: '262', mnc: '01', eutran: true } ], (err, res) => {
		eq(err, null, 'plmn write (fallback): succeeds after stepping down');
		ok(index(sent, 'AT+CPOL=1,2,"26201",0,0,0,1,0') >= 0, 'plmn write (fallback): tried 5-field first');
		ok(index(sent, 'AT+CPOL=1,2,"26201",0,0,0,1') >= 0, 'plmn write (fallback): accepted the 4-field form');
		next();
	});
});

scenario('plmn read: AT+CPOL fallback when UIM rejects the EF read', (next) => {
	let sent = [];
	// a modem WITH a UIM client that returns null for the user EF (E392-style
	// rejection) but answers AT+CPOL? — read_plmn_lists must fall back to AT
	let m = {
		uim: { request: (name, args, cb) => uloop.timer(1, () => cb({ error: 'ef_read' }, null)) },
		at: {
			send: (cmd, cb, o) => {
				push(sent, cmd);
				if (match(cmd, /^AT\+CPOL\?$/))
					return uloop.timer(1, () => cb(null, { lines: [
						'+CPOL: 1,2,"26202",1,0,1,1', '+CPOL: 2,2,"310260",0,0,0,1,1', 'OK' ] }));
				uloop.timer(1, () => cb(null, { lines: [ 'OK' ] }));
			},
		},
	};

	sim.read_plmn_lists(m, (lists) => {
		eq(length(lists.user), 2, 'plmn read: user list came from AT+CPOL fallback');
		eq(lists.user[0], { mcc: '262', mnc: '02', name: null, gsm: true, utran: true, eutran: true, ngran: false },
			'plmn read: first record decoded from CPOL');
		eq(lists.user[1].mnc, '260', 'plmn read: 3-digit mnc');
		eq(lists.user[1].ngran, true, 'plmn read: NG-RAN flag from CPOL');
		ok(index(sent, 'AT+CPLS=0') >= 0, 'plmn read: selected the user list first');
		next();
	});
});

// QMI NAS path preferred over AT: write via SET_PREFERRED_NETWORKS, read via GET
function mock_nas(store, calls) {
	return {
		request: (name, args, cb) => {
			push(calls, name);
			if (name == 'SET_PREFERRED_NETWORKS') {
				store.pn = args.preferred_networks;
				store.pcs = args.mnc_pcs_digit;
				return uloop.timer(1, () => cb(null, {}));
			}
			if (name == 'GET_PREFERRED_NETWORKS')
				return uloop.timer(1, () => cb(null, {
					preferred_networks: store.pn ?? [],
					mnc_pcs_digit: store.pcs ?? [] }));
			uloop.timer(1, () => cb({ error: 'unknown' }));
		},
	};
}

// write_nas_plmn writes the SEPARATE QMI NAS preferred-networks list (not AT).
scenario('plmn write (nas): QMI NAS Set + read-back via NAS Get', (next) => {
	let store = {}, calls = [];
	let m = { nas: mock_nas(store, calls), uim: null };

	sim.write_nas_plmn(m, [
		{ mcc: '262', mnc: '01', utran: true, eutran: true },
		{ mcc: '310', mnc: '260', eutran: true, ngran: true },
		{ mcc: '310', mnc: '030', eutran: true },
	], (err, res) => {
		eq(err, null, 'nas write: ok');
		eq(index(calls, 'SET_PREFERRED_NETWORKS') >= 0, true, 'nas write: used NAS Set');
		eq(store.pn[0], { mcc: 262, mnc: 1, rat: 0xC000 }, 'nas write: record 0 mcc/mnc/rat');
		eq(store.pn[1].rat, 0x4800, 'nas write: record 1 rat (E-UTRAN|NG-RAN)');
		eq(length(res.nas), 3, 'nas write: read-back returns the nas list');
		eq(res.nas[1], { mcc: '310', mnc: '260', gsm: false, utran: false, eutran: true, ngran: true },
			'nas write: read-back decodes 3-digit mnc + AcT flags');

		// A 3-DIGIT MNC IS NOT KNOWABLE FROM THE NUMBER. 310/030 and 310/30
		// are different operators and both become the integer 30 in the
		// record above, so the modem wrote whichever its own default assumed
		// — and read it back the same way, so the list looked right on both
		// sides while naming the wrong network. The width is in the string
		// this writer receives; libqmi 1.38 carries it per entry in Set
		// Preferred Networks TLV 0x11. Found by a full review, 2026-09-19.
		eq(length(store.pcs ?? []), 3,
			'nas write: a PCS-digit record accompanies every entry');
		eq((store.pcs ?? [])[0], { mcc: 262, mnc: 1, includes_pcs_digit: 0 },
			'nas write: 262/01 declared as a 2-digit MNC');
		eq((store.pcs ?? [])[1], { mcc: 310, mnc: 260, includes_pcs_digit: 1 },
			'nas write: 310/260 declared as a 3-digit MNC');
		eq((store.pcs ?? [])[2], { mcc: 310, mnc: 30, includes_pcs_digit: 1 },
			'nas write: 310/030 too — the leading zero is the whole point');

		// AND THE READ-BACK AGREES. This list is advertised as a cross-
		// verification of the write, and it reconstructed the width from
		// `mnc >= 100` — which cannot see a leading zero, so 310/030 came back
		// as 310/30 and the check confirmed a PLMN that was not the one
		// written. libqmi 1.38 carries the companion array in Get Preferred
		// Networks TLV 0x12. Raised by Codex review, 2026-09-19.
		eq(res.nas[2].mnc, '030',
			'nas read-back: 310/030 comes back with its leading zero');
		next();
	});
});

scenario('plmn write (nas): clean error when NAS Set fails', (next) => {
	let m = { nas: { request: (name, args, cb) => uloop.timer(1, () => cb({ error: 'not_supported' })) } };
	sim.write_nas_plmn(m, [ { mcc: '262', mnc: '01', eutran: true } ], (err) => {
		eq(err?.error, 'nas_set', 'nas write: surfaces the NAS error');
		next();
	});
});

scenario('plmn write (nas): no NAS client -> clean error', (next) => {
	sim.write_nas_plmn({ uim: null }, [ { mcc: '262', mnc: '01' } ], (err) => {
		eq(err?.error, 'no_nas_client', 'nas write: no NAS reported');
		next();
	});
});

// read returns the user (EF/AT) and nas lists as SEPARATE fields
scenario('plmn read: user (AT+CPOL) and nas (NAS Get) are separate', (next) => {
	let store = { pn: [ { mcc: 262, mnc: 2, rat: 0x8000 | 0x4000 | 0x0080 } ] }, calls = [], sent = [];
	let m = { nas: mock_nas(store, calls), at: mock_at(sent), uim: null };
	sim.read_plmn_lists(m, (lists) => {
		eq(index(calls, 'GET_PREFERRED_NETWORKS') >= 0, true, 'read: used NAS Get for the nas list');
		eq(lists.nas[0], { mcc: '262', mnc: '02', gsm: true, utran: true, eutran: true, ngran: false },
			'read: nas list decoded from NAS Get');
		// user list comes from AT+CPOL (the mock_at returns two records)
		eq(length(lists.user), 2, 'read: user list from AT+CPOL, distinct from nas');
		next();
	});
});

scenario('plmn write: no write channel -> clean error', (next) => {
	sim.write_user_plmn({ at: null }, [ { mcc: '262', mnc: '01' } ], (err, res) => {
		eq(err?.error, 'no_write_channel', 'plmn write: no NAS and no AT reported');
		next();
	});
});

scenario('plmn write: invalid plmn rejected', (next) => {
	sim.write_user_plmn({ at: mock_at([]), uim: null }, [ { mcc: '26', mnc: '1' } ], (err, res) => {
		eq(err?.error, 'invalid_plmn', 'plmn write: too-short plmn rejected');
		next();
	});
});

// --- a teardown must not let a two-step UIM sequence issue its second step ---
// Destroying a client reports `cancelled` to its pending callbacks
// SYNCHRONOUSLY, while the hub is still live. Both of these sequences read any
// error as "carry on", which sent the second request down a client that was
// being destroyed — and armed a timer that outlives the pending table it should
// have died with. In the slot case the second request is a SLOT SWITCH.
scenario('slot switch: a cancelled read does not switch anyway', (next) => {
	let sent = [];
	let m = { timing: T, config: {} };

	m.uim = {
		request: (name, args, cb) => {
			push(sent, name);
			// what a destroy() does to everything pending
			if (name == 'GET_SLOT_STATUS')
				return cb({ error: 'cancelled' }, null);
			cb(null, {});
		},
	};

	sim.switch_slot(m, 2, (err, res) => {
		eq(err?.error, 'cancelled', 'slot switch: the caller is told, not silently switched');
		eq(m.active_slot, null, 'slot switch: a refused switch does not claim the new slot');
		eq(sent, [ 'GET_SLOT_STATUS' ], 'slot switch: no SWITCH_SLOT during teardown');
		next();
	});
});

scenario('sim power cycle: a cancelled power-off does not power on', (next) => {
	let sent = [];
	let m = { timing: T, config: {} };

	m.uim = {
		request: (name, args, cb) => {
			push(sent, name);
			if (name == 'POWER_OFF_SIM')
				return cb({ error: 'cancelled' }, null);
			cb(null, {});
		},
	};

	sim.power_cycle(m, 1, (err) => {
		eq(err?.error, 'cancelled', 'power cycle: reported as cancelled');
		eq(sent, [ 'POWER_OFF_SIM' ],
			'power cycle: the card is not powered back on for a modem that is going away');
		next();
	});
});

// ...and a REAL error still carries on, which is the behaviour these sequences
// were written for: a power-off that failed because the card was already down
// must not stop the power-on.
scenario('sim power cycle: a real error still powers back on', (next) => {
	let sent = [];
	let m = { timing: T, config: {} };

	m.uim = {
		request: (name, args, cb) => {
			push(sent, name);
			if (name == 'POWER_OFF_SIM')
				return cb({ error: 'qmi', code: 26 }, null);
			cb(null, {});
		},
	};

	sim.power_cycle(m, 1, (err) => {
		eq(sent, [ 'POWER_OFF_SIM', 'POWER_ON_SIM' ],
			'power cycle: a genuine failure still brings the card back');
		next();
	});
});

// --- long APDU: the card's answer did not fit in one message -----------------
// The modem then returns NO response TLV and a token, and the bytes arrive as
// indications. Read as "no response TLV" that is a card with nothing to say —
// silent truncation, and eSIM is exactly where it bites.
scenario('apdu: a long response is reassembled from its chunks', (next) => {
	let ind_cb = null;
	let m = { timing: T, config: {} };

	m.uim = {
		on: (name, cb) => { if (name == 'SEND_APDU_IND') ind_cb = cb; },
		request: (name, args, cb) => {
			// no response TLV, a token instead
			cb(null, { long_response: { total_length: 5, token: 77 } });
		},
	};

	sim.install_apdu_reassembly(m);
	ok(ind_cb != null, 'long apdu: the indication handler is installed up front');

	let got = 'unset';
	sim.apdu_send(m, 1, 1, '00A40004', (e, hex) => { got = e ?? hex; });

	eq(got, 'unset', 'long apdu: the caller waits rather than getting a short answer');

	// chunks, deliberately out of order — the offset is authoritative
	ind_cb({ chunk: { token: 77, total_length: 5, offset: 3, apdu: [ 0x90, 0x00 ] } });
	eq(got, 'unset', 'long apdu: still waiting on the missing head');
	ind_cb({ chunk: { token: 77, total_length: 5, offset: 0, apdu: [ 0xAA, 0xBB, 0xCC ] } });

	// lowercase: that is what arr_to_hex produces, and every existing caller
	// (lpac's stdio driver included) already consumes it that way
	eq(got, 'aabbcc9000', 'long apdu: reassembled in offset order, not arrival order');

	// a token that is not ours must be ignored rather than corrupt anything
	ind_cb({ chunk: { token: 999, total_length: 2, offset: 0, apdu: [ 1, 2 ] } });
	eq(got, 'aabbcc9000', 'long apdu: a foreign token changes nothing');

	next();
});

// A retransmitted chunk must not complete the reassembly early. Accumulating a
// running total counted the same bytes twice, and the result then had the right
// LENGTH with a hole in the middle — the worst possible shape for a certificate,
// because it parses far enough to be believed.
scenario('apdu: a duplicate chunk does not fake completion', (next) => {
	let ind_cb = null;
	let m = { timing: T, config: {} };

	m.uim = {
		on: (name, cb) => { if (name == 'SEND_APDU_IND') ind_cb = cb; },
		request: (name, args, cb) => cb(null, { long_response: { total_length: 6, token: 5 } }),
	};

	sim.install_apdu_reassembly(m);

	let got = 'unset';
	sim.apdu_send(m, 1, 1, '00A4', (e, hex) => { got = e ?? hex; });

	ind_cb({ chunk: { token: 5, total_length: 6, offset: 0, apdu: [ 1, 2, 3 ] } });
	ind_cb({ chunk: { token: 5, total_length: 6, offset: 0, apdu: [ 1, 2, 3 ] } });
	eq(got, 'unset', 'apdu dup: the same offset twice is still only 3 of 6 bytes');

	ind_cb({ chunk: { token: 5, total_length: 6, offset: 3, apdu: [ 4, 5, 6 ] } });
	eq(got, '010203040506', 'apdu dup: completes only once the gap is genuinely filled');

	next();
});

// Completion means CONTIGUOUS coverage, not a length that happens to add up.
// Overlapping or out-of-range chunks can reach the total with a gap still in
// the middle, and the result then has the right length and a hole.
scenario('apdu: overlapping chunks cannot paper over a gap', (next) => {
	let ind_cb = null;
	let m = { timing: T, config: {} };

	m.uim = {
		on: (name, cb) => { if (name == 'SEND_APDU_IND') ind_cb = cb; },
		request: (name, args, cb) => cb(null, { long_response: { total_length: 6, token: 9 } }),
	};

	sim.install_apdu_reassembly(m);

	let got = 'unset';
	sim.apdu_send(m, 1, 1, '00A4', (e, hex) => { got = e ?? hex; });

	// 0..2 and 4..6 — six bytes of payload, but nothing covers offset 3
	ind_cb({ chunk: { token: 9, total_length: 6, offset: 0, apdu: [ 1, 2, 3 ] } });
	ind_cb({ chunk: { token: 9, total_length: 6, offset: 4, apdu: [ 5, 6, 7 ] } });
	eq(got, 'unset', 'apdu gap: six bytes present, but not contiguous — not complete');

	// the missing byte, overlapping the tail we already hold
	ind_cb({ chunk: { token: 9, total_length: 6, offset: 3, apdu: [ 4, 5 ] } });
	eq(got, '010203040506', 'apdu gap: completes once covered, overlap counted once');

	next();
});

// A token handed out twice while the first is still open must not orphan the
// first caller — and its timer must not later delete the second waiter.
scenario('apdu: a reused token fails the old waiter, not the new one', (next) => {
	let ind_cb = null;
	let m = { timing: T, config: {} };

	m.uim = {
		on: (name, cb) => { if (name == 'SEND_APDU_IND') ind_cb = cb; },
		request: (name, args, cb) => cb(null, { long_response: { total_length: 2, token: 4 } }),
	};

	sim.install_apdu_reassembly(m);

	let a = 'unset', b = 'unset';
	sim.apdu_send(m, 1, 1, '00A4', (e, hex) => { a = e ?? hex; });
	sim.apdu_send(m, 1, 1, '00A4', (e, hex) => { b = e ?? hex; });

	eq(a?.error, 'long_apdu_token_reused', 'apdu token: the first caller is told, not abandoned');
	eq(b, 'unset', 'apdu token: the second is still waiting');

	ind_cb({ chunk: { token: 4, total_length: 2, offset: 0, apdu: [ 0x90, 0x00 ] } });
	eq(b, '9000', 'apdu token: and completes normally');

	next();
});

// A chunk beyond the announced total sorts LAST, so a naive gap check trips on
// it after coverage is already complete — and a finished response then sits
// until its timer fires.
scenario('apdu: a chunk past the end does not stall a complete response', (next) => {
	let ind_cb = null;
	let m = { timing: T, config: {} };

	m.uim = {
		on: (name, cb) => { if (name == 'SEND_APDU_IND') ind_cb = cb; },
		request: (name, args, cb) => cb(null, { long_response: { total_length: 3, token: 11 } }),
	};

	sim.install_apdu_reassembly(m);

	let got = 'unset';
	sim.apdu_send(m, 1, 1, '00A4', (e, hex) => { got = e ?? hex; });

	ind_cb({ chunk: { token: 11, total_length: 3, offset: 5, apdu: [ 0xEE ] } });
	ind_cb({ chunk: { token: 11, total_length: 3, offset: 0, apdu: [ 1, 2, 3 ] } });

	eq(got, '010203', 'apdu: the stray chunk past total is ignored, not read as a gap');
	next();
});

// A long response announcing zero bytes has nothing to wait for. Parking a
// waiter would cost the caller a full 30 s and then report a timeout, when what
// happened is that the modem answered nonsense.
scenario('apdu: a zero-length long response fails at once', (next) => {
	let m = { timing: T, config: {}, uim: {
		on: () => null,
		request: (name, args, cb) => cb(null, { long_response: { total_length: 0, token: 3 } }),
	} };

	sim.install_apdu_reassembly(m);
	sim.apdu_send(m, 1, 1, '00A4', (e, hex) => {
		eq(e?.error, 'long_apdu_empty', 'apdu: reported immediately, not after a timeout');
		next();
	});
});

scenario('apdu: a short response still takes the direct path', (next) => {
	let m = { timing: T, config: {} };

	m.uim = {
		on: () => null,
		request: (name, args, cb) => cb(null, { response: [ 0x6F, 0x00 ] }),
	};

	sim.install_apdu_reassembly(m);
	sim.apdu_send(m, 1, 1, '00A4', (e, hex) => {
		eq(e, null, 'short apdu: no error');
		eq(hex, '6f00', 'short apdu: returned directly, no token dance');
		next();
	});
});

// The eUICC walk must not spend its timeout budget index by index. An
// unsupported message answers immediately (error 94 on both modems here), so a
// TIMEOUT means the modem is not talking — and 16 indices x 10 s would leave a
// ubus caller waiting nearly three minutes.
scenario('euicc: a timeout ends the walk instead of repeating it', (next) => {
	let asked = 0;
	let m = { timing: T, config: {}, uim: {
		on: () => null,
		request: (name, args, cb) => {
			asked++;
			// index 1 answers, then the modem goes quiet
			if (args.profile_id == 1)
				return cb(null, { iccid: [], state: 1, nickname: '', spn: '', name: '' });
			cb({ error: 'timeout' }, null);
		},
	} };

	sim.euicc_profiles(m, 1, (err, profiles) => {
		eq(err?.error, 'euicc_timeout', 'euicc: a silent modem is reported, not waited out');
		eq(asked, 2, 'euicc: exactly one timeout is spent, not sixteen');
		eq(length(err?.partial ?? []), 1, 'euicc: what was already read is handed back');
		next();
	});
});

// ...and a modem that simply has no native interface says so on the FIRST index,
// so the caller falls back to lpac rather than believing in an empty card
// A transport failure is not "the end of the list" at any index. Reporting a
// truncated enumeration as a complete one is how a profile silently disappears.
scenario('euicc: a transport error is never mistaken for the end of the list', (next) => {
	let m = { timing: T, config: {}, uim: {
		on: () => null,
		request: (name, args, cb) => {
			if (args.profile_id == 1)
				return cb(null, { iccid: [], state: 1, nickname: '', spn: '', name: '' });
			cb({ error: 'proto', detail: 'truncated response' }, null);
		},
	} };

	sim.euicc_profiles(m, 1, (err, profiles) => {
		eq(err?.error, 'euicc_transport', 'euicc: a decode failure is reported as one');
		eq(length(err?.partial ?? []), 1, 'euicc: with what was already read');
		next();
	});
});

scenario('euicc: an unsupported first index is not an empty card', (next) => {
	let m = { timing: T, config: {}, uim: {
		on: () => null,
		request: (name, args, cb) => cb({ error: 'qmi', code: 94 }, null),
	} };

	sim.euicc_profiles(m, 1, (err, profiles) => {
		eq(err?.error, 'no_native_euicc', 'euicc: reported as unsupported, not as zero profiles');
		eq(profiles, null, 'euicc: and no list is invented');
		next();
	});
});

// --- physical slots: passthrough bring-up + native MBIM fallback -------------

// QMI-shaped GET_SLOT_STATUS canned response (2 slots, slot 1 active)
const SLOTS2 = { slots: [
	{ card_status: 2, slot_status: 1, logical_slot: 1, iccid: '' },
	{ card_status: 2, slot_status: 0, logical_slot: 0, iccid: '' },
] };

scenario('slots: MBIM modem brings up the passthrough UIM on demand', (next) => {
	let calls = [];
	let m = { timing: T, config: {} };
	m._ensure_uim = (cb) => { m.uim = mkclient({ GET_SLOT_STATUS: SLOTS2 }, calls); cb(); };

	sim.slot_status(m, (err, slots) => {
		eq(err, null, 'slots: no error after on-demand UIM bring-up');
		eq(calls, [ 'GET_SLOT_STATUS' ], 'slots: served by the passthrough UIM');
		eq(length(slots), 2, 'slots: both slots listed');
		eq(slots[0].active, true, 'slots: slot 1 active');
		eq(slots[1].card, 'present', 'slots: slot 2 present');
		// the SIM_BUSY indication carries one byte PER SLOT, and the configured
		// sim_slot is often unset and never follows a runtime switch — the slot
		// status is the only thing that knows which card is in use
		eq(m.active_slot, 1, 'slots: the active slot is recorded for the busy indication');

		// ...and the multi-SIM summary over the REAL mapper output, which is
		// where a hand-built fixture can quietly lie: the inactive slot here
		// carries logical_slot 0, exactly as a modem reports it, and counting
		// it would turn a single-SIM-active modem into a dual-standby claim.
		let ms = sim.multisim(slots, null);
		eq(ms.executors, 1, 'slots: one ACTIVE logical slot through the real mapper');
		eq(ms.mode, null, 'slots: an inferred count states no mode');
		eq(ms.mode_min, null, 'slots: and floors at nothing');

		next();
	});
});

scenario('slots: pure-MBIM fallback fills the active ICCID from modem info', (next) => {
	let m = { timing: T, config: {}, info: { iccid: '891234' },
		mbim_slots: { status: (cb) => cb(null, [
			{ physical: 1, card: 'present', active: true, logical_slot: 1,
			  iccid: null, is_euicc: true, eid: null },
			{ physical: 2, card: 'absent', active: false, logical_slot: null,
			  iccid: null, is_euicc: false, eid: null },
		]) } };

	sim.slot_status(m, (err, slots) => {
		eq(err, null, 'slots-mbim: no error');
		eq(slots[0].iccid, '891234', 'slots-mbim: active slot ICCID from modem info');
		eq(slots[1].iccid, null, 'slots-mbim: inactive slot has no identity');
		next();
	});
});

scenario('slots: UIM refusal (err 71) flips to native MBIM permanently', (next) => {
	let calls = [];
	let native = 0;
	let m = { timing: T, config: {}, info: {},
		uim: mkclient({ GET_SLOT_STATUS: { __err: { code: 71 } } }, calls),
		mbim_slots: { status: (cb) => { native++; cb(null, []); },
		              switch_to: (p, cb) => cb(null, { unchanged: true }) } };

	sim.slot_status(m, (err) => {
		eq(err, null, 'slots-flip: native fallback answered');
		eq(m._slot_via_mbim, true, 'slots-flip: flip cached on the modem');

		sim.slot_status(m, () => {
			eq(calls, [ 'GET_SLOT_STATUS' ], 'slots-flip: UIM not asked again');
			eq(native, 2, 'slots-flip: second call went native directly');

			sim.switch_slot(m, 1, (serr, sres) => {
				ok(sres?.unchanged, 'slots-flip: switch rides native too (idempotent)');
				next();
			});
		});
	});
});

// A modem that cannot ENUMERATE slots is not a modem with no slots. Every
// caller turned the old 'unsupported' refusal into an empty list, and an empty
// list is a claim — it says there is no eUICC here. That hid a completely
// readable eSIM behind the LuCI panel's slot gate on a MeiG SLM770A, whose
// vendor has no dual-SIM recipe (ncm_vendors.uc: Fibocom is the only `slots:`
// entry). Same hole on a QMI firmware that answers 71/94. 2026-09-22.
scenario('slots: a firmware that cannot enumerate reports its one slot', (next) => {
	let calls = [];
	let m = { timing: T, config: {}, info: { iccid: '89000123456789012341' },
		uim: mkclient({ GET_SLOT_STATUS: { __err: { code: 94 } } }, calls) };

	sim.slot_status(m, (err, slots) => {
		eq(err, null, 'slots-one: a refusal to enumerate is not an error to pass on');
		eq(length(slots), 1, 'slots-one: ...it is one slot');
		eq(slots[0].physical, 1, 'slots-one: numbered 1, as every caller assumes');
		eq(slots[0].active, true, 'slots-one: and active — there is nothing else to be');
		eq(slots[0].iccid, '89000123456789012341', 'slots-one: carrying the card we did read');
		eq(slots[0].card, 'present', 'slots-one: ...which is what makes it present');

		// THE LOAD-BEARING FIELD. false would mean "asked, no eUICC" and would
		// leave the panel hidden for the same reason as before; null means the
		// question is still open, which is what licenses a probe.
		eq(slots[0].is_euicc, null, 'slots-one: eUICC-ness is unknown, not denied');
		eq(slots[0].inferred, true, 'slots-one: marked as inference, not as a reading');

		// and the cached path answers the same way without re-asking
		sim.slot_status(m, (err2, slots2) => {
			eq(calls, [ 'GET_SLOT_STATUS' ], 'slots-one: the modem is not asked twice');
			eq(length(slots2), 1, 'slots-one: the cached refusal answers alike');
			next();
		});
	});
});

scenario('slots: no card read yet -> present is not asserted', (next) => {
	let m = { timing: T, config: {}, info: {},
		uim: mkclient({ GET_SLOT_STATUS: { __err: { code: 71 } } }, []) };

	sim.slot_status(m, (err, slots) => {
		eq(slots[0].card, 'unknown', 'slots-one: without an ICCID, presence is not claimed');
		eq(slots[0].iccid, null, 'slots-one: ...and no identity is invented for it');
		next();
	});
});

scenario('slots: an AT vendor with no dual-sim recipe', (next) => {
	let m = { timing: T, config: {}, info: { iccid: '8988' },
		slot_status: (cb) => cb({ error: 'unsupported' }, null) };

	sim.slot_status(m, (err, slots) => {
		eq(err, null, 'slots-at: the NCM refusal is translated, not forwarded');
		eq(length(slots), 1, 'slots-at: one slot');
		eq(slots[0].inferred, true, 'slots-at: marked as inference');
		next();
	});
});

// ...but only that one refusal. A modem that vanished mid-call has not told us
// it has one slot; dressing that up as a slot would report a card that may not
// be there at all.
scenario('slots: a real AT failure stays a failure', (next) => {
	let m = { timing: T, config: {}, info: {},
		slot_status: (cb) => cb({ error: 'modem_gone' }, null) };

	sim.slot_status(m, (err, slots) => {
		eq(err?.error, 'modem_gone', 'slots-at: a transient failure is passed on');
		eq(slots, null, 'slots-at: ...and no slot is invented for it');
		next();
	});
});

scenario('slots: an MBIM device with no client of any kind', (next) => {
	let m = { timing: T, config: {}, info: { iccid: '8944' } };

	sim.slot_status(m, (err, slots) => {
		eq(err, null, 'slots-mbim: no uim and no mbim_slots is an inability, not a failure');
		eq(length(slots), 1, 'slots-mbim: one addressable card');
		eq(slots[0].inferred, true, 'slots-mbim: marked as inference');
		next();
	});
});

// A CAPABILITY STATEMENT NEEDS EVIDENCE. `multisim` answers what the hardware
// IS; an inferred row says only that one card is reachable, and a modem that
// refuses to enumerate may well have two slots. It used to publish `slots: 1`
// with `source: 'qmi-logical-slots'` on an NCM modem — a fallback dressed up as
// discovered topology (seen on the Cudy LT300, 2026-09-22).
scenario('slots: an inference is not a capability claim', (next) => {
	let m = { timing: T, config: {}, info: { iccid: '8944' } };

	sim.slot_status(m, (err, slots) => {
		eq(sim.enumerated(slots), false, 'multisim: an inferred list is not enumerated');
		eq(sim.multisim(slots, null), null, 'multisim: ...so no slot count is claimed for it');

		// and a real list still answers
		let real = [ { physical: 1, active: true, card: 'present', logical_slot: 0, is_euicc: false },
		             { physical: 2, active: false, card: 'absent', logical_slot: null, is_euicc: false } ];
		eq(sim.enumerated(real), true, 'multisim: a reported list is enumerated');
		eq(sim.multisim(real, null)?.slots, 2, 'multisim: ...and is counted as before');
		next();
	});
});

// unlock on a modem with neither uim nor dms (native-MBIM-UICC / NCM) must not
// crash (used to null-deref modem.dms via unlock_dms — eSIM apply path)
scenario('unlock: no uim/dms -> clean no_unlock_backend', (next) => {
	let m = { timing: T, config: {} };

	sim.unlock(m, (err, st) => {
		eq(err, null, 'unlock-none: no error');
		eq(st.status, 'no_unlock_backend', 'unlock-none: clean status');
		next();
	});
});

// unlock on an MBIM modem bridges via _ensure_uim to the passthrough UIM
scenario('unlock: _ensure_uim bridges to passthrough UIM', (next) => {
	let m = { timing: T, config: {} };
	m._ensure_uim = (cb) => {
		m.uim = mkclient({
			GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_READY, 3) },
		}, []);
		cb(m.uim);
	};

	sim.unlock(m, (err, st) => {
		eq(err, null, 'unlock-ensure: no error');
		eq(st.status, 'ready', 'unlock-ensure: unlocked via passthrough UIM');
		next();
	});
});

// read_identity without a dms client (AT-only modem) must not crash and still
// return via the AT chain
scenario('read_identity: no dms -> AT chain, no crash', (next) => {
	let m = { timing: T, config: {},
		at: { send: (cmd, cb) => cb(null, { lines: [
			(cmd == 'AT+CIMI') ? '262021234567890' : '89490240001234567890',
		] }) } };

	sim.read_identity(m, (id) => {
		eq(id.imsi, '262021234567890', 'identity-nodms: imsi via AT');
		eq(id.iccid, '89490240001234567890', 'identity-nodms: iccid via AT');
		eq(id.msisdn, null, 'identity-nodms: msisdn stays null');
		next();
	});
});

// A UIM that REJECTS the raw EF read must fall through to the legacy DMS
// getters, not give up. This is the shape the comment at read_iccid describes
// (the EG06 answers an error to an MF-level EF read) and the reason old modems
// keep working at all: DMS UIM Get ICCID / Get IMSI are message 0x003C / 0x0043
// with the value in TLV 0x01 (libqmi 1.38 qmi-service-dms.json, both "since
// 1.0"), and they predate the UIM service entirely.
scenario('identity: a rejecting uim falls through to the legacy DMS getters', (next) => {
	let asked = [];
	let m = { timing: T, config: {},
		uim: { request: (name, args, cb) => uloop.timer(1, () => cb({ error: 'ef_read' }, null)) },
		dms: { request: (name, args, cb) => {
			push(asked, name);
			uloop.timer(1, () => cb(null, {
				imsi: '262031234567890',
				iccid: '89490260007654321',
				msisdn: null,
			}));
		} } };

	sim.read_identity(m, (id) => {
		eq(id.imsi, '262031234567890', 'identity-dms: imsi from the legacy DMS getter');
		eq(id.iccid, '89490260007654321', 'identity-dms: iccid from the legacy DMS getter');
		ok(index(asked, 'GET_IMSI') >= 0, 'identity-dms: GET_IMSI was actually asked');
		ok(index(asked, 'GET_ICCID') >= 0, 'identity-dms: GET_ICCID was actually asked');
		next();
	});
});

// right after a card change the DMS getter answers from the firmware's
// cache — the previous card's IMSI: a fresh read leaves it out and takes AT
scenario('identity: fresh leaves out the cached DMS IMSI', (next) => {
	let asked = [];
	let m = { timing: T, config: {},
		uim: { request: (name, args, cb) => uloop.timer(1, () => cb({ error: 'qmi', code: 48 }, null)) },
		dms: { request: (name, args, cb) => {
			push(asked, name);
			uloop.timer(1, () => cb(null, { imsi: '262014943410220', iccid: '89490200001113571379', msisdn: null }));
		} },
		at: { send: (cmd, cb) => cb(null, { lines: [ (cmd == 'AT+CIMI') ? '262011203308161' : 'ERROR' ] }) } };

	sim.read_identity(m, (id) => {
		eq(id.imsi, '262011203308161', 'identity-fresh: the IMSI from the card (AT), not the cached one');
		eq(index(asked, 'GET_IMSI'), -1, 'identity-fresh: GET_IMSI not asked');
		next();
	}, { fresh: true });
});

// ...but a modem with no AT channel has no other way to the IMSI: DMS then
scenario('identity: fresh without an AT channel still asks DMS', (next) => {
	let m = { timing: T, config: {},
		uim: { request: (name, args, cb) => uloop.timer(1, () => cb({ error: 'qmi', code: 48 }, null)) },
		dms: { request: (name, args, cb) => uloop.timer(1, () => cb(null, { imsi: '262031234567890', iccid: '89490260007654321' })) } };

	sim.read_identity(m, (id) => {
		eq(id.imsi, '262031234567890', 'identity-fresh-noat: DMS is the only source left, so it is asked');
		next();
	}, { fresh: true });
});

// A CARD SERVED OVER A READER SESSION (deps.reader_card): the modem keeps
// answering for its LOCAL card — UIM EF reads, the DMS cache and AT — while it
// registers on the remote one (RG502Q + Pixel SAP, 2026-11-05). The published
// identity must win for BOTH the IMSI and the ICCID, or the pair is the
// reader's ICCID with the local card's IMSI.
scenario('identity: a reader card wins over a local card that still answers', (next) => {
	let asked = [], sent = [];
	// EF_IMSI 262011234567890 (len 8, nibble-swapped, parity 9) and a local ICCID
	let ef = { '28423': [ 0x08, 0x29, 0x26, 0x10, 0x21, 0x43, 0x65, 0x87, 0x09 ],
	           '12258': [ 0x98, 0x94, 0x20, 0x00, 0x10, 0x00, 0x00, 0x00, 0x00, 0xf0 ] };
	let m = { timing: T, config: {},
		reader_card: { iccid: '8944500000000000001', imsi: '204083209110281' },
		uim: { request: (name, args, cb) => uloop.timer(1, () =>
			cb(null, { data: ef[sprintf('%d', args?.file?.file_id)] })) },
		dms: { request: (name, args, cb) => {
			push(asked, name);
			uloop.timer(1, () => cb(null, { imsi: '262019999999999', iccid: '89490299999999999', msisdn: '+4915100000000' }));
		} },
		at: { send: (cmd, cb) => { push(sent, cmd); cb(null, { lines: [ '262018888888888' ] }); } } };

	sim.read_identity(m, (id) => {
		eq([ id.imsi, id.iccid ], [ '204083209110281', '8944500000000000001' ],
			'identity-reader: the published IMSI and ICCID, a consistent pair');
		eq(index(asked, 'GET_IMSI'), -1, 'identity-reader: the DMS IMSI cache is not asked');
		eq(index(sent, 'AT+CIMI'), -1, 'identity-reader: nor AT+CIMI');
		eq(id.msisdn, null, 'identity-reader: no MSISDN — the local card\'s would not belong to this pair');
		next();
	});
});

// a PARTIAL publication (the plugin knows the ICCID, not yet the IMSI): the
// unknown field stays null, never the local card's
scenario('identity: a reader card known only by its ICCID leaves the IMSI null', (next) => {
	let ef = { '28423': [ 0x08, 0x29, 0x26, 0x10, 0x21, 0x43, 0x65, 0x87, 0x09 ] };
	let m = { timing: T, config: {},
		reader_card: { iccid: '8944500000000000001', imsi: null },
		uim: { request: (name, args, cb) => uloop.timer(1, () =>
			cb(null, { data: ef[sprintf('%d', args?.file?.file_id)] })) } };

	sim.read_identity(m, (id) => {
		eq([ id.imsi, id.iccid ], [ null, '8944500000000000001' ],
			'identity-reader-partial: no local IMSI beside the reader ICCID');
		next();
	});
});

// ...and with nothing published the local card is read as before (the
// fixture above is a real local card): the reader path changes nothing else
scenario('identity: no reader card, the local card as before', (next) => {
	let ef = { '28423': [ 0x08, 0x29, 0x26, 0x10, 0x21, 0x43, 0x65, 0x87, 0x09 ] };
	let m = { timing: T, config: {},
		uim: { request: (name, args, cb) => uloop.timer(1, () =>
			cb(null, { data: ef[sprintf('%d', args?.file?.file_id)] })) } };

	sim.read_identity(m, (id) => {
		eq(id.imsi, '262011234567890', 'identity-local: the IMSI from EF_IMSI');
		next();
	});
});

// the unlock reports a card the plugin published when the modem's UIM has no
// application of its own — and enters no PIN for it
scenario('uim: a reader card with no local application unlocks as that card', (next) => {
	let calls = [];
	let m = { timing: T, config: { pincode: '1234' }, _gen: 1,
		reader_card: { iccid: '8944500000000000001', imsi: null },
		uim: mkclient({ GET_CARD_STATUS: { card_status: { cards: [] } } }, calls) };

	sim.unlock(m, (err, st) => {
		eq(err, null, 'unlock-reader: no error');
		eq(st?.status, 'ok (remote reader card)', 'unlock-reader: the reader card stands in');
		eq(m._no_card, true, 'unlock-reader: the slot-local reads are off for it');
		eq(calls, [], 'unlock-reader: no request to the local card at all, no VERIFY_PIN');
		next();
	});
});

// ...and when the UIM still lists the LOCAL card's application, wanting its
// PIN (RG502Q + Pixel SAP, 2026-11-05): that card is not the one the modem
// runs on, so no VERIFY_PIN goes to it
scenario('uim: a reader card wins over a local application that wants a PIN', (next) => {
	let calls = [];
	let m = { timing: T, config: { pincode: '1234' }, _gen: 1,
		reader_card: { iccid: '8944500000000000001', imsi: null },
		uim: mkclient({ GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_PIN1_OR_UPIN_PIN_REQUIRED, 3) } }, calls) };

	sim.unlock(m, (err, st) => {
		eq([ err, st?.status ], [ null, 'ok (remote reader card)' ], 'unlock-reader-local: the reader card stands in');
		eq(calls, [], 'unlock-reader-local: no VERIFY_PIN to the local card, no request at all');
		next();
	});
});

// ...nor does a failing local status read stop it: the reader card is not in
// the slots that status describes
scenario('uim: a reader card unlocks without asking the local status', (next) => {
	let calls = [];
	let m = { timing: T, config: {}, _gen: 1,
		reader_card: { iccid: null, imsi: null },
		uim: mkclient({ GET_CARD_STATUS: { __err: { error: 'qmi', code: 3 } } }, calls) };

	sim.unlock(m, (err, st) => {
		eq([ err, st?.status, calls ], [ null, 'ok (remote reader card)', [] ],
			'unlock-reader-nostatus: synthesized before any request');
		next();
	});
});

// --- PUK unblock chain (sim.unblock_puk) --------------------------------------

// UIM UNBLOCK_PIN succeeds -> done, no fallback
scenario('puk: uim unblock ok', (next) => {
	let calls = [];
	let m = { timing: T, config: {}, uim: mkclient({
		UNBLOCK_PIN: { retries: { verify: 3, unblock: 9 } },
	}, calls), at: { send: () => ok(false, 'puk-uim: AT must not be touched') } };

	sim.unblock_puk(m, '12345678', '4321', (err, res) => {
		eq(err, null, 'puk-uim: no error');
		eq(res.via, 'uim', 'puk-uim: via uim');
		eq(calls, [ 'UNBLOCK_PIN' ], 'puk-uim: single request');
		next();
	});
});

// UIM transport rejection (NotSupported 94 — card untouched) -> falls to AT
scenario('puk: uim transport-reject falls through to AT', (next) => {
	let at_cmds = [];
	let m = { timing: T, config: {},
		uim: mkclient({ UNBLOCK_PIN: { __err: { error: 'qmi', code: 94 } } }, []),
		at: { send: (cmd, cb) => { push(at_cmds, cmd); cb(null, { lines: [ 'OK' ] }); } } };

	sim.unblock_puk(m, '12345678', '4321', (err, res) => {
		eq(err, null, 'puk-fallback: no error');
		eq(res.via, 'at', 'puk-fallback: via at');
		eq(at_cmds, [ 'AT+CPIN="12345678","4321"' ], 'puk-fallback: CPIN puk+newpin form');
		next();
	});
});

// UIM says wrong PUK (IncorrectPin 12 — an unblock retry was CONSUMED):
// terminal, the chain must NOT re-try the PUK over AT
scenario('puk: wrong puk is terminal, never retried on AT', (next) => {
	let m = { timing: T, config: {},
		uim: mkclient({ UNBLOCK_PIN: { __err: { error: 'qmi', code: 12 } } }, []),
		at: { send: () => ok(false, 'puk-wrong: AT retry would burn a PUK attempt') } };

	sim.unblock_puk(m, '00000000', '4321', (err) => {
		eq(err.error, 'qmi', 'puk-wrong: error surfaced');
		next();
	});
});

// no transport at all -> clean error
scenario('puk: no transport -> clean error', (next) => {
	sim.unblock_puk({ timing: T, config: {} }, '12345678', '4321', (err) => {
		eq(err.error, 'no_sim_transport', 'puk-none: clean error');
		next();
	});
});

// --- the cached APDU transport outlives its client ---------------------------
// A modem re-initialising has torn its clients down while `_apdu_be` still
// names one. An eSIM session in that window (an IPA's poll) dereferenced the
// missing client and killed the daemon (EG25-G, 2026-10-01). Every entry point
// must answer an error instead.
scenario('apdu: a cached transport whose client is gone is an error, not a crash', (next) => {
	for (let be in [ 'qmi', 'mbim', 'at' ]) {
		let m = { timing: T, config: {}, _apdu_be: be, uim: null, mbim_uicc: null, at: null };
		let r = {};

		sim.apdu_open(m, 1, sim.ISDR_AID, (err, ch) => { r.open = err?.error; });
		sim.apdu_send(m, 1, 1, '80E2910003BF2000', (err, v) => { r.send = err?.error; });
		sim.apdu_close(m, 1, 1, (err) => { r.close = err?.error; });

		eq(r, { open: 'no_apdu_channel', send: 'no_apdu_channel', close: 'no_apdu_channel' },
			sprintf('apdu: cached %s without its client -> no_apdu_channel everywhere', be));
	}

	next();
});

// --- which IPA runs the card (sim.fci_iot_info / card_euicc_info) -----------
// The FCI of the ISD-R as an SGP.32 IoT eUICC with an IPAe answered it
// (EG25-G, 2026-10-01), and the same without the IoT template (SGP.22).
const FCI_IOT = '6f648410a0000005591010ffffffff8900000100a543733d06072a864886fc6b01600b06092a864886fc6b020202630906072a864886fc6b036400650a06082a864886fc6b0504660c060a2b060104012a026e01039f6501ffe0058203020500e104800206c0';
const FCI_22  = '6f5e8410a0000005591010ffffffff8900000100a543733d06072a864886fc6b01600b06092a864886fc6b020202630906072a864886fc6b036400650a06082a864886fc6b0504660c060a2b060104012a026e01039f6501ffe0058203020500';

eq(sim.fci_iot_info(FCI_IOT), { iot: true, ipae_supported: true, svn: '2.5.0' }, 'fci: SGP.32 template, IPAe supported, SGP.22 2.5.0');
eq(sim.fci_iot_info(FCI_22), { iot: false, ipae_supported: false, svn: '2.5.0' }, 'fci: an SGP.22 ISD-R has no IoT template');
eq(sim.fci_iot_info(''), null, 'fci: none to read');
eq(sim.fci_iot_info('6f0be104800206400000000000')?.ipae_supported, false,
	'fci: IoT template without the ipaeSupported bit');

function hex_to_bytes(h)
{
	let out = [];
	for (let i = 0; i < length(h); i += 2)
		push(out, hex(substr(h, i, 2)));
	return out;
}

function ipae_modem(fci, store_sw, sent)
{
	let m = { timing: T, config: {}, _gen: 1 };

	m.uim = mkclient({
		OPEN_LOGICAL_CHANNEL: { channel_id: 1, select_response: hex_to_bytes(fci) },
		SEND_APDU: (args, cb) => cb(null, { response: hex_to_bytes(store_sw) }),
		LOGICAL_CHANNEL: {},
	}, sent);

	return m;
}

scenario('ipae: ES10 refused on an IPAe-capable card -> its IPAe is in charge', (next) => {
	let sent = [], got = {};

	sim.card_euicc_info(ipae_modem(FCI_IOT, '6985', sent), (v) => { got.refused = v?.ipa; });
	sim.card_euicc_info(ipae_modem(FCI_IOT, 'bf20039000', []), (v) => { got.answered = v?.ipa; });
	sim.card_euicc_info(ipae_modem(FCI_22, '9000', []), (v) => { got.sgp22 = v?.sgp32; });

	eq(got, { refused: 'ipae', answered: 'ipad', sgp22: false },
		'ipae: 6985 = IPAe, an answer = IPAd, no IoT template = not SGP.32');

	let info = null;
	sim.card_euicc_info(ipae_modem(FCI_IOT, '6985', []), (v) => { info = v; });
	eq(info, { sgp32: true, ipae_supported: true, svn: '2.5.0', ipa: 'ipae' },
		'ipae: the whole answer for the status page');
	ok(index(sent, 'LOGICAL_CHANNEL') >= 0, 'ipae: the channel is closed again');
	next();
});

// An IDEMIA card serves ES10 only once the device declared an IPAd with
// TERMINAL CAPABILITY tag 84 (HW-seen behind an RG502Q, 2026-11-11): the card
// below answers 6985 until it has seen that declaration on the basic channel.
// `denied` models an EG25-G (HW-seen 2026-11-11): QMI refuses the basic
// channel with ACCESS_DENIED, and its AT port carries the same APDU through.
function tc_modem(ipa, tc_sw, denied)
{
	let m = { timing: T, config: { ipa_mode: ipa }, _gen: 1, apdus: [], at_cmds: [] };
	let declared = false;

	if (denied)
		m.at = { send: (cmd, cb) => {
			push(m.at_cmds, cmd);

			if (index(cmd, 'AT+CSIM=') != 0)
				return cb({ error: 'ERROR' }, null);

			declared = (tc_sw == '9000');
			cb(null, { lines: [ sprintf('+CSIM: 4,"%s"', uc(tc_sw)) ] });
		} };

	m.uim = mkclient({
		OPEN_LOGICAL_CHANNEL: { channel_id: 1, select_response: hex_to_bytes(FCI_IOT) },
		SEND_APDU: (args, cb) => {
			let h = lc(join('', map(args.apdu, (b) => sprintf('%02x', b))));

			push(m.apdus, { channel: args.channel_id, apdu: h });

			if (substr(h, 0, 4) == '80aa' && denied)
				return cb({ error: 'qmi', result: 1, code: 82 }, null);

			if (substr(h, 0, 4) == '80aa') {
				declared = (tc_sw == '9000');
				return cb(null, { response: hex_to_bytes(tc_sw) });
			}

			cb(null, { response: hex_to_bytes(declared ? 'bf20039000' : '6985') });
		},
		LOGICAL_CHANNEL: {},
	}, []);

	return m;
}

scenario('ipad: option ipa_mode declares the IPAd before the ISD-R open, then ES10 answers', (next) => {
	let got = {};
	let on = tc_modem('ipad', '9000');
	let off = tc_modem(null, '9000');

	sim.card_euicc_info(on, (v) => { got.on = v?.ipa; });
	sim.card_euicc_info(off, (v) => { got.off = v?.ipa; });

	eq(got, { on: 'ipad', off: 'ipae' }, 'ipad: declared -> IPAd; not asked for -> the card keeps its IPAe');
	eq(on.apdus[0], { channel: null, apdu: '80aa000005a903840101' },
		'ipad: TERMINAL CAPABILITY A9 { 84 01 01 } first, on the basic channel');
	eq(length(filter(off.apdus, (a) => substr(a.apdu, 0, 4) == '80aa')), 0,
		'ipad: nothing declared without the option');

	sim.card_euicc_info(on, () => null);
	eq(length(filter(on.apdus, (a) => substr(a.apdu, 0, 4) == '80aa')), 2,
		'ipad: declared again before every ISD-R open (a card reset in between drops it)');

	let refused = tc_modem('ipad', '6d00');
	sim.card_euicc_info(refused, (v) => { got.refused = v?.ipa; });
	eq(got.refused, 'ipae', 'ipad: a refused declaration still opens the ISD-R and reports what the card runs');

	// QMI refusing the basic channel: the AT port takes the declaration
	let eg25 = tc_modem('ipad', '9000', true);
	sim.card_euicc_info(eg25, (v) => { got.eg25 = v?.ipa; });
	eq([ got.eg25, eg25.at_cmds ], [ 'ipad', [ 'AT+CSIM=20,"80AA000005A903840101"' ] ],
		'ipad: a modem that denies the QMI basic channel declares over AT+CSIM instead');

	// AT: the declaration goes out as AT+CSIM, ahead of the CCHO
	let cmds = [];
	let at = { config: { ipa_mode: 'ipad' }, _apdu_be: 'at', at: { send: (cmd, cb) => {
		push(cmds, cmd);
		if (index(cmd, 'AT+CSIM') == 0)
			return cb(null, { lines: [ '+CSIM: 4,"9000"' ] });
		cb({ error: 'ERROR' }, null);
	} } };

	sim.apdu_open(at, 1, sim.ISDR_AID, () => null);
	eq(cmds[0], 'AT+CSIM=20,"80AA000005A903840101"', 'ipad: AT path declares with AT+CSIM');
	ok(index(cmds[1] ?? '', 'AT+CCHO=') == 0, 'ipad: then opens the ISD-R');

	cmds = [];
	sim.apdu_open(at, 1, 'a0000000871002', () => null);
	ok(index(cmds[0] ?? '', 'AT+CCHO=') == 0, 'ipad: not before an open of another application');
	next();
});

// --- a card re-initialisation that never ends (sim.refresh_fallback) --------
// An eSIM profile enable by somebody else's LPA: the card announces it and goes
// quiet. The fallback applies what the eSIM bridge applies after its own
// enable — power-cycle, unlock, reapply — and nothing when the bridge (or the
// END) got there first.

function refresh_modem(sent)
{
	let m = { timing: T, config: {}, _gen: 1 };

	m.uim = mkclient({
		GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_READY, 3) },
	}, sent);

	return m;
}

function refresh_fb(m, reapplied, logs)
{
	return sim.refresh_fallback(m, {
		log: (lvl, msg) => push(logs ?? [], msg),
		reapply: () => push(reapplied, true),
		alive: () => m._gen == 1,
		end_ms: 5, apply_ms: 1,
	});
}

scenario('refresh fallback: an announcement with no end is applied like an eSIM switch', (next) => {
	let sent = [], reapplied = [], logs = [];
	let m = refresh_modem(sent);
	let fb = refresh_fb(m, reapplied, logs);

	fb.arm('refresh (mode 0) started');

	uloop.timer(40, () => {
		eq(slice(sent, 0, 2), [ 'POWER_OFF_SIM', 'POWER_ON_SIM' ],
			'refresh fallback: the card is power-cycled');
		ok(index(sent, 'GET_CARD_STATUS') > 1, 'refresh fallback: then unlocked (card status read after power-on)');
		eq(length(reapplied), 1, 'refresh fallback: and re-read once');
		ok(length(filter(logs, (l) => index(l, 'did not complete') >= 0)) == 1,
			'refresh fallback: the log says why the card was reset');
		next();
	});
});

scenario('refresh fallback: an END in time leaves the card alone', (next) => {
	let sent = [], reapplied = [];
	let m = refresh_modem(sent);
	let fb = refresh_fb(m, reapplied);

	fb.arm('refresh (mode 0) started');
	fb.end();

	uloop.timer(20, () => {
		eq(sent, [], 'refresh fallback: no reset after the END arrived');
		eq(length(reapplied), 0, 'refresh fallback: the END path re-reads, not the fallback');
		next();
	});
});

// the eSIM bridge power-cycles right after its own enable: the refresh is
// theirs, and a second reset would only cut the new session again
scenario('refresh fallback: a reset by somebody else after the start wins', (next) => {
	let sent = [], reapplied = [];
	let m = refresh_modem(sent);
	let fb = refresh_fb(m, reapplied);

	fb.arm('refresh (mode 0) started');
	m._sim_power_cycled_at = time() + 1;   // "after the start", whole seconds

	uloop.timer(20, () => {
		eq(sent, [], 'refresh fallback: nothing applied over the bridge');
		eq(length(reapplied), 0, 'refresh fallback: no second re-read');
		next();
	});
});

// a power-cycle re-initialises the card, which announces itself again: arming
// on that echo would make every reset arm the next one
scenario('refresh fallback: the echo of a recent reset does not arm', (next) => {
	let sent = [], reapplied = [];
	let m = refresh_modem(sent);
	let fb = refresh_fb(m, reapplied);

	m._sim_power_cycled_at = time();
	fb.arm('refresh (mode 0) started');

	uloop.timer(20, () => {
		eq(sent, [], 'refresh fallback: no reset on the echo');
		next();
	});
});

scenario('refresh fallback: an END with failure applies at once', (next) => {
	let sent = [], reapplied = [];
	let m = refresh_modem(sent);
	let fb = sim.refresh_fallback(m, {
		log: (lvl, msg) => null, reapply: () => push(reapplied, true),
		alive: () => true, end_ms: 60000, apply_ms: 1,
	});

	fb.arm('refresh (mode 0) started');
	fb.fire();

	uloop.timer(20, () => {
		eq(slice(sent, 0, 2), [ 'POWER_OFF_SIM', 'POWER_ON_SIM' ],
			'refresh fallback: applied without waiting out end_ms');
		eq(length(reapplied), 1, 'refresh fallback: and re-read');
		fb.disarm();
		next();
	});
});

scenario('refresh fallback: a modem torn down meanwhile is left alone', (next) => {
	let sent = [], reapplied = [];
	let m = refresh_modem(sent);
	let fb = refresh_fb(m, reapplied);

	fb.arm('refresh (mode 0) started');
	m._gen = 2;

	uloop.timer(20, () => {
		eq(sent, [], 'refresh fallback: no reset for a modem that went away');
		next();
	});
});

// QMI: what arms it. FCN rewrites files under running applications and sends
// its END; only the re-initialising modes arm.
scenario('refresh: QMI START arms for a reset mode, not for FCN', (next) => {
	let sent = [], reapplied = [];
	let m = refresh_modem(sent);
	let disarm = sim.install_refresh(m, m.uim, {
		log: (lvl, msg) => null, reapply: () => push(reapplied, true),
		end_ms: 5, apply_ms: 1,
	});

	eq(sent, [ 'REFRESH_REGISTER_ALL' ], 'refresh: registered for refresh indications');

	m.uim._ind.REFRESH_IND({ event: { stage: uimmod.REFRESH_STAGE_START,
		mode: uimmod.REFRESH_MODE_FCN, session_type: 0 } });

	uloop.timer(20, () => {
		eq(sent, [ 'REFRESH_REGISTER_ALL' ], 'refresh: FCN start arms nothing');

		m.uim._ind.REFRESH_IND({ event: { stage: uimmod.REFRESH_STAGE_START,
			mode: uimmod.REFRESH_MODE_RESET, session_type: 0 } });

		uloop.timer(40, () => {
			eq(slice(sent, 1, 3), [ 'POWER_OFF_SIM', 'POWER_ON_SIM' ],
				'refresh: a RESET start with no end power-cycles the card');
			eq(length(reapplied), 1, 'refresh: and re-reads it');

			// END_SUCCESS keeps its own direct re-read
			m.uim._ind.REFRESH_IND({ event: { stage: uimmod.REFRESH_STAGE_END_SUCCESS,
				mode: uimmod.REFRESH_MODE_RESET, session_type: 0 } });
			eq(length(reapplied), 2, 'refresh: END_SUCCESS re-reads directly');
			disarm();
			next();
		});
	});
});

// --- drive -------------------------------------------------------------------

uloop.timer(1, run_next);
uloop.run();

ok(all_done, 'all scenarios completed (no silent uloop unwind)');
eq(idx, length(scenarios), 'every scenario ran');

// --- EF_FPLMN codec (forbidden-PLMN list, 3 bytes/entry, no AcT) -------------
// 262/02 = 62 F2 20 ; 234/07 = 32 F4 70 (2-digit MNC -> MNC3 nibble = F); 0xFF pad
eq(sim.decode_fplmn([ 0x62, 0xF2, 0x20, 0x32, 0xF4, 0x70, 0xFF, 0xFF, 0xFF ]),
	[ { mcc: '262', mnc: '02' }, { mcc: '234', mnc: '07' } ],
	'decode_fplmn: two 2-digit-MNC entries + pad');
// 3-digit MNC: 310/410 = 13 00 14 (octet2 = MNC3<<4 | MCC3)
eq(sim.decode_fplmn([ 0x13, 0x00, 0x14 ]), [ { mcc: '310', mnc: '410' } ],
	'decode_fplmn: 3-digit MNC');
eq(sim.decode_fplmn([ 0xFF, 0xFF, 0xFF ]), [], 'decode_fplmn: all-empty -> []');
eq(sim.decode_fplmn(null), [], 'decode_fplmn: null -> []');

// encode round-trips, padded to the 12-byte (4-slot) minimum
eq(sim.encode_fplmn([ { mcc: '262', mnc: '02' } ]),
	[ 0x62, 0xF2, 0x20, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF ],
	'encode_fplmn: one entry padded to 12 bytes');
eq(sim.encode_fplmn([ { mcc: '310', mnc: '410' } ], 3),
	[ 0x13, 0x00, 0x14 ], 'encode_fplmn: 3-digit MNC, no extra pad');
eq(sim.decode_fplmn(sim.encode_fplmn([ { mcc: '262', mnc: '02' }, { mcc: '234', mnc: '07' }, { mcc: '310', mnc: '410' } ])),
	[ { mcc: '262', mnc: '02' }, { mcc: '234', mnc: '07' }, { mcc: '310', mnc: '410' } ],
	'fplmn: encode->decode round-trip');
// malformed entries are skipped
eq(sim.encode_fplmn([ { mcc: '26', mnc: '02' }, { mcc: '262', mnc: '2' } ], 0), [],
	'encode_fplmn: drops short mcc / short mnc');

// --- AT APDU open: the T700 answers CCHO with a BARE session id (field-
// verified on the FM350-GL) — both response forms must parse
let mk_modem = (lines) => ({
	at: { send: (cmd, cb) => cb(null, { lines: lines }) },
	_apdu_be: 'at',
});

// The probe note reaches the AT engine ONLY from the eUICC discovery
// (card_euicc_info): a plain SIM's bare ERROR there is an answer and logs at
// info, while an open for a real eSIM operation keeps warning
// (ddimension/wwand#51).
{
	let seen = [];
	let probe_modem = {
		at: { send: (cmd, cb, o) => { push(seen, o?.probe); cb({ error: 'ERROR' }, null); } },
		_apdu_be: 'at',
	};

	sim.card_euicc_info(probe_modem, () => null);
	sim.apdu_open(probe_modem, 1, sim.ISDR_AID, () => null);
	eq(seen, [ 'no eUICC answered on this card', null ],
		'apdu_open: the probe note comes from the discovery only, not from a plain open');
}

// A discovery open is not a channel fault: on a plain SIM every backend
// refuses the ISD-R, and those refusals must not reach the recovery ladder's
// protocol-error counter (ddimension/wwand#51, RM520N: MBIM UICC SelectFailed
// and QMI OPEN_LOGICAL_CHANNEL counted at every start). The backend choice
// probes MBIM and QMI with no_recovery; the eUICC discovery's own open does
// too, a real open does not.
{
	let mopts = [], qopts = [];
	let m = {
		mbim_uicc: { open: (aid, cb, o) => { push(mopts, o?.no_recovery ?? false); cb({ error: 'mbim', status: 2269315074 }, null); },
		             close: (c, cb) => cb() },
		uim: { request: (name, args, cb, o) => { push(qopts, o?.no_recovery ?? false); cb({ error: 'qmi', code: 1 }, null); } },
		at: null,
	};

	sim.apdu_open(m, 1, sim.ISDR_AID, () => null);
	// QMI is asked twice: the logical channel, then SEND_APDU alone
	eq([ mopts, qopts ], [ [ true ], [ true, true ] ],
		'apdu backend choice: the MBIM and QMI ISD-R probes do not vote on the channel');

	let m2 = { mbim_uicc: { open: (aid, cb, o) => { push(mopts, o?.no_recovery ?? false); cb({ error: 'mbim', status: 2 }, null); } },
	           _apdu_be: 'mbim' };
	mopts = [];
	sim.card_euicc_info(m2, () => null);
	sim.apdu_open(m2, 1, sim.ISDR_AID, () => null);
	eq(mopts, [ true, false ], 'apdu_open: the eUICC discovery open is no_recovery, a real open is not');
}

// A card that ANSWERED the ISD-R open — with a no — is a final answer; a
// transport that could not ask is not (ddimension/wwand#57: an EG12-EA with a
// plain SIM logged the refusal at every retry). The daemon retries only the
// second kind.
{
	let got = [];
	let ask = (err) => sim.card_euicc_info({ at: { send: (cmd, cb) => cb(err, null) }, _apdu_be: 'at' },
		(info, final) => push(got, [ info, final ]));

	ask({ error: 'ERROR' });
	ask({ error: 'cme', code: '3' });
	ask({ error: 'timeout' });
	eq(got, [ [ null, true ], [ null, true ], [ null, false ] ],
		'euicc info: a refused open is final, a timeout is not');

	// over QMI: an error answer is final unless it describes the moment
	let qgot = [];
	let qask = (code) => sim.card_euicc_info({ uim: { request: (n, a, cb) => cb({ error: 'qmi', code: code }, null) },
	                                           _apdu_be: 'qmi' }, (info, final) => push(qgot, final));

	qask(80);   // SIM_FILE_NOT_FOUND: no such application
	qask(3);    // INTERNAL
	qask(52);   // DEVICE_NOT_READY
	eq(qgot, [ true, false, false ], 'euicc info: QMI not-found is final, INTERNAL / not-ready are not');
}

// SEND_APDU alone: a firmware without the QMI logical channel messages and
// without CCHO on its AT port (Huawei E392, HW-measured 2026-11-19). The
// channel is opened, selected and closed with the card's own commands.
{
	let h2a = (h) => map(match(h, /../g), (x) => hex(x[0]));
	let a2h = (a) => join('', map(a, (b) => sprintf('%02x', b)));
	// a card: MANAGE CHANNEL gives channel 2, the USIM answers 61xx then its
	// FCP, an unknown application 6a82
	let mk = (extra) => {
		let m = { sent: [], at_cmds: [], olc_asked: [], olc_closed: [], ...extra };

		m.uim = { request: (name, args, cb) => {
			// the UIM logical channel: absent on the E392 (asked first since
			// wwand-ims#4), present where `olc` is set
			if (name == 'OPEN_LOGICAL_CHANNEL') {
				push(m.olc_asked, a2h(args.aid));
				return m.olc ? cb(null, { channel_id: 5, select_response: h2a('6201bb') })
				             : cb({ error: 'qmi', code: 71 }, null);
			}

			if (name == 'LOGICAL_CHANNEL') {
				push(m.olc_closed, args.channel_id);
				return cb(null, {});
			}

			let a = a2h(args.apdu);

			push(m.sent, [ name, args.channel_id ?? null, a ]);
			if (m.deny)
				return cb({ error: 'qmi', code: 82 }, null);

			let r = (a == '0070000001') ? '029000'
				: (a == '02a4040407a0000000871002') ? '6103'
				: (a == '02c0000003') ? '6201aa9000'
				: (substr(a, 2, 4) == 'a404') ? '6a82'
				: '9000';

			cb(null, { response: h2a(r) });
		} };
		m.at = { send: (cmd, cb) => { push(m.at_cmds, cmd); cb({ error: 'ERROR' }, null); } };
		return m;
	};

	// the AT port has no CCHO: a real open goes on over SEND_APDU, and stays there
	let m = mk({ _apdu_be: 'at' }), got = {};

	sim.apdu_open(m, 1, 'A0000000871002', (err, ch) => { got.open = err ?? ch; });
	eq(got.open, { channel: 2, select_response: '6201aa' }, 'qmi_apdu: MANAGE CHANNEL, SELECT by AID, GET RESPONSE');
	eq(m.sent, [ [ 'SEND_APDU', null, '0070000001' ], [ 'SEND_APDU', null, '02a4040407a0000000871002' ],
	             [ 'SEND_APDU', null, '02c0000003' ] ], 'qmi_apdu: no QMI channel id, the channel is in the CLA');
	eq(m._apdu_be, 'qmi_apdu', 'qmi_apdu: the transport that worked stays');
	m.sent = [];
	sim.apdu_send(m, 1, 2, '0288008122' + '00', (err, r) => { got.send = err ?? r; });
	sim.apdu_send(m, 1, 2, '00c0000010', () => null);
	sim.apdu_send(m, 1, 2, '80e2910000', () => null);
	eq([ got.send, map(m.sent, (x) => x[2]) ], [ '9000', [ '028800812200', '02c0000010', '82e2910000' ] ],
		'qmi_apdu: send passes the APDU, and puts the channel into a CLA that has none');
	m.sent = [];
	sim.apdu_close(m, 1, 2, (err) => { got.close = err; });
	eq([ got.close, m.sent ], [ null, [ [ 'SEND_APDU', null, '0070800200' ] ] ], 'qmi_apdu: MANAGE CHANNEL closes');
	m.at_cmds = [];
	sim.apdu_open(m, 1, 'A0000000871002', () => null);
	eq(m.at_cmds, [], 'qmi_apdu: the next open does not ask the AT port again');

	// an application that is not on the card: the channel is closed again, the AT answer is reported
	m = mk({ _apdu_be: 'at' });
	sim.apdu_open(m, 1, 'A0000000871004', (err, ch) => { got.none = err; });
	eq([ got.none, m._apdu_be, m.sent[2] ], [ { error: 'ERROR' }, 'at', [ 'SEND_APDU', null, '0070800200' ] ],
		'qmi_apdu: a refused SELECT closes the channel and leaves the transport as it was');

	// the eUICC discovery open is not retried (a plain SIM refuses it on every modem)
	m = mk({ _apdu_be: 'at' });
	sim.apdu_open(m, 1, sim.ISDR_AID, () => null, { probe: 'no eUICC' });
	eq(m.sent, [], 'qmi_apdu: the discovery open stays on AT');

	// a port that has opened a channel before is not second-guessed
	m = mk({ _apdu_be: 'at', _at_ccho_ok: true });
	sim.apdu_open(m, 1, 'A0000000871002', (err) => { got.proven = err; });
	eq([ got.proven, m.sent ], [ { error: 'ERROR' }, [] ], 'qmi_apdu: not behind an AT port that opens channels');

	// the AT port has no CCHO, but QMI UIM opens the real AID (the discovery
	// probed it with the ISD-R only): the UIM channel, before SEND_APDU
	m = mk({ _apdu_be: 'at', olc: true });
	sim.apdu_open(m, 1, 'A0000000871002', (err, ch) => { got.olc = err ?? ch; });
	eq([ got.olc, m._apdu_be, m.olc_asked, m.sent ],
	   [ { channel: 5, select_response: '6201bb' }, 'qmi', [ 'a0000000871002' ], [] ],
	   'uim channel: a refused CCHO opens the AID over QMI UIM, and that transport stays');
	sim.apdu_send(m, 1, 5, '00b0000010', (err, r) => { got.olc_send = err ?? r; });
	sim.apdu_close(m, 1, 5, (err) => { got.olc_close = err; });
	eq([ got.olc_send, m.sent[0]?.[1], got.olc_close, m.olc_closed, m.at_cmds ],
	   [ '9000', 5, null, [ 5 ], [ 'AT+CCHO="A0000000871002"' ] ],
	   'uim channel: send and close go over that channel id, not the AT port');

	// a modem that denies SEND_APDU without a channel (EG25-G): the AT error stands
	m = mk({ _apdu_be: 'at', deny: true });
	sim.apdu_open(m, 1, 'A0000000871002', (err) => { got.denied = err; });
	eq([ got.denied, m._apdu_be ], [ { error: 'ERROR' }, 'at' ], 'qmi_apdu: a modem that denies it keeps the AT answer');
}

// T=0 over a pass-through transport: send fetches a 61xx answer with GET
// RESPONSE (and re-sends a case 2 command on 6Cxx), so the caller gets the
// whole answer — the RG650E answered GetEUICCInfo2 over CGLA with a bare 618b
// (HW-observed 2026-11-22, ddimension/wwand#98)
{
	let h2a = (h) => map(match(h, /../g), (x) => hex(x[0]));
	let a2h = (a) => join('', map(a, (b) => sprintf('%02x', b)));
	// AT: the card answers in pieces, 61xx in between
	let cmds = [];
	let answers = {
		'80E2910003BF2200': '6104',
		'80C0000004': 'bf2281026102',
		'80C0000002': '01029000',
		'00B0000010': '6c08',
		'00B0000008': '1122334455667788' + '9000',
		'80E2910003BF5500': '6985',
	};
	let at = { _apdu_be: 'at', at: { send: (cmd, cb) => {
		push(cmds, cmd);
		let m = match(cmd, /AT\+CGLA=1,[0-9]+,"([0-9A-F]+)"/);
		let r = m ? answers[m[1]] : null;

		if (r == null)
			return cb({ error: 'ERROR' }, null);
		cb(null, { lines: [ sprintf('+CGLA: %d,"%s"', length(r), r) ] });
	} } };
	let got = {};

	sim.apdu_send(at, 1, 1, '80E2910003BF2200', (e, v) => { got.info = e ?? v; });
	eq(got.info, 'bf228102' + '0102' + '9000', 't0 at: two GET RESPONSE rounds, the data joined, the last SW');
	eq(cmds, [ 'AT+CGLA=1,16,"80E2910003BF2200"', 'AT+CGLA=1,10,"80C0000004"', 'AT+CGLA=1,10,"80C0000002"' ],
		't0 at: GET RESPONSE on the same channel, in the class of the command it continues (80, ES10), Le from the 61xx');
	sim.apdu_send(at, 1, 1, '00B0000010', (e, v) => { got.wrong_le = e ?? v; });
	eq(got.wrong_le, '1122334455667788' + '9000', 't0 at: 6Cxx re-sends a case 2 command with Le = xx');
	sim.apdu_send(at, 1, 1, '80E2910003BF5500', (e, v) => { got.refused = e ?? v; });
	eq(got.refused, '6985', 't0 at: an error status word is passed through untouched');

	// a transport error in the middle is an error, never a truncated answer
	answers['80C0000004'] = null;
	sim.apdu_send(at, 1, 1, '80E2910003BF2200', (e, v) => { got.broken = e ?? v; });
	eq(got.broken, { error: 'ERROR' }, 't0 at: a failed GET RESPONSE fails the send');

	// a card that never stops saying 61xx is cut off, not followed forever
	answers['80C0000004'] = '6104';
	sim.apdu_send(at, 1, 1, '80E2910003BF2200', (e, v) => { got.endless = e?.error ?? v; });
	eq(got.endless, 'apdu_chain', 't0 at: an endless 61xx chain stops with an error');

	// QMI SEND_APDU alone: the same, the channel in the CLA of both
	let sent = [];
	let q = { _apdu_be: 'qmi_apdu', uim: { request: (name, args, cb) => {
		let a = a2h(args.apdu);

		push(sent, a);
		cb(null, { response: h2a(a == '82e2910003bf2200' ? '6103' : a == '82c0000003' ? 'aabbcc9000' : '6d00') });
	} } };

	// channel 4 and up: a further CLA of the same family, for the command and its GET RESPONSE
	sent = [];
	sim.apdu_send(q, 1, 5, '80e2910003bf2200', () => null);
	sim.apdu_send(q, 1, 4, '00b0000010', () => null);
	eq(sent, [ 'c1e2910003bf2200', '40b0000010' ], 't0 qmi_apdu: channel 5 -> C1 (proprietary), channel 4 -> 40 (interindustry)');
	sent = [];
	sim.apdu_send(q, 1, 5, '0cb0000010', () => null);
	sim.apdu_send(q, 1, 5, '8ce2910003bf2200', () => null);
	eq(sent, [ '61b0000010', 'e1e2910003bf2200' ], 't0 qmi_apdu: secure messaging survives the further CLA (0C -> 61, 8C -> E1)');
	sent = [];
	sim.apdu_send(q, 1, 2, '80e2910003bf2200', (e, v) => { got.qmi = e ?? v; });
	eq([ got.qmi, sent ], [ 'aabbcc9000', [ '82e2910003bf2200', '82c0000003' ] ], 't0 qmi_apdu: GET RESPONSE chained, proprietary class kept, channel in the CLA');

	// the modem's own logical channel: the EG25-G's QMI UIM hands back a bare
	// 61xx (HW-seen 2026-11-23), so it is chained there too, on the channel id
	let native = [];
	let n = { _apdu_be: 'qmi', uim: { request: (name, args, cb) => {
		let a = a2h(args.apdu);

		push(native, [ args.channel_id, a ]);
		cb(null, { response: h2a(a == '81e2910003bf5500' ? '6102' : a == '81c0000002' ? 'bf559000' : '6d00') });
	} } };

	sim.apdu_send(n, 1, 1, '81e2910003bf5500', (e, v) => { got.native = e ?? v; });
	eq([ got.native, native ], [ 'bf559000', [ [ 1, '81e2910003bf5500' ], [ 1, '81c0000002' ] ] ],
		't0 native QMI UIM: a bare 61xx chained with GET RESPONSE on the same channel');

	// ...and a modem that chained by itself costs one request, as before
	native = [];
	n.uim.request = (name, args, cb) => { push(native, a2h(args.apdu)); cb(null, { response: h2a('bf559000') }); };
	sim.apdu_send(n, 1, 1, '81e2910003bf5500', (e, v) => { got.native = e ?? v; });
	eq([ got.native, length(native) ], [ 'bf559000', 1 ], 't0 native QMI UIM: an answer already complete is one request');

	// MBIM UICC the same way
	let mb = [];
	let u = { _apdu_be: 'mbim', mbim_uicc: { apdu: (ch, a, cb) => {
		push(mb, [ ch, a ]);
		cb(null, a == '81e2910003bf5500' ? '6102' : a == '81c0000002' ? 'bf559000' : '6d00');
	} } };

	sim.apdu_send(u, 1, 1, '81e2910003bf5500', (e, v) => { got.mbim = e ?? v; });
	eq([ got.mbim, mb ], [ 'bf559000', [ [ 1, '81e2910003bf5500' ], [ 1, '81c0000002' ] ] ],
		't0 MBIM UICC: a bare 61xx chained too');
}

// QMI logical channels address the LOGICAL slot: the eUICC in physical slot
// 2, active, is logical slot 1 — an RG650E answered NOT_SUPPORTED (94) to
// slot 2 and opened the ISD-R on slot 1 (HW-observed on 245, 2026-10-15).
{
	let asked = [];
	let mk = (extra) => ({
		uim: { request: (name, args, cb) => { push(asked, [ name, args.slot ]);
		                                      cb(null, { channel_id: 3, select_response: [] }); } },
		_apdu_be: 'qmi', ...extra,
	});
	let slots = [ { physical: 1, active: false, logical_slot: 1 },
	              { physical: 2, active: true,  logical_slot: 1 } ];

	sim.apdu_open(mk({ slots: slots }), 2, sim.ISDR_AID, () => null);
	sim.apdu_send(mk({ slots: slots }), 2, 3, '00A4040000', () => null);
	sim.apdu_close(mk({ slots: slots }), 2, 3, () => null);
	sim.apdu_open(mk({ active_slot: 2 }), 2, sim.ISDR_AID, () => null);   // no slot status: active = logical 1
	sim.apdu_open(mk({ slots: slots }), 1, sim.ISDR_AID, () => null);     // inactive: passed through, the modem refuses
	// a STALE slot list (read before the switch to slot 2) loses to the slot
	// the switch set — the case HW-hit on 245
	let stale = [ { physical: 1, active: true, logical_slot: 1 },
	              { physical: 2, active: false, logical_slot: 1 } ];
	sim.apdu_open(mk({ slots: stale, active_slot: 2 }), 2, sim.ISDR_AID, () => null);
	// two executors: physical 1 active as logical 2 — the list wins over
	// "the switched slot is logical 1"
	let dual = [ { physical: 1, active: true, logical_slot: 2 },
	             { physical: 2, active: true, logical_slot: 1 } ];
	sim.apdu_open(mk({ slots: dual, active_slot: 2 }), 1, sim.ISDR_AID, () => null);
	eq(asked, [ [ 'OPEN_LOGICAL_CHANNEL', 1 ], [ 'SEND_APDU', 1 ], [ 'LOGICAL_CHANNEL', 1 ],
	            [ 'OPEN_LOGICAL_CHANNEL', 1 ], [ 'OPEN_LOGICAL_CHANNEL', 1 ], [ 'OPEN_LOGICAL_CHANNEL', 1 ],
	            [ 'OPEN_LOGICAL_CHANNEL', 2 ] ],
		'uim slot: active physical 2 is logical 1 (stale list notwithstanding); a listed second executor keeps its logical 2');
}

sim.apdu_open(mk_modem([ '1' ]), 1, sim.ISDR_AID, (err, ch) => {
	eq(err, null, 'apdu_open: bare session id accepted');
	eq(ch?.channel, 1, 'apdu_open: channel parsed from the bare form');

	sim.apdu_open(mk_modem([ '+CCHO: 7' ]), 1, sim.ISDR_AID, (e2, ch2) => {
		eq(e2, null, 'apdu_open: prefixed form accepted');
		eq(ch2?.channel, 7, 'apdu_open: channel parsed from +CCHO');

		sim.apdu_open(mk_modem([ 'ERROR' ]), 1, sim.ISDR_AID, (e3, ch3) => {
			eq(e3?.error, 'no_channel', 'apdu_open: garbage response -> no_channel');
			eq(ch3, null, 'apdu_open: no channel on garbage');
		});
	});
});

// --- simops slot-switch cache clears (the ubus wrapper layer) -----------------
//
// A real switch must drop the cached eSIM/APDU backends + the once-per-object
// refresh gate + the stale surface data (the new slot may hold a different
// eUICC); an unchanged switch must keep them.
import * as simops from 'wwand/simops.uc';

let sw_reapplied = 0;
let sw_modem = {
	switch_slot: (p, cb) => cb(null, {}),   // pretend the switch succeeded
	_esim_be: 'at', _apdu_be: 'at',
	_esim_refreshed: true, esim_info: { eid: 'x' },
	// ...and the card that is about to leave
	sim_note: 'session closed: card removed', sim_busy: true, active_slot: 1,
	active_sim: { iccid: '8949000000000000001', pincode: '1234' }, _gen: 0,
	info: { iccid: '8949000000000000001', imsi: '262011111111111', msisdn: '+49' },
	reapply_sim: () => { sw_reapplied++; },
};
let sw_self = { modems: { m0: { modem: sw_modem } } };
let sw_deferred = null;

simops.install(sw_self, {
	log: () => null,
	check_modem: (ref, cb) => sw_self.modems[ref] ?? null,
	load_esim: () => null,
	// captured instead of armed: this file's uloop has already stopped by the
	// time these run, so the deferred re-read would otherwise be untestable
	defer: (ms, fn) => { sw_deferred = fn; },
});

sw_self.modem_sim_switch_slot('m0', 1, (err) => {
	eq(err, null, 'slot-clear: switch ok');
	ok(sw_modem._esim_be == null && sw_modem._apdu_be == null,
		'slot-clear: eSIM/APDU backends dropped');
	ok(sw_modem._esim_refreshed == null && sw_modem.esim_info == null,
		'slot-clear: refresh gate + surface dropped');

	// THE CARD ITSELF, which that list used to forget. Nothing re-reads these
	// on its own after a switch, so the status page kept showing the previous
	// SIM's identity and its parting "session closed" note — through a switch
	// back as well (ddimension/wwand#39, MassiPi on an NR7101, 2026-09-22).
	eq(sw_modem.sim_note, null, 'slot-clear: the old card\'s session note is dropped');
	eq(sw_modem.sim_busy, false, 'slot-clear: ...and its busy state');
	// ...and the slot it sat in gives way to the one switched TO: the switch
	// knows it, and the APDU layer maps physical to QMI-logical slots by it
	// (sim.uc uim_slot; the eSIM page found nothing on 245 without it)
	eq(sw_modem.active_slot, 1, 'slot-clear: the active slot is the one switched to');
	eq(sw_modem.info.iccid, null, 'slot-clear: ...and its ICCID');
	eq(sw_modem.info.imsi, null, 'slot-clear: ...and its IMSI');

	// THE MATCHED OVERRIDE GOES WITH THE CARD, and this is the one that can do
	// harm rather than merely mislead: effective_pincode prefers
	// active_sim.pincode over the modem's own (sim.uc:57-70), so a stale entry
	// would offer the OLD card's PIN to the new one and spend one of three
	// attempts on it.
	eq(sw_modem.active_sim, null, 'slot-clear: the old card\'s wwand_sim override is dropped');

	// the re-read is DEFERRED, never synchronous: on the AT backends the
	// switch ends in a reset that re-enumerates the modem
	eq(sw_reapplied, 0, 'slot-clear: the new card is not read inside the switch callback');
	ok(sw_deferred != null, 'slot-clear: ...it is armed for later');

	// a modem REPLACED underneath us (AT/CFUN re-enumeration) — the new object
	// runs its own init chain, and this timer must not talk to the old one
	let sw_other = { reapply_sim: () => { sw_reapplied += 100; } };
	sw_self.modems.m0.modem = sw_other;
	sw_deferred();
	eq(sw_reapplied, 0, 'slot-clear: a replaced modem suppresses the deferred read');

	// ...and the same object torn down and restarted by ordinary recovery,
	// which identity alone cannot see (modem_common make_fail); `_gen` is the
	// counter both backends bump on teardown
	sw_self.modems.m0.modem = sw_modem;
	sw_modem._gen = 1;
	sw_deferred();
	eq(sw_reapplied, 0, 'slot-clear: a torn-down-and-restarted modem suppresses it too');

	// the ordinary case: same object, same generation
	sw_modem._gen = 0;
	sw_deferred();
	eq(sw_reapplied, 1, 'slot-clear: an untouched modem reads the new card');

	// TWO card changes inside the two seconds (a remote SIM that comes and
	// goes, via the plugin dep sim_changed): no teardown in between, so only
	// the card-change generation tells the first re-read it is stale
	sw_self.card_changed('m0', 'first');
	let first = sw_deferred;
	sw_self.card_changed('m0', 'second');
	let second = sw_deferred;
	first();
	eq(sw_reapplied, 1, 'card change: the re-read for a card that has already left again is dropped');
	second();
	eq(sw_reapplied, 2, 'card change: ...and the one for the card now in place runs');

	// a modem that stopped for lack of a card resumes its init instead of
	// only re-reading an identity it never got (wwand-rsim on an empty slot)
	let resumed = 0;

	sw_modem.retry_sim = () => { resumed++; return true; };
	sw_self.card_changed('m0', 'remote SIM in use');
	sw_deferred();
	eq([ resumed, sw_reapplied ], [ 1, 2 ], 'card change: a blocked modem resumes from the SIM step, no bare re-read');
	delete sw_modem.retry_sim;

	// a modem still in its init chain reads the card there: no second
	// unlock and re-read beside it
	sw_modem.state = 'SIM_UNLOCK';
	sw_self.card_changed('m0', 'remote SIM off');
	sw_deferred();
	eq(sw_reapplied, 2, 'card change: a modem in its SIM step is left to it — no parallel re-read');
	delete sw_modem.state;

	// a card that is slow to come up (a remote SIM): read FRESH — not the
	// firmware's cached IMSI, which is the old card's — and again while the
	// IMSI is not there yet
	{
		let seen = [];
		let plain = sw_modem.reapply_sim;

		sw_modem.reapply_sim = (cb, opts) => { push(seen, opts); cb(true); };
		sw_self.card_changed('m0', 'remote SIM in use');
		sw_deferred();
		eq(seen, [ { fresh: true } ], 'card change: the new card is read fresh (no cached IMSI)');
		sw_deferred();
		eq(length(seen), 2, 'card change: no IMSI yet — read again later');
		sw_modem.info.imsi = '262011203308161';
		sw_deferred();
		eq(length(seen), 3, 'card change: ...until there is one');
		sw_modem.reapply_sim = plain;
	}

	// idempotent switch keeps the caches
	sw_modem._esim_refreshed = true;
	sw_modem.sim_note = 'session closed: card removed';
	sw_modem.info.iccid = '8949000000000000002';
	sw_modem.switch_slot = (p, cb) => cb(null, { unchanged: true });
	sw_self.modem_sim_switch_slot('m0', 1, (e2, r2) => {
		eq(r2?.unchanged, true, 'slot-clear: unchanged switch short-circuits');
		eq(sw_modem._esim_refreshed, true, 'slot-clear: caches kept on an unchanged switch');
		eq(sw_modem.sim_note, 'session closed: card removed',
			'slot-clear: ...and so is the card state, because no card changed');
		eq(sw_modem.info.iccid, '8949000000000000002',
			'slot-clear: ...including its identity');
		// --- multi-SIM shape, read-only ---------------------------------------------
// The vocabulary is MBIM's because MBIM is the protocol that names it. QMI has
// no message meaning "concurrency" at all — Qualcomm's own MBIM stack writes
// the executor count as a literal 1 rather than asking — so over QMI the count
// is inferred from distinct logical slots and marked inexact.
let ms_qmi = sim.multisim([
	{ physical: 1, active: true,  logical_slot: 1 },
	{ physical: 2, active: false, logical_slot: null },
], null);
eq(ms_qmi.slots, 2, 'multisim: both physical slots counted');
eq(ms_qmi.executors, 1, 'multisim: one distinct logical slot -> one executor');
eq(ms_qmi.exact, false, 'multisim: the QMI figure is a lower bound, not a report');
eq(ms_qmi.concurrency, null, 'multisim: QMI cannot answer concurrency at all');

// ...and a lower bound of one supports NO categorical claim: a modem with a
// second executor whose other slot is empty reports exactly this. Calling it
// DSSA would state as fact the one thing the observation cannot reach.
eq(ms_qmi.mode, null, 'multisim: an inferred count never yields a definite mode');
eq(ms_qmi.mode_min, null, 'multisim: one logical slot rules nothing out either');

// Only ACTIVE slots count. QMI reports a logical_slot on inactive slots too and
// the value there is stale, not meaningful — HW-observed on the RG650E, whose
// empty second slot also answers logical_slot 1, and the canned QMI fixture
// above has the inactive slot answering 0. Either read as a live stack would
// floor a plain single-SIM modem at DSDS on no evidence whatsoever.
let ms_stale = sim.multisim([
	{ physical: 1, active: true,  logical_slot: 1 },
	{ physical: 2, active: false, logical_slot: 0 },
], null);
eq(ms_stale.executors, 1, 'multisim: an inactive slot\'s logical_slot does not count');
eq(ms_stale.mode_min, null, 'multisim: and cannot floor the modem at dual standby');

// two logical slots ACTIVE at once is different: two stacks ARE registered, so
// DSSA is ruled out. Whether it is really DSDA stays unanswerable over QMI.
let ms_two = sim.multisim([
	{ physical: 1, active: true, logical_slot: 1 },
	{ physical: 2, active: true, logical_slot: 2 },
], null);
eq(ms_two.executors, 2, 'multisim: two distinct logical slots -> two executors');
eq(ms_two.mode, null, 'multisim: still no definite mode without concurrency');
eq(ms_two.mode_min, 'dsds', 'multisim: but the floor rules out single-active');

// MBIM reports the numbers instead of us inferring them
let ms_dsds = sim.multisim([{ physical: 1 }, { physical: 2 }],
	{ number_of_executors: 2, number_of_slots: 2, concurrency: 1, modem_id: 'abc' });
eq(ms_dsds.mode, 'dsds', 'multisim: two executors, concurrency 1 -> dual standby');
eq(ms_dsds.mode_min, 'dsds', 'multisim: an exact mode is its own floor');
eq(ms_dsds.exact, true, 'multisim: MBIM figures are exact');
eq(ms_dsds.modem_id, 'abc', 'multisim: modem identity carried through');

// an EXACT count of one is a real DSSA report, unlike the inferred one above
let ms_dssa = sim.multisim([{ physical: 1 }, { physical: 2 }],
	{ number_of_executors: 1, number_of_slots: 2, concurrency: 1 });
eq(ms_dssa.mode, 'dssa', 'multisim: an exact single executor IS dual-SIM single-active');

let ms_dsda = sim.multisim([{ physical: 1 }, { physical: 2 }],
	{ number_of_executors: 2, concurrency: 2 });
eq(ms_dsda.mode, 'dsda', 'multisim: concurrency 2 -> dual active');

// a modem that reports executors but no concurrency stays honest rather than
// guessing which of the two it is
let ms_part = sim.multisim([{ physical: 1 }, { physical: 2 }],
	{ number_of_executors: 2 });
eq(ms_part.mode, null, 'multisim: executors without concurrency is not classified');
eq(ms_part.mode_min, 'dsds', 'multisim: two executors still floor at dual standby');

eq(sim.multisim([], null), null, 'multisim: no slots, nothing to say');

// --- the eSIM profile list re-read after a change (esim_bridge `changed`) ------
// A change reported while a re-read is armed is not dropped: that read may
// already have the old list, so one more follows it.
{
	let defers = [];
	let lists = [ [ { iccid: '1' } ], [ { iccid: '1' }, { iccid: '2' } ] ];
	let reads = 0;
	let em = { id: 'e0', _esim_op: 0 };
	let es = {
		backend: (m, sl, cb) => cb('qmi'),
		get_eid: (m, sl, cb) => cb(null, { eid: 'E' }),
		profiles: (m, sl, cb) => cb(null, { profiles: lists[reads++ > 0 ? 1 : 0] }),
		enable: (m, sl, i, cb) => cb(null, { ok: true }),
		disable: (m, sl, i, cb) => cb(null, { ok: true }),
		del: (m, sl, i, cb) => cb(null, { ok: true }),
	};
	let es_self = { modems: { e0: { modem: em } } };

	simops.install(es_self, {
		log: () => null,
		check_modem: (ref, cb) => es_self.modems[ref] ?? null,
		load_esim: () => es,
		defer: (ms, fn) => push(defers, fn),
	});

	// no lpac on the host: the bridge falls back to the esim module
	es_self.modem_esim('e0', 'delete', { iccid: '89000000000000000001', slot: 1 }, () => null);
	es_self.modem_esim('e0', 'delete', { iccid: '89000000000000000002', slot: 1 }, () => null);
	eq(length(defers), 1, 'eSIM re-read: two quick changes arm one read, not two');

	shift(defers)();
	eq(length(em.esim_info?.profiles ?? []), 1, 'eSIM re-read: the first read ran');
	eq(length(defers), 1, 'eSIM re-read: ...and the change that came in meanwhile armed one more');

	shift(defers)();
	eq(length(em.esim_info.profiles), 2, 'eSIM re-read: the second read has the list after both changes');
	eq(length(defers), 0, 'eSIM re-read: then nothing more is pending');
}

// boot_slot: the bound interface's card wins over sim_slot, so the init does
// not switch to sim_slot only for the ifup to switch back
{
	let slots = [ { physical: 1, iccid: '89490200001022832490', active: true },
	              { physical: 2, iccid: '89882390001598474352F', active: false } ];
	let m = { config: { sim_slot: 1 }, bound_iccid: () => ({ iccid: '89882390001598474352', interface: 'away' }) };

	eq(sim.boot_slot(m, slots).slot, 2, 'boot slot: the slot holding the bound card');
	eq(sim.boot_slot(m, null).slot, -1, 'boot slot: before the list, "look for a card"');
	m.bound_iccid = () => ({ iccid: '89000000000000000001', interface: 'x' });
	eq(sim.boot_slot(m, slots), { slot: 1, why: 'option sim_slot' }, 'boot slot: a bound card in no slot leaves sim_slot');
	m.bound_iccid = null;
	m.config.sim_slot = 0;
	eq(sim.boot_slot(m, slots).slot, 0, 'boot slot: neither — leave as is');

	// a plugin's slot (wwand-rsim with a remote card offered) comes first,
	// before the list is read too
	m.plugin_slot = () => ({ slot: 1, why: 'rsim: the remote card is on slot 1' });
	m.bound_iccid = () => ({ iccid: '89490000000000000002', interface: 'wan' });
	eq(sim.boot_slot(m, slots), { slot: 1, why: 'rsim: the remote card is on slot 1' },
		'boot slot: a plugin\'s slot wins over a bound card and sim_slot');
	eq(sim.boot_slot(m, null).slot, 1, 'boot slot: ...also before the slot list is read');
	m.plugin_slot = () => null;
	eq(sim.boot_slot(m, null).slot, -1, 'boot slot: no plugin answer, the bound card again');
}

// The configured PIN follows a PIN change: the next start would otherwise enter
// the old one and burn an attempt per start. It is rewritten only on the
// section the PIN comes from, and only while that still holds the OLD PIN.
{
	let writes = [];
	let mk = (cfg_pin, sim_pin) => ({
		config: { pincode: cfg_pin },
		active_sim: (sim_pin != null) ? { section: 'card1', pincode: sim_pin } : null,
		uim: mkclient({
			GET_CARD_STATUS: { card_status: card(uimmod.APP_STATE_READY, 3) },
			CHANGE_PIN: {}, SET_PIN_PROTECTION: {},
		}, []),
	});
	let pself = { modems: {} };

	simops.install(pself, {
		log: () => null,
		check_modem: (ref, cb) => pself.modems[ref] ?? null,
		load_esim: () => null,
		store_pincode: (section, stype, pin, expect) => {
			push(writes, [ section, stype, pin, expect ]);
			return { written: true };
		},
	});

	let run = (m, f) => {
		let out;

		pself.modems.m0 = { modem: m };
		f((err, res) => out = { err: err, res: res });
		return out;
	};

	let m = mk('1234', null);
	let r = run(m, (cb) => pself.modem_sim_pin_change('m0', '1234', '5678', cb));

	eq(r.res?.config?.updated, true, 'pin follows: the modem\'s PIN updated');
	eq(writes[0], [ 'm0', 'wwand_modem', '5678', '1234' ], 'pin follows: on the modem section, expecting the old PIN');
	eq(m.config.pincode, '5678', 'pin follows: the running config holds it, the reload finds nothing');

	writes = [];
	m = mk('1234', '1111');
	r = run(m, (cb) => pself.modem_sim_pin_change('m0', '1111', '2222', cb));
	eq(writes[0], [ 'card1', 'wwand_sim', '2222', '1111' ], 'pin follows: the per-SIM PIN wins');
	eq(m.active_sim.pincode, '2222', 'pin follows: ...in memory too');

	writes = [];
	m = mk('9999', null);
	r = run(m, (cb) => pself.modem_sim_pin_change('m0', '1234', '5678', cb));
	eq(r.res?.config?.reason, 'configured_pin_differs', 'pin follows: another configured PIN is left alone');
	eq(length(writes), 0, 'pin follows: ...and nothing is written');

	m = mk(null, null);
	r = run(m, (cb) => pself.modem_sim_pin_change('m0', '1234', '5678', cb));
	eq(r.res?.config?.reason, 'none_configured', 'pin follows: none configured, no store — nothing written');
	r = run(m, (cb) => pself.modem_sim_pin_change('m0', '1234', '5678', cb, { store: true }));
	eq(writes[0]?.[2], '5678', 'pin follows: store writes it where none is');

	// turning the query on proves the PIN right: a wrong configured one is fixed
	writes = [];
	m = mk('0000', null);
	m.uim = mkclient({ GET_CARD_STATUS: { card_status: (() => {
		let c = card(uimmod.APP_STATE_READY, 3);
		c.cards[0].applications[0].pin1_state = 3;
		return c;
	})() }, SET_PIN_PROTECTION: {} }, []);
	r = run(m, (cb) => pself.modem_sim_pin_lock('m0', '1234', true, cb, { store: true }));
	eq(writes[0], [ 'm0', 'wwand_modem', '1234', '0000' ], 'pin lock: store replaces a PIN the card just refuted');
	// the query already on: nothing was sent, so nothing the card verified
	writes = [];
	m = mk(null, null);
	r = run(m, (cb) => pself.modem_sim_pin_lock('m0', '1234', true, cb, { store: true }));
	eq([ r.res?.already, r.res?.config?.reason, length(writes) ], [ true, 'not_verified', 0 ],
	   'pin lock: an unchecked PIN is never stored');

	r = run(m, (cb) => pself.modem_sim_pin_lock('m0', '12a4', false, cb));
	eq(r.err?.error, 'invalid_pin', 'pin lock: a non-digit PIN never reaches a transport');
}

done('test_sim');
	});
});
