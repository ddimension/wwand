// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — SIM / SMS / eSIM / APDU daemon ops, kept apart from daemon.uc.
// install() attaches the ubus-facing methods onto the daemon `self` (same
// pattern as netsel_ops.uc); modem/context state stays on self, the lazy
// esim loader is injected so the daemon keeps owning package presence.

'use strict';

import * as uloop from 'uloop';
import { once as timer_once } from 'wwand.timer';
import * as sim from 'wwand.sim';
import * as sms from 'wwand.sms';
import * as ussd from 'wwand.ussd';
import * as sms_rx from 'wwand.sms_rx';
import * as sms_pdu from 'wwand.sms_pdu';

// The states of a modem's init chain up to and including the SIM step: a
// modem in one of them reads its card as part of that chain.
const INIT_STATES = [ 'INIT_TRANSPORT', 'INIT_SERVICES', 'SIM_UNLOCK' ];

export function install(self, o)
{
	let log = o.log;
	let check_modem = o.check_modem;
	let load_esim = o.load_esim;
	let store_pincode = o.store_pincode;

	// injectable so the deferred card re-read can be driven from a test: this
	// module's only timer is armed after a slot switch, long after the suite's
	// uloop has stopped (tests/test_sim.uc runs it at :1814 and the simops
	// block sits below that), so a real uloop.timer there is unobservable.
	let defer = o.defer ?? ((ms, fn) => timer_once(ms, fn));

	// physical SIM slots: list (status page) and switch (guarded; the modem
	// re-initializes the SIM stack after a switch, recovery handles the rest)
	self.modem_sim_slots = function(ref, cb) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		let m = entry.modem;

		sim.slot_status(m, (err, slots) => {
			if (err)
				return cb({ error: 'sim_transport', detail: err });

			// the last reading, for the SIM inventory: the cards in the
			// slots that are not active are known from here only. Kept on
			// the modem it was read from — a modem gone or replaced
			// meanwhile must not get it (or throw on a null)
			if (self.modems?.[ref]?.modem === m)
				m.slots = slots;

			// alongside the slots, what SHAPE of multi-SIM this modem is. Purely
			// descriptive — see sim.multisim. It is the one thing we cannot
			// determine for hardware we do not own, so it is worth reporting
			// wherever someone does own it.
			// On MBIM the exact figures come from SYS_CAPS, and they are worth
			// one extra round trip: a modem carrying the QMI-over-MBIM
			// passthrough answers the slot list over QMI-UIM, so without asking
			// separately we would infer what the modem can simply state.
			// each card's label from its wwand_sim, for the status page's slot
			// cards — the inactive slot's card included, which is the one a
			// name helps with most before switching to it
			let named = map(slots ?? [], (s) => ({ ...s, name: self.sim_name_of?.(s.iccid, s.imsi, ref) ?? null }));

			if (entry.modem?.read_multisim_caps)
				return entry.modem.read_multisim_caps((caps) =>
					cb(null, { slots: named, multisim: sim.multisim(slots, caps) }));

			cb(null, { slots: named, multisim: sim.multisim(slots, null) });
		});
	};

	// The modem's own read of an eUICC's profiles, without lpac. See
	// sim.euicc_profiles: this is for the card lpac structurally cannot
	// enumerate — an M2M eUICC with no local ES10 — not a replacement for it.
	self.modem_euicc_profiles = function(ref, slot, cb) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		sim.euicc_profiles(entry.modem, slot, (err, profiles) => {
			if (err)
				return cb({ error: 'euicc_read', detail: err });

			cb(null, { slot: +(slot ?? 1) || 1, profiles: profiles });
		});
	};

	// A different card sits behind the modem now: forget everything about the
	// one that left and read the one that arrived. One process for every way a
	// card changes underneath a running modem — a slot switch, and a plugin
	// that swaps the card itself (wwand-rsim: the modem moves to a card in a
	// reader on the router and back, and nothing in the modem's own init chain
	// re-reads the identity for that; HW-observed on 245, 2026-09-26: the
	// status kept the local SIM's IMSI while the remote one was in use).
	// `why` goes into the log.
	self.card_changed = function(ref, why) {
		let m = self.modems?.[ref]?.modem;

		if (!m)
			return false;

		// another CARD, not another profile on the same one: what its ISD-R
		// says has to be asked again (daemon.uc probe_euicc keeps the answer
		// per modem, since a profile switch does not change the chip)
		let ent = self.modems[ref];

		ent._euicc_st = null;
		ent._euicc_for = null;
		ent.euicc = null;

		// a different slot may hold a different eUICC — drop the cached
		// eSIM/APDU backends so they are re-probed, and clear the
		// once-per-object refresh guard + the stale surface data
		delete m._esim_be;
		delete m._apdu_be;
		delete m._esim_refreshed;
		delete m.esim_info;

		// AND THE CARD ITSELF, which that list forgot. Everything cleared
		// below describes the card that just left: its identity, the slot
		// it sat in, and the card-side events the UIM indications reported
		// about it. None of it is re-read on its own — a slot switch does
		// not restart the init chain — so the status page went on showing
		// the previous SIM's ICCID and its parting "session closed: card
		// removed" indefinitely, through a switch BACK as well, because
		// nothing on either path ever clears them (evidence:
		// ddimension/wwand#39, NR7101).
		//
		// modem.uc:2131-2136 already states the rule — card-side
		// diagnostics belong to the card we were talking to — and acts on
		// it during teardown. This path is the other place a card changes
		// underneath us, and it did not.
		m.sim_note = null;
		m.sim_note_for = null;
		m.sim_busy = false;
		m.active_slot = null;

		// AND THE MATCHED PER-SIM OVERRIDE, which is the one that can do
		// damage rather than merely mislead. `active_sim` is the wwand_sim
		// entry resolved for the card that just left, and effective_pincode
		// prefers its `pincode` over the modem's own (sim.uc:59-72) — so
		// the unlock scheduled below would have offered the OLD card's PIN
		// to the new one and spent one of three attempts on it. Its APN and
		// credentials would have applied too, until a reapply replaced it.
		m.active_sim = null;

		if (m.info) {
			m.info.iccid = null;
			m.info.imsi = null;
			m.info.msisdn = null;
		}

		// ...then read the card that arrived, the way an eSIM profile
		// switch does (esim_bridge apply_sim_reset): give the firmware a
		// moment, unlock — a PIN can re-arm with a different card — and
		// run the full per-SIM reapply, which re-matches the wwand_sim
		// override and the attach profile.
		//
		// RE-CHECKED WHEN THE TIMER FIRES, not when it is armed, and on TWO
		// counts. On the AT backends the switch ends in a CFUN reset that
		// re-enumerates the modem, so `entry.modem` can by then be a
		// different object or gone — identity covers that. But ordinary
		// backend recovery tears the SAME object down and starts it again
		// (modem_common make_fail), which identity does not see: the timer
		// belongs to this module, not to the modem, so it outlives the
		// teardown and would talk to a client that is mid-initialisation.
		// `_gen` is the counter both backends already bump on teardown
		// (modem.uc:2054, modem_mbim.uc:3290); NCM has none and degrades to
		// the identity check, which is the case its reset already answers.
		let gen = m._gen;
		// ...and a card change of its own: a remote SIM that comes and goes
		// within the two seconds arms a second re-read without a teardown in
		// between, and the first must not apply the card that has already left
		let cgen = m._card_change_gen = +(m._card_change_gen ?? 0) + 1;

		if (m.reapply_sim)
			defer(2000, () => {
				if (self.modems?.[ref]?.modem !== m || m._gen !== gen || m._card_change_gen !== cgen)
					return;

				// a modem that stopped for lack of a card resumes its init
				// from the SIM step instead: re-reading the identity alone
				// would leave it SIM_BLOCKED on a card that is now there
				if (m.retry_sim?.())
					return;

				// still in its init chain (resumed by an earlier change, or
				// starting): that chain reads the card itself, and a second
				// unlock + re-read beside it is two writers on one SIM
				if (index(INIT_STATES, m.state) >= 0)
					return;

				// fresh: no firmware-cached IMSI, which is the old card's
				// for a while. A card that is slow to initialise (a remote
				// SIM, ~1 s a command) has no IMSI to read yet: asked again,
				// a few times, as long as this is still the card that came
				let tries = 0;
				let read;
				read = () => m.reapply_sim(() => {
					if (m.info?.imsi != null || ++tries >= 6)
						return;

					defer(15000, () => {
						// the same checks as the first read: this card, this
						// modem object, and not inside its init chain, which
						// reads the card itself (NCM has no _gen)
						if (self.modems?.[ref]?.modem === m && m._gen === gen && m._card_change_gen === cgen &&
						    index(INIT_STATES, m.state) < 0)
							read();
					});
				}, { fresh: true });

				sim.unlock(m, read);
			});

		log('notice', sprintf('modem %s: card changed (%s) — re-reading the SIM', ref, why ?? '?'));
		return true;
	};

	// opts: { force } past an ICCID-bound interface using the card, or
	// { for_interface } from that interface's own switch (daemon sim_binding)
	self.modem_sim_switch_slot = function(ref, physical, cb, opts) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		if (!(physical > 0))
			return cb({ error: 'invalid_slot' });

		let user = self.sim_bound_user?.(ref, opts);

		if (user)
			return cb({ error: 'sim_in_use', interface: user,
			            detail: sprintf('interface %s is bound to the card in use; ifdown it first, or pass force', user) });

		sim.switch_slot(entry.modem, physical, (err, res) => {
			if (err)
				return cb({ error: 'sim_transport', detail: err });

			// idempotency guard: slot already active — nothing switched, keep caches
			if (res?.unchanged) {
				log('info', sprintf('modem %s: SIM slot %d already active — not switching', ref, physical));
				return cb(null, { slot: physical, unchanged: true });
			}

			self.card_changed(ref, sprintf('SIM slot %d', physical));

			// THE SWITCH KNOWS WHICH SLOT IS ACTIVE NOW, so say it. card_changed
			// forgets the old one (it serves re-inits and plugin swaps too,
			// where the slot is not known), and the slot status list is read
			// once per registration — left as it was, it still showed the slot
			// switched away from as active. The APDU layer maps the physical
			// slot to QMI's logical one by exactly these two (sim.uc uim_slot):
			// with the eUICC switched in, the eSIM page addressed "slot 2" and
			// QMI refused it (NOT_SUPPORTED) until a restart re-read the list
			// (HW-seen on 245, 2026-10-15).
			let m = entry.modem;

			m.active_slot = +physical;

			// Two rows change, no more: the target is now logical slot 1 —
			// what switch_slot asked for (SWITCH_SLOT { logical: 1 }), so the
			// number the list held for it while inactive is not to be trusted
			// — and the slot that held logical 1 gave it up. Another executor's
			// active slot (DSDA/DSDS) is untouched. A list that carries no
			// logical numbers (AT/NCM) only gets its active flags.
			let qmi_rows = length(filter(m.slots ?? [], (sl) => sl.logical_slot != null)) > 0;

			for (let sl in (m.slots ?? [])) {
				if (+sl.physical == +physical) {
					sl.active = true;

					if (qmi_rows)
						sl.logical_slot = 1;
				}
				else if (sl.active && (!qmi_rows || +sl.logical_slot == 1))
					sl.active = false;
			}

			log('notice', sprintf('modem %s: switched to SIM slot %d', ref, physical));
			cb(null, { slot: physical });
		});
	};

	// Re-initialise the SIM in the active slot without resetting the modem:
	// power the card off and on (sim.power_cycle — QMI UIM, MBIM UICC reset,
	// or an AT CFUN cycle), then re-read it as after a slot switch. For a card
	// swapped in a slot the modem does not watch (ddimension/openwrt-repo#3);
	// far lighter than a modem reset. A data session drops and comes back by
	// the normal transient-loss path.
	self.modem_sim_reinit = function(ref, cb) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		let m = entry.modem;
		let slot = +(m.active_slot ?? m.config?.sim_slot ?? 1) || 1;

		log('notice', sprintf('modem %s: re-initialising the SIM in slot %d', ref, slot));

		sim.power_cycle(m, slot, (err) => {
			if (err)
				return cb({ error: 'sim_transport', detail: err });

			self.card_changed(ref, sprintf('SIM slot %d re-initialised', slot));
			cb(null, { slot: slot });
		});
	};

	// Where the card's PIN comes from at the next SIM step, as
	// sim.effective_pincode resolves it (the one-shot override aside): the
	// wwand_sim matched to the card when it carries one, else the modem.
	// -> { stype, section, value, holder } (holder: the running object to
	// update in place, so the reload after the write finds nothing to do).
	let pin_source = (ref, m) => {
		let sp = m.active_sim?.pincode;

		if (sp != null && sp != '' && m.active_sim.section)
			return { stype: 'wwand_sim', section: m.active_sim.section, value: sp, holder: m.active_sim };

		return { stype: 'wwand_modem', section: ref, value: m.config?.pincode ?? '', holder: m.config };
	};

	// Put `pin` into the config after the card accepted it. `old` = the PIN
	// the card held before: the source is rewritten only while it still holds
	// that one, so a PIN configured for another card (a per-SIM override the
	// card does not match) is never touched. `store` = also write it where no
	// PIN is configured at all. -> the `config` part of the reply.
	let keep_pin = (ref, m, pin, old, store) => {
		let src = pin_source(ref, m);

		if (src.value == pin)
			return { updated: false, reason: 'unchanged', section: src.section };

		if (src.value == '' ? !store : (old == null || src.value != old))
			return { updated: false, reason: (src.value == '') ? 'none_configured' : 'configured_pin_differs',
			         section: src.section };

		if (type(store_pincode) != 'function')
			return { updated: false, reason: 'no_writer' };

		let w = store_pincode(src.section, src.stype, pin, src.value,
			{ iccid: m.info?.iccid, imsi: m.info?.imsi });

		if (w?.written && src.holder)
			src.holder.pincode = pin;

		return { updated: !!w?.written, reason: w?.reason, section: src.section };
	};

	let pin_args = (pin) => match(pin ?? '', /^[0-9]{4,8}$/);

	// opts: { store, force }. `store` writes the PIN into the config when the
	// query is turned ON and none is configured — the next boot asks for it.
	self.modem_sim_pin_lock = function(ref, pin, enable, cb, opts) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		if (!length(pin ?? ''))
			return cb({ error: 'missing_pin' });

		if (!pin_args(pin))
			return cb({ error: 'invalid_pin', detail: 'PIN must be 4-8 digits' });

		sim.set_pin_lock(entry.modem, enable, pin, (err, res) => {
			if (err)
				return cb(err);

			log('notice', sprintf('modem %s: SIM PIN query %s', ref, enable ? 'enabled' : 'disabled'));

			// the snapshot status() shows was read at the SIM step; without
			// this the page goes on showing the old state until the next start
			let m = entry.modem;

			m.pin1 = { ...(m.pin1 ?? {}), enabled: !!enable, state: enable ? 2 : 3 };

			// the card just took this PIN, so it is the right one: a source
			// holding another value would fail the next SIM step. NOT when the
			// query was on already — then nothing was sent, the card never saw
			// the PIN, and a typo would be stored as the PIN to enter at start.
			if (enable && opts?.store && !res.already)
				res.config = keep_pin(ref, entry.modem, pin, pin_source(ref, entry.modem).value, true);
			else if (enable && opts?.store)
				res.config = { updated: false, reason: 'not_verified' };

			cb(null, res);
		}, { force: !!opts?.force });
	};

	// change PIN1 (ubus modem_sim_pin_change). The configured PIN follows when
	// it was the old one: otherwise the next start enters a PIN the card no
	// longer has, and the SIM step burns an attempt on every start until the
	// low-retry guard stops it. opts: { store, force }.
	self.modem_sim_pin_change = function(ref, old_pin, new_pin, cb, opts) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		if (!pin_args(old_pin) || !pin_args(new_pin))
			return cb({ error: 'invalid_pin', detail: 'PINs must be 4-8 digits' });

		sim.change_pin(entry.modem, old_pin, new_pin, (err, res) => {
			if (err)
				return cb(err);

			log('notice', sprintf('modem %s: SIM PIN changed (via %s)', ref, res.via));

			res.config = keep_pin(ref, entry.modem, new_pin, old_pin, !!opts?.store);
			cb(null, res);
		}, { force: !!opts?.force });
	};

	// USSD (ubus modem_ussd): op 'send' { text } — a code, or the answer to
	// the question the network asked last; 'cancel'; 'status' (the session
	// and the last message, network-initiated ones included). ussd.uc never
	// re-sends a code over a second transport.
	self.modem_ussd = function(ref, op, text, cb) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		let m = entry.modem;

		if (op == 'send')
			return ussd.send(m, text, (err, res) => {
				if (!err)
					log('info', sprintf('modem %s: USSD answered via %s%s', ref, res.via,
						res.action_required ? ' (the network wants a reply)' : ''));
				cb(err, res);
			});

		if (op == 'cancel')
			return ussd.cancel(m, cb);

		if (op == 'status' || op == null || op == '')
			return cb(null, ussd.status(m) ?? { session: 'idle', via: null, last: null });

		cb({ error: 'invalid_argument', detail: 'op is send, cancel or status' });
	};

	// the last Cell Broadcast messages (ubus modem_cell_broadcast), newest
	// first, and whether the config switches the feature (null = untouched)
	self.modem_cell_broadcast = function(ref, cb) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		cb(null, { configured: entry.modem.config?.cell_broadcast ?? null,
		           messages: sms_rx.messages(entry.modem) });
	};

	// raw APDU channel (eSIM foundation; also used by the lpac glue).
	// op: 'open' {slot, aid} -> {channel, select_response}
	//     'send' {slot, channel, apdu} -> {response}
	//     'close' {slot, channel} -> {}
	self.modem_apdu = function(ref, op, params, cb) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		let slot = +(params?.slot ?? 1);

		switch (op) {
		case 'open':
			return sim.apdu_open(entry.modem, slot, params?.aid ?? '', (err, res) =>
				cb(err ? { error: 'sim_transport', detail: err } : null, res));

		case 'send':
			return sim.apdu_send(entry.modem, slot, +(params?.channel ?? 0), params?.apdu ?? '',
				(err, res) => cb(err ? { error: 'sim_transport', detail: err } : null,
				                 err ? null : { response: res }));

		case 'close':
			return sim.apdu_close(entry.modem, slot, +(params?.channel ?? 0), (err) =>
				cb(err ? { error: 'sim_transport', detail: err } : null, err ? null : {}));

		default:
			return cb({ error: 'invalid_op', op: op });
		}
	};

	// The card's AKA, run by the MODEM rather than over an APDU channel of our
	// own: params { type: 'aka' | 'akap', rand, autn (32 hex digits each),
	// network_name (AKAP only) }. Answers { res, ck, ik } or { sync: true,
	// auts } in hex — the shape of wwand-ims's USIM path — or { error: 'mac' |
	// 'amf' } for a challenge the card refused. MBIM only for now (its Auth
	// service); every other backend answers unsupported_on_backend. The keys
	// it returns are secrets: nothing here logs them.
	self.modem_sim_auth = function(ref, params, cb) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		let kind = params?.type || 'aka';
		let hex32 = (v) => type(v) == 'string' && match(v, /^[0-9a-fA-F]{32}$/);

		if (kind != 'aka' && kind != 'akap')
			return cb({ error: 'invalid_type', type: kind });

		if (!hex32(params?.rand) || !hex32(params?.autn))
			return cb({ error: 'invalid_challenge', detail: 'rand and autn are 16 bytes each, as 32 hex digits' });

		if (kind == 'akap' && !length(params?.network_name ?? ''))
			return cb({ error: 'invalid_network_name', detail: "AKA' needs the access network's name" });

		if (type(entry.modem?.sim_auth) != 'function')
			return cb({ error: 'unsupported_on_backend' });

		entry.modem.sim_auth(lc(params.rand), lc(params.autn),
			(kind == 'akap') ? params.network_name : null, cb);
	};

	// SMS list/read/delete. `storage` 'SM' (SIM) or 'ME' (modem). Backend-neutral
	// (sms.uc dispatches QMI-WMS / MBIM / AT); unsupported_on_backend when none.
	self.modem_sms_list = function(ref, storage, cb) {
		let entry = check_modem(ref, cb);
		if (entry)
			sms.sms_list(entry.modem, storage ?? 'SM', cb);
	};

	self.modem_sms_read = function(ref, storage, index, cb) {
		let entry = check_modem(ref, cb);
		if (entry)
			sms.sms_read(entry.modem, storage ?? 'SM', +index, cb);
	};

	// `indices` deletes a SET in one call; `index` stays for the single-message
	// callers that predate it (and keeps their plain { ok: true } reply shape).
	// Not a "delete all": see the comment on sms.sms_delete for why a bulk
	// primitive is the wrong thing to expose here at all.
	self.modem_sms_delete = function(ref, storage, index, indices, cb) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		// AN EMPTY SELECTION MUST NOT DELETE ANYTHING.
		//
		// An omitted `index` reaches here as null, and `+null` is 0 in ucode
		// (measured on the host interpreter, 2026-09-19) — so `indices: []`
		// used to fall through to "delete index 0" and issue a real delete.
		// HW-confirmed on an NR7101: the modem answered +CMS ERROR 321
		// (invalid memory index), which it only does because the command was
		// actually sent. On a card whose slot 0 is occupied, that message
		// would simply be gone (2026-09-12).
		//
		// ubus does NOT default-fill a declared argument: the policy in ubus.uc
		// is validation only, and req.args carries what the caller sent and
		// nothing else. Either mechanism produces the same symptom, which makes
		// the wrong one easy to believe — and believing it invites
		// "fixing" the `?? default` patterns elsewhere in this tree that work
		// precisely because the key is absent.
		//
		// So a bare `index` must be positive. That does refuse a real slot: QMI
		// WMS numbers its memory indexes from 0 (a listing with slot 0 in ME and
		// a delete of [0, 1, 2] in SM: ddimension/wwand#94), and so may AT. A
		// bare 0 cannot be told apart from the placeholder an empty LuCI
		// selection sends next to its list, so slot 0 is reached through
		// `indices` only — sms_delete takes 0 there, and wwandctl sends a list.
		let which = (type(indices) == 'array' && length(indices)) ? indices
			: ((+index > 0) ? +index : null);

		if (which == null)
			return cb({ error: 'no_index' }, null);

		sms.sms_delete(entry.modem, storage ?? 'SM', which, cb);
	};

	// A plugin may carry the modem's outgoing SMS (plugins_sms_send: wwand-ims
	// with SMS over IMS on); else the modem sends it.
	self.modem_sms_send = function(ref, number, text, cb) {
		let entry = check_modem(ref, cb);
		if (!entry)
			return;
		if (!length(number ?? '') || text == null)
			return cb({ error: 'invalid_argument' });
		if (self.plugins_sms_send?.(ref, number, text, cb))
			return;
		sms.sms_send(entry.modem, number, text, cb);
	};

	// An SMS a plugin received outside the modem (wwand-ims: SMS over IMS),
	// as its SMS-DELIVER TPDU behind an SMSC address — the form the modems
	// deliver it in (sms_pdu.decode_deliver). Written into the modem's own
	// store `storage` ('ME' by default, or 'SM') as received and unread
	// (sms.sms_write), and announced like one the modem received (the event
	// `sms`). From then on it is an SMS of that store like any other. A full
	// or refusing store is the caller's error to report (the network delivers
	// it again later). Not for LuCI: no ACL grants it.
	self.modem_sms_deliver = function(ref, storage, pdu, via, cb) {
		let entry = check_modem(ref, cb);
		if (!entry)
			return;
		let st = (uc(storage ?? '') == 'SM') ? 'SM' : 'ME';
		let m = sms_pdu.decode_deliver(pdu ?? '');
		if (!m)
			return cb({ error: 'invalid_pdu' }, null);
		sms.sms_write(entry.modem, st, pdu, (err, res) => {
			if (err)
				return cb(err, null);
			entry.modem._emit?.('sms', { storage: st, index: res.index, sender: m.sender, text: m.text,
				timestamp: m.timestamp, concat: m.udh ? { ref: m.udh.ref, part: m.udh.part,
				total: m.udh.total } : null, via: via ?? 'plugin' });
			cb(null, { ok: true, storage: st, index: res.index });
		});
	};

	// eSIM download/notification bridge (optional wwand-esim, esim_bridge.uc); lazy.
	// The card's profile list changed (bridge `changed`): read it again into
	// modem.esim_info, which status `esim` and the SIM inventory derive from.
	// Delayed, because an enable is followed by the SIM power-cycle and the
	// card answers nothing while it is down; one retry for the same reason.
	// The EID is read again too: card_changed drops esim_info along with it.
	// the bridge instance (load_esim_bridge below); declared ahead of the
	// re-read, which asks it whether a host session is running
	let esim_bridge = null;

	// One re-read per modem at a time: several quick operations (enable,
	// then notify) coalesce into the one already armed.
	let profiles_pending = {};
	// a change reported while a re-read is armed or running: that read may
	// already have the old list, so one more follows it
	let profiles_dirty = {};
	let profiles_changed;   // forward-declared: it re-arms itself (ucode TDZ)

	// the read ended (read, given up, modem gone): a change that came in
	// meanwhile gets its own
	let profiles_done = (ref, slot) => {
		delete profiles_pending[ref];

		if (profiles_dirty[ref]) {
			delete profiles_dirty[ref];
			profiles_changed(ref, slot);
		}
	};
	profiles_changed = (ref, slot, retry, waited) => {
		if (!retry && !waited && profiles_pending[ref]) {
			profiles_dirty[ref] = true;
			return;
		}

		profiles_pending[ref] = true;

		defer(retry ? 15000 : 5000, () => {
			let m = self.modems?.[ref]?.modem;

			if (!m) {
				profiles_done(ref, slot);
				return;
			}

			// another host session on the ISD-R (a download, a plugin's
			// session) is running: a read beside it corrupts that session
			// (esim_bridge busy) — wait for it, up to a minute
			if (esim_bridge?.busy?.()) {
				if (+(waited ?? 0) < 12)
					return profiles_changed(ref, slot, retry, +(waited ?? 0) + 1);

				profiles_done(ref, slot);
				return;
			}

			let again = () => {
				if (!retry)
					return profiles_changed(ref, slot, true);
				profiles_done(ref, slot);
			};

			self.modem_esim(ref, 'eid', { slot: slot }, (e1, r1) => {
				if (e1)
					return again();

				self.modem_esim(ref, 'profiles', { slot: slot }, (e2, r2) => {
					if (e2 || self.modems?.[ref]?.modem !== m)
						return again();

					profiles_done(ref, slot);
					m.esim_info = { eid: r1?.eid ?? m.esim_info?.eid ?? null, profiles: r2?.profiles ?? [] };
					log('info', sprintf('modem %s: eSIM profile list re-read (%d profiles)', ref, length(m.esim_info.profiles)));
				});
			});
		});
	};

	let load_esim_bridge = () => {
		if (esim_bridge === false)
			return null;

		if (!esim_bridge) {
			let esim = load_esim();
			let mod = null;

			if (esim) {
				try { mod = require('wwand.esim_bridge'); }
				catch (e) { mod = null; }
			}

			if (!mod) {
				esim_bridge = false;
				return null;
			}

			esim_bridge = mod.create({
				esim: esim,
				log: log,
				modem_of: (ref) => self.modems[ref],
				changed: (ref, slot) => profiles_changed(ref, slot),
			});
		}

		return esim_bridge;
	};

	// Operations that change what is on the card or tell the SM-DP+ about it.
	// Refused while a plugin manages the card (plugins.uc esim_guard): such a
	// plugin keeps its own record of the card, and a change made past it puts
	// the two out of step. `force: true` is the way past it, for someone who
	// knows.
	const ESIM_CHANGING = { download: true, enable: true, disable: true, delete: true, notify: true };

	self.modem_esim = function(ref, op, params, cb) {
		let br = load_esim_bridge();

		if (!br)
			return cb({ error: 'esim_not_installed' });

		let g = (ESIM_CHANGING[op] && !params?.force) ? self.esim_guard?.(ref, op) : null;

		if (g)
			return cb({ error: 'esim_managed', by: g.by,
			            detail: sprintf('%s; pass force to override', g.reason ?? sprintf('this card is managed by %s', g.by)) });

		// enable and disable change the card in use (see modem_sim_switch_slot)
		let user = (op == 'enable' || op == 'disable') ? self.sim_bound_user?.(ref, params) : null;

		if (user)
			return cb({ error: 'sim_in_use', interface: user,
			            detail: sprintf('interface %s is bound to the card in use; ifdown it first, or pass force', user) });

		return br.modem_esim(ref, op, params, cb);
	};

	// The eSIM bridge for a plugin that runs its own host session on the card
	// (esim_bridge session_run), or null without wwand-esim.
	self.esim_bridge = () => load_esim_bridge();

	// The connection generation of a modem: a token that changes with every new
	// data session and is null while none is up. For a plugin that has to wait
	// for a NEW session — "connected" alone is true again before the old
	// session has even been dropped. Contexts in name order, so a modem with
	// two interfaces answers the same one each time.
	self.connection_token = function(ref) {
		for (let name in sort(keys(self.contexts))) {
			let c = self.contexts[name];

			if (c?.cfg?.modem == ref && c.ctx?.state == 'CONNECTED')
				return sprintf('%s:%d', name, c._conn_seq ?? 0);
		}

		return null;
	};

	// Re-read the card's profile list into the record status `esim` shows —
	// the one the esim_ready bring-up read fills — and hand it to cb.
	self.esim_refresh = function(ref, eid, slot, cb) {
		self.modem_esim(ref, 'profiles', { slot: slot }, (e, r) => {
			let m = self.modems[ref]?.modem;

			if (e || !m)
				return;

			m.esim_info = { eid: eid, profiles: r?.profiles ?? [] };
			cb?.(m.esim_info.profiles);
		});
	};

	// SIM PLMN selector lists (settings editor; user list is editable on SIMs
	// that carry EF 6F60 — absent lists read as null)
	self.modem_plmn_lists = function(ref, cb) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		// read_plmn_lists falls back to AT+CPOL for the user list, so a modem
		// with no UIM client (NCM) or one that rejects UIM EF reads (E392) still
		// returns its user list; MBIM modems get the passthrough UIM on demand
		// (_ensure_uim). Only a modem with none of the three is stuck.
		if (!entry.modem.uim && !entry.modem.at && !entry.modem._ensure_uim)
			return cb({ error: 'no_sim_transport' });

		sim.read_plmn_lists(entry.modem, (lists) => cb(null, lists));
	};

	// write a preferred-PLMN list. `list_type` selects which one: 'nas' (the QMI
	// NAS preferred-networks list) or 'user' (the SIM EF 6F60 user list via
	// AT+CPOL). entries: [ { mcc, mnc, gsm, utran, eutran, ngran } ] in priority
	// order; the daemon reads it back for cross-verification.
	self.modem_plmn_set = function(ref, list_type, entries, cb) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		if (type(entries) != 'array')
			return cb({ error: 'invalid_entries' });

		if (index([ 'user', 'nas', 'fplmn' ], list_type) < 0)
			return cb({ error: 'invalid_list_type', list_type: list_type });

		log('notice', sprintf('modem %s: writing %d %s PLMN record(s)', ref, length(entries), list_type));

		sim.write_plmn(entry.modem, list_type, entries, cb);
	};

	// apply this modem's configured plmn list (wwand_modem option plmn_list) on
	// demand — the "restore now" button. Uses the same type-aware write + logging
	// as the pre-radio-on hook.
	self.modem_plmn_restore = function(ref, cb) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		// the effective list = per-SIM (active card) override, else the modem's —
		// same resolution as the boot-time restore, so "restore now" applies the
		// SAME list the daemon would at radio-on.
		let r = sim.effective_plmn_restore(entry.modem);

		if (type(r) != 'object' || type(r.entries) != 'array' || !length(r.entries))
			return cb({ error: 'no_configured_list' });

		let kind = (r.type == 'nas') ? 'nas' : (r.type == 'fplmn') ? 'fplmn' : 'user';

		log('notice', sprintf('modem %s: restoring the configured %s list (%d records)',
			ref, kind, length(r.entries)));

		sim.write_plmn(entry.modem, kind, r.entries, cb);
	};

	// manual PIN release: enter the PIN past the low-retry safety block (with <=1
	// attempt left the daemon refuses to auto-enter, to avoid burning the last try
	// into a PUK lock). Optional `pin` overrides the configured one. The one-shot
	// pin_force/_pin_override flags clear on the next registered/sim_blocked event.
	self.sim_pin_verify = function(ref, pin, cb) {
		let entry = self.modems[ref];

		if (!entry?.modem)
			return cb({ error: 'no_such_modem', ref: ref });

		entry.modem.pin_force = true;

		if (pin != null && pin != '')
			entry.modem._pin_override = pin;

		log('warn', sprintf('modem %s: manual PIN release requested (entering PIN past the low-retry guard)', ref));

		entry.modem.stop();
		entry.modem.start();

		cb(null, { ok: true });
	};

	// PUK entry (ubus modem_sim_puk): unblock a PUK-locked SIM and set a NEW
	// PIN in one operation. Digits-only validation keeps it AT/shell-safe; the
	// transport chain in sim.unblock_puk never retries a PUK on a second
	// transport (wrong PUKs brick the SIM). On success the state machine
	// restarts with the new PIN as a one-shot override, and the configured PIN
	// follows it (keep_pin: whatever the source held, the card now has the new
	// one; `store` writes it where none is configured). opts: { store }.
	self.sim_puk_unblock = function(ref, puk, new_pin, cb, opts) {
		let entry = check_modem(ref, cb);

		if (!entry)
			return;

		if (!match(puk ?? '', /^[0-9]{8}$/))
			return cb({ error: 'invalid_puk', detail: 'PUK must be 8 digits' });

		if (!match(new_pin ?? '', /^[0-9]{4,8}$/))
			return cb({ error: 'invalid_pin', detail: 'new PIN must be 4-8 digits' });

		log('warn', sprintf('modem %s: PUK entry requested (unblock + set new PIN)', ref));

		sim.unblock_puk(entry.modem, puk, new_pin, (err, res) => {
			if (err)
				return cb(err);

			let kept = keep_pin(ref, entry.modem, new_pin,
				pin_source(ref, entry.modem).value, !!opts?.store);

			entry.modem._pin_override = new_pin;
			entry.modem.pin_force = true;
			entry.modem.stop();
			entry.modem.start();

			cb(null, { ...res, config: kept,
				note: (kept.updated || kept.reason == 'unchanged') ? null
					: 'SIM unblocked - update the configured pincode to the new PIN' });
		});
	};
};
