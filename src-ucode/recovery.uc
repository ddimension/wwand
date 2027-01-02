// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — recovery ladder with persisted counters.
//
// Two inputs, thresholds preserved from the old proto handler:
// - connection attempts (old 'connecttries'), default thresholds — per modem
//   `option recovery_steps` moves them (steps_from below):
//     < 8              plain retry (backoff handled by the caller)
//     >= 8             DMS operating-mode low_power -> online cycle
//     >= 16            DMS offline -> reset (modem reboot)
//     >= 24            board repower / reset-GPIO pulse (skipped if absent)
//     > failreboot     system reboot (default 100)
//   The hardware rungs (opmode cycle / modem reset / repower) fire on their
//   thresholds INDEPENDENT of failreboot. `failreboot == 0` disables ONLY the
//   final reboot rung: the cheaper hardware recovery still runs and the ladder
//   then keeps retrying forever, so the router stays up for logging/debugging
//   (forum request: keep a headless GPIO-reset recovery without ever rebooting).
// - protocol request errors (old 'qmi_errors'): reset on any success, ceiling
//   `proto_error_limit` (default 25) -> system reboot, but ALSO gated by
//   failreboot (<=0 never reboots). Protocol-neutral: QMI and MBIM both feed it.
//
// Counters persist to <state_dir>/<id>.json (tmpfs): they survive daemon
// restarts and are intentionally cleared by a reboot — the ladder's last
// rung. Persistence and command execution go through an injectable fx
// object (read/write/run) so everything is host-testable.

'use strict';

import * as uloop from 'uloop';
import { once as timer_once } from 'wwand.timer';

const PROTO_ERROR_LIMIT = 25;
// s the first failed attempt of an outage must lie back before a modem that has
// never answered gets its reset-line pulse (config `unarmed_reset_after`)
const UNARMED_RESET_AFTER = 300;
const DEFAULT_STATE_DIR = '/tmp/wwand/state';
const REBOOT_DELAY_MS = 10000;

// the three hardware rungs in order; their thresholds are per modem (create)
const RUNG_ACTIONS = [ 'opmode_cycle', 'modem_reset', 'usb_repower' ];   // usb_repower: board repower / reset-GPIO pulse
export const DEFAULT_STEPS = [ 8, 16, 24 ];

// The attempt counts the three hardware rungs fire at, as given by
// `option recovery_steps` (config.uc): 1-3 positive integers, the first ones
// replacing the defaults in order ('2' = radio cycle at 2, the rest as
// before). The result must rise strictly — each rung is a crossing ABOVE the
// previous one (see the rung table in create). null when the
// input does not make such a ladder; the caller reports it and keeps the
// defaults. Why configurable: after a reject the spec answers with a
// switch-off (TS 24.301 §5.5.1.2.6, reject #7), and 8 attempts at the
// 240 s registration timeout is half an hour before the first radio cycle
// (ddimension/wwand#52).
export function steps_from(list)
{
	if (type(list) != 'array' || !length(list) || length(list) > length(DEFAULT_STEPS))
		return null;

	let out = [ ...DEFAULT_STEPS ];

	for (let i = 0; i < length(list); i++) {
		let n = +list[i];

		if (n != n || n < 1 || n != int(n))
			return null;

		out[i] = n;
	}

	for (let i = 1; i < length(out); i++)
		if (out[i] <= out[i - 1])
			return null;

	return out;
};

// the rung table for a set of steps (DEFAULT_STEPS when none)
function ladder_of(steps)
{
	let st = steps ?? DEFAULT_STEPS;

	return map(RUNG_ACTIONS, (a, i) => ({ at: st[i], action: a }));
}

// The ladder, for anyone who has to explain a box's behaviour rather than
// produce it — the status page shows which rungs have fired and what comes
// next. Exported from here so there is one table, not a copy in the UI that
// says 8/16/24 long after these numbers moved. `steps` is the modem's
// configured recovery_steps (null = defaults).
export function rungs(failreboot, steps)
{
	let out = ladder_of(steps);

	// THE REBOOT IS PART OF THE LADDER and was missing from this list, which
	// made the status page show "nothing comes next" while a reboot was still
	// pending — at attempts 25 with the default failreboot 100 there are 76
	// failures to go, and the page said the escalation was exhausted. It is
	// gated separately (<=0 disables only the reboot, the hardware rungs still
	// run), so it is included only when it can actually fire.
	let fr = +(failreboot ?? 0);

	if (fr > 0)
		push(out, { at: fr + 1, action: 'reboot' });

	// IN FIRING ORDER, not "reboot last": a failreboot below a step reboots
	// before that step is reached (on_attempt checks the reboot whenever no
	// hardware rung is due), and a table that put it last told the status
	// page the wrong next step. A tie goes to the hardware rung, as there.
	return sort(out, (a, b) => (a.at != b.at) ? (a.at - b.at)
		: ((a.action == 'reboot') ? 1 : (b.action == 'reboot') ? -1 : 0));
};

