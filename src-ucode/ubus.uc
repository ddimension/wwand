// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — ubus object registration. Maps the 'wwand' ubus object onto the
// daemon core. context_up uses a deferred reply: the request stays open
// until the context reports CONNECTED or fails.

'use strict';

import * as uloop from 'uloop';
import { once as timer_once } from 'wwand.timer';

// Backstop watchdog for a deferred reply. All deferred methods route through a
// daemon op whose own client/AT timeouts guarantee a callback — but a dropped
// callback (a bug on some future path) would otherwise leave the ubus request
// open forever. This far exceeds any legitimate op (a network scan can run a few
// minutes), so it never false-fires; it only frees a genuinely wedged request.
const REPLY_WATCHDOG_MS = 300000;

// defer(req, run, watchdog_ms?): run(reply) starts the backend op and must call
// reply(obj) once with the final response object. Guarantees the request
// completes exactly once: a late/second callback after completion is ignored,
// and the watchdog replies with a timeout error if the backend never calls back.
// Preserves each method's own reply shape (run builds the object). Exported for
// unit testing.
export function defer(req, run, watchdog_ms)
{
	let settled = false;

	let timer = timer_once(watchdog_ms ?? REPLY_WATCHDOG_MS, () => {
		if (settled)
			return;

		settled = true;
		req.reply({ ok: false, error: 'timeout', detail: 'wwand backend did not respond' });
	});

	let reply = (obj) => {
		if (settled)
			return;

		settled = true;
		timer.cancel();
		req.reply(obj);
	};

	// defer BEFORE running: a handler that validates its arguments answers
	// synchronously, and then reply() would land on a request not yet marked
	// deferred. It happens to be harmless in the current ubus binding (the
	// post-handler completion path is skipped once `replied` is set), but that
	// is an internal detail of the binding, not a contract — and the deferred
	// pattern the binding documents is defer-then-reply.
	req.defer();
	run(reply);
};

// ok_reply(reply): the standard deferred-method completion — adapts a daemon
// op's (err, res) callback to the uniform { ok: ... } reply envelope.
let ok_reply = (reply) => (err, res) =>
	reply(err ? { ok: false, ...err } : { ok: true, ...(res ?? {}) });

// ok_sync(r): uniform envelope for LuCI-facing sync methods. Purely additive —
// keeps every field of the daemon result and only adds the ok flag, so existing
// consumers reading fields or .error keep working.
let ok_sync = (r) => (r?.error ? { ok: false, ...r } : { ok: true, ...(r ?? {}) });

