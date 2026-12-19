// wwand tests — the deferred-reply watchdog helper (ubus.uc defer()).
// Every deferred ubus method routes through defer(); this pins its contract:
// exactly one reply, req.defer() always called, and a watchdog that completes a
// wedged request (dropped backend callback) instead of leaking it open forever.

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as uloop from 'uloop';
import { defer, publish, publish_plugins } from 'wwand/ubus.uc';

uloop.init();

function fake_req() {
	let r = { replies: [], deferred: 0 };
	r.reply = (obj) => push(r.replies, obj);
	r.defer = () => { r.deferred++; };
	return r;
}

// --- happy path: the backend replies once ------------------------------------

let r1 = fake_req();
defer(r1, (reply) => reply({ ok: true, v: 1 }), 50);
eq(r1.deferred, 1, 'defer: req.defer() called');
eq(length(r1.replies), 1, 'happy: exactly one reply');
eq(r1.replies[0], { ok: true, v: 1 }, 'happy: the backend object is passed through verbatim');

// --- double reply: a second callback after completion is ignored -------------

let r2 = fake_req();
defer(r2, (reply) => { reply({ ok: true, n: 1 }); reply({ ok: true, n: 2 }); }, 50);
eq(length(r2.replies), 1, 'double: only the first reply is delivered');
eq(r2.replies[0].n, 1, 'double: the first reply wins');

// --- watchdog: a dropped backend callback is completed with a timeout --------

let steps = [], si = 0, run_next;
run_next = () => { if (si >= length(steps)) return uloop.end(); steps[si++](run_next); };

push(steps, (next) => {
	let r = fake_req();
	defer(r, (reply) => { /* backend never calls reply */ }, 30);
	eq(length(r.replies), 0, 'watchdog: no reply before the timeout');

	uloop.timer(70, () => {
		eq(length(r.replies), 1, 'watchdog: fired a reply after the timeout');
		eq(r.replies[0].ok, false, 'watchdog: reply is an error');
		eq(r.replies[0].error, 'timeout', 'watchdog: timeout error');
		next();
	});
});

// a backend that replies before the watchdog cancels it (watchdog never fires)
push(steps, (next) => {
	let r = fake_req();
	defer(r, (reply) => uloop.timer(10, () => reply({ ok: true, late: true })), 60);

	uloop.timer(120, () => {
		eq(length(r.replies), 1, 'cancel: exactly one reply (watchdog cancelled)');
		eq(r.replies[0].late, true, 'cancel: the real reply, not a timeout');
		next();
	});
});

// a late backend callback AFTER the watchdog already fired is ignored
push(steps, (next) => {
	let r = fake_req();
	let stash;
	defer(r, (reply) => { stash = reply; }, 20);   // capture, reply later

	uloop.timer(60, () => {
		eq(r.replies[0].error, 'timeout', 'late: watchdog fired first');
		stash({ ok: true, v: 9 });                 // backend finally replies
		eq(length(r.replies), 1, 'late: post-timeout reply is ignored');
		next();
	});
});

run_next();
uloop.run();

// Every method must declare ubus_rpc_session, and as a string. LuCI's calls
// reach the object through uhttpd-mod-ubus, which adds the session id to the
// arguments as a STRING (uhttpd ubus.c:564-579, 2026.06.16~7b1bec45), and
// ucode's ubus module refuses any argument its policy does not name, or names
// with another type (lib/ubus.c:2377-2385, ucode 2026.07.09~b885dd0f). A
// method that lost the declaration answers INVALID_ARGUMENT, which LuCI's
// legacy call format turns into an empty result — a silent `{}`, not an error.
{
	let table = null;
	let fake_conn = { publish: (name, methods) => { table = methods; return {}; } };

	publish(fake_conn, {}, null);

	ok(table != null && length(keys(table)) > 0, 'publish: the method table was handed over');

	let missing = [];

	for (let name, m in (table ?? {}))
		if (type(m?.args?.ubus_rpc_session) != 'string')
			push(missing, name);

	eq(missing, [], 'publish: every method accepts ubus_rpc_session as a string');

	// the same refusal for an op's own argument: `wwandctl esim discovery
	// <smds>` and a single `notify` by seq go through modem_esim, and an
	// undeclared one is refused before the daemon sees it
	let me = table?.modem_esim?.args ?? {};

	eq([ type(me.smds), type(me.seq) ], [ 'string', 'int' ], 'publish: modem_esim declares smds (string) and seq (int)');
}