// how many rungs a given attempt count has already passed (used only to default
// the fired-rung index when restoring a legacy state file that predates `rung`).
function rungs_reached(n, RUNGS)
{
	let k = 0;

	for (let r in RUNGS)
		if (n >= r.at)
			k++;

	return k;
}

export function create(opts)
{
	let fx = opts.fx;
	let log = opts.log ?? ((level, msg) => warn(sprintf('%s: %s\n', level, msg)));
	// MONOTONIC, not time(): an RTC-less board starts its outage before NTP
	// sets the clock, and a wall-clock step of years between the capture and
	// the read would pulse the line on the very next failure (a step back
	// would postpone it indefinitely). The state file lives in tmpfs, so its
	// lifetime is exactly one boot — the lifetime of CLOCK_MONOTONIC.
	let now = opts.now ?? (() => clock(true)[0]);

	// escalation rungs, in ascending order of attempt count. Each fires exactly
	// once per outage (tracked by the persisted `rung` index) the first time the
	// attempt counter reaches its threshold — a THRESHOLD CROSSING, not an exact
	// `== n` match. Exact matches were fragile: two callers can increment the
	// shared counter in one failed cycle (the modem step-chain fail() and the
	// daemon on a context-activation error), so a jump from 7 to 9 would sail past
	// `== 8` and silently skip opmode_cycle; likewise a daemon restart mid-outage
	// that restored e.g. attempts=9 would never re-hit `== 8`. Crossing + a
	// persisted fired-index is robust to both. Per modem: `recovery_steps`.
	let RUNGS = ladder_of(opts.recovery_steps);

	let self = {
		id: opts.id,
		failreboot: +(opts.failreboot ?? 100),
		proto_error_limit: +(opts.proto_error_limit ?? PROTO_ERROR_LIMIT),
		unarmed_reset_after: +(opts.unarmed_reset_after ?? UNARMED_RESET_AFTER),
		// `proto_ok` is STICKY, unlike proto_errors: it records that at least one
		// request has ever completed on this control channel with the protocol
		// currently selected. Everything physical is gated on it — see the
		// comment at the hardware rungs below. `proto_name` exists only to clear
		// it again when the selected protocol changes.
		// `proto_hw_base` is the error count when the hardware rung fired: the
		// reboot gate measures its window from THERE, not from zero (see the
		// rungs below).
		// `unarmed_reset` is the fired-once flag for the ONE hardware action an
		// unarmed modem may receive — see unarmed_reset_line() below. Separate
		// from `rung` on purpose: sharing that index would mark the two cheaper
		// rungs fired as well, and a modem that armed afterwards would never get
		// its opmode cycle or its modem reset again.
		// `outage_since` is when the first failure of this outage was counted
		// (monotonic seconds, 0 when none): the unarmed pulse is due by elapsed
		// time, and a restart mid-outage must not start that clock again.
		// `card_hold_until` (monotonic seconds, 0 = none): until then no step
		// that resets the CARD may fire — see hold_for_card() below.
		counters: { attempts: 0, proto_errors: 0, rung: 0, proto_hw: 0,
		            proto_hw_base: 0, proto_ok: 0, proto_name: null,
		            unarmed_reset: 0, outage_since: 0, card_hold_until: 0,
		            // the IMEI the counters belong to (note_identity), null
		            // until the modem has told us
		            identity: null },
		// set by revoke_arming(): no path may grant the permission any more.
		// Not persisted — it is re-derived from the config on every build.
		arm_blocked: false,
		rebooting: false,
	};

	let state_file = sprintf('%s/%s.json', opts.state_dir ?? DEFAULT_STATE_DIR, opts.id);

	self.load = function() {
		let data = fx?.read ? fx.read(state_file) : null;

		if (data == null)
			return;

		// outside the counter block below: a hold is set on a card change,
		// usually before any attempt has failed
		let ch = match(data, /"card_hold_until": *([0-9]+)/);

		self.counters.card_hold_until = ch ? +ch[1] : 0;

		// also outside it: recorded at the first answer, before any failure
		let idn = match(data, /"identity": *"([0-9A-Za-z]+)"/);

		self.counters.identity = idn ? idn[1] : null;

		// we write this file ourselves; extract via match() because ucode's
		// json() throws uncatchably on corrupt input
		let att = match(data, /"attempts": *([0-9]+)/);
		// accept the legacy 'qmi_errors' key from state files written before the
		// counter was renamed to the protocol-neutral 'proto_errors'
		let perr = match(data, /"proto_errors": *([0-9]+)/) ?? match(data, /"qmi_errors": *([0-9]+)/);
		// `rung` (fired-rung index) may be absent in legacy state files; default
		// it from the restored attempt count so a restart mid-outage does not
		// re-run rungs that already fired (attempts>=24 -> all three done).
		let rung = match(data, /"rung": *([0-9]+)/);
		let phw = match(data, /"proto_hw": *([0-9]+)/);

		if (att || perr) {
			self.counters.attempts = att ? +att[1] : 0;
			self.counters.proto_errors = perr ? +perr[1] : 0;
			self.counters.proto_hw = phw ? +phw[1] : 0;

			// A state file written before the window base existed has proto_hw
			// but no proto_hw_base, and defaulting that to 0 would make the
			// gate below read the absolute count again — rebooting SOONER than
			// either version intended. Start the window at the restored count
			// instead: conservative, and it costs at most one extra window
			// once, after an upgrade.
			let phwb = match(data, /"proto_hw_base": *([0-9]+)/);

			self.counters.proto_hw_base = phwb ? +phwb[1]
				: (self.counters.proto_hw ? self.counters.proto_errors : 0);

			let pok = match(data, /"proto_ok": *([0-9]+)/);
			let pnm = match(data, /"proto_name": *"([a-z0-9_]*)"/);

			self.counters.proto_ok = pok ? +pok[1] : 0;
			self.counters.proto_name = pnm ? pnm[1] : null;

			// RESTORED FOR THE SAME REASON `rung` IS: the unarmed exception is
			// bounded to once per outage, and an outage outlives a daemon
			// restart. Left unread it would have reset to 0 on every start, so
			// a procd respawn loop on a modem already past the threshold would
			// have pulsed the reset line once per restart — the repetition the
			// guard above exists to prevent, reintroduced through the door the
			// exception opened. Absent in a state file that predates this, which
			// is correct: such a file never fired it.
			let ur = match(data, /"unarmed_reset": *([0-9]+)/);

			self.counters.unarmed_reset = ur ? +ur[1] : 0;

			let os = match(data, /"outage_since": *([0-9]+)/);

			self.counters.outage_since = os ? +os[1] : 0;

			// a start in the future is not a start: another clock wrote it, and
			// read as-is it would hold the pulse back until that time comes
			// ...persisted, or a restart loop re-clamps the same future value
			// to "now" on every start and postpones the pulse indefinitely
			if (self.counters.outage_since > now()) {
				self.counters.outage_since = now();
				self.persist();
			}
			self.counters.rung = rung ? +rung[1] : rungs_reached(self.counters.attempts, RUNGS);
			log('notice', sprintf('restored recovery state: attempts %d, proto_errors %d, rung %d',
				self.counters.attempts, self.counters.proto_errors, self.counters.rung));
		}
	};

	self.persist = function() {
		if (!fx?.write)
			return;

		if (!fx.write(state_file, sprintf('%J', self.counters)))
			log('warn', sprintf('failed to persist recovery state to %s%s', state_file,
				fx.last_error ? sprintf(': %s', fx.last_error) : ''));
	};

	// Authorised for the NEXT usb_repower() call only, set when the ladder takes
	// the unarmed exception below. Deliberately not a counter field: it must not
	// survive a restart, and it must not be readable by any other caller.
	let unarmed_reset_pending = false;

	// THE ONE HARDWARE ACTION a modem that has never answered may receive: a
	// pulse of its own named RESET line, once per outage, when the outage is
	// `unarmed_reset_after` seconds old (default 300; 0 = never). Everything
	// else stays refused — opmode cycle, modem reset, board power cycle, reboot.
	//
	// Why this one is different. The guard above exists because a MISDETECTED
	// control device fails exactly like a wedged one, and the field report that
	// produced it (2026-08-30) was about repeated power cycling of healthy
	// hardware. But the commit that added the guard already named the case it
	// could not serve: "an NR7101 can wedge so that only a power cycle clears
	// it, and without the rung the router reboot-loops" — and that is a board
	// whose profile exports the modem's RESET line for exactly this failure.
	// Its owner reported it (ddimension/wwand#40, 2026-09-23): the mechanism
	// written for his hardware is gated behind a condition his failure prevents
	// from ever being met, because the arming evidence lives in tmpfs and every
	// reboot makes a modem that has worked for months one that never answered.
	//
	// Three things keep this narrow:
	//  - A RESET LINE ASSIGNED TO THIS MODEM ONLY (`option reset_gpio` in its
	//    own section; opts.reset_line answers nothing else). Not a power cycle
	//    (the action complained about), not the `usb-repower` fallback, and not
	//    the board's default line either: on a box with one configured modem
	//    that modem may be a USB backup stick, and the board's line would reset
	//    the built-in modem instead. It is what the modem-reset BUTTON already
	//    does on an unarmed modem: a human
	//    may pulse this line today, unguarded, and the comment there says why —
	//    "a modem that never answered is exactly the one they are most likely
	//    to be trying to revive". This does automatically, once, what the
	//    operator is otherwise woken up to do by hand.
	//  - ONCE PER OUTAGE, cleared on a successful connection like `rung`. A
	//    misdetected modem on such a board gets one pulse, re-enumerates
	//    unchanged, and is left alone.
	//  - NEVER WHEN WE ALREADY KNOW THE PIN IS WRONG. `arm_blocked` means the
	//    configured protocol is contradicted by the bound driver — the active
	//    form of the 2026-08-30 case. No pulse can fix a language mismatch.
	//
	// WHEN: by time, not by attempt count. It used to wait for the repower
	// rung's 24 attempts, which with the backoff and the time each attempt
	// spends on SYNC and the version query came to about 32 minutes — half an
	// hour offline after every router reboot on a board whose modem needs the
	// pulse to come up at all (NR7101, ddimension/wwand#40). The attempt count
	// is the wrong measure for "has this been going on long enough", because
	// its pace depends on how each attempt fails.
	let unarmed_reset_line = (n) => {
		if (self.counters.unarmed_reset || self.arm_blocked || !opts.reset_line)
			return null;

		if (self.unarmed_reset_after <= 0 || !self.counters.outage_since ||
		    now() - self.counters.outage_since < self.unarmed_reset_after)
			return null;

		// ...and an empty answer is not a line either: the caller normalises it
		// (daemon.board_reset_line), and this repeats the test rather than
		// trusting it, because what follows is the one hardware action a modem
		// that never answered may receive.
		let g = opts.reset_line();

		return (g != null && g != '') ? g : null;
	};

	// A CARD THAT IS SORTING OUT ITS OWN PROFILE CHANGE. An IoT eUICC that
	// switched profile by itself (its IPA, on the eIM's order) watches the new
	// profile and rolls back — or falls back to another — if it brings no
	// connectivity within its own timer, and it counts the card resets on the
	// way so that a reboot loop cannot keep it switching (SGP.32 rollback /
	// fallback; the timer is the card's configuration, 30 min is a common
	// default). Every attempt that fails on the new profile climbs this
	// ladder meanwhile — on 3.123 the opmode cycle came 27 min after the card's
	// switch (EG25-G, 2026-10-01), the modem reset would have come inside the
	// card's window — and every rung above the opmode cycle resets the card:
	// a modem reset, a power-cycle or reset-line pulse, a reboot. Each of those
	// restarts the card's own recovery under it or uses up its loop guard.
	//
	// So for `secs` after a subscription change those steps are held back.
	// The ladder keeps COUNTING — a due rung fires on the first failure after
	// the hold, because rungs fire on a threshold crossing — and the opmode
	// cycle still runs: it re-registers without powering the card down.
	// Persisted with the counters, so a daemon restart inside the window does
	// not end it. Only ever extended, never shortened, by a second change.
	let held_noted = {};

	self.hold_for_card = function(secs, why) {
		secs = +secs;

		if (!(secs > 0))
			return;

		let until = now() + secs;

		if (until <= (self.counters.card_hold_until ?? 0))
			return;

		self.counters.card_hold_until = until;
		held_noted = {};
		log('notice', sprintf('recovery: no modem reset, power-cycle or reboot for the next %d s — %s', secs, why ?? 'the card changed its subscription'));
		self.persist();
	};

	// seconds the hold still runs, 0 when there is none
	self.card_hold_left = function() {
		let left = (self.counters.card_hold_until ?? 0) - now();

		return (left > 0) ? left : 0;
	};

	// true (and logged once per action) when `action` must wait for the card
	let held_for_card = (action) => {
		if (action == 'retry' || action == 'opmode_cycle' || !self.card_hold_left())
			return false;

		if (!held_noted[action]) {
			held_noted[action] = true;
			log('notice', sprintf('recovery: %s due, held back for another %d s while the card settles its profile change',
				action, self.card_hold_left()));
		}

		return true;
	};

	let note_outage = () => {
		if (!self.counters.outage_since) {
			self.counters.outage_since = now();
			self.persist();
		}
	};

	// the unarmed pulse, authorised for the next usb_repower() call, or null
	let take_unarmed_reset = (n, what) => {
		let rl = unarmed_reset_line(n);

		if (rl == null)
			return null;

		self.counters.unarmed_reset = 1;
		unarmed_reset_pending = true;
		self.persist();

		log('warn', sprintf('%d s since the outage began (%d %s) and the %s control channel has never answered — pulsing the modem\'s reset line (%s) once; nothing further will be touched',
			now() - self.counters.outage_since, n, what,
			self.counters.proto_name ?? 'modem', rl));

		return 'usb_repower';
	};

	// record a failed connection cycle, return the ladder action:
	// 'retry' | 'opmode_cycle' | 'modem_reset' | 'usb_repower' | 'reboot'
	self.on_attempt = function() {
		self.counters.attempts++;

		let n = self.counters.attempts;

		note_outage();

		// an authorisation the dispatcher did not act on must not sit here
		// waiting for an unrelated caller to pick it up
		unarmed_reset_pending = false;

		log('info', sprintf('connection attempt %d failed', n));

		// NOTHING PHYSICAL until the modem has answered us at least once with the
		// protocol we chose. A misdetected control device fails every attempt
		// exactly like a wedged one, and the ladder used to escalate through
		// opmode cycle, modem reset and board power-cycle against hardware that
		// was never broken — reported from the field on 2026-08-30, where a
		// huawei_cdc_ncm modem classified as QMI was power-cycled for it. If we
		// have never completed one request, the errors are evidence about our own
		// detection, not about the modem.
		//
		// This guard sits ABOVE the whole ladder, reboot included, and returns
		// before any of it. It used to wrap only the rung branch, which left two
		// ways to reach the reboot unarmed — both of them the migration case this
		// gate exists for: a legacy state file whose restored attempt count puts
		// `rung` at the end of the ladder (rungs_reached), and a protocol change
		// on a modem that had already climbed all three rungs. In either the rung
		// branch is skipped for being exhausted, not for being unarmed, and
		// execution fell through to the reboot.
		if (!self.counters.proto_ok) {
			let act = held_for_card('usb_repower') ? null : take_unarmed_reset(n, 'failed attempts');

			if (act)
				return act;

			// Once per threshold we would have acted on, so the operator sees it
			// at the same points the ladder would have escalated. Compared
			// against EVERY rung, not against the current one: `rung` cannot
			// advance while we return early here, so keying on it would have
			// reported 8 forever and never 16 or 24.
			let at_rung = false;

			for (let r in RUNGS)
				if (n == r.at)
					at_rung = true;

			if (at_rung || (self.failreboot > 0 && n == self.failreboot + 1))
				log('warn', sprintf('%d failed attempts and the %s control channel has never answered — not touching the hardware; check `option protocol` and the driver',
					n, self.counters.proto_name ?? 'modem'));

			self.persist();
			return 'retry';
		}

		// Fire the next not-yet-fired hardware rung once we've reached its
		// threshold. One rung per call (escalate step by step), in order — a
		// jump past a threshold does not fire several rungs at once, and never
		// skips one. These run INDEPENDENT of failreboot: disabling the reboot
		// must not disable the cheaper hardware recovery below it.
		if (self.counters.rung < length(RUNGS) && n >= RUNGS[self.counters.rung].at) {
			let action = RUNGS[self.counters.rung].action;

			// not advanced: the rung is still due when the hold ends
			if (held_for_card(action)) {
				self.persist();
				return 'retry';
			}

			self.counters.rung++;
			self.persist();
			return action;
		}

		// Reboot is the final rung, gated by failreboot: <=0 disables ONLY the
		// reboot and the ladder retries forever (router stays up for
		// logging/debugging); >0 reboots once the count passes it.
		if (self.failreboot > 0 && n > self.failreboot) {
			self.persist();
			return held_for_card('reboot') ? 'retry' : 'reboot';
		}

		self.persist();
		return 'retry';
	};

	// Called whenever the daemon settles on a control protocol. A change means
	// the previous "it answered once" says nothing about the new choice, so the
	// permission to touch hardware is withdrawn until the new protocol proves
	// itself. This is what makes a corrected misdetection safe.
	// THE WHOLE PROTO-ERROR LADDER IS PER-PROTOCOL EVIDENCE, not just the
	// arming flag. Clearing proto_ok alone left the error count, the fired-once
	// hardware flag and its window base behind, so the NEXT protocol inherited
	// them: it skipped its own hardware reset (proto_hw was already 1) and then
	// rebooted the router on a window measured partly under the protocol it had
	// just stopped speaking. The attempt ladder is separate and still climbs,
	// so a modem that fails under every protocol is still caught.
	let clear_proto_ladder = () => {
		if (!self.counters.proto_errors && !self.counters.proto_hw &&
		    !self.counters.proto_hw_base && !self.counters.proto_ok)
			return false;

		self.counters.proto_errors = 0;
		self.counters.proto_hw = 0;
		self.counters.proto_hw_base = 0;
		self.counters.proto_ok = 0;

		return true;
	};

	self.note_protocol = function(name) {
		if (self.counters.proto_name == name)
			return;

		self.counters.proto_name = name;
		clear_proto_ladder();
		self.persist();
	};

	// The modem behind this id told us its IMEI (modem_common check_identity).
	// The counters are keyed on the modem's config id and outlive a daemon
	// restart, so a modem swapped in behind the same id inherits the outage of
	// the one it replaced: its attempts, the rungs already fired, the protocol
	// errors — and escalates on a failure history that is not its own.
	//
	// Only a DIFFERENT IMEI clears them; the first one is just recorded. This
	// cannot close the window before the replacement answers — a modem that
	// never answers is indistinguishable from the old one gone silent, which is
	// the case the hardware rungs exist for — so it acts only once the new one
	// has answered. The arming (proto_ok) stays: that answer came over the
	// selected protocol, which is what proto_ok records.
	self.note_identity = function(imei) {
		if (imei == null || imei == '' || self.counters.identity == imei)
			return;

		let before = self.counters.identity;

		self.counters.identity = imei;

		if (before != null) {
			let c = self.counters;

			if (c.attempts || c.rung || c.proto_errors || c.proto_hw || c.unarmed_reset || c.outage_since)
				log('notice', sprintf('another modem behind this id (IMEI changed): its recovery state starts fresh (was attempts %d, rung %d, proto_errors %d)',
					c.attempts, c.rung, c.proto_errors));

			// in place: the modem holds this very object as self.counters
			c.attempts = 0;
			c.rung = 0;
			c.unarmed_reset = 0;
			c.outage_since = 0;
			c.proto_errors = 0;
			c.proto_hw = 0;
			c.proto_hw_base = 0;
		}

		self.persist();
	};

	// Withdraw a persisted arming outright. note_protocol() only withdraws on a
	// protocol CHANGE, which is the wrong hook when the protocol name is right
	// and the EVIDENCE behind it is not: a modem pinned to a protocol its driver
	// contradicts inherits proto_ok from the state file, and refusing to arm it
	// again does nothing about the permission it already holds. Persisted, so a
	// restart does not hand it back.
	self.revoke_arming = function(reason) {
		// Refuse ALL later arming, not just this one grant. Three different
		// paths can set proto_ok — note_answer, on_proto_success and
		// on_connect_success — and clearing the flag while leaving them free to
		// set it again made the withdrawal last until the next one fired. That
		// is how a modem pinned to a protocol its driver contradicts re-armed
		// through a connection "up", which on NCM means the dial and the IP read
		// completed and proves nothing about packets moving.
		//
		// In memory, deliberately NOT persisted: it is derived from the current
		// configuration every time the modem is built, so correcting the pin
		// lifts it by simply not setting it again.
		self.arm_blocked = true;

		// ...and the rest of the ladder with it. Returning early when proto_ok
		// was already clear left proto_hw and its window base standing, and
		// arm_blocked is deliberately NOT persisted — so after a restart with a
		// corrected configuration the modem could arm afresh while still
		// carrying a hardware rung it never fired in this incarnation, skip its
		// own reset, and reboot on the old window.
		let had = self.counters.proto_ok;

		if (!clear_proto_ladder())
			return;

		if (had)
			log('warn', sprintf('withdrawing hardware recovery for %s: %s',
				self.counters.proto_name ?? 'modem', reason));

		self.persist();
	};

	// the one place that grants it, so no caller can bypass the block above
	let arm = () => {
		if (self.arm_blocked || self.counters.proto_ok)
			return false;

		self.counters.proto_ok = 1;

		return true;
	};

	self.on_connect_success = function() {
		// A working data connection is the strongest proof the protocol is
		// right — stronger than a single answered request — and it is the only
		// proof some backends can offer at all: an AT-driven one has no
		// per-request hook to feed note_answer(). Taken from the device-support
		// branch, which arrived at the same invariant independently and covered
		// this case where this implementation did not.
		let armed = arm();

		if (armed)
			log('info', sprintf('%s connected — hardware recovery armed',
				self.counters.proto_name ?? 'modem'));

		// the counters reset either way: a connection that came up IS progress,
		// whether or not it is allowed to prove the protocol
		if (armed || self.counters.attempts != 0 || self.counters.rung != 0 ||
		    self.counters.unarmed_reset != 0 || self.counters.outage_since != 0) {
			self.counters.attempts = 0;
			self.counters.rung = 0;
			// the unarmed exception is per outage, exactly like `rung`
			self.counters.unarmed_reset = 0;
			self.counters.outage_since = 0;
			self.persist();
		}
	};

	// per-request error bookkeeping; returns 'reboot' when the ceiling hits.
	// persist only at milestones, not on every error — during a sustained
	// outage this fires per QMI request; a restart loses at most a few counts
	self.on_proto_error = function() {
		self.counters.proto_errors++;
		let n = self.counters.proto_errors;

		if (n % 5 == 0) {
			log('warn', sprintf('protocol error counter at %d', n));
			self.persist();
		}

		// A wedged control channel (repeated SYNC / request timeouts) never
		// completes a connection *attempt*, so the attempt-ladder's reset /
		// repower rungs (on_attempt) never fire — the proto-error counter is the
		// ONLY thing that climbs. Give the modem a hardware reset (reset-GPIO
		// pulse / power-cycle, via usb_repower) ONCE when the count first crosses
		// the limit, BEFORE a router reboot: a reboot does not power-cycle a
		// self-powered modem, so a wedge only a modem reset clears would otherwise
		// reboot-loop (observed on the NR7101). Independent of failreboot — the
		// cheaper hardware recovery must run even when reboots are disabled.
		// Same gate as the attempt ladder, and this is the path the field report
		// actually took: a control channel that never answered produces nothing
		// BUT protocol errors, so this counter is the only one that climbs.
		// The unarmed pulse is due by time, and a control channel that never
		// answers reaches it HERE: it produces protocol errors and may never
		// complete an attempt at all, so a clock started and read only in
		// on_attempt would never run for exactly the modem it is meant for.
		if (!self.counters.proto_ok) {
			note_outage();

			let act = held_for_card('usb_repower') ? null : take_unarmed_reset(n, 'protocol errors');

			if (act)
				return act;
		}

		if (n > self.proto_error_limit && !self.counters.proto_ok) {
			if (n == self.proto_error_limit + 1)
				log('warn', sprintf('%d protocol errors and the %s control channel has never answered — refusing the hardware reset; this looks like the wrong protocol, not broken hardware',
					n, self.counters.proto_name ?? 'modem'));

			return 'retry';
		}

		if (n > self.proto_error_limit && !self.counters.proto_hw) {
			if (held_for_card('usb_repower'))
				return 'retry';

			self.counters.proto_hw = 1;
			// WHERE THE REBOOT WINDOW STARTS. Without this the gate below reads
			// the ABSOLUTE count, and the count does not start climbing when the
			// hardware rung fires — it climbs from the very first error. A
			// channel that never answers sits at :651 returning 'retry' while n
			// runs far past limit*2; the first decoded reply (an error reply
			// counts) arms proto_ok, the next error fires this repower, and the
			// error AFTER that satisfies `n > limit*2` on the strength of
			// counting that happened before the reset was even attempted. So the
			// router rebooted while the modem was still inside its reset hold —
			// the exact reboot-loop this rung exists to prevent (NR7101). The
			// comment below has always claimed "a further full window"; this is
			// what makes it true.
			self.counters.proto_hw_base = n;
			self.persist();
			return 'usb_repower';
		}

		// Reboot only after the hardware reset has been tried and errors persist a
		// further full window. Same gate as the attempt ladder: never reboot when
		// failreboot<=0 — a headless install keeps retrying instead of cycling.
		// >=, not >: "a further full window" is proto_error_limit errors AFTER
		// the reset, which is the boundary this has always had when the counter
		// was armed from the start (base 26, limit 25 -> the 51st error). The
		// base is what makes it hold when it was not.
		if (self.counters.proto_hw && self.counters.proto_ok &&
		    n - self.counters.proto_hw_base >= self.proto_error_limit) {
			self.persist();
			return (self.failreboot > 0 && !held_for_card('reboot')) ? 'reboot' : 'retry';
		}

		return 'retry';
	};

	// "the modem answered us in the protocol we chose" — the ONLY thing the
	// hardware gate needs, and deliberately weaker than a successful request.
	// A modem that decodes our request and replies with a service error has
	// answered; so has one that returns a command-done with a failure status.
	// Arming on success alone would leave a modem that talks to us perfectly
	// well but refuses everything we ask (locked SIM, unsupported message set)
	// permanently unable to reach the recovery it may genuinely need. Sticky,
	// and it must NOT touch the error counters — those measure something else,
	// and resetting them here would defeat the proto-error ladder entirely.
	self.note_answer = function() {
		if (!arm())
			return;

		log('info', sprintf('%s control channel answered — hardware recovery armed',
			self.counters.proto_name ?? 'modem'));
		self.persist();
	};

	self.on_proto_success = function() {
		let armed = arm();

		if (armed)
			log('info', sprintf('%s control channel answered — hardware recovery armed',
				self.counters.proto_name ?? 'modem'));

		if (armed || self.counters.proto_errors != 0 || self.counters.proto_hw != 0) {
			self.counters.proto_errors = 0;
			self.counters.proto_hw = 0;
			self.counters.proto_hw_base = 0;
			self.persist();
		}
	};

	// Would usb_repower() actually act on this modem? The zero-rx watchdog asks
	// before it falls through to a modem reset (modem_common.trip_zero_rx): a
	// board that CAN repower should, and only a board that cannot gets the
	// reset. Prefer the assembler's mechanism-aware answer (opts.can_repower,
	// which the daemon computes from the real reset_gpio / power_gpio); without
	// one, mirror usb_repower()'s own reach below — a board repower callback
	// exists (opts.repower) or nothing here does. NOT a bare usb_repower()==false:
	// the daemon always hands a repower closure, even where it no-ops, so the
	// closure's mere presence cannot distinguish "no mechanism" from "refused"
	// (ddimension/wwand#59).
	self.can_repower = function() {
		return opts.can_repower ? opts.can_repower() : (opts.repower != null);
	};

	// hardware repower rung. Preferred: a board-provided callback (opts.repower)
	// that power-cycles the modem's USB power GPIO — or, if the modem has a
	// `reset_gpio`, pulses that instead (decided by the caller). It fully
	// replaces the old external `usb-repower` tool; the fx.run fallback stays
	// only for hosts that still ship such a tool and have no board profile.
	self.usb_repower = function() {
		// The gate lives HERE, at the primitive, not only in the ladder that
		// usually calls it. The ladder is not the only caller: the zero-rx
		// watchdog falls back to it (modem_common.trip_zero_rx), and it is
		// reachable on a modem that never proved its protocol — a contradicted
		// NCM pin still lets AT replies drive the state machine far enough to
		// bring a context up, and a stall on that context would then power-cycle
		// hardware we have no evidence is broken. Anything that grows a new
		// caller inherits the rule instead of having to remember it.
		if (!self.counters.proto_ok) {
			// The ladder's one narrow exception (see unarmed_reset_line), granted
			// for THIS call and consumed here. Every other caller keeps the rule:
			// the zero-rx watchdog reaches this primitive directly on a modem
			// whose data path may well be working, which is why the token is not
			// a counter anyone can read.
			if (!unarmed_reset_pending) {
				log('warn', sprintf('refusing to repower: the %s control channel has never answered, so nothing here is evidence about the hardware',
					self.counters.proto_name ?? 'modem'));
				return false;
			}

			unarmed_reset_pending = false;
		}

		if (opts.repower) {
			log('err', 'recovery: triggering modem repower (board)');
			return opts.repower() ? true : false;
		}

		log('err', 'recovery: triggering usb-repower');

		let rc = fx?.run ? fx.run([ 'usb-repower' ]) : -1;

		if (rc != 0)
			log('warn', sprintf('usb-repower unavailable or failed (rc %d)', rc));

		return rc == 0;
	};

	self.reboot = function(reason) {
		if (self.rebooting)
			return;

		// same rule, same reasoning as usb_repower above: a router must not
		// reboot itself over a modem that has never answered us
		if (!self.counters.proto_ok) {
			log('warn', sprintf('refusing to reboot (%s): the %s control channel has never answered',
				reason, self.counters.proto_name ?? 'modem'));
			return;
		}

		self.rebooting = true;
		log('err', sprintf('recovery: rebooting system (%s) in %ds',
			reason, (opts.reboot_delay ?? REBOOT_DELAY_MS) / 1000));

		// deferred so logs get flushed and ubus consumers see the state
		timer_once(opts.reboot_delay ?? REBOOT_DELAY_MS, () => {
			if (fx?.run)
				fx.run([ 'reboot' ]);
		});
	};

	return self;
};