export function publish(conn, daemon, log)
{
	// Which plugin a LuCI session may reach. modem_plugin is one method for
	// every plugin, and rpcd grants methods, not arguments: a role granted it
	// for one plugin's page reached every op of every installed plugin — a
	// remote-SIM page reached wwand-ims's mbn_load/mbn_read, which read and
	// write any path as root. So a call that carries a session is also asked
	// of rpcd under a scope of wwand's own: scope "wwand-plugin", object the
	// plugin's name, function "read" or "write". A plugin's ACL file grants
	// it as `"wwand-plugin": [ "<name>" ]` in its read and write blocks
	// (rpcd loads any scope name, session.c rpc_login_setup_acl_scope,
	// rpcd 28faf640). A call without a session is root's (ubus, wwandctl)
	// and passes. null, or the error reply.
	let plugin_denied = (sid, plugin, fn) => {
		if (!length(sid ?? ''))
			return null;

		let r = conn.call('session', 'access', { ubus_rpc_session: sid, scope: 'wwand-plugin',
			object: plugin ?? '', function: fn });

		return r?.access ? null : { ok: false, error: 'permission_denied',
			detail: sprintf('this login may not %s plugin %s (rpcd scope wwand-plugin)',
				fn == 'read' ? 'read' : 'use', plugin ?? '') };
	};

	let obj = conn.publish('wwand', {
		status: {
			args: { ubus_rpc_session: '' },
			call: (req) => daemon.status(),
		},

		modem_list: {
			args: { ubus_rpc_session: '' },
			call: (req) => daemon.status(),
		},

		modem_signal: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => ok_sync(daemon.modem_signal(req.args.modem)),
		},

		// The four per-modem numbers the collectd feed needs from status(), and
		// NOTHING else. This exists so telemetry can be read WITHOUT granting
		// access to status(), which carries iccid/imsi/imei/msisdn — a ubus ACL
		// cannot filter a result, so the only way to keep subscriber
		// identifiers out of an unprivileged reader's hands is a method that
		// never had them. Reached by `wwandctl collectd` running as `nobody`
		// under collectd's exec plugin, which refuses to run as root
		// (ddimension/wwand#14).
		modem_telemetry: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => {
				let st = daemon.status();
				let want = req.args.modem;
				let out = {}, ctxs = {};

				for (let name, m in (st?.modems ?? {})) {
					if (want != null && want != '' && name != want)
						continue;

					out[name] = {
						state: m?.state,
						temperature: m?.temperature,
						attempts: +(m?.attempts ?? 0),
						proto_errors: +(m?.proto_errors ?? 0),
					};
				}

				// collectd also graphs whether each configured connection is up
				// (`gauge-connected`, which reference.md promises), and the collectd
				// feed reads it from this method (wwandctl.uc) — dropping it here
				// stops that gauge silently. ONLY the state:
				// the status context also carries addresses and the interface name,
				// which this deliberately narrow endpoint has no business handing to
				// an unprivileged reader.
				for (let cname, c in (st?.contexts ?? {})) {
					if (want != null && want != '' && c?.modem != want)
						continue;

					ctxs[cname] = { state: c?.state };
				}

				return { modems: out, contexts: ctxs };
			},
		},

		// manual hardware repower/reset via the board profile (also the recovery
		// path). modem optional; defaults to the first configured modem.
		modem_repower: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => ok_sync(daemon.repower_modem(req.args.modem)),
		},

		// admin soft modem reset (QMI: DMS offline->reset, NCM: AT+CFUN=1,1) —
		// the apply step for `deferred` selection/band settings (write ACL).
		// auto interfaces come back up on their own once the modem re-registers.
		modem_reset: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_reset(req.args.modem, ok_reply(reply))),
		},

		// the router is powering down (files/wwand.init shutdown): tell the
		// modems that can hear it. Not for a restart — see hwops.host_shutdown
		host_shutdown: {
			args: { ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) => daemon.host_shutdown(ok_reply(reply))),
		},

		// manual PIN release: enter the PIN once past the low-retry safety block
		// (security relevant — write ACL). `pin` optional (overrides the config).
		modem_sim_puk: {
			args: { modem: '', puk: '', new_pin: '', store: false, ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.sim_puk_unblock(req.args.modem, req.args.puk, req.args.new_pin, ok_reply(reply),
					{ store: !!req.args.store })),
		},

		modem_sim_pin_verify: {
			args: { modem: '', pin: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.sim_pin_verify(req.args.modem, req.args.pin, ok_reply(reply))),
		},

		modem_profiles: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_profiles(req.args.modem, ok_reply(reply))),
		},

		modem_get_settings: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_get_settings(req.args.modem, ok_reply(reply))),
		},

		// every SIM card wwand has seen, by ICCID, and where it is
		// (siminventory.uc)
		sim_inventory: {
			args: { ubus_rpc_session: '' },
			call: (req) => daemon.sim_inventory(),
		},

		modem_sim_slots: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_sim_slots(req.args.modem, ok_reply(reply))),
		},

		// carrier configuration (MBN) over QMI PDC — list / get / set. The
		// protocol-native form of what `AT+QMBNCFG` does on Quectel only.
		modem_carrier_config: {
			args: { modem: '', op: '', id: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_carrier_config(req.args.modem, req.args.op ?? 'get',
					req.args.id, ok_reply(reply))),
		},

		// the modem's own eUICC profile read (no lpac). For an M2M eUICC whose
		// ES10 is SM-SR-managed, this is the only enumeration that works.
		modem_euicc_profiles: {
			args: { modem: '', slot: 0, ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_euicc_profiles(req.args.modem, req.args.slot, ok_reply(reply))),
		},

		// detected modems for the LuCI stable-binding picker (managed + present)
		modem_probe: {
			args: { ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_probe(ok_reply(reply))),
		},

		// power-cycle the card in the active slot and re-read it
		modem_sim_reinit: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_sim_reinit(req.args.modem, ok_reply(reply))),
		},

		modem_sim_switch_slot: {
			args: { modem: '', slot: 0, force: false, ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_sim_switch_slot(req.args.modem, req.args.slot, ok_reply(reply),
					{ force: !!req.args.force })),
		},

		// enable/disable the SIM PIN query (PIN lock); needs the current PIN
		// `store`: write the PIN into the config when none is there (enable
		// only); `force`: go past the low-retry guard (fewer than 2 attempts)
		modem_sim_pin_lock: {
			args: { modem: '', pin: '', enable: false, store: false, force: false, ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_sim_pin_lock(req.args.modem, req.args.pin, req.args.enable, ok_reply(reply),
					{ store: !!req.args.store, force: !!req.args.force })),
		},

		// the last Cell Broadcast messages (read ACL: what the network told
		// every phone in the cell)
		modem_cell_broadcast: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_cell_broadcast(req.args.modem, ok_reply(reply))),
		},

		// USSD: op send|cancel|status (write ACL — a code may book a tariff)
		modem_ussd: {
			args: { modem: '', op: '', text: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_ussd(req.args.modem, req.args.op, req.args.text, ok_reply(reply))),
		},

		// change the SIM PIN; the configured PIN follows when it was the old one
		modem_sim_pin_change: {
			args: { modem: '', old_pin: '', new_pin: '', store: false, force: false, ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_sim_pin_change(req.args.modem, req.args.old_pin, req.args.new_pin, ok_reply(reply),
					{ store: !!req.args.store, force: !!req.args.force })),
		},

		// eSIM management (optional wwand-esim package; reports
		// esim_not_installed when absent)
		// READ-ONLY twin of modem_esim's `profiles` op, and `op` is deliberately
		// NOT a parameter: rpcd grants a METHOD, never a method with certain
		// arguments, so modem_esim has to live in the WRITE set — its other ops
		// enable, disable and delete profiles. That left the status page needing
		// write permission to render a profile list, so a read-only operator was
		// denied on every eUICC box (openwrt/luci#8917).
		//
		// NOT modem_euicc_profiles, which already exists and is read-granted:
		// that one is the modem's own enumeration and needs a QMI UIM client, so
		// it cannot serve an NCM modem at all. This goes through the same APDU
		// ladder as the write method (MBIM UICC -> QMI UIM -> AT), which is what
		// an FM350-GL on NCM is read with.
		modem_esim_profiles: {
			args: { modem: '', slot: 0, ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_esim(req.args.modem, 'profiles',
					{ slot: req.args.slot }, ok_reply(reply))),
		},

		// READ-ONLY twin of modem_esim's `info` op, for the same reason as
		// modem_esim_profiles above: what the eUICC itself says it is
		// (GetEUICCInfo2: SGP.22 version, category, capabilities, free memory)
		// and whether it is an SGP.32 IoT eUICC
		modem_esim_info: {
			args: { modem: '', slot: 0, ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_esim(req.args.modem, 'info',
					{ slot: req.args.slot }, ok_reply(reply))),
		},

		modem_esim: {
			args: { modem: '', op: '', slot: 0, iccid: '',
			        activation_code: '', confirmation_code: '',
			        auto_notify: true, force: false,
			        // discovery: the SM-DS host; notify: one notification
			        smds: '', seq: 0, ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_esim(req.args.modem, req.args.op, req.args, ok_reply(reply))),
		},

		// Optional plugins (plugins.uc): `op` on plugin `plugin` for a modem,
		// `args` passed through. Write ACL: what an op does is the plugin's
		// business, and some change the card.
		modem_plugin: {
			args: { modem: '', plugin: '', op: '', args: {}, ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) => {
				let no = plugin_denied(req.args.ubus_rpc_session, req.args.plugin, 'write');
				if (no)
					return reply(no);
				daemon.modem_plugin(req.args.modem, req.args.plugin, req.args.op || 'status',
					req.args.args, ok_reply(reply), false,
					{ session: !!length(req.args.ubus_rpc_session ?? '') });
			}),
		},

		// its READ-ONLY twin, for the reason given at modem_esim_profiles above
		// (rpcd grants methods, not arguments): it reaches only the ops a plugin
		// lists as read_ops
		modem_plugin_status: {
			args: { modem: '', plugin: '', op: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) => {
				let no = plugin_denied(req.args.ubus_rpc_session, req.args.plugin, 'read');
				if (no)
					return reply(no);
				daemon.modem_plugin(req.args.modem, req.args.plugin, req.args.op || 'status',
					{}, ok_reply(reply), true, { session: !!length(req.args.ubus_rpc_session ?? '') });
			}),
		},

		// a text command over the modem's Intel USB Profile service
		// (hwops.modem_usb_profile). Root only: it can change the modem's USB
		// composition
		modem_usb_profile: {
			args: { modem: '', command: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_usb_profile(req.args.modem, req.args.command, ok_reply(reply))),
		},

		// the card's AKA run by the modem (simops.modem_sim_auth). Root only,
		// like the APDU channel below: the answer carries the session keys
		modem_sim_auth: {
			args: { modem: '', type: '', rand: '', autn: '', network_name: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_sim_auth(req.args.modem, req.args, ok_reply(reply))),
		},

		// raw APDU access (write ACL — security relevant)
		modem_apdu: {
			args: { modem: '', op: '', slot: 0, channel: 0, aid: '', apdu: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_apdu(req.args.modem, req.args.op, req.args, ok_reply(reply))),
		},

		// SMS: list/read (read ACL), delete (write ACL). storage 'SM'|'ME'.
		modem_sms_list: {
			args: { modem: '', storage: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_sms_list(req.args.modem, req.args.storage, ok_reply(reply))),
		},

		modem_sms_read: {
			args: { modem: '', storage: '', index: 0, ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_sms_read(req.args.modem, req.args.storage, req.args.index, ok_reply(reply))),
		},

		modem_sms_send: {
			args: { modem: '', number: '', text: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_sms_send(req.args.modem, req.args.number, req.args.text, ok_reply(reply))),
		},

		// an SMS a plugin received outside the modem (SMS over IMS), written
		// into the modem's store (simops modem_sms_deliver). No LuCI ACL grants it.
		modem_sms_deliver: {
			args: { modem: '', storage: '', pdu: '', via: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_sms_deliver(req.args.modem, req.args.storage, req.args.pdu, req.args.via,
					ok_reply(reply))),
		},

		// `indices` (a list) deletes several in one call and reports
		// { deleted, requested, failed }; `index` (a single number) is kept for
		// callers that predate it and still answers { ok: true }.
		modem_sms_delete: {
			args: { modem: '', storage: '', index: 0, indices: [], ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_sms_delete(req.args.modem, req.args.storage, req.args.index,
					req.args.indices, ok_reply(reply))),
		},

		modem_plmn_lists: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_plmn_lists(req.args.modem, ok_reply(reply))),
		},

		modem_plmn_set: {
			args: { modem: '', list_type: '', entries: [], ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_plmn_set(req.args.modem, req.args.list_type, req.args.entries, ok_reply(reply))),
		},

		modem_plmn_restore: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_plmn_restore(req.args.modem, ok_reply(reply))),
		},

		modem_set_settings: {
			args: { modem: '', settings: {}, ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_set_settings(req.args.modem, req.args.settings, ok_reply(reply))),
		},

		// scan visible operators (COPS=? equivalent); may be slow, so the reply
		// is deferred until the modem answers. NOTE: a real scan often runs
		// MINUTES — interactive callers should use the async start/status pair
		// below instead of this blocking form (kept for CLI use).
		modem_scan: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_scan(req.args.modem, ok_reply(reply))),
		},

		// async scan: start returns immediately, status is polled. Survives the
		// LuCI→uhttpd→rpcd timeout chain that kills a minutes-long blocking call.
		modem_scan_start: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_scan_start(req.args.modem, ok_reply(reply))),
		},

		modem_scan_status: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_scan_status(req.args.modem, ok_reply(reply))),
		},

		// network selection: mode 'auto' or 'manual' + mcc/mnc (write ACL)
		// `mnc` is an INTEGER here, and 310/030 is not 310/30 — two different
		// operators that both arrive as 30, so the leading zero cannot survive
		// this boundary on its own. `mnc_digits` carries the width (2 or 3);
		// omitting it keeps today's behaviour, and an MNC of 100 or more
		// settles itself. Added rather than switching `mnc` to a string so
		// existing callers keep working.
		modem_set_network_selection: {
			args: { modem: '', mode: '', mcc: 0, mnc: 0, mnc_digits: 0,
				ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_set_network_selection(req.args.modem, req.args.mode,
					req.args.mcc, req.args.mnc, ok_reply(reply), req.args.mnc_digits)),
		},

		modem_reattach: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_reattach(req.args.modem, ok_reply(reply))),
		},

		modem_detach: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_detach(req.args.modem, ok_reply(reply))),
		},

		modem_attach: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_attach(req.args.modem, ok_reply(reply))),
		},

		modem_cells: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => ok_sync(daemon.modem_cells(req.args.modem)),
		},

		modem_location: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => ok_sync(daemon.modem_location(req.args.modem)),
		},

		modem_datapath: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => ok_sync(daemon.modem_datapath(req.args.modem)),
		},

		// GNSS: what wwand knows (NMEA port, receiver state) together with the
		// fix its own reader has off that port. Still deferred, though nothing
		// waits on another process any more — the reply shape is a caller's
		// contract and narrowing it to sync would be a separate change.
		modem_gps: {
			args: { modem: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_gps(req.args.modem, ok_reply(reply))),
		},

		modem_at: {
			args: { modem: '', command: '', timeout: 0, ubus_rpc_session: '' },
			call: (req) => {
				// the watchdog must outlast the (user-supplied) AT timeout so it
				// only ever catches a genuinely dropped callback, never a slow but
				// working command.
				let at_to = req.args.timeout > 0 ? req.args.timeout : null;
				let wd = at_to ? (at_to + 30000) : null;

				defer(req, (reply) =>
					daemon.modem_at(req.args.modem, req.args.command, (err, res) =>
						reply(err ? { ok: false, ...err } : { ok: true, response: res.lines }),
					at_to), wd);
			},
		},

		// one raw QMI request / MBIM command (daemon.uc modem_qmi_raw /
		// modem_mbim_raw); the watchdog outlasts the op's own timeout, which
		// the daemon caps at 120 s
		modem_qmi_raw: {
			args: { modem: '', service: 0, message: 0, payload: '', timeout: 0, ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_qmi_raw(req.args.modem, req.args, ok_reply(reply)), 150000),
		},

		modem_mbim_raw: {
			args: { modem: '', service: '', cid: 0, type: '', info: '', timeout: 0, ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_mbim_raw(req.args.modem, req.args, ok_reply(reply)), 150000),
		},

		modem_set_protocol: {
			args: { modem: '', protocol: '', ubus_rpc_session: '' },
			call: (req) => defer(req, (reply) =>
				daemon.modem_set_protocol(req.args.modem, req.args.protocol, ok_reply(reply))),
		},

		context_status: {
			args: { context: '', interface: '', ubus_rpc_session: '' },
			call: (req) => daemon.context_status(req.args.context ?? req.args.interface),
		},

		// read-only current IP settings (proto shim renew path); same shape as
		// context_up's reply but never (re)activates the context
		context_settings: {
			args: { context: '', interface: '', ubus_rpc_session: '' },
			call: (req) => daemon.context_settings(req.args.context ?? req.args.interface),
		},

		context_up: {
			args: { context: '', interface: '', ubus_rpc_session: '' },
			call: (req) => {
				let ref = req.args.context ?? req.args.interface;

				if (ref == null)
					return { up: false, error: 'missing_argument' };

				defer(req, (reply) =>
					daemon.context_up(ref, (err, result) =>
						reply(err ? { up: false, ...err } : result)));
			},
		},

		context_down: {
			args: { context: '', interface: '', ubus_rpc_session: '' },
			call: (req) => {
				let ref = req.args.context ?? req.args.interface;

				if (ref == null)
					return { error: 'missing_argument' };

				defer(req, (reply) =>
					daemon.context_down(ref, (err) => reply(err ? { ...err } : {})));
			},
		},

		// for an external connection monitor — see daemon.context_failed
		context_failed: {
			args: { context: '', interface: '', reason: '', ubus_rpc_session: '' },
			call: (req) => {
				let ref = req.args.context ?? req.args.interface;

				if (ref == null)
					return { error: 'missing_argument' };

				defer(req, (reply) =>
					daemon.context_failed(ref, req.args.reason,
						(err, result) => reply(err ? { ...err } : result)));
			},
		},

		hotplug: {
			args: { action: '', device: '', ubus_rpc_session: '' },
			call: (req) => {
				daemon.hotplug(req.args.action, req.args.device);
				return {};
			},
		},

		reload: {
			args: { ubus_rpc_session: '' },
			call: (req) => {
				if (daemon.reload)
					daemon.reload();

				return {};
			},
		},

		// user-triggered config migration (LuCI modem list). apply=false returns
		// the planned uci changes for preview; apply=true converts the selected
		// legacy proto qmi/mbim/ncm interfaces to proto wwand in place. An empty
		// interfaces list migrates everything migratable.
		migrate: {
			args: { apply: false, interfaces: [], ubus_rpc_session: '' },
			call: (req) => {
				if (!daemon.migrate)
					return { ok: false, error: 'unsupported' };

				return ok_sync(daemon.migrate(req.args.interfaces, req.args.apply));
			},
		},

		// runtime debug switch: ubus call wwand set_log_level '{"level":"debug"}'
		// (reverted to the uci value on reload)
		set_log_level: {
			args: { level: '', ubus_rpc_session: '' },
			call: (req) => {
				if (!req.args.level)
					return { ok: false, error: 'missing_argument' };

				if (!daemon.set_log_level || !daemon.set_log_level(req.args.level))
					return { ok: false, error: 'invalid_level' };

				return { ok: true, level: req.args.level };
			},
		},
	});

	if (!obj && log)
		log('err', 'failed to publish wwand ubus object');

	return obj;
};