// modem_plugin from a LuCI login: rpcd is asked whether that login may reach
// THIS plugin (scope wwand-plugin); one method for all plugins let a role
// granted it for one page reach every plugin's ops. Root (no session) passes.
{
	let table = null, asked = [], calls = [];
	let grants = { 'sid-ipa': { ipa: [ 'read', 'write' ] } };
	let fake_conn = {
		publish: (name, methods) => { table = methods; return {}; },
		call: (obj, method, a) => {
			push(asked, [ obj, method, a.scope, a.object, a.function ]);
			return { access: index(grants[a.ubus_rpc_session]?.[a.object] ?? [], a.function) >= 0 };
		},
	};
	let daemon = { modem_plugin: (m, p, op, args, cb, ro, ctx) => { push(calls, [ p, op, ro, ctx?.session ]); cb(null, { done: true }); } };
	publish(fake_conn, daemon, null);

	let mk = (sid, plugin, method) => {
		let r = fake_req();
		r.args = { modem: 'm0', plugin: plugin, op: 'x', args: {}, ubus_rpc_session: sid };
		table[method].call(r);
		return r.replies[0];
	};

	eq(mk('sid-ipa', 'ipa', 'modem_plugin'), { ok: true, done: true }, 'plugin scope: a login granted ipa reaches ipa');
	eq(calls[0], [ 'ipa', 'x', false, true ], 'plugin scope: the op learns a login called (ctx.session)');
	eq(asked[0], [ 'session', 'access', 'wwand-plugin', 'ipa', 'write' ], 'plugin scope: rpcd asked under wwand-plugin, write');
	eq(mk('sid-ipa', 'ims', 'modem_plugin')?.error, 'permission_denied', 'plugin scope: the same login cannot reach ims');
	eq(length(calls), 1, 'plugin scope: a denied call never reaches the daemon');
	mk('sid-ipa', 'ipa', 'modem_plugin_status');
	eq(asked[length(asked) - 1][4], 'read', 'plugin scope: the read twin asks for read');
	asked = [];
	eq(mk('', 'ims', 'modem_plugin'), { ok: true, done: true }, 'plugin scope: no session (root, wwandctl) passes');
	eq([ length(asked), calls[length(calls) - 1][3] ], [ 0, false ], 'plugin scope: ...without asking rpcd, ctx.session false');
}

// a plugin's own ubus object: published under its name, every method takes
// ubus_rpc_session, the plugin sees { session, user } instead of the id, and
// a throw answers plugin_failed instead of ending the daemon
{
	let objs = {}, sessions = { 'sid-a': { values: { username: 'asterisk' } } };
	let fake_conn = {
		publish: (name, methods) => { objs[name] = methods; return {}; },
		defer: (obj, method, a, cb) => (obj == 'session' && method == 'get' && sessions[a.ubus_rpc_session])
			? cb(0, sessions[a.ubus_rpc_session]) : cb(4, null),
	};
	let seen = [];
	let daemon = { plugins_ubus: () => [ { plugin: 'simauth', object: 'wwand.simauth', methods: {
		aka: { args: { modem: '', rand: '' }, call: (a, ctx, cb) => { push(seen, [ a, ctx ]); cb(null, { res: 'r' }); } },
		bad: { args: {}, call: (a, ctx, cb) => die('boom') },
		nofn: { args: {} },
	} } ] };
	let got = publish_plugins(fake_conn, daemon, null);
	eq(keys(got), [ 'wwand.simauth' ], 'plugin object: published, by name');
	let t = objs['wwand.simauth'];
	eq(sort(keys(t)), [ 'aka', 'bad' ], 'plugin object: only methods with a call');
	eq(t.aka.args, { modem: '', rand: '', ubus_rpc_session: '' }, 'plugin object: ubus_rpc_session declared');
	let r = fake_req();
	r.args = { modem: 'm0', rand: 'aa', ubus_rpc_session: 'sid-a' };
	t.aka.call(r);
	eq(r.replies[0], { ok: true, res: 'r' }, 'plugin object: answer in the ok envelope');
	eq(seen[0], [ { modem: 'm0', rand: 'aa' }, { session: true, user: 'asterisk' } ], 'plugin object: no session id, the login name instead');
	r = fake_req(); r.args = { modem: 'm0' };
	t.aka.call(r);
	eq(seen[1][1], { session: false, user: null }, 'plugin object: root call -> no session, no user');
	r = fake_req(); r.args = {};
	t.bad.call(r);
	eq(r.replies[0]?.error, 'plugin_failed', 'plugin object: a throw answers plugin_failed');
	r = fake_req(); r.args = { modem: 'm0', ubus_rpc_session: 'sid-gone' };
	t.aka.call(r);
	eq(seen[2][1], { session: true, user: null }, 'plugin object: an unknown session -> session, but no user');
}

done('test_ubus');
