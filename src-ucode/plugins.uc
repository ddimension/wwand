// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// Optional daemon plugins: features that ship in their own packages and hook
// into the daemon without the core knowing them.
//
// A plugin is a plain script at /usr/share/ucode/wwand/plugins/<name>.uc
// (require()d, like the backend shims) that returns
//
//   { name,
//     options: [ ... ],      // wwand_modem options it reads. They are passed
//                            // to it raw as entry.ext, never warned about as
//                            // unknown, and never restart the modem on reload.
//     create(deps) -> {      // all hooks optional
//       tick(ref, ext),                 // every 10 s, per modem
//       radio_hold(ref, ext),           // -> null, or a reason the modem's
//                                       //    radio must stay off (its card
//                                       //    is in use elsewhere)
//       sim_slot(ref, ext),             // -> null, or { slot, why }: the
//                                       //    physical slot the modem must run
//                                       //    on now (a remote card offered on
//                                       //    that slot); asserted at bring-up
//                                       //    ahead of option sim_slot
//       radio_busy(ref, ext),           // -> null, or why the radio must
//                                       //    not be re-tuned right now (a
//                                       //    voice call): optional radio
//                                       //    work such as anchor steering
//                                       //    waits, nothing else is held
//       stop(),                         // the daemon exits -> true when it
//                                       //    started work that needs the loop
//       busy(),                         // -> true while that work runs
//       card_source(ref, ext),          // -> the reader the active card is
//                                       //    really in, or null
//       status(ref, ext),               // -> status row(s), or null
//       esim_guard(ref, op, ext),       // -> null, or { reason } to refuse a
//                                       //    card-changing modem_esim op
//       at_init(ref, ext, info),        // -> AT init steps for this modem:
//                                       //    commands, or settings
//                                       //    { check, want, set, note, reset }
//                                       //    written only when they differ
//                                       //    (atcmd run_sequence)
//       sms_send(ref, ext, number, text, cb),  // -> true when it sends this
//                                       //    modem's SMS itself (SMS over
//                                       //    IMS); cb(err, { parts, ... })
//       ops: { <op>: (ref, ext, args, cb, ctx) },   // ubus modem_plugin;
//                                              // ctx.session: a LuCI login
//                                              // called (confine its paths)
//       read_ops: [ 'status', ... ],           // ...and which of them the
//                                              // read-only twin may call
//       ubus: { 'wwand.<name>[.<x>]': {        // ubus objects of its own,
//                 <method>: { args, call(args, ctx, cb) } } },
//                                              // published beside 'wwand';
//                                              // cb(err, res) as for ops,
//                                              // ctx { session, user }: the
//                                              // rpcd login that called, if any
//     } }
//
// Why a registry and not direct imports: the core must not depend on a
// feature package, and a plugin must not need a core change to exist. What a
// plugin needs from the daemon comes in through deps (see install below);
// nothing reaches into daemon internals.

'use strict';

import * as fs from 'fs';

const PLUGIN_DIR = '/usr/share/ucode/wwand/plugins';

let found = null;

// Scan once per process. main.uc needs the option names before the daemon
// exists (to parse the config) and the daemon needs the same modules later;
// both import this module, so they share the one scan. A plugin that fails to
// load is skipped with a note rather than taking the daemon down: it is an
// optional package, and the core runs without it.
export function list(dir, req, notes)
{
	if (found != null && dir == null)
		return found;

	let out = [];
	let d = dir ?? PLUGIN_DIR;
	let load = req ?? ((n) => require(sprintf('wwand.plugins.%s', n)));

	for (let f in sort(fs.lsdir(d) ?? [])) {
		let m = match(f, /^([a-z0-9_]+)\.uc$/);

		if (!m)
			continue;

		let mod = null;

		try { mod = load(m[1]); }
		catch (e) { push(notes ?? [], sprintf('plugin %s: failed to load (%s)', m[1], e)); }

		if (type(mod?.create) == 'function')
			push(out, { name: mod.name ?? m[1], options: mod.options ?? [], mod: mod });
	}

	if (dir == null)
		found = out;

	return out;
};

// every wwand_modem option some installed plugin reads
export function option_names(plugins)
{
	let out = [];

	for (let p in (plugins ?? list()))
		for (let o in p.options)
			if (index(out, o) < 0)
				push(out, o);

	return out;
};