// publish_plugins(conn, daemon, log): the plugins' own ubus objects
// (plugins.uc plugins_ubus), each beside 'wwand'. Returns { <name>: object }
// of those published — the daemon's plugin dep ubus_notify sends through
// them; one that fails to publish is logged and skipped, it costs the
// daemon nothing — a plugin is optional.
//
// Every method accepts ubus_rpc_session (rpcd adds it to every call over
// HTTP, and ucode refuses an undeclared argument), and the plugin sees not
// the session id but ctx { session, user }: whether the call carried a
// session, and whose login it is (rpcd keeps the login name as session
// value "username", session.c rpc_handle_login :1206, and `session get`
// returns it under "values", :727, rpcd 28faf640). The user is what a
// plugin keys a per-client allowlist on. Over HTTP uhttpd-mod-ubus puts the
// caller's own session id there; a call without one is a local ubus call,
// from whoever ubusd lets call the object — not a login, not "trusted".
export function publish_plugins(conn, daemon, log)
{
	let out = {};

	let warn = (msg) => log ? log('warn', msg) : null;

	// asynchronous, as every call out of the daemon (main.uc, the netifd
	// calls): a blocking conn.call() would park the single uloop until rpcd
	// answers, and the daemon could serve nothing else meanwhile.
	// cb(username or null).
	let user_of = (sid, cb) => {
		if (!length(sid ?? ''))
			return cb(null);

		try {
			conn.defer('session', 'get', { ubus_rpc_session: sid },
				(ret, r) => cb((ret == 0) ? (r?.values?.username ?? null) : null));
		}
		catch (e) {
			cb(null);
		}
	};

	let method = (plugin, object, mname, m) => ({
		args: { ...(m.args ?? {}), ubus_rpc_session: '' },
		call: (req) => defer(req, (reply) => {
			let a = { ...(req.args ?? {}) };
			let sid = a.ubus_rpc_session;
			delete a.ubus_rpc_session;

			user_of(sid, (user) => {
				// the same reason as at plugins.uc modem_plugin: an
				// exception in a ubus handler ends the daemon
				try {
					m.call(a, { session: !!length(sid ?? ''), user: user }, ok_reply(reply));
				}
				catch (e) {
					warn(sprintf('plugin %s: %s.%s failed (%s)', plugin, object, mname, e));
					reply({ ok: false, error: 'plugin_failed', detail: sprintf('%s', e) });
				}
			});
		}),
	});

	for (let o in (daemon.plugins_ubus ? daemon.plugins_ubus() : [])) {
		let table = {};

		for (let mname, m in o.methods)
			if (type(m?.call) == 'function')
				table[mname] = method(o.plugin, o.object, mname, m);

		let obj = conn.publish(o.object, table);

		if (obj)
			out[o.object] = obj;
		else if (log)
			log('err', sprintf('plugin %s: failed to publish ubus object %s', o.plugin, o.object));
	}

	return out;
};