// Hook the plugins into the daemon object. o: { log, plugins (list()), deps }
// where deps is what every plugin's create() receives besides log.
export function install(self, o)
{
	let log = o.log;
	let instances = null;

	let active = () => {
		if (instances == null) {
			instances = [];

			for (let p in (o.plugins ?? list())) {
				let inst = null;

				// ubus_notify bound to the plugin's own object names, the
				// same rule plugins_ubus publishes them under
				let own = 'wwand.' + p.name;
				let notify = (object, ev, data) =>
					((object == own || index(object ?? '', own + '.') == 0) && o.deps?.ubus_notify)
						? o.deps.ubus_notify(object, ev, data) : false;

				try { inst = p.mod.create({ ...o.deps, log: log, ubus_notify: notify }); }
				catch (e) { log('warn', sprintf('plugin %s: create failed (%s)', p.name, e)); }

				if (inst)
					push(instances, { name: p.name, inst: inst });
			}
		}

		return instances;
	};

	let ext_of = (ref) => self.modems[ref]?.ext ?? {};

	// One plugin that throws must not cost the others their tick, nor the
	// daemon the rest of its own (the tick runs inside a uloop timer, where an
	// exception ends the process). Logged once per plugin until it recovers.
	// Keyed by plugin and modem: a plugin that fails for one modem and not
	// another is logged once, not every tick.
	let tick_failed = {};
	let stopped = false;

	self.plugins_tick = function() {
		// stopped for the daemon's exit: a tick now would undo the stop
		if (stopped)
			return;

		for (let name, entry in self.modems)
			for (let p in active()) {
				if (type(p.inst.tick) != 'function')
					continue;

				let k = p.name + '/' + name;

				try {
					p.inst.tick(name, entry?.ext ?? {});
					delete tick_failed[k];
				}
				catch (e) {
					if (!tick_failed[k])
						log('warn', sprintf('plugin %s: tick for %s failed (%s)', p.name, name, e));
					tick_failed[k] = true;
				}
			}
	};

	// Why this modem's radio must stay off, or null: a plugin that lent its
	// card to another modem says so, and a bring-up of one of its interfaces
	// must not switch the radio back on — two modems would register with one
	// IMSI. Only plugins that already run are asked: one that never started
	// has lent nothing.
	self.plugins_radio_hold = function(ref) {
		for (let p in (instances ?? [])) {
			if (type(p.inst.radio_hold) != 'function')
				continue;

			let r = null;

			try { r = p.inst.radio_hold(ref, ext_of(ref)); } catch (e) { r = null; }

			if (type(r) == 'string' && length(r))
				return sprintf('%s: %s', p.name, r);
		}

		return null;
	};

	// The physical slot a plugin needs this modem on now, { slot, why } with
	// the plugin's name in why, or null. The first plugin that answers wins.
	self.plugins_sim_slot = function(ref) {
		for (let p in (instances ?? [])) {
			if (type(p.inst.sim_slot) != 'function')
				continue;

			let r = null;

			try { r = p.inst.sim_slot(ref, ext_of(ref)); } catch (e) { r = null; }

			if (+(r?.slot ?? 0) > 0)
				return { slot: +r.slot, why: sprintf('%s: %s', p.name, r.why ?? 'needs it') };
		}

		return null;
	};

	// Why optional radio work (a cell scan, a steering lock) must wait now, or
	// null. Unlike radio_hold this never keeps the radio off or fails a
	// bring-up; it only defers work that would cost the user seconds of
	// service while something time-critical runs.
	self.plugins_radio_busy = function(ref) {
		for (let p in (instances ?? [])) {
			if (type(p.inst.radio_busy) != 'function')
				continue;

			let r = null;

			try { r = p.inst.radio_busy(ref, ext_of(ref)); } catch (e) { r = null; }

			if (type(r) == 'string' && length(r))
				return sprintf('%s: %s', p.name, r);
		}

		return null;
	};

	// Whether a stopped plugin still has requests on their way (its busy()).
	// A plugin without busy() that said it had work is given the benefit of
	// the doubt until the caller's deadline.
	self.plugins_busy = function() {
		for (let p in (instances ?? [])) {
			if (!p.stopping)
				continue;

			let b = true;

			if (type(p.inst.busy) == 'function')
				try { b = !!p.inst.busy(); } catch (e) { b = false; }
			else if (!p.waited) {
				p.waited = true;
				log('info', sprintf('plugin %s: stopping, has no busy() — waiting the full grace time', p.name));
			}

			if (b)
				return true;
		}

		return false;
	};

	// The daemon is exiting: each running plugin winds down (a lent card goes
	// back, a remote one is withdrawn so the modem returns to its own).
	// Returns true when one of them started work that needs the event loop
	// for a moment longer — main.uc then runs it briefly before exiting.
	self.plugins_stop = function() {
		let pending = false;

		stopped = true;

		for (let p in (instances ?? [])) {
			if (type(p.inst.stop) != 'function')
				continue;

			try {
				p.stopping = !!p.inst.stop();
				pending = p.stopping || pending;
			}
			catch (e) { log('warn', sprintf('plugin %s: stop failed (%s)', p.name, e)); }
		}

		return pending;
	};

	// Rows plugins add to a modem's status: [ { plugin, label, text, level } ],
	// level 'ok' | 'warn' | 'error'. A plugin's optional `status(ref, ext)`
	// returns one row, an array of them, or null. SYNCHRONOUS AND CHEAP:
	// status() is what LuCI polls every second. A plugin that throws costs its
	// own row, not the status answer — and is logged once, not every second.
	let status_failed = {};

	self.plugins_status = function(ref) {
		let out = [];

		for (let p in active()) {
			if (type(p.inst.status) != 'function')
				continue;

			let r = null;

			try { r = p.inst.status(ref, ext_of(ref)); }
			catch (e) {
				if (!status_failed[p.name])
					log('warn', sprintf('plugin %s: status failed (%s)', p.name, e));
				status_failed[p.name] = true;
				continue;
			}

			for (let row in ((type(r) == 'array') ? r : (r ? [ r ] : [])))
				if (type(row) == 'object' && row.label != null && row.text != null)
					push(out, { plugin: p.name, label: sprintf('%s', row.label),
					            text: sprintf('%s', row.text),
					            level: (index([ 'ok', 'warn', 'error' ], row.level) >= 0) ? row.level : 'ok' });
		}

		return out;
	};

	// Where the modem's active card really is, when a plugin put it there:
	// `card_source(ref, ext)` -> a place name (a reader), or null. The SIM
	// inventory files a remote card under it instead of the modem's slot.
	self.plugins_card_source = function(ref) {
		for (let p in active()) {
			if (type(p.inst.card_source) != 'function')
				continue;

			let r = null;

			try { r = p.inst.card_source(ref, ext_of(ref)); } catch (e) { r = null; }

			if (type(r) == 'string' && length(r))
				return r;
		}

		return null;
	};

	// A plugin that carries this modem's outgoing SMS takes the message:
	// true when one did (it calls cb), false when the modem sends it. The
	// first that says yes wins; one that throws is passed over.
	// A plugin that answered (called cb) has taken it whatever it returns or
	// throws: falling through then would send the SMS twice and answer twice.
	self.plugins_sms_send = function(ref, number, text, cb) {
		for (let p in active()) {
			if (type(p.inst.sms_send) != 'function')
				continue;

			let took = false, answered = false;
			let once = (err, res) => {
				if (answered)
					return;
				answered = true;
				cb(err, res);
			};

			try { took = !!p.inst.sms_send(ref, ext_of(ref), number, text, once); }
			catch (e) {
				log('warn', sprintf('plugin %s: sms_send failed (%s)', p.name, e));
				took = false;
			}

			if (took || answered)
				return true;
		}

		return false;
	};

	// The first plugin that manages this card for this operation, or null.
	// Loading the plugins here is deliberate: a guard that answers "free"
	// because nothing happened to load them yet would let a change through.
	// A guard that throws REFUSES, the opposite of the other hooks: it could
	// not say the card is free, and a profile change on a card a plugin
	// manages is the thing it exists to stop. Unguarded, the throw also ended
	// the daemon (it runs in the modem_esim ubus handler, see modem_plugin).
	self.esim_guard = function(ref, op) {
		for (let p in active()) {
			if (type(p.inst.esim_guard) != 'function')
				continue;

			let g = null;

			try { g = p.inst.esim_guard(ref, op, ext_of(ref)); }
			catch (e) {
				log('warn', sprintf('plugin %s: esim_guard failed (%s) — refusing %s', p.name, e, op));
				return { by: p.name, reason: sprintf('its guard failed: %s', e) };
			}

			if (g)
				return { by: p.name, reason: g.reason };
		}

		return null;
	};

	// The AT init steps the plugins add for a modem, in plugin order. info:
	// the modem's identity (manufacturer, model, revision) and its control
	// protocol. A plugin that throws adds nothing and costs the others
	// nothing.
	self.plugins_at_init = function(ref, info) {
		let out = [];

		for (let p in active()) {
			if (type(p.inst.at_init) != 'function')
				continue;

			try {
				let steps = p.inst.at_init(ref, ext_of(ref), info ?? {});

				// checked HERE, where a throw is caught: atcmd runs the steps
				// inside uloop callbacks, where a bad regex ends the daemon
				for (let st in (type(steps) == 'array') ? steps : []) {
					let rx_ok = (w) => { try { return type(regexp(w)) == 'regexp'; } catch (e) { return false; } };
					let good = (type(st) == 'string') ||
						(type(st) == 'object' && type(st.check) == 'string' &&
						 type(st.set) == 'string' && type(st.want) == 'string' && rx_ok(st.want));

					if (good)
						push(out, st);
					else
						log('warn', sprintf('plugin %s: at_init step ignored (not a command or a {check, want, set} setting): %J',
							p.name, st));
				}
			}
			catch (e) {
				log('warn', sprintf('plugin %s: at_init failed (%s)', p.name, e));
			}
		}

		return out;
	};

	// ubus modem_plugin { modem, plugin, op, args } — and the read-only twin,
	// which passes read_only and may only reach a plugin's read_ops.
	// ctx { session }: the call came from a LuCI login (ubus.uc has already
	// checked that it may reach this plugin). An op that takes a file path
	// confines it for such a caller: a login is not root, a ubus call is.
	self.modem_plugin = function(ref, plugin, op, args, cb, read_only, ctx) {
		let p = filter(active(), (x) => x.name == plugin)[0];

		if (!p)
			return cb({ error: 'no_such_plugin', plugin: plugin });

		let fn = p.inst.ops?.[op];

		if (type(fn) != 'function')
			return cb({ error: 'invalid_op', op: op });

		if (read_only && index(p.inst.read_ops ?? [], op) < 0)
			return cb({ error: 'permission_denied', detail: sprintf('%s is not a read operation', op) });

		if (!self.modems[ref]?.modem)
			return cb({ error: 'no_such_modem', ref: ref });

		// A plugin op runs inside the modem_plugin ubus handler, and an
		// exception there is not the caller's error but the end of the
		// daemon: ucode's ubus binding answers UNKNOWN_ERROR and then calls
		// uloop_end() (lib/ubus.c :1134-1157, :2610-2614, ucode dfc64d4), so
		// the daemon stops and procd restarts it. An op that throws after it
		// already answered is harmless here: the reply is settled once
		// (ubus.uc defer). What it throws LATER, from its own callbacks, this
		// cannot catch — client.request answers the commonest cause, a value
		// the schema cannot carry, as an error instead.
		try {
			fn(ref, ext_of(ref), args ?? {}, cb, { session: !!ctx?.session });
		}
		catch (e) {
			log('warn', sprintf('plugin %s: op %s failed (%s)', p.name, op, e));
			cb({ error: 'plugin_failed', plugin: plugin, op: op, detail: sprintf('%s', e) });
		}
	};

	// The ubus objects plugins publish of their own: [ { plugin, object,
	// methods } ]. Why not one more op behind modem_plugin: rpcd grants whole
	// objects and methods, so a login that may call modem_plugin for one
	// plugin's API would need the wwand-plugin scope to be set up exactly
	// right to be kept from the others. An object of its own is granted in
	// the plain `ubus` scope, and a client (a remote host doing SIM AKA over
	// HTTPS) gets that object and nothing else of wwand.
	//
	// A name must be 'wwand.<plugin>' or below it: a plugin cannot take an
	// object another package owns (ubusd refuses a second publish of a name,
	// and then the first package to start would win). A name taken twice is
	// published once, for the first plugin.
	self.plugins_ubus = function() {
		let out = [], taken = {};

		for (let p in active()) {
			let objs = p.inst.ubus;

			if (type(objs) != 'object')
				continue;

			let own = 'wwand.' + p.name;

			for (let oname, methods in objs) {
				if (oname != own && index(oname, own + '.') != 0) {
					log('warn', sprintf('plugin %s: ubus object %s refused (must be %s or below it)', p.name, oname, own));
					continue;
				}

				if (type(methods) != 'object' || taken[oname])
					continue;

				taken[oname] = true;
				push(out, { plugin: p.name, object: oname, methods: methods });
			}
		}

		return out;
	};
};
