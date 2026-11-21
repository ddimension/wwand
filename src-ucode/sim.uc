// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — SIM PIN handling: UIM service first, legacy DMS fallback.
//
// sim.unlock(modem, cb) drives the card to a usable state.
//   cb(null, { status: 'ready' | 'no_pin_needed' })  on success
//   cb({ blocked: true, reason: ... })               terminal, do not retry
//   cb({ error: ... })                               transient failure
//
// Load-bearing behaviors preserved from the old proto handler:
// - retry-count guard: never send a PIN when too few tries remain
//   (< 1 left on UIM, < 2 on legacy DMS)
// - QMI error 26 ("no effect") on DMS verify means "PIN not needed"
// - settle delay after successful verify when no card-status indication
//   confirms readiness

'use strict';

import * as uloop from 'uloop';
import * as hexmod from 'wwand.codec.hex';
import * as backend from 'wwand.backend';
import * as uimmod from 'wwand.codec.schema.uim';
import * as sim_plmn from 'wwand.sim_plmn';
import * as siminventory from 'wwand.siminventory';

const QMI_ERR_NO_EFFECT = 26;

// how often to re-poll a card that is still initializing
const CARD_POLL_TRIES = 10;
const CARD_POLL_MS = 1000;

function find_app(card_status)
{
	for (let card in (card_status?.cards ?? [])) {
		if (card.card_state != uimmod.CARD_STATE_PRESENT)
			continue;

		let best = null;

		for (let app in (card.applications ?? [])) {
			if (app.type == uimmod.APP_TYPE_USIM)
				return { card: card, app: app };

			if (app.type == uimmod.APP_TYPE_SIM && !best)
				best = { card: card, app: app };
		}

		if (best)
			return best;
	}

	return null;
}

// the PIN to try: a per-SIM override (config wwand_sim matched to the active
// card's ICCID, set on modem.active_sim before unlock) wins over the modem's
// default pincode; an empty override falls through to the modem default.
export function effective_pincode(modem)
{
	// a manual PIN release (the pin-verify ubus method) sets a one-shot override
	// that wins over the configured PIN — used to unlock past the low-retry block.
	if (modem._pin_override != null && modem._pin_override != '')
		return modem._pin_override;

	let sp = modem.active_sim?.pincode;

	if (sp != null && sp != '')
		return sp;

	return modem.config?.pincode;
};

// PIN-safety threshold: with this many verify attempts left (or fewer), do NOT
// auto-enter the PIN — burning the last try locks the SIM to PUK. The daemon
// blocks and waits for a manual release (modem.pin_force, set by the pin-verify
// ubus call). Shared by all backends so the behaviour is uniform.
export const PIN_MIN_RETRIES = 2;

// decide whether to block auto PIN entry given the remaining attempts; returns
// a blocked reason string, or null to proceed. `force` = a manual release.
export function pin_block_reason(retries, force)
{
	if (retries == null || force)
		return null;

	if (retries < 1)
		return 'retries_exhausted';   // 0 left — PUK needed

	if (retries < PIN_MIN_RETRIES)
		return 'pin_retries_low';     // precautionary block, releasable manually

	return null;
};

// A CARD POLL MUST NOT OUTLIVE ITS SESSION. The retries below re-enter
// unlock_uim/unlock_dms, which re-read modem.uim / modem.dms at entry — and
// teardown nulls those (modem.uc:2081). An anonymous timer firing after an
// unplug or a config reload inside the up-to-10 s poll window therefore
// dereferenced null, and a throw inside a uloop callback ends the program: the
// next timer never runs and uloop.run() does not return (measured 2026-09-19).
// The generation says whether the wait still belongs to anyone.
//
// A CANCELLED REQUEST IS NOT AN ANSWER ABOUT THE CARD. Teardown destroys the
// clients, which completes everything in flight with `cancelled` — and every
// callback below used to translate that into a statement it had no basis for:
// "card_status failed", "the PIN was refused", "no PIN needed", "the unlock was
// not confirmed". The last two are the dangerous ones. A refused PIN enters the
// TERMINAL sim-blocked path, where make_fail's cancellation exemption never
// applies, and "no PIN needed" advances the init chain for a modem that is
// gone.
function cancelled(err)
{
	return err?.error == 'cancelled';
};

function poll_again(modem, gen, fn)
{
	uloop.timer(modem.timing?.card_poll ?? CARD_POLL_MS, () => {
		if ((modem._gen ?? 0) != gen)
			return;

		fn();
	});
};

// install the card-readiness watch ONCE PER CLIENT and dispatch to whoever is
// waiting now. client.on is append-only with no removal, so registering it per
// PIN verify accumulated a closure for every re-unlock over the life of one
// client — an eSIM or slot switch re-verifies, and every old handler then ran on
// every indication. Keyed on the CLIENT, not the modem: a new incarnation gets a
// new client and must hook it again.
function watch_card_ready(modem, uim, on_ready)
{
	// THE WAITER LIVES ON THE CLIENT, and carries an owner token. A single
	// modem-wide slot let two unlocks steal from each other: init calls
	// sim.unlock (modem_init_qmi.uc:753) while the eSIM path schedules its own
	// (esim_bridge.uc:775), and nothing serialises them — the second overwrote
	// the first, and whichever finished first cleared the OTHER's waiter.
	let mine = {};

	uim._card_ready_cb = on_ready;
	uim._card_ready_owner = mine;

	if (!uim._card_ready_hooked) {
		uim._card_ready_hooked = true;

		uim.on('CARD_STATUS_IND', (idata) => {
			let f = find_app(idata.card_status);

			if (f?.app?.state == uimmod.APP_STATE_READY && uim._card_ready_cb)
				uim._card_ready_cb();
		});
	}

	// retire — but only if the waiter is still ours
	return () => {
		if (uim._card_ready_owner != mine)
			return;

		uim._card_ready_cb = null;
		uim._card_ready_owner = null;
	};
};

// The QMI card status is the LOCAL slot's card. When a remote SIM is presented
// over UIM Remote, the modem's AT side is the only view of the card actually
// used for registration: QMI keeps saying READY / PIN1-disabled (the local
// card, down to its ICCID and IMSI) while AT says "SIM PIN" for the remote
// card. Seen on an RG502Q + Pixel SAP, 2026-11-05. The phone's own unlock does
// not transfer to the modem; the remote card's PIN is enabled and is the
// configured PIN. The card verifies it — a wrong value is rejected with
// CME 16 — so never guess: no configured PIN, no attempt.
//
// The AT card state only becomes SIM PIN after the remote card has been offered
// and the modem has started its UIM session (~20 s), long after the QMI unlock
// returned. Poll a bounded window and enter the configured PIN once. CME 16
// stops the watch (the configured PIN is wrong); busy/failure errors are
// retried — they mean the VERIFY never reached the card.
function unlock_uim(modem, cb, tries)
{
	let uim = modem.uim;

	// the session ended under a retry (see poll_again)
	if (!uim)
		return cb({ error: 'modem_gone' });

	let pincode = effective_pincode(modem);
	let settle = modem.timing?.sim_settle ?? 5000;

	uim.request('GET_CARD_STATUS', {}, (err, data) => {
		if (cancelled(err))
			return cb({ error: 'cancelled' });

		if (err)
			return cb({ error: 'card_status', detail: err });

		let found = find_app(data.card_status);

		// A card served over a reader session never appears in the modem's
		// UIM slots (HW-observed RG502Q-EA, 2026-11-14), so the unlock
		// reports the card the plugin published: the status is synthesized
		// and the modem's own SIM manager handles the card — including any
		// PIN, through its internal path (a daemon-level `pincode` would go
		// through QMI UIM VERIFY_PIN, which the reader's SAP server
		// intercepts; the core never enters a PIN for a reader card — that
		// is the plugin's job, latched and ledgered, see wwand-rsim#3).
		// `_no_card` is set deliberately: the modem has no card of its own,
		// so the PLMN reads for a slot-local card are skipped for this one.
		if (!found && modem.reader_card) {
			modem._no_card = true;
			return cb(null, {
				status: 'ok (remote reader card)',
				pin1_state: 3,
				pin1_retries: null,
			});
		}

		if (!found) {
			if ((tries ?? 0) < CARD_POLL_TRIES) {
				poll_again(modem, modem._gen ?? 0,
					() => unlock_uim(modem, cb, (tries ?? 0) + 1));
				return;
			}

			// remember it: every EF read on an unusable slot answers err 48,
			// and the LuCI status poll asks for four PLMN files a time
			// (6F60/61/62/7B) — four warnings per poll for a slot we already
			// know we cannot read.
			modem._no_card = true;

			// "no application" is not the same as "no card". A card that is
			// physically there but never answers sits in CARD_STATE_ERROR with
			// an error code that says why — `no ATR received` is what a SIM
			// inserted the wrong way round looks like, and reporting that as
			// `no_sim` sends people hunting for the wrong fault (it did:
			// BPi-R4 bring-up, hours spent on the slot wiring and the modem).
			for (let card in (data.card_status?.cards ?? [])) {
				if (card.card_state != uimmod.CARD_STATE_ERROR)
					continue;

				let why = uimmod.CARD_ERRORS[sprintf('%d', card.error_code)]
					?? sprintf('code %d', card.error_code);

				return cb({ blocked: true, reason: 'card_error',
				            card_error: why, card_error_code: card.error_code });
			}

			return cb({ blocked: true, reason: 'no_sim' });
		}

		modem._no_card = false;

		let app = found.app;

		switch (app.state) {
		case uimmod.APP_STATE_READY:
			return cb(null, {
				status: 'ready',
				pin1_state: app.pin1_state,
				pin1_retries: app.pin1_retries,
			});

		case uimmod.APP_STATE_DETECTED:
		case uimmod.APP_STATE_UNKNOWN:
			// card still initializing
			if ((tries ?? 0) < CARD_POLL_TRIES) {
				poll_again(modem, modem._gen ?? 0,
					() => unlock_uim(modem, cb, (tries ?? 0) + 1));
				return;
			}

			return cb({ error: 'card_not_ready', state: app.state });

		case uimmod.APP_STATE_PIN1_OR_UPIN_PIN_REQUIRED: {
			let retries = app.upin_replaces_pin1 ? found.card.upin_retries : app.pin1_retries;

			// guard: never auto-burn the last try (<= 1 left blocks and waits for
			// a manual release; 0 left needs the PUK)
			let br = pin_block_reason(retries, modem.pin_force);

			if (br)
				return cb({ blocked: true, reason: br, retries: retries });

			if (!pincode)
				return cb({ blocked: true, reason: 'pin_required_no_pin' });

			// best-effort: get card status change indications for readiness.
			// The FULL mask, not just card status — modem.uc arms the same set
			// when it brings UIM up, and REGISTER_EVENTS replaces the mask
			// rather than adding to it, so asking for less here would silently
			// switch the card diagnostics back off.
			uim.request('REGISTER_EVENTS', { mask: uimmod.EVENTS_WANTED },
				(e) => null);

			let pin_id = app.upin_replaces_pin1 ? uimmod.PIN_ID_UPIN : uimmod.PIN_ID_PIN1;

			uim.request('VERIFY_PIN', {
				session: { session_type: uimmod.SESSION_TYPE_PRIMARY_GW_PROVISIONING, aid: '' },
				info: { pin_id: pin_id, pin: pincode },
			}, (verr, vdata) => {
				// NOT the terminal sim-blocked path: make_fail's cancellation
				// exemption never reaches that one (see `cancelled` above)
				if (cancelled(verr))
					return cb({ error: 'cancelled' });

				if (verr) {
					return cb({
						blocked: true,
						reason: 'verify_failed',
						detail: verr,
						retries: vdata?.retries?.verify,
					});
				}

				// wait for card-status indication signalling readiness,
				// fall back to a settle timer + one re-check
				let done = false;

				let gen = modem._gen ?? 0;
				let retire;

				let finish = (ok, detail) => {
					if (done)
						return;

					done = true;
					retire();

					if (ok)
						cb(null, { status: 'ready' });
					else
						cb({ error: 'unlock_not_confirmed', detail: detail });
				};

				retire = watch_card_ready(modem, uim, () => finish(true));

				uloop.timer(settle, () => {
					if (done)
						return;

					// the session ended under the settle wait: `uim` is the
					// client captured above, so this would re-read a DESTROYED
					// one — which answers `cancelled` and would be reported as
					// unlock_not_confirmed, i.e. a failure the init ladder acts
					// on. Say what actually happened instead; make_fail ignores
					// a cancellation (modem_common.uc).
					if ((modem._gen ?? 0) != gen || modem.uim != uim) {
						done = true;
						retire();
						return cb({ error: 'cancelled' });
					}

					uim.request('GET_CARD_STATUS', {}, (e2, d2) => {
						// teardown can land between the guard above and this
						// answer, too
						if (cancelled(e2)) {
							done = true;
							retire();
							return cb({ error: 'cancelled' });
						}

						let f = find_app(d2?.card_status);
						finish(f?.app?.state == uimmod.APP_STATE_READY, e2);
					});
				});
			});

			return;
		}

		case uimmod.APP_STATE_CHECK_PERSONALIZATION_STATE: {
			// NOT a PIN/PUK lock — the modem asks the host to check network/SP
			// personalization. Unless a perso code is actually required the card
			// is usable. Some modems (Huawei E392) report this state PERSISTENTLY
			// over QMI-UIM while AT already reports the SIM READY, so a blanket
			// block here wedges a perfectly usable SIM.
			let ps = app.personalization_state;

			// a real, active personalization lock -> honest block
			if (ps == uimmod.PERSO_STATE_CODE_REQUIRED ||
			    ps == uimmod.PERSO_STATE_PUK_CODE_REQUIRED ||
			    ps == uimmod.PERSO_STATE_PERMANENTLY_BLOCKED) {
				return cb({
					blocked: true,
					reason: 'personalization',
					state: app.state,
					perso_state: ps,
					perso_feature: app.personalization_feature,
					perso_retries: app.personalization_retries,
				});
			}

			// no active lock: give the card a few polls to settle to READY (like
			// DETECTED/UNKNOWN); if it never leaves state 4 (the Huawei quirk),
			// let it through as ready.
			if ((tries ?? 0) < CARD_POLL_TRIES) {
				poll_again(modem, modem._gen ?? 0,
					() => unlock_uim(modem, cb, (tries ?? 0) + 1));
				return;
			}

			return cb(null, {
				status: 'ready',
				pin1_state: app.pin1_state,
				pin1_retries: app.pin1_retries,
			});
		}

		case uimmod.APP_STATE_PUK1_OR_UPUK_REQUIRED: {
			// PUK-locked: surface it distinctly (LuCI/CLI show the PUK dialog)
			// with the remaining unblock attempts so the user knows the risk.
			let pukr = app.upin_replaces_pin1 ? found.card.upuk_retries : app.puk1_retries;
			return cb({ blocked: true, reason: 'puk_required',
			            puk_retries: pukr, retries: pukr });
		}

		default:
			// pin blocked, illegal, or an unmapped terminal state
			return cb({ blocked: true, reason: 'app_state', state: app.state });
		}
	});
}

function unlock_dms(modem, cb, tries)
{
	let dms = modem.dms;

	// the session ended under a retry (see poll_again)
	if (!dms)
		return cb({ error: 'modem_gone' });
	let pincode = effective_pincode(modem);
	let settle = modem.timing?.sim_settle ?? 5000;

	dms.request('GET_PIN_STATUS', {}, (err, data) => {
		// ...but a CANCELLED read says nothing about the PIN facility, and
		// reporting "no pin needed" for it advances the init chain for a modem
		// that is already gone (see `cancelled` above)
		if (cancelled(err))
			return cb({ error: 'cancelled' });

		if (err) {
			// modems without any PIN facility fail here; treat as unlocked
			// (matches old code falling through when no pin status found)
			return cb(null, { status: 'no_pin_needed' });
		}

		let pin1 = data.pin1;

		if (!pin1)
			return cb(null, { status: 'no_pin_needed' });

		switch (pin1.status) {
		case 0: // not initialized ("UIM uninitialized" wait loop in old code)
			if ((tries ?? 0) < CARD_POLL_TRIES) {
				poll_again(modem, modem._gen ?? 0,
					() => unlock_dms(modem, cb, (tries ?? 0) + 1));
				return;
			}

			return cb({ error: 'card_not_ready' });

		case 2: // enabled, verified
		case 3: // disabled
			return cb(null, { status: 'ready' });

		case 1: { // enabled, not verified
			// guard: never auto-burn the last try (shared PIN-safety threshold)
			let br = pin_block_reason(pin1.verify_retries, modem.pin_force);

			if (br)
				return cb({ blocked: true, reason: br, retries: pin1.verify_retries });

			if (!pincode)
				return cb({ blocked: true, reason: 'pin_required_no_pin' });

			dms.request('VERIFY_PIN', {
				info: { pin_id: 1, pin: pincode },
			}, (verr, vdata) => {
				if (verr) {
					// not the terminal blocked path (see `cancelled` above)
					if (cancelled(verr))
						return cb({ error: 'cancelled' });

					// "no effect" means the PIN was not needed after all
					if (verr.error == 'qmi' && verr.code == QMI_ERR_NO_EFFECT)
						return cb(null, { status: 'no_pin_needed' });

					return cb({
						blocked: true,
						reason: 'verify_failed',
						detail: verr,
						retries: vdata?.retries?.verify,
					});
				}

				// settle before using the card (old: sleep 5) — but do not
				// report a ready card into a session that ended meanwhile; the
				// init chain would carry on with a modem that is gone.
				let dms_gen = modem._gen ?? 0;

				uloop.timer(settle, () => {
					if ((modem._gen ?? 0) != dms_gen || modem.dms != dms)
						return cb({ error: 'cancelled' });

					cb(null, { status: 'ready' });
				});
			});

			return;
		}

		case 4: // blocked -> PUK required (5 = permanently blocked)
			return cb({ blocked: true, reason: 'puk_required',
			            puk_retries: pin1.unblock_retries, retries: pin1.unblock_retries });

		default: // permanently blocked, illegal
			return cb({ blocked: true, reason: 'pin_blocked', state: pin1.status });
		}
	});
}

export function unlock(modem, cb)
{
	if (modem.uim)
		return unlock_uim(modem, cb, 0);

	if (modem.dms)
		return unlock_dms(modem, cb, 0);

	// no QMI clients (native-MBIM-UICC or NCM modem): try to bring up the
	// passthrough UIM on demand (MBIM), else report cleanly — callers like the
	// eSIM apply path just continue; the backend's own init owns AT+CPIN.
	// Without this guard unlock_dms would null-deref modem.dms.
	if (modem._ensure_uim) {
		modem._ensure_uim((uim) => {
			if (uim && modem.uim)
				return unlock_uim(modem, cb, 0);

			cb(null, { status: 'no_unlock_backend' });
		});
		return;
	}

	return cb(null, { status: 'no_unlock_backend' });
};

// QMI codes where the transport rejected the op WITHOUT touching the PIN, so it
// is safe to try the next transport: MissingArgument 17, InvalidArgument 48,
// DeviceNotReady 52, AccessDenied 82, NotSupported 94. Real PIN results
// (IncorrectPin 12, PinBlocked 35) stop the chain so we never burn a retry on
// another transport. NoEffect 26 means already in the requested state = done.
const PINLOCK_FALLBACK = { '17': 1, '48': 1, '52': 1, '82': 1, '94': 1 };

// PUK entry: unblock a PUK-locked PIN1 and set a NEW pin in one operation (a
// PUK-locked card refuses plain verify). Transport chain UIM -> native MBIM
// (duck-typed modem.mbim_pin, keeps this base module free of mbim imports) ->
// AT+CPIN="<puk>","<newpin>". SAFETY: fall through ONLY after a QMI transport
// rejection that provably never reached the card (PINLOCK_FALLBACK codes) —
// an attempt that reached the card is terminal, whatever the transport said:
// ~10 wrong PUKs brick the SIM permanently, so no second transport may ever
// re-try the same PUK. cb(err, { unblocked, via, retries }).
export function unblock_puk(modem, puk, new_pin, cb)
{
	let chain = [];
	if (modem.uim)      push(chain, 'uim');
	if (modem.mbim_pin) push(chain, 'mbim');
	if (modem.at)       push(chain, 'at');

	if (!length(chain))
		return cb({ error: 'no_sim_transport' });

	let i = 0, attempt;

	attempt = () => {
		let be = chain[i++];

		let handle = (err, data) => {
			if (!err)
				return cb(null, { unblocked: true, via: be,
				                  retries: data?.retries ?? null });

			// only the QMI reject codes guarantee the card was not touched
			let transport_reject = (be == 'uim') &&
				(err.error == 'qmi') && PINLOCK_FALLBACK[sprintf('%d', err.code)];

			if (transport_reject && i < length(chain))
				return attempt();

			cb({ error: err.error ?? 'unblock_failed', detail: err,
			     retries: err.retries ?? data?.retries?.unblock });
		};

		if (be == 'uim')
			return modem.uim.request('UNBLOCK_PIN', {
				session: { session_type: uimmod.SESSION_TYPE_PRIMARY_GW_PROVISIONING, aid: '' },
				info: { pin_id: uimmod.PIN_ID_PIN1, puk: puk, new_pin: new_pin },
			}, (err, data) => handle(err ? { ...err, retries: data?.retries?.unblock } : null, data),
			{ no_recovery: true });

		if (be == 'mbim')
			return modem.mbim_pin.unblock(puk, new_pin, handle);

		// AT+CPIN with two arguments = PUK + new PIN (3GPP TS 27.007)
		modem.at.send(sprintf('AT+CPIN="%s","%s"', puk, new_pin),
			(err) => handle(err ? { error: 'at', detail: err } : null));
	};

	attempt();
};

// the attempts a bring-up read (modem_mbim.uc self.pin1), for the retry
// guard only, when nothing can be asked live. Not its state — a snapshot that
// old must not decide "already" or "disabled".
function pin1_snapshot(modem)
{
	if (modem.pin1?.retries != null)
		return { state: null, retries: modem.pin1.retries };

	return null;
}

// PIN1 as the card reports it, for the two PIN operations below: cb({ state,
// retries }) with state 1/2 = enabled (not verified / verified), 3 = disabled,
// 4/5 = blocked / permanently blocked (QmiUimPinState, libqmi 1.38 — the DMS
// QmiDmsUimPinStatus numbers the same states the same way). cb(null) when no
// transport can say, which the callers treat as "unknown", never as a state;
// cb(null, err) when the channel went away while asking.
// UIM is authoritative where present; a card whose UPIN replaces PIN1 counts
// the UPIN's attempts (unlock_uim reads them the same way).
function pin1_status(modem, cb)
{
	if (modem.uim)
		return modem.uim.request('GET_CARD_STATUS', {}, (err, data) => {
			let found = err ? null : find_app(data.card_status);
			let app = found?.app;

			if (!app)
				return cb(null);

			cb({ state: app.pin1_state,
			     retries: app.upin_replaces_pin1 ? found.card.upin_retries : app.pin1_retries });
		}, { no_recovery: true });

	if (modem.dms)
		return modem.dms.request('GET_PIN_STATUS', {}, (err, data) =>
			cb(err || data?.pin1 == null ? null
			   : { state: data.pin1.status, retries: data.pin1.verify_retries }),
			{ no_recovery: true });

	// native MBIM without the passthrough: asked live (modem_mbim.uc
	// mbim_pin.status, PIN List + PIN query). `err` = the channel went away
	// meanwhile: the operation stops there, nothing is sent on a closing client
	if (type(modem.mbim_pin?.status) == 'function')
		return modem.mbim_pin.status((st, err) => cb(err ? null : (st ?? pin1_snapshot(modem)), err));

	cb(pin1_snapshot(modem));
}


// A PIN typed by hand into an operation that verifies it costs an attempt when
// it is wrong, like the automatic entry does. The same floor applies, so a typo
// on a card with one attempt left cannot turn it into a PUK lock — unless the
// caller says it means it (`force`), the manual release's rule (pin_block_reason).
function pin_retry_guard(st, force)
{
	if (st?.state == 4 || st?.state == 5)
		return { error: 'pin_blocked', status: st.state };

	if (!force && st?.retries != null && st.retries < PIN_MIN_RETRIES)
		return { error: 'low_retries', retries: st.retries };

	return null;
}

// After a PIN operation failed in a way that may have reached the card: bring
// the attempts the retry guard falls back to (modem.pin1, pin1_status) down to
// what the card said, or one lower when it said nothing. A snapshot left as it
// was would let the guard see two attempts on a card that has one. Erring low
// only ever asks for `force` one time too many.
function note_failed_attempt(modem, retries)
{
	if (modem.pin1 == null)
		return;

	if (retries != null)
		modem.pin1.retries = retries;
	else if (modem.pin1.retries != null && modem.pin1.retries > 0)
		modem.pin1.retries--;
}

// the transports that can run a PIN operation, in the order they are tried.
// Native MBIM sits after QMI and before AT: on an MBIM modem with the
// passthrough the QMI path is there and goes first, without it this is the one
// transport that needs no AT port (duck-typed modem.mbim_pin, like the PUK).
function pin_chain(modem)
{
	let chain = [];

	if (modem.uim)      push(chain, 'uim');
	if (modem.dms)      push(chain, 'dms');
	if (modem.mbim_pin) push(chain, 'mbim');
	if (modem.at)       push(chain, 'at');

	return chain;
}

// enable (lock) or disable (unlock) the SIM PIN1 query — whether the card asks
// for the PIN at power-on. Needs the current PIN. Tries QMI first (UIM, then
// DMS), then native MBIM, then AT+CLCK, moving on only after a transport
// rejection. cb(err, { enabled, retries? }).
export function set_pin_lock(modem, enable, pin, cb, opts)
{
	let enabled = enable ? 1 : 0;
	let pin_id = uimmod.PIN_ID_PIN1;

	let chain = pin_chain(modem);

	let i = 0, attempt;

	attempt = () => {
		if (i >= length(chain))
			return cb({ error: 'no_pin_backend' });

		let be = chain[i++];

		let handle = (err, data) => {
			// already in the requested state — and the card verified nothing,
			// which is what `already` tells a caller that would store the PIN
			if (err && err.code == QMI_ERR_NO_EFFECT)
				return cb(null, { enabled: !!enable, note: 'no_effect', already: true });

			if (!err)
				return cb(null, { enabled: !!enable });

			// transport rejected the op (PIN untouched) -> try the next; a real
			// PIN error stops here so another transport can't burn a retry.
			//
			// ONLY A QMI REJECT CODE CARRIES THAT GUARANTEE. Reading every
			// NON-QMI error as a transport rejection (`err.error != 'qmi' || …`)
			// is wrong for a timeout, the one error that proves nothing at all:
			// the request may well have reached the card and the answer merely
			// failed to come back. The chain would then replay
			// the same PIN over DMS and AT+CLCK, so one LuCI click on a slow
			// stack could burn all three verify attempts and PUK-lock the card
			// the user was only trying to unlock. unblock_puk (:548) has had
			// the right rule all along, and the PINLOCK_FALLBACK comment states
			// it: these are the codes where the transport rejected the op
			// WITHOUT touching the PIN.
			let transport_reject = (err.error == 'qmi') && PINLOCK_FALLBACK[sprintf('%d', err.code)];

			if (transport_reject && i < length(chain))
				return attempt();

			if (!transport_reject)
				note_failed_attempt(modem, data?.retries?.verify);

			cb({ error: err.error ?? 'qmi', detail: err, retries: data?.retries?.verify });
		};

		if (be == 'uim')
			return modem.uim.request('SET_PIN_PROTECTION', {
				session: { session_type: uimmod.SESSION_TYPE_PRIMARY_GW_PROVISIONING, aid: '' },
				info: { pin_id: pin_id, enabled: enabled, pin: pin },
			}, handle, { no_recovery: true });

		if (be == 'dms')
			return modem.dms.request('SET_PIN_PROTECTION', {
				info: { pin_id: pin_id, enabled: enabled, pin: pin },
			}, handle, { no_recovery: true });

		if (be == 'mbim')
			return modem.mbim_pin.lock(!!enable, pin, (err, d) =>
				handle(err ? { error: 'mbim', detail: err } : null, d));

		// AT+CLCK="SC",<1 lock|0 unlock>,"<pin>"
		modem.at.send(sprintf('AT+CLCK="SC",%d,"%s"', enabled, pin),
			(err) => handle(err ? { error: 'at', detail: err } : null));
	};

	// idempotent: read the current PIN1 state and short-circuit if already in
	// the requested state — avoids a spurious AccessDenied and never touches a
	// retry. Use UIM (authoritative where present, and what the EG06 uses),
	// else DMS.
	// "already" before the retry guard: a request that sends nothing costs
	// nothing, and refusing it for low retries would report a failure that is
	// not one. A BLOCKED PIN first, though — it is neither on nor off, and
	// "not enabled" would read it as already disabled.
	pin1_status(modem, (st, serr) => {
		if (serr)
			return cb(serr);

		if (st?.state == 4 || st?.state == 5)
			return cb({ error: 'pin_blocked', status: st.state });

		if (st?.state != null && !!enable == (st.state == 1 || st.state == 2))
			return cb(null, { enabled: !!enable, already: true });

		let g = pin_retry_guard(st, opts?.force);

		if (g)
			return cb(g);

		attempt();
	});
};

// change PIN1 from `old_pin` to `new_pin` (QMI UIM Change PIN 0x0028, DMS UIM
// Change PIN 0x002A, libqmi 1.38; MBIM PIN set with PinOperation CHANGE,
// libmbim 1.32 mbim-enums.h; AT+CPWD="SC", 3GPP TS 27.007 7.5). The chain and
// its one rule are set_pin_lock's: move on only after a QMI reject that never
// reached the card, so a wrong old PIN costs one attempt, not one per transport.
//
// A card whose PIN query is OFF is refused before anything is sent: the card
// itself refuses CHANGE CHV on a disabled CHV1 ("in contradiction with CHV
// status", GSM 11.11 9.2.10), and what a firmware makes of that is its own —
// the one thing it must never become is an attempt counted against a PIN the
// user believes is not even in use.
// cb(err, { changed: true, via, retries? }).
export function change_pin(modem, old_pin, new_pin, cb, opts)
{
	let chain = pin_chain(modem);

	if (!length(chain))
		return cb({ error: 'no_pin_backend' });

	let i = 0, attempt;

	attempt = () => {
		let be = chain[i++];

		let handle = (err, data) => {
			if (!err)
				return cb(null, { changed: true, via: be });

			let transport_reject = (err.error == 'qmi') && PINLOCK_FALLBACK[sprintf('%d', err.code)];

			if (transport_reject && i < length(chain))
				return attempt();

			if (!transport_reject)
				note_failed_attempt(modem, data?.retries?.verify);

			cb({ error: err.error ?? 'change_failed', detail: err, retries: data?.retries?.verify });
		};

		if (be == 'uim')
			return modem.uim.request('CHANGE_PIN', {
				session: { session_type: uimmod.SESSION_TYPE_PRIMARY_GW_PROVISIONING, aid: '' },
				info: { pin_id: uimmod.PIN_ID_PIN1, old_pin: old_pin, new_pin: new_pin },
			}, handle, { no_recovery: true });

		if (be == 'dms')
			return modem.dms.request('CHANGE_PIN', {
				info: { pin_id: uimmod.PIN_ID_PIN1, old_pin: old_pin, new_pin: new_pin },
			}, handle, { no_recovery: true });

		if (be == 'mbim')
			return modem.mbim_pin.change(old_pin, new_pin, (err, d) =>
				handle(err ? { error: 'mbim', detail: err } : null, d));

		modem.at.send(sprintf('AT+CPWD="SC","%s","%s"', old_pin, new_pin),
			(err) => handle(err ? { error: 'at', detail: err } : null));
	};

	pin1_status(modem, (st, serr) => {
		if (serr)
			return cb(serr);

		let g = pin_retry_guard(st, opts?.force);

		if (g)
			return cb(g);

		if (st?.state == 3)
			return cb({ error: 'pin_disabled' });

		attempt();
	});
};

// --- card identity (IMSI / ICCID) -------------------------------------------

// SIM files are nibble-swapped BCD — helpers live in codec/hex.uc
const swap_nibbles = hexmod.bcd_swapped_arr;

// module-internal aliases (NOT re-exported; import codec/hex.uc directly)
const hex_to_arr = hexmod.hex_to_arr;
const arr_to_hex = hexmod.arr_to_hex;

const EF_IMSI  = { file_id: 0x6F07, path: "\x00\x3F\xFF\x7F" };   // 3F00/7FFF
const EF_ICCID = { file_id: 0x2FE2, path: "\x00\x3F" };           // 3F00

// generic transparent-EF reader — lives in sim_plmn.uc (the EF read/write
// module); aliased here for the identity paths below
const read_ef = sim_plmn.read_ef;

// --- physical SIM slots ------------------------------------------------------

const CARD_STATES = { '0': 'unknown', '1': 'absent', '2': 'present' };

const decode_iccid = hexmod.decode_iccid;
const decode_eid = hexmod.decode_eid;

// slot list with card/activity state and identifying ICCID. A firmware with no
// slot-status support does NOT error here — it gets the one inferred row below,
// marked so that callers which act on topology can refuse it (enumerated()).
// A MODEM THAT CANNOT ENUMERATE ITS SLOTS STILL HAS A CARD, and saying so is
// not the same as inventing it. Three firmwares end up here: a QMI UIM refusing
// GET_SLOT_STATUS as 71/94, an MBIM device with no UIM client at all, and every
// AT/NCM modem whose vendor has no dual-SIM recipe — which today is all of them
// but Fibocom (ncm_vendors.uc:1809 is the only `slots:` entry). What they have
// in common is that they cannot enumerate, not that they have nothing.
//
// Refusing instead left an "unsupported" error that every caller absorbed into
// an empty list, and an empty list is a statement: it says there is no eUICC
// here. So LuCI hid the eSIM panel on a Cudy LT300 / MeiG SLM770A whose eUICC
// was completely readable — `wwandctl esim eid` returned it while the web
// interface showed nothing (2026-09-22). One slot, active, is what we can
// honestly assert; `is_euicc` stays NULL, which is "not known" and is what
// distinguishes this record from one a modem actually reported.
function single_slot(modem)
{
	return [ {
		physical: 1,
		logical_slot: null,
		card: (modem.info?.iccid != null) ? 'present' : 'unknown',
		active: true,
		iccid: modem.info?.iccid ?? null,
		is_euicc: null,
		eid: null,
		// so a consumer can tell an inference from a reading — enumerated()
		// below is the check, and every caller that would DRIVE hardware on
		// this row has to make it
		inferred: true,
	} ];
}

// Did this list come from the modem, or from us? A caller that merely DISPLAYS
// slots can take the inferred row at face value; one that acts on slot topology
// — enforcing `option sim_slot`, counting slots as a capability — cannot, and
// must fall back to what it did when the read failed outright. Nothing else in
// the row distinguishes the two, which is why the flag exists.
export function enumerated(slots)
{
	if (!length(slots ?? []))
		return false;

	for (let s in slots)
		if (s.inferred)
			return false;

	return true;
};

// The slot a bring-up asserts, { slot, why }: the one a plugin needs the
// modem on (`self.plugin_slot`, daemon.uc — wwand-rsim while a remote card
// is offered: the RG502Q-EA uses UIM Remote slot 1 only while it runs on
// physical slot 1, and asserting sim_slot 2 instead made it power the remote
// card down 7 s after its first SELECT, for ever — HW 2026-11-21), else the
// one holding the card an ICCID-bound interface needs (`self.bound_iccid`,
// daemon.uc), else `option sim_slot`; slot 0 = leave as is. The bound card wins because the
// interface switches to it on its ifup anyway: asserting sim_slot first would
// change the card twice on every boot. `slots` null asks only whether there
// is anything to assert (no slot list read yet).
export function boot_slot(self, slots)
{
	let p = self.plugin_slot?.();

	if (+(p?.slot ?? 0) > 0)
		return { slot: +p.slot, why: p.why ?? 'a plugin needs it' };

	let b = self.bound_iccid?.();
	let cfg = +(self.config?.sim_slot ?? 0);

	if (slots == null)
		return { slot: (b ? -1 : cfg), why: null };

	for (let s in (b ? slots : []))
		if (!s.inferred && +s.physical > 0 && siminventory.norm_iccid(s.iccid) == b.iccid)
			return { slot: +s.physical, why: sprintf('it holds card %s, which interface %s is bound to', b.iccid, b.interface) };

	return { slot: cfg, why: cfg ? 'option sim_slot' : null };
};

export function slot_status(modem, cb)
{
	// single-slot firmwares (e.g. old Huawei sticks) don't implement the
	// message at all — and LuCI polls this method every few seconds. Cache
	// the deterministic refusal instead of hammering the modem and flooding
	// the log on every poll.
	if (modem._slot_status_unsupported)
		return cb(null, single_slot(modem));

	// NCM/AT modems: dual-slot management via the vendor AT recipe
	// (modem_ncm.slot_status — Fibocom GTDUALSIM etc.). A vendor without one
	// answers 'unsupported', which is the enumerate-vs-read distinction above
	// and not an error to pass on. Anything else is a real failure and stays
	// one, so a transient refusal is never dressed up as a slot.
	if (modem.slot_status)
		return modem.slot_status((err, slots) => {
			if (err?.error == 'unsupported')
				return cb(null, single_slot(modem));

			cb(err, slots);
		});

	// native MBIM slot CIDs (MS BCE SysCaps/SlotInfoStatus/DeviceSlotMappings)
	// — the pure-MBIM fallback. They carry no per-slot ICCID/EID, so fill the
	// active slot's identity from what the modem itself reported.
	let via_mbim = () => {
		// no client of any kind left to ask — not a failure to read, an
		// inability to enumerate (see single_slot)
		if (!modem.mbim_slots)
			return cb(null, single_slot(modem));

		modem.mbim_slots.status((err, slots) => {
			if (err)
				return cb(err, null);

			for (let s in slots)
				if (s.active && s.iccid == null)
					s.iccid = modem.info?.iccid ?? null;

			cb(null, slots);
		});
	};

	// this modem's QMI UIM refused GET_SLOT_STATUS earlier — go native directly
	if (modem._slot_via_mbim)
		return via_mbim();

	// MBIM modem: prefer the QMI passthrough UIM client (richer: per-slot
	// ICCID/EID, same proven path as APDU/power_cycle) — bring it up on
	// first use, then fall back to the native slot CIDs
	if (!modem.uim && modem._ensure_uim)
		return modem._ensure_uim(() =>
			modem.uim ? slot_status(modem, cb) : via_mbim());

	if (!modem.uim)
		return via_mbim();

	modem.uim.request('GET_SLOT_STATUS', {}, (err, data) => {
		if (err) {
			// 71 InvalidQmiCommand / 94 NotSupported: permanent for this fw —
			// go native MBIM when available, otherwise cache the refusal
			if (err.code == 71 || err.code == 94) {
				if (modem.mbim_slots) {
					modem._slot_via_mbim = true;
					return via_mbim();
				}
				modem._slot_status_unsupported = true;
				return cb(null, single_slot(modem));
			}
			return cb(err, null);
		}

		let out = map(data.slots ?? [], (s, i) => {
			let info = data.info?.[i];
			let eid = data.eids?.[i]?.eid;

			// Remember which slot is actually active. It is the only
			// authoritative source for it, and the SIM_BUSY indication needs it:
			// that message carries one byte PER SLOT, and indexing it with the
			// configured `sim_slot` is wrong twice over — the option is often
			// unset, and a runtime slot switch never updates it.
			if (s.slot_status == 1)
				modem.active_slot = i + 1;

			return {
				physical: i + 1,
				card: CARD_STATES[sprintf('%d', s.card_status)] ?? sprintf('%d', s.card_status),
				active: s.slot_status == 1,
				logical_slot: s.logical_slot,
				iccid: length(s.iccid ?? '') ? decode_iccid(s.iccid) : null,
				is_euicc: !!info?.is_euicc,
				eid: length(eid ?? '') ? decode_eid(eid) : null,
			};
		});

		cb(null, out);
	});
};

// Summarise the multi-SIM shape of a modem from a slot list. Read-only: this
// says what the hardware IS, never changes it.
//
// The vocabulary is MBIM's, because MBIM is the protocol that names it — a
// *slot* holds a card, an *executor* is a cellular stack that can register, and
// the two are mapped onto each other. MS Basic Connect Extensions reports the
// counts directly (SYS_CAPS: NumberOfExecutors / NumberOfSlots / Concurrency).
// QMI has no equivalent message at all: Qualcomm's own MBIM implementation
// writes the executor count and concurrency as literal 1 rather than asking the
// modem, which is as clear a statement as one could want that the question is
// not askable over QMI. There the executor count is inferred from how many
// DISTINCT logical slots the physical slots report, which is a lower bound and
// is marked as such.
//
//   1 executor              -> DSSA, dual SIM single active (slot switching)
//   >1, concurrency 1       -> DSDS, both registered, one carries traffic
//   concurrency >1          -> DSDA, both usable at once
//
// `mode` is only ever set from EXACT counts, and therefore only over MBIM. The
// QMI inference is a lower bound, and a lower bound of one proves nothing: a
// modem with a second executor that currently has no card in the other slot
// reports exactly one logical slot, so calling it DSSA would state as fact the
// very thing we could not observe. What a lower bound does support is a FLOOR,
// which is what `mode_min` carries — it rules modes out (two logical slots in
// use cannot be DSSA) without ever claiming the modem can do no more.
//
// wwand implements DSSA. The rest is reported so that anyone holding hardware
// that can do more can say so, which is the one thing we cannot do ourselves.
export function multisim(slots, caps)
{
	let n_slots = length(slots ?? []);

	if (!n_slots)
		return null;

	// A CAPABILITY STATEMENT NEEDS EVIDENCE. An inferred row says one card is
	// reachable, which is not a slot count: a modem that refuses to enumerate
	// may well have two. Publishing `slots: 1` there dressed a fallback up as
	// discovered hardware — and labelled it `source: 'qmi-logical-slots'` on an
	// NCM modem into the bargain (seen on the Cudy LT300, 2026-09-22). Saying
	// nothing is the honest answer.
	if (!enumerated(slots))
		return null;

	// Distinct logical slots actually IN USE. This can UNDER-count a genuine
	// dual-executor modem whose second stack happens to be idle, and that is the
	// safe direction: the count only ever feeds a floor, so under-counting
	// weakens a claim and never invents one.
	//
	// Only active slots count: QMI
	// reports a logical_slot on inactive ones too, and the value is stale
	// rather than meaningful there — HW on an RG650E with one active slot,
	// where the empty second slot also reports logical_slot 1, and libqmi
	// documents the field as significant only while the slot is active. Taking
	// it at face value would read two stale values as two live stacks and
	// floor the modem at DSDS on nothing at all.
	let logical = {};

	for (let s in slots)
		if (s.active && s.logical_slot != null)
			logical[sprintf('%d', s.logical_slot)] = true;

	let inferred = length(keys(logical));
	let exact = caps != null;
	let executors = caps?.number_of_executors ?? (inferred > 0 ? inferred : null);
	let concurrency = caps?.concurrency ?? null;
	let mode = null, mode_min = null;

	// determined: the modem told us both numbers
	if (exact && executors != null) {
		if (executors <= 1)
			mode = 'dssa';
		else if (concurrency != null)
			mode = (concurrency > 1) ? 'dsda' : 'dsds';
	}

	// the floor the evidence supports. Over QMI `executors` is a count of
	// distinct logical slots in use: two of them means two stacks are registered
	// at once, so the modem is at least DSDS — whether it is really DSDA is not
	// askable here, because QMI has no concurrency to ask for. One logical slot
	// supports no floor at all, which is why nothing is said in that case.
	if (mode != null)
		mode_min = mode;
	else if (executors != null && executors > 1)
		mode_min = 'dsds';

	return {
		slots: n_slots,
		executors: executors,
		concurrency: concurrency,
		// what the modem IS, stated only when the counts are exact
		mode: mode,
		// ...and the weakest mode consistent with the evidence, which is all an
		// inferred count can support. Equal to `mode` whenever that is known.
		mode_min: mode_min,
		// 64-bit modem identity, MBIM only. Its purpose there is to tell you
		// that several control nodes belong to one physical modem; over QMI the
		// question does not arise, because there is only ever one node.
		modem_id: caps?.modem_id ?? null,
		// where the numbers came from, because they are not equally trustworthy
		source: exact ? 'mbim-sys-caps' : 'qmi-logical-slots',
		exact: exact,
	};
};

// The modem's own view of an eUICC's profiles — no LPA, no APDU channel.
//
// lpac stays the tool for anything that CHANGES a profile, and for ordinary
// consumer eUICCs it is also the better reader. This exists for the case lpac
// structurally cannot serve: an SGP.02 M2M eUICC has no local ES10 (it is
// managed over the air by its SM-SR and answers STORE DATA with 6985 —
// HW-observed on the Chateau's card, 2026-08), so host-driven enumeration is
// impossible by design. The modem's internal path is not subject to that.
//
// Read-only. Nothing here enables, disables or downloads anything.
//
// HW RESULT (2026-08-30): neither modem here implements it. The RG650E and the
// RG502Q both answer QMI error 94 (not supported) to 0x0064 on slot 1 and slot
// 2 alike — even though 0x0064 IS listed in the RG650E's own service-object
// message table. Being in the table means the id is declared, not that the
// firmware handles it, which is a sharper version of the same lesson as service
// reachability. So this path is untested against a modem that answers, and its
// value is entirely prospective; the first-index failure is reported as
// `no_native_euicc` precisely so a caller falls back to lpac rather than
// believing in an empty card.
export function euicc_profiles(modem, slot, cb)
{
	if (!modem.uim)
		return cb({ error: 'no_uim_client' }, null);

	slot = +(slot ?? 1) || 1;

	// how many profiles to ask for. There is no "list" message — each profile is
	// fetched by index — so walk until the card says it has no more. 16 is a
	// ceiling, not an expectation: consumer eUICCs hold a handful.
	const MAX_PROFILES = 16;

	let out = [];
	let i = 1, step;

	step = () => {
		if (i > MAX_PROFILES)
			return cb(null, out);

		let id = i++;

		modem.uim.request('GET_PROFILE_INFO',
			{ slot: slot, profile_id: id }, (err, data) => {
				// The first index the card declines ends the walk. An error here
				// is the normal terminator, not a failure — but if the FIRST
				// index already fails, say so, because then the modem has no
				// native eUICC interface at all and the caller should fall back
				// to lpac rather than believe in an empty card.
				if (err) {
					// A TIMEOUT is never "no more profiles" — at any index. An
					// unsupported message answers immediately (error 94 on both
					// modems here), so silence means the modem stopped talking,
					// and saying "that is the end of the list" would report a
					// truncated enumeration as a complete one.
					if (err.error == 'timeout')
						return cb({ error: 'euicc_timeout', detail: err,
						            partial: out }, null);

					// Only a QMI-level refusal on the FIRST index means "this
					// modem has no native eUICC interface". Anything else at
					// index 1 is a transport problem and must not be dressed up
					// as one.
					if (id == 1)
						return cb({ error: (err.error == 'qmi') ? 'no_native_euicc'
						                                       : 'euicc_transport',
						            detail: err }, null);

					// A refusal at a LATER index is the normal terminator: there
					// is no list message, so the walk ends where the card stops
					// having profiles. A transport error is not that.
					if (err.error != 'qmi')
						return cb({ error: 'euicc_transport', detail: err,
						            partial: out }, null);

					return cb(null, out);
				}

				let iccid = length(data?.iccid ?? []) ? decode_iccid(arr_to_hex(data.iccid)) : null;

				push(out, {
					index:    id,
					iccid:    iccid,
					state:    uimmod.PROFILE_STATES[sprintf('%d', data?.state ?? -1)]
					          ?? sprintf('%d', data?.state ?? -1),
					active:   data?.state == 1,
					nickname: (data?.nickname != '') ? data?.nickname : null,
					spn:      (data?.spn != '') ? data?.spn : null,
					name:     (data?.name != '') ? data?.name : null,
					class:    uimmod.PROFILE_CLASSES[sprintf('%d', data?.class ?? -1)]
					          ?? sprintf('%d', data?.class ?? -1),
					// why a profile may refuse to go away, which is otherwise a
					// mystery the operator has to resolve
					policy: {
						disable_not_allowed: !!((data?.policy ?? 0) & uimmod.PROFILE_POLICY_DISABLE_NOT_ALLOWED),
						delete_not_allowed:  !!((data?.policy ?? 0) & uimmod.PROFILE_POLICY_DELETE_NOT_ALLOWED),
						delete_on_disable:   !!((data?.policy ?? 0) & uimmod.PROFILE_POLICY_DELETE_ON_DISABLE),
					},
				});

				step();
			}, { no_recovery: true, timeout: 10000 });
	};

	step();
};

export function switch_slot(modem, physical, cb)
{
	// native MBIM DEVICE_SLOT_MAPPINGS set — pure-MBIM fallback (carries its
	// own idempotency guard in mbim_backend.slot_switch)
	let via_mbim = () => modem.mbim_slots
		? modem.mbim_slots.switch_to(physical, cb)
		: cb({ error: 'no_uim_client' });

	// NCM/AT modems: vendor AT slot switch (modem_ncm.switch_slot)
	if (modem.switch_slot)
		return modem.switch_slot(physical, cb);

	if (modem._slot_via_mbim)
		return via_mbim();

	// MBIM modem: same passthrough-UIM bring-up as slot_status above
	if (!modem.uim && modem._ensure_uim)
		return modem._ensure_uim(() =>
			modem.uim ? switch_slot(modem, physical, cb) : via_mbim());

	if (!modem.uim)
		return via_mbim();

	// idempotency guard: switching to the already-active slot would still
	// bounce the SIM (and with it the registration) on most firmwares —
	// read the slot status first and no-op when nothing would change.
	// captured so the second request cannot go out on a client that has been
	// destroyed or replaced underneath us — see the cancellation check below
	let uim = modem.uim;

	uim.request('GET_SLOT_STATUS', {}, (gerr, data) => {
		// A teardown destroys this client and reports `cancelled` to this
		// callback SYNCHRONOUSLY, with the hub still live. Falling through
		// would then send SWITCH_SLOT — a slot change! — down a client
		// mid-destruction, and arm a timer that outlives the pending table it
		// should have died with. A cancellation is not "we could not read the
		// current slot, so switch anyway".
		if (gerr?.error == 'cancelled' || modem.uim != uim)
			return cb({ error: 'cancelled' });

		let cur = null;

		if (!gerr)
			for (let i, s in (data?.slots ?? []))
				if (s.slot_status == 1 && s.logical_slot == 1)
					cur = i + 1;

		// record what the read just told us, whatever happens next — an
		// unchanged or refused switch still learned which slot is active
		if (cur != null)
			modem.active_slot = cur;

		if (cur != null && cur == +physical)
			return cb(null, { unchanged: true });

		uim.request('SWITCH_SLOT', {
			logical: 1, physical: physical,
		}, (err) => {
			// A runtime switch is the other thing that changes which card is in
			// use, and the configured `sim_slot` never follows it. Without this
			// the SIM_BUSY indication — one byte per slot — would keep reading
			// the slot we switched AWAY from.
			if (!err)
				modem.active_slot = +physical;

			cb(err ?? null);
		});
	});
};

// hot-reset the SIM: power the card off and on again (slot 1-based). The modem
// drops its cached SIM state and re-reads the card — the working "apply" after
// an eSIM profile switch (the RG650E ignores the eUICC REFRESH, keeps serving
// the old profile's identity and ends up in limited service). Far lighter than
// a full modem reset: no USB re-enumeration, the data session recovers via the
// normal transient-loss path. NOTE the precedence here deliberately DIFFERS
// from apdu_backend (which probes native MBIM first): for the reset we prefer
// the HW-proven QMI-UIM path and keep the unvalidated MBIM UICC Reset as
// fallback:
//   QMI UIM POWER_OFF/ON_SIM (native, or over the QMI-over-MBIM passthrough)
//   -> native MBIM MS UICC Reset (pure-MBIM firmware)
//   -> AT CFUN=0/1 cycle (NCM/AT modems: powers the (U)SIM down with the
//      stack, the card is re-read on the way back up)
// cb(err).
export function power_cycle(modem, slot, cb)
{
	slot = (+slot >= 1) ? +slot : 1;

	// when the card was last reset from here: the refresh fallback reads it
	// to tell a refresh somebody already applied (the eSIM bridge
	// power-cycles right after its own enable) and the echo of a reset from
	// an unapplied one — without it each reset would arm the next. Stamped
	// where a reset is actually sent, not on entry: a call that finds no
	// reset path must not count, and one that first waits for the
	// passthrough (_ensure_uim) must not have its echo fall outside the window.
	let mark = () => { modem._sim_power_cycled_at = time(); };

	let via_uim = () => {
		let uim = modem.uim;

		mark();
		uim.request('POWER_OFF_SIM', { slot: slot }, (offerr) => {
			// Power on regardless: if off failed because the card was already
			// down, on still brings it back. That intent is right for a real
			// error and wrong for a CANCELLATION — a teardown reports one
			// synchronously while destroying this client, and powering the SIM
			// back on from there sends through a client mid-destruction. Worse
			// than the send itself: it would leave the card powered on behalf of
			// a modem that no longer exists.
			if (offerr?.error == 'cancelled' || modem.uim != uim)
				return cb({ error: 'cancelled' });

			uim.request('POWER_ON_SIM', { slot: slot }, (onerr) =>
				cb(onerr ?? offerr ?? null));
		});
	};

	let via_at = () => {
		if (!modem.at)
			return cb({ error: 'no_sim_reset_path' });

		mark();
		modem.at.send('AT+CFUN=0', (e1) => {
			if (e1)
				return cb(e1);

			modem.at.send('AT+CFUN=1', (e2) => cb(e2 ?? null), { timeout: 15000 });
		}, { timeout: 15000 });
	};

	let via_mbim_or_at = () => {
		if (modem.mbim_uicc?.reset) {
			mark();
			return modem.mbim_uicc.reset((err) => err ? via_at() : cb(null));
		}

		via_at();
	};

	if (modem.uim)
		return via_uim();

	// MBIM modem: prefer the QMI passthrough UIM (same proven path as native
	// QMI); fall through to the native UICC Reset / AT when unavailable
	if (modem._ensure_uim)
		return modem._ensure_uim(() => modem.uim ? via_uim() : via_mbim_or_at());

	via_mbim_or_at();
};

// --- a card that re-initialised itself ---------------------------------------

// A REFRESH THAT NEVER ENDS. A card that re-initialises itself — what an eSIM
// profile enable by somebody else's LPA does, an SGP.32 IPA on the card or on
// the router — announces it and then goes quiet: the END a re-read would wait
// for never arrives, and the modem goes on running the previous profile's
// identity into limited service. HW-observed on an EG25-G after an IPAe
// profile enable (EG25GGBR07A08M2G, 2026-10-01: UIM refresh stage 1, then
// `uim session closed: refresh`, nothing more; the status kept the old ICCID
// until wwand was restarted). It is the RG650E's behaviour after lpac's enable
// too, which is why the eSIM bridge never trusts the refresh and power-cycles
// the card itself (esim_bridge.uc apply_sim_reset).
//
// So an announced re-initialisation that has not ended after `end_ms` gets
// that same apply: power-cycle the card, unlock it, opts.reapply() — whose
// `sim_refresh` sends the daemon to drop the old subscription's session and
// re-dial. The ANNOUNCEMENT is the backend's business (QMI: UIM REFRESH
// START, install_refresh below; MBIM: the native ready-state leaving
// INITIALIZED, modem_mbim.uc), the apply is the same for all of them.
//
// Two guards keep this from becoming a second bridge. A re-initialisation
// somebody else applied — the bridge power-cycles within a second of its own
// enable — has a power-cycle after its start and is left to them. And one that
// follows a power-cycle within the window is that reset's own echo: arming on
// it would make every reset arm the next.
//
// opts: { log, reapply(), alive() → bool, end_ms, apply_ms }.
// Returns { arm(why), end(), fire(), disarm() }: end() is the announced END
// (the caller re-reads itself), fire() applies now if armed (an END that
// reported failure), disarm() is teardown.
export function refresh_fallback(modem, opts)
{
	let log = opts.log;
	let fb = null;

	let disarm = () => {
		fb?.timer?.cancel();
		fb = null;
	};

	let apply = (why, started) => {
		if (!opts.alive())
			return;

		if ((modem._sim_power_cycled_at ?? 0) >= started)
			return;   // applied by whoever started it

		log('notice', sprintf('sim %s and did not complete — power-cycling the card and re-reading it, as after an eSIM switch',
			why));

		let slot = +(modem.active_slot ?? modem.config?.sim_slot ?? 1) || 1;

		power_cycle(modem, slot, (perr) => {
			if (!opts.alive())
				return;

			// a failed reset still leaves a re-read worth doing: the card
			// may have come back on its own
			if (perr)
				log('warn', sprintf('sim: card power-cycle failed (%s) — re-reading it as it is',
					perr.error ?? '?'));

			uloop.timer(opts.apply_ms, () => {
				if (opts.alive())
					unlock(modem, () => opts.reapply());
			});
		});
	};

	let fire = () => {
		if (!fb)
			return;

		let f = fb;

		disarm();
		apply(f.why, f.started);
	};

	let arm = (why) => {
		if (fb)
			return;

		let started = time();
		let window = int(opts.end_ms / 1000) + 1;

		if (started - (modem._sim_power_cycled_at ?? 0) < window)
			return;

		fb = { why: why, started: started };
		fb.timer = uloop.timer(opts.end_ms, fire);
	};

	return { arm: arm, end: disarm, fire: fire, disarm: disarm };
};

// QMI UIM REFRESH: registration, the WAIT_FOR_OK answer, and the fallback
// above armed on START. Installed per UIM client (the handlers live on it).
// Returns the teardown (cancels a pending fallback).
export function install_refresh(modem, uim, opts)
{
	let log = opts.log;
	let gen = modem._gen;

	let fb = refresh_fallback(modem, {
		...opts,
		alive: () => modem._gen == gen && modem.uim == uim,
	});

	let session = () => ({
		session_type: uimmod.SESSION_TYPE_PRIMARY_GW_PROVISIONING, aid: '',
	});

	uim.on('REFRESH_IND', (data) => {
		let stage = data?.event?.stage;
		let mode = data?.event?.mode;
		let enf = data?.enforcement;

		// What the card is prepared to interrupt to get this through. Worth
		// logging because DATA_CALL means our WAN is about to be pulled and
		// nothing else would explain it.
		let forced = (enf != null && (enf & uimmod.REFRESH_ENFORCE_DATA_CALL))
			? ' (will interrupt an active data call)' : '';

		log('info', sprintf('sim refresh (stage %d, mode %d)%s', stage ?? -1, mode ?? -1, forced));

		// WAIT_FOR_OK: the card is ASKING and is now waiting for an answer.
		// wwand does not ASK to be asked (see the registration below), but a
		// card can reach this stage for its own reasons, and then the only
		// safe thing is to answer — a card waiting on a terminal response is
		// a card that can stall.
		if (stage == uimmod.REFRESH_STAGE_WAIT_FOR_OK) {
			uim.request('REFRESH_OK', {
				session: session(), ok: { ok_to_refresh: 1 },
			}, (e) => {
				if (e)
					log('warn', sprintf('refresh-ok refused (%s) — the card may stall until its own timeout',
						e.error ?? '?'));
			}, { no_recovery: true });

			return;
		}

		// FCN rewrites files under running applications and does send its
		// END; every other mode re-initialises them (REFRESH_MODE_*)
		if (stage == uimmod.REFRESH_STAGE_START) {
			if (mode != null && mode != uimmod.REFRESH_MODE_FCN)
				fb.arm(sprintf('refresh (mode %d) started', mode));

			return;
		}

		// full reapply only once the refresh completed successfully
		if (stage == uimmod.REFRESH_STAGE_END_SUCCESS) {
			fb.end();
			opts.reapply();
		}

		// a re-initialisation that failed has still left the card in an
		// unknown state: apply it now rather than at the timeout
		else if (stage == uimmod.REFRESH_STAGE_END_FAILURE)
			fb.fire();
	});

	uim.request('REFRESH_REGISTER_ALL', {
		session:  session(),
		register: { register_flag: 1 },
		// vote_for_init is DELIBERATELY not sent. Voting asks the card to
		// consult us before it refreshes, which sounds strictly better —
		// until the reply does not happen. Then the card waits out its own
		// timeout instead of refreshing immediately, and every way the reply
		// can be lost (the request failing, the client being torn down and
		// rebuilt mid-refresh) turns a brief session interruption into a
		// stall. Not voting is the status quo: the card refreshes at once
		// and may pull the session, which is worse in one narrow case and
		// better in every failure case. The TLV stays modelled, and the
		// WAIT_FOR_OK handler above stays, so a card that asks anyway still
		// gets an answer.
	}, (e) => {
		if (e)
			log('debug', 'uim refresh register failed (sim-refresh notifications unavailable)');
	}, { no_recovery: true });

	return fb.disarm;
};

// --- raw APDU channel (eSIM/ES10 foundation) ---------------------------------

// APDU transport is either QMI UIM (SEND_APDU + logical channel) or, on
// firmwares that return NOT_SUPPORTED for the QMI channel (e.g. RG650E), the
// standard 3GPP AT commands CCHO/CGLA/CCHC. The eUICC's ISD-R must be free of
// the modem's internal LPA for the AT path (AT+QESIM="lpa_enable",0 + reset).

// --- AT (CCHO/CGLA/CCHC) transport ---
function at_apdu_open(modem, aid_hex, cb, opts)
{
	modem.at.send(sprintf('AT+CCHO="%s"', uc(aid_hex)), (err, res) => {
		if (err)
			return cb(err, null);

		for (let l in (res?.lines ?? [])) {
			// the session id comes either with a +CCHO: prefix or as a BARE
			// integer line — the T700 answers the bare form (field-verified)
			let m = match(l, /\+CCHO: *([0-9]+)/) ?? match(l, /^([0-9]+)$/);

			if (m)
				return cb(null, { channel: +m[1], select_response: '' });
		}

		cb({ error: 'no_channel' }, null);
	}, { timeout: 15000, probe: opts?.probe });
}

// The card (or the modem on its behalf) ANSWERED the open with a no: the AT
// command came back ERROR / +CME ERROR, QMI sent an error response, MBIM
// named a refused SELECT. As against a timeout, a closed port or no APDU
// transport at all, which say nothing about the card. A plain SIM refuses the
// ISD-R the same way on every try, so this is a final answer
// (ddimension/wwand#57: an EG12-EA logged the refusal at each retry).
//
// A QMI error is an answer EXCEPT the ones that describe the moment, not the
// card: NO_MEMORY 2, INTERNAL 3, ABORTED 4, DEVICE_NOT_READY 52,
// NETWORK_NOT_READY 53, INSUFFICIENT_RESOURCES 68, INCOMPATIBLE_STATE 90
// (libqmi 1.38 qmi-errors.h:232-317) — asked again later, those can come out
// differently.
const QMI_TRANSIENT = [ 2, 3, 4, 52, 53, 68, 90 ];

function refused_answer(err)
{
	let e = err?.error;

	if (e == 'qmi')
		return index(QMI_TRANSIENT, +(err?.code ?? -1)) < 0;

	return e == 'ERROR' || e == 'cme' || e == 'cms' ||
	       e == 'uicc_select' || (e == 'mbim' && err?.reason != null);
}

function at_apdu_send(modem, channel, apdu_hex, cb)
{
	let h = uc(apdu_hex);

	// CGLA length is the command length in hex characters (2 * bytes); the
	// APDU MUST be quoted — Quectel rejects the unquoted form with ERROR.
	// The response comes back quoted too: +CGLA: <len>,"<hex>"
	modem.at.send(sprintf('AT+CGLA=%d,%d,"%s"', channel, length(h), h), (err, res) => {
		if (err)
			return cb(err, null);

		for (let l in (res?.lines ?? [])) {
			let m = match(l, /\+CGLA: *[0-9]+,"?([0-9A-Fa-f]+)"?/);

			if (m)
				return cb(null, lc(m[1]));
		}

		cb({ error: 'no_response' }, null);
	}, { timeout: 30000 });
}

function at_apdu_close(modem, channel, cb)
{
	modem.at.send(sprintf('AT+CCHC=%d', channel), (err) => cb(err ?? null));
}

// pick the APDU transport once per modem, in order: native MBIM MS UICC Low
// Level Access -> QMI UIM logical channel (native, or over the QMI-over-MBIM
// passthrough) -> AT CCHO/CGLA/CCHC. cb('mbim' | 'qmi' | 'at' | null)
export const ISDR_AID = 'a0000005591010ffffffff8900000100';

// QMI UIM LOGICAL CHANNELS ADDRESS THE LOGICAL SLOT, the APDU API a PHYSICAL
// one. On a single-executor modem the active card is logical slot 1 whatever
// physical slot holds it: with the eUICC in physical slot 2 active, an RG650E
// opens the ISD-R on slot 1 and answers NOT_SUPPORTED (94) on slot 2
// (HW-observed on 245, 2026-10-15) — the eSIM page asked for "slot 2" and got
// nothing. The slot status list (modem.slots, simops modem_sim_slots) gives
// the logical number of a slot it says is ACTIVE — on a multi-executor modem
// that can be 2 for another active slot. Without such a row, the active slot
// as last switched (modem.active_slot) is logical 1: the list is read once per
// registration, and before the switch updated it (simops modem_sim_switch_slot)
// it still showed slot 2 inactive after the switch to it. Any other slot passes
// through unchanged: a card that is not active is not reachable, and the
// modem says so.
function uim_slot(modem, slot)
{
	let n = +slot;
	let listed = null;

	for (let s in (modem?.slots ?? []))
		if (+s.physical == n && s.active && s.logical_slot != null)
			listed = +s.logical_slot;

	// a mapping the list states for an ACTIVE slot wins — on a modem with
	// several executors another active physical slot is not logical 1
	if (listed != null)
		return listed;

	return (modem?.active_slot != null && n == +modem.active_slot) ? 1 : n;
}

// A DISCOVERY OPEN IS NOT A CHANNEL FAULT. Opening the ISD-R is how the
// transport and the eUICC are found, and on a plain SIM every backend refuses
// it (MBIM UICC SelectFailed, QMI OPEN_LOGICAL_CHANNEL error). Counted toward
// the recovery ladder's protocol-error ceiling, a card without an eUICC drew
// errors at every start (evidence: ddimension/wwand#51, RM520N, 2026-10-14).
const NOT_A_FAULT = { no_recovery: true };

// --- QMI SEND_APDU alone (channels by hand) transport ---
//
// A firmware can carry UIM SEND_APDU and neither of the logical channel
// messages, and no CCHO/CGLA/CSIM on its AT port either. HW-measured on a
// Huawei E392 (11.433.59.00.192), 2026-11-19: LOGICAL_CHANNEL (0x3F) answers
// InvalidArgument for any AID, OPEN_LOGICAL_CHANNEL (0x42) InvalidQmiCommand,
// while SEND_APDU without a channel id passes the APDU to the card as it is —
// MANAGE CHANNEL opens a channel, and a SELECT with that channel in its CLA
// reaches it. So the channel is opened, selected and closed with the card's
// own commands (ISO 7816-4 MANAGE CHANNEL / SELECT by DF name), and the
// channel travels in the CLA byte, not in the QMI channel TLV.
function qmi_raw_apdu(modem, slot, apdu_hex, cb, opts)
{
	modem.uim.request('SEND_APDU', {
		slot: uim_slot(modem, slot), apdu: hex_to_arr(apdu_hex),
	}, (err, data) => {
		if (err)
			return cb(err, null);

		cb(null, lc(arr_to_hex(data?.response ?? [])));
	}, { timeout: 30000, ...(opts ?? {}) });
}

// ISO 7816-4 5.4.1: channels 0-3 in the low bits of a first interindustry
// CLA, 4-19 in a further interindustry one (0x40 | channel - 4)
function channel_cla(channel)
{
	return channel < 4 ? channel : (0x40 | (channel - 4));
}

// The caller's APDU for a channel it got from qmi_apdu_open. Most callers
// put the channel into the CLA themselves; one that left a first
// interindustry (or proprietary 8x) CLA at channel 0 gets it set here — in
// the low bits for 1-3, and for 4-19 as a FURTHER CLA of the same family
// (0x40 | n-4 interindustry, 0xC0 | n-4 proprietary, chaining and secure
// messaging kept; ISO 7816-4 5.4.1, the coding the IPAe probe in
// card_euicc_info uses): left alone, a channel-4 APDU would go to the basic
// channel.
function qmi_apdu_on_channel(channel, apdu_hex)
{
	let c = hex(substr(apdu_hex, 0, 2));

	if ((c & 0x40) || (c & 0x03) || channel < 1 || channel > 19)
		return apdu_hex;

	// a further CLA has one secure-messaging bit (0x20) for the first's two (0x0C)
	let cla = (channel <= 3) ? (c | channel)
		: ((c & 0x80) | 0x40 | ((c & 0x0c) ? 0x20 : 0) | (c & 0x10) | (channel - 4));

	return sprintf('%02x%s', cla, substr(apdu_hex, 2));
}

// T=0 LEAVES THE ANSWER ON THE CARD. A transport that passes the APDU through
// as it is (AT+CGLA, QMI SEND_APDU without a channel) hands back what the card
// said, and over T=0 a command with response data says `61xx` — xx bytes wait
// for a GET RESPONSE — or `6Cxx` (wrong Le, re-send with Le = xx; the T=0
// procedure bytes of ISO/IEC 7816-3; lpac 2.3.0 euicc/euicc.c and
// es10_transceive in esim.uc chain 61xx the same way). Some modems' own
// logical channel fetches them itself, and neither a pass-through nor every
// QMI UIM does: `STORE DATA GetEUICCInfo2` on the RG650E over CGLA answered a
// bare `618b` (HW-observed, 2026-11-22, ddimension/wwand#98), and the EG25-G's
// QMI UIM SEND_APDU on a logical channel a bare `6100` to
// GetEimConfigurationData (EG25GGBR07A08M2G, IDEMIA IoT eUICC, HW-observed
// 2026-11-23). So every path chains it here, and a caller gets the whole
// answer whichever transport the modem has; where the modem already chained,
// no 61xx arrives and this is one send. `send(apdu, cb)` is the
// transport. GET RESPONSE goes out in the CLASS OF THE COMMAND it continues:
// ES10 is proprietary (`8x`), and an `01 C0` after an `81 E2` is another
// class a strict eUICC may refuse (6E00) — so the command's CLA is reused,
// chaining bit (0x10) cleared, and the transport puts the channel in as it
// did for the command (qmi_apdu_on_channel; CGLA carries it apart). cb(err, hex) — the
// concatenated data plus the LAST status word; a transport error mid-chain is
// returned as such, never a truncated answer that looks complete.
const GET_RESPONSE_MAX = 64;   // 64 x 256 B: far past any ES10 answer

function apdu_complete(send, apdu_hex, cb)
{
	let cla = hex(substr(apdu_hex, 0, 2)) & 0xef;
	let data = '';
	let rounds = 0;
	let step;

	step = (err, r) => {
		if (err)
			return cb(err, null);

		r = lc(r ?? '');

		let sw = substr(r, -4);

		data += substr(r, 0, length(r) - 4);

		if (++rounds > GET_RESPONSE_MAX)
			return cb({ error: 'apdu_chain', detail: sprintf('still %s after %d GET RESPONSE', sw, GET_RESPONSE_MAX) }, null);

		if (substr(sw, 0, 2) == '61')
			return send(sprintf('%02xc00000%s', cla, substr(sw, 2)), step);

		// wrong Le: only a command whose last byte IS Le (a 5-byte case 2
		// header) can be re-sent with another; a case 4 command keeps its 6Cxx
		if (substr(sw, 0, 2) == '6c' && rounds == 1 && length(apdu_hex) == 10)
			return send(substr(apdu_hex, 0, 8) + substr(sw, 2), step);

		cb(null, data + sw);
	};

	send(apdu_hex, step);
}

function qmi_apdu_close(modem, slot, channel, cb)
{
	qmi_raw_apdu(modem, slot, sprintf('007080%02x00', channel), (err) => cb(err ?? null));
}

function qmi_apdu_open(modem, slot, aid_hex, cb)
{
	if (!modem.uim)
		return cb({ error: 'no_uim_client' }, null);

	// MANAGE CHANNEL, open: the card assigns the number
	qmi_raw_apdu(modem, slot, '0070000001', (err, r) => {
		if (err)
			return cb(err, null);

		if (length(r) != 6 || substr(r, 2) != '9000')
			return cb({ error: 'uicc_select', detail: sprintf('MANAGE CHANNEL: %s', r) }, null);

		let ch = hex(substr(r, 0, 2));

		if (!(ch >= 1 && ch <= 19))
			return cb({ error: 'no_channel' }, null);

		let fail = (e) => qmi_apdu_close(modem, slot, ch, () => cb(e, null));
		let aid = lc(aid_hex);

		// SELECT by DF name. A 3GPP application (RID A000000087) is asked for
		// its FCP as TS 102 221 has it; anything else (the ISD-R) gets the
		// GlobalPlatform form, whose answer is the FCI the eUICC code reads.
		let p2 = (substr(aid, 0, 10) == 'a000000087') ? 0x04 : 0x00;
		let select = sprintf('%02xa404%02x%02x%s', channel_cla(ch), p2, length(aid) / 2, aid);

		qmi_raw_apdu(modem, slot, select, (err, r) => {
			if (err)
				return fail(err);

			let sw = substr(r, -4);
			let ok = (data) => cb(null, { channel: ch, select_response: data });

			if (sw == '9000')
				return ok(substr(r, 0, length(r) - 4));

			// T=0: the answer waits to be fetched
			if (substr(sw, 0, 2) == '61')
				return qmi_raw_apdu(modem, slot, sprintf('%02xc00000%s', channel_cla(ch), substr(sw, 2)), (err, g) => {
					if (err || substr(g ?? '', -4) != '9000')
						return ok('');

					ok(substr(g, 0, length(g) - 4));
				});

			fail({ error: 'uicc_select', detail: sprintf('SELECT %s: %s', aid, sw) });
		});
	});
}

function apdu_backend(modem, slot, cb)
{
	backend.choose(modem, '_apdu_be', [
		// native MBIM UICC (modem exposes modem.mbim_uicc): probe by opening the
		// ISD-R channel and closing it again
		{ name: 'mbim', probe: (ok) => {
			if (!modem.mbim_uicc)
				return ok(false);

			modem.mbim_uicc.open(ISDR_AID, (err, data) => {
				if (!err && data?.channel != null) {
					modem.mbim_uicc.close(data.channel, () => {});
					return ok(true);
				}
				ok(false);
			}, NOT_A_FAULT);
		} },
		// QMI logical channel: probe with the ISD-R AID; NOT_SUPPORTED -> next.
		// On an MBIM modem modem.uim is null until a UIM client is allocated over
		// the passthrough (modem._ensure_uim) — the fallback for modems whose
		// firmware lacks native MBIM UICC but exposes the QMI passthrough.
		{ name: 'qmi', probe: (ok) => {
			let go = () => {
				if (!modem.uim)
					return ok(false);

				modem.uim.request('OPEN_LOGICAL_CHANNEL', {
					slot: uim_slot(modem, slot), aid: hex_to_arr(ISDR_AID),
				}, (err, data) => {
					if (!err && data.channel_id != null) {
						modem.uim.request('LOGICAL_CHANNEL',
							{ slot: uim_slot(modem, slot), channel_id: data.channel_id, terminate: 1 }, () => {});
						return ok(true);
					}
					ok(false);
				}, NOT_A_FAULT);
			};

			if (!modem.uim && modem._ensure_uim)
				return modem._ensure_uim(() => go());

			go();
		} },
		{ name: 'at', probe: (ok) => ok(!!modem.at) },
		// no AT port: SEND_APDU alone, when the card answers a MANAGE CHANNEL
		// through it. A modem with an AT port that cannot open a channel
		// gets here from apdu_open, on its first real open.
		{ name: 'qmi_apdu', probe: (ok) => {
			if (!modem.uim)
				return ok(false);

			qmi_raw_apdu(modem, slot, '0070000001', (err, r) => {
				if (err || length(r) != 6 || substr(r, 2) != '9000')
					return ok(false);

				qmi_apdu_close(modem, slot, hex(substr(r, 0, 2)), () => ok(true));
			}, NOT_A_FAULT);
		} },
	], cb);
}

// IS THE CARD'S OWN IPA IN CHARGE? An SGP.32 IoT eUICC says what it is in its
// ISD-R's SELECT answer: the FCI carries ISDRProprietaryApplicationTemplateIoT,
// tag E1, which only SGP.32 defines (SGP32Definitions, sgp32v1), with the
// BIT STRING euiccConfiguration { ipaeSupported(0), enabledProfile(1) }. An
// SGP.22 card stops at E0. HW-seen on an IoT eUICC behind an EG25-G,
// 2026-10-01: `… E0 05 82 03 020500 E1 04 80 02 06C0` — ipaeSupported set.
// E0 (ISDRProprietaryApplicationTemplate, SGP.22) carries the SGP.22 version
// the card implements, `svn [2]` — 2.5.0 on that card.
// Returns { iot, ipae_supported, svn }, null when there is no FCI to read.
export function fci_iot_info(fci_hex)
{
	let b = hex_to_arr(fci_hex ?? '');

	// walk a BER-TLV list in b[from..to), call fn(tag, vstart, vend)
	let walk = (from, to, fn) => {
		let i = from;

		while (i < to) {
			let tag = b[i++];

			if ((tag & 0x1f) == 0x1f)
				tag = (tag << 8) | b[i++];

			let len = b[i++];

			if (len == 0x81)
				len = b[i++];
			else if (len == 0x82) {
				len = (b[i] << 8) | b[i + 1];
				i += 2;
			}

			if (len == null || i + len > to)
				return;

			fn(tag, i, i + len);
			i += len;
		}
	};

	if (length(b) < 2 || b[0] != 0x6f)
		return null;

	let out = { iot: false, ipae_supported: false, svn: null };

	let svn = (vs, ve) => walk(vs, ve, (t, s0, e0) => {
		if (t == 0x82 && e0 - s0 == 3)
			out.svn = sprintf('%d.%d.%d', b[s0], b[s0 + 1], b[s0 + 2]);
	});

	// the BIT STRING: first content byte is the unused-bit count, bit 0 of
	// the ASN.1 named bits is the MSB of the byte after it
	let template = (vs, ve) => {
		out.iot = true;
		walk(vs, ve, (t, s0, e0) => {
			if (t == 0x80 && e0 - s0 >= 2)
				out.ipae_supported = !!(b[s0 + 1] & 0x80);
		});
	};

	walk(0, length(b), (tag, vs, ve) => {
		if (tag != 0x6f)
			return;

		// E1 sits next to E0 in the FCI on the card seen; also accepted one
		// level down, inside the proprietary A5 template
		walk(vs, ve, (t2, s2, e2) => {
			if (t2 == 0xe1)
				template(s2, e2);
			else if (t2 == 0xe0)
				svn(s2, e2);
			else if (t2 == 0xa5)
				walk(s2, e2, (t3, s3, e3) => {
					if (t3 == 0xe1)
						template(s3, e3);
					else if (t3 == 0xe0)
						svn(s3, e3);
				});
		});
	});

	return out;
};

// THE CHOSEN TRANSPORT CAN BE GONE. `_apdu_be` is a cache, and it outlives
// the client it names: a modem that dropped off and is re-initialising has
// torn its clients down while the choice still says `qmi`, and the init
// resets the cache only once it gets that far. An eSIM session in that window
// (an IPA polling its eIM does not know the modem is restarting) dereferenced
// the missing client and took the daemon down — HW-hit on an EG25-G, 2026-10-01,
// `modem.uim.request` on null in apdu_open during INIT_TRANSPORT. The answer
// is an error the session can report; the next init re-probes.
// Returns that error, or null when the transport is there.
function apdu_transport_gone(modem, be)
{
	let there = (be == 'mbim') ? modem.mbim_uicc
		: (be == 'at') ? modem.at
		: (be == 'qmi' || be == 'qmi_apdu') ? modem.uim : true;

	return there ? null : { error: 'no_apdu_channel', detail: sprintf('%s transport not available (modem re-initialising?)', be) };
}

// DECLARING AN IPAd. An SGP.32 card that also carries an IPAe picks the IPA it
// serves from the TERMINAL CAPABILITY the device sends (ETSI TS 102 221, INS
// AA): none, or one without tag 84, runs the card's own IPAe, and ES10 from
// the device then gets 6985; tag 84 saying "IPAd supported" switches the IPAe
// off and serves ES10 (IDEMIA DAKOTA IoT v1.2 Device Requirements, DEV_REQ_8
// and §3, 2025-10-17). The modem does not send tag 84 by itself: an IDEMIA card
// behind the RG502Q on 5.202 answered 6985 until `A9 03 84 01 01` went out on
// the basic channel, then GetEID and GetEUICCInfo1 answered (HW-seen,
// 2026-11-11). The declaration holds for one card session, so it goes out
// before every ISD-R open rather than once — a card reset in between would
// otherwise bring the IPAe back. Only on `option ipa_mode 'ipad'`: sent
// unasked it would switch off the IPAe of every such card, and a fleet may
// run on it.
// Best-effort: a refusal is logged, and the open goes ahead either way.
const TERMINAL_CAPABILITY_IPAD = '80AA000005A903840101';

function declare_ipad(modem, slot, be, cb)
{
	if (modem.config?.ipa_mode != 'ipad' || index([ 'at', 'mbim', 'qmi' ], be) < 0)
		return cb();

	let done = (err, resp) => {
		let sw = (!err && length(resp ?? '') >= 4) ? uc(substr(resp, -4)) : null;

		// stderr, in the modem log's own format: procd hands it to syslog
		// (files/wwand.init), and no logger reaches this far down
		if (sw != '9000')
			warn(sprintf('warn: modem %s: TERMINAL CAPABILITY (IPAd) not accepted: %s\n',
				modem.id ?? '?', sw ?? sprintf('%J', err)));
		cb();
	};
	let via_at = () => modem.at.send(sprintf('AT+CSIM=%d,"%s"', length(TERMINAL_CAPABILITY_IPAD), TERMINAL_CAPABILITY_IPAD), (err, res) => {
		for (let l in (res?.lines ?? [])) {
			let m = match(l, /\+CSIM: *[0-9]+,"?([0-9A-Fa-f]+)"?/);

			if (m)
				return done(null, m[1]);
		}

		done(err ?? { error: 'no_response' }, null);
	}, { timeout: 15000 });

	// THE MODEM CAN REFUSE WHAT THE CARD WOULD TAKE. An EG25-G answers a QMI
	// SEND_APDU without a channel id with ACCESS_DENIED (QMI error 82), while
	// the same APDU over AT+CSIM gets 9000 from the card and ES10 is served
	// after it (KeepGo eUICC, EG25GGBR07A08M2G, HW-seen 2026-11-11). So a
	// transport error — not a card status word — goes on to AT when the modem
	// has a port. A status word is the card's answer and is final.
	let or_at = (err, resp) => (err && modem.at) ? via_at() : done(err, resp);

	// the basic channel: AT+CSIM, QMI SEND_APDU without a channel id, and
	// channel 0 for MBIM UICC (not HW-tested there)
	if (be == 'at')
		return via_at();

	if (be == 'mbim')
		return modem.mbim_uicc.apdu(0, TERMINAL_CAPABILITY_IPAD, or_at);

	modem.uim.request('SEND_APDU', {
		slot: uim_slot(modem, slot), apdu: hex_to_arr(TERMINAL_CAPABILITY_IPAD),
	}, (err, data) => or_at(err, err ? null : arr_to_hex(data.response ?? [])), { timeout: 15000 });
}

// open a logical channel to `aid_hex` on physical slot `slot` (1-based);
// cb(err, { channel, select_response })
// `opts.probe` (a string) marks a DISCOVERY open: its bare AT ERROR is the
// answer "no such application here", logged at info under that note. Only the
// eUICC probe passes it — an open for a real eSIM or raw-APDU operation keeps
// warning when it fails.
export function apdu_open(modem, slot, aid_hex, cb, opts)
{
	apdu_backend(modem, slot, (be) => {
		let gone = apdu_transport_gone(modem, be);

		if (gone)
			return cb(gone, null);

		if (lc(aid_hex ?? '') == ISDR_AID && !opts?._declared)
			return declare_ipad(modem, slot, be, () =>
				apdu_open(modem, slot, aid_hex, cb, { ...(opts ?? {}), _declared: true }));

		if (be == 'mbim')
			return modem.mbim_uicc.open(aid_hex, (err, d) =>
				cb(err, d ? { channel: d.channel, select_response: d.select_response } : null),
				opts?.probe ? NOT_A_FAULT : null);

		// THE AT PORT MAY NOT KNOW CCHO. `at` is chosen for having a port, not
		// for having opened a channel (the discovery open fails the same way
		// on every plain SIM). So a real open the modem refuses, on a port
		// that never opened one, is tried over SEND_APDU alone, and that
		// transport stays when it works (Huawei E392, see qmi_apdu_open).
		if (be == 'at')
			return at_apdu_open(modem, aid_hex, (err, ch) => {
				if (!err)
					modem._at_ccho_ok = true;

				if (!err || opts?.probe || modem._at_ccho_ok || !modem.uim || !refused_answer(err))
					return cb(err, ch);

				qmi_apdu_open(modem, slot, aid_hex, (e2, ch2) => {
					if (e2)
						return cb(err, null);

					modem._apdu_be = 'qmi_apdu';
					cb(null, ch2);
				});
			}, opts);

		if (be == 'qmi_apdu')
			return qmi_apdu_open(modem, slot, aid_hex, cb);

		if (be != 'qmi')
			return cb({ error: 'no_apdu_channel' }, null);

		modem.uim.request('OPEN_LOGICAL_CHANNEL', {
			slot: uim_slot(modem, slot), aid: hex_to_arr(aid_hex),
		}, (err, data) => {
			if (err || data.channel_id == null)
				return cb(err ?? { error: 'no_channel' }, null);

			cb(null, { channel: data.channel_id,
			           select_response: arr_to_hex(data.select_response) });
		}, opts?.probe ? NOT_A_FAULT : null);
	});
};

// Long APDU responses. When the card's answer does not fit in the SEND_APDU
// response, the modem returns NO response TLV and a token instead; the bytes
// then arrive as SEND_APDU indications carrying { token, total_length, offset,
// chunk }. Without this the missing TLV read as "the card said nothing" —
// silent truncation, and eSIM is where it bites: an ES10 profile list or a
// certificate routinely exceeds one message.
//
// Installed once per UIM client (from modem.uc, at the same point as the other
// UIM handlers) so a chunk cannot arrive before there is anything to catch it.
export function install_apdu_reassembly(modem)
{
	if (!modem.uim || modem._apdu_long)
		return;

	// token (as a string key) -> { total, parts, cb, timer }
	modem._apdu_long = {};

	modem.uim.on('SEND_APDU_IND', (data) => {
		let c = data?.chunk;

		if (c?.token == null)
			return;

		let key = sprintf('%u', c.token);
		let w = modem._apdu_long[key];

		if (!w)
			return;   // not ours, or already completed/timed out

		// Chunks are ordered in practice but the offset is authoritative, so
		// place by offset rather than append — a reordered chunk would
		// otherwise corrupt the middle of a certificate and still look valid.
		w.parts[sprintf('%u', c.offset ?? 0)] = c.apdu ?? [];

		// Completion is CONTIGUOUS COVERAGE from offset 0 to total, not a sum of
		// lengths. Summing was wrong twice over: a chunk repeated at the same
		// offset counted twice, and overlapping or out-of-range chunks can still
		// reach the total with a gap left in the middle. The result then has the
		// right LENGTH and a hole — the worst possible shape for a certificate,
		// because it parses far enough to be believed. So walk the offsets and
		// require each to start no later than where the last one ended.
		let total = w.total ?? c.total_length ?? 0;
		let offs = sort(map(keys(w.parts), (k) => +k), (a, b) => a - b);
		let pos = 0, out = [];

		for (let o in offs) {
			// Everything we were promised is already covered. A chunk sitting
			// BEYOND `total` must not be read as a gap — sorted last, it would
			// otherwise trip the check below and a response that was complete
			// would sit there until its timer fired.
			if (pos >= total)
				break;

			// a gap: nothing has covered [pos, o) yet, so we are not done
			if (o > pos)
				return;

			let part = w.parts[sprintf('%u', o)];

			// an overlap is tolerated but never trusted to extend coverage
			// twice: take only the bytes beyond what we already hold
			for (let n = pos - o; n < length(part); n++)
				push(out, part[n]);

			if (o + length(part) > pos)
				pos = o + length(part);
		}

		if (pos < total)
			return;

		w.timer?.cancel();
		delete modem._apdu_long[key];

		// a card that sent MORE than it promised is not a card to trust the tail
		// of; keep exactly what was announced
		if (length(out) > total)
			out = slice(out, 0, total);

		w.cb(null, arr_to_hex(out));
	});
};

// one APDU over the QMI UIM logical channel, the long-response reassembly
// included; cb(err, hex) as the card answered it
function qmi_uim_apdu(modem, slot, channel, apdu_hex, cb)
{
	modem.uim.request('SEND_APDU', {
		slot: uim_slot(modem, slot), channel_id: channel, apdu: hex_to_arr(apdu_hex),
	}, (err, data) => {
		if (err)
			return cb(err, null);

		// the ordinary case: the whole answer came back in the response
		if (data.response != null)
			return cb(null, arr_to_hex(data.response));

		let lr = data.long_response;

		// no response and no token is a card that genuinely said nothing
		if (lr?.token == null)
			return cb(null, arr_to_hex(data.response));

		if (!modem._apdu_long) {
			// nothing is listening for the chunks, so waiting would hang
			return cb({ error: 'long_apdu_unsupported',
			            detail: 'no reassembly handler installed' }, null);
		}

		// A token with nothing to fetch. Waiting on indications that will never
		// come would cost the caller the full 30 s and then report a timeout,
		// when what actually happened is that the modem answered nonsense.
		if (!(+(lr.total_length ?? 0) > 0))
			return cb({ error: 'long_apdu_empty',
			            detail: 'long response announced with zero length' }, null);

		let key = sprintf('%u', lr.token);

		// A token the modem has handed out twice while the first is still open.
		// Overwriting the slot would orphan the first caller AND leave its timer
		// running, which would then delete the NEW waiter out from under itself.
		// Fail the old one explicitly and take its timer with it.
		let prev = modem._apdu_long[key];

		if (prev) {
			prev.timer?.cancel();
			prev.cb({ error: 'long_apdu_token_reused',
			          detail: sprintf('token %u handed out again while still open', lr.token) }, null);
		}

		let done = false;
		let finish = (e, v) => {
			if (done)
				return;
			done = true;
			cb(e, v);
		};

		modem._apdu_long[key] = {
			total: lr.total_length ?? 0, parts: {}, cb: finish,
			// the chunks are pushed, so nothing else would ever fail this
			timer: uloop.timer(30000, () => {
				delete modem._apdu_long[key];
				finish({ error: 'long_apdu_timeout',
				         detail: sprintf('token %u incomplete', lr.token) }, null);
			}),
		};
	}, { timeout: 30000 });
}

export function apdu_send(modem, slot, channel, apdu_hex, cb)
{
	let gone = apdu_transport_gone(modem, modem._apdu_be);

	if (gone)
		return cb(gone, null);

	// every transport goes through apdu_complete: a T=0 answer may stay on the
	// card behind any of them, the modem's own logical channel included
	if (modem._apdu_be == 'mbim')
		return apdu_complete((a, k) => modem.mbim_uicc.apdu(channel, a, k), apdu_hex, cb);

	if (modem._apdu_be == 'at')
		return apdu_complete((a, k) => at_apdu_send(modem, channel, a, k), apdu_hex, cb);

	if (!modem.uim)
		return cb({ error: 'no_uim_client' }, null);

	if (modem._apdu_be == 'qmi_apdu')
		return apdu_complete((a, k) => qmi_raw_apdu(modem, slot, qmi_apdu_on_channel(+channel, a), k),
			apdu_hex, cb);

	apdu_complete((a, k) => qmi_uim_apdu(modem, slot, channel, a, k), apdu_hex, cb);
};

export function apdu_close(modem, slot, channel, cb)
{
	let gone = apdu_transport_gone(modem, modem._apdu_be);

	if (gone)
		return cb(gone);

	if (modem._apdu_be == 'mbim')
		return modem.mbim_uicc.close(channel, cb);

	if (modem._apdu_be == 'at')
		return at_apdu_close(modem, channel, cb);

	if (!modem.uim)
		return cb({ error: 'no_uim_client' });

	if (modem._apdu_be == 'qmi_apdu')
		return qmi_apdu_close(modem, slot, +channel, cb);

	modem.uim.request('LOGICAL_CHANNEL', {
		slot: uim_slot(modem, slot), channel_id: channel, terminate: 1,
	}, (err) => cb(err ?? null));
};

// card_euicc_info(modem, cb): what the card's ISD-R says about it, and which
// IPA is in charge. cb(info | null, final), null = no ISD-R reached (a plain
// SIM, no APDU channel, an AT transport without the FCI). `final` says whether
// asking again can change the answer: true when the card ANSWERED — it refused
// the SELECT (refused_answer), or the channel opened — false when the
// transport could not ask (a timeout, no channel yet). The daemon retries
// only the second kind (probe_euicc).
// info: { sgp32: bool, ipae_supported: bool, svn: '2.5.0' | null,
//         ipa: 'ipae' | 'ipad' | null } — ipa only for an SGP.32 card.
//
// The FCI only says the card SUPPORTS an IPAe. Which IPA is active follows the
// device's TERMINAL CAPABILITY (declare_ipad, above apdu_open), and a card
// running its IPAe refuses ES10 from the device altogether, since ES10 is then
// internal to it. So GetEUICCInfo1 — which an eUICC that serves a device IPA
// always answers — tells the two apart: 6985 (conditions of use not
// satisfied) is IPAe, an answer is IPAd. HW-seen on the card above: every ES10
// command, GetEUICCInfo1 included, 6985. With `option ipa_mode 'ipad'` the open
// below declares the IPAd first, so the read reports what that achieved.
export function card_euicc_info(modem, cb)
{
	let slot = +(modem.active_slot ?? modem.config?.sim_slot ?? 1) || 1;

	apdu_open(modem, slot, ISDR_AID, (err, ch) => {
		if (err || ch?.channel == null)
			return cb(null, refused_answer(err));

		let fin = (v) => {
			apdu_close(modem, slot, ch.channel, () => null);
			cb(v, true);
		};

		let f = length(ch.select_response ?? '') ? fci_iot_info(ch.select_response) : null;

		if (f == null)
			return fin(null);

		let info = { sgp32: f.iot, ipae_supported: f.ipae_supported, svn: f.svn, ipa: null };

		if (!f.iot)
			return fin(info);

		// a card without an IPAe has only the device's IPA to serve
		if (!f.ipae_supported) {
			info.ipa = 'ipad';
			return fin(info);
		}

		// STORE DATA, GetEUICCInfo1 (BF20), on this logical channel
		let cla = (ch.channel < 4) ? (0x80 | ch.channel) : (0xc0 | (ch.channel - 4));

		apdu_send(modem, slot, ch.channel, sprintf('%02XE2910003BF2000', cla), (e2, resp) => {
			let sw = (!e2 && length(resp ?? '') >= 4) ? uc(substr(resp, -4)) : null;

			info.ipa = (sw == '6985') ? 'ipae'
				: (sw == '9000' || substr(sw ?? '', 0, 2) == '61') ? 'ipad' : null;
			fin(info);
		});
	// A plain SIM has no ISD-R and answers a bare ERROR: the probe's "no",
	// reached three times on every start of a plain-SIM modem (daemon
	// probe_euicc, EUICC_TRIES), not a fault (ddimension/wwand#51).
	}, { probe: 'no eUICC answered on this card' });
};

// --- PLMN selector lists (settings editor) -----------------------------------
// Implemented in sim_plmn.uc (PLMN/FPLMN codec + EF read/write); re-exported
// here so consumers keep the stable sim.<name> API.

export const decode_plmn_act = sim_plmn.decode_plmn_act;
export const decode_fplmn = sim_plmn.decode_fplmn;
export const encode_fplmn = sim_plmn.encode_fplmn;
export const read_fplmn = sim_plmn.read_fplmn;
export const write_fplmn = sim_plmn.write_fplmn;
export const plmn_act_flags = sim_plmn.plmn_act_flags;
export const plmn_act_bits = sim_plmn.plmn_act_bits;
export const read_plmn_lists = sim_plmn.read_plmn_lists;
export const write_user_plmn = sim_plmn.write_user_plmn;
export const write_nas_plmn = sim_plmn.write_nas_plmn;
export const write_plmn = sim_plmn.write_plmn;
export const log_preradio = sim_plmn.log_preradio;
export const effective_plmn_restore = sim_plmn.effective_plmn_restore;
export const restore_preferred_plmn = sim_plmn.restore_preferred_plmn;

// sequential-provider ladder: try providers in order until one yields non-null.
const first_of = backend.first_of;

// first line of an AT reply that is a run of >= min digits (IMSI/ICCID)
function at_digits(lines, min)
{
	for (let l in (lines ?? [])) {
		let m = match(trim(l), /([0-9]{8,})/);

		if (m && length(m[1]) >= min)
			return m[1];
	}

	return null;
}

// read just the ICCID (UIM EF read -> DMS getter -> AT; modems whose UIM
// rejects raw EF reads, e.g. the EG06, fall through — no_recovery keeps a
// rejection off the reboot ladder). The MF-level EF-ICCID is readable BEFORE
// PIN unlock, so this identifies the active card and picks a matching per-SIM
// override (wwand_sim) before choosing the PIN. Already trailing-'f'-stripped,
// matching the ICCID shown in status/LuCI.
export function read_iccid(modem, cb)
{
	let chain = [];

	// A card served over a reader session never appears in the modem's UIM
	// slots, its DMS cache or its AT layer — those describe the last LOCAL
	// card (HW-observed RG502Q-EA, 2026-11-14: a stale local ICCID answered
	// while the reader's card was active). For a reader card the identity
	// the plugin published is the only honest source, so it comes first and
	// the modem-side reads never run — the IMSI/ICCID pair stays consistent.
	if (modem.reader_card?.iccid != null)
		push(chain, (done) => done(modem.reader_card.iccid));
	if (modem.uim)
		push(chain, (done) => read_ef(modem, EF_ICCID, (b) =>
			done(b != null ? hexmod.bytes_to_iccid(b) : null)));
	if (modem.dms)
		push(chain, (done) => modem.dms.request('GET_ICCID', {}, (e, d) =>
			done((!e && length(d?.iccid ?? '')) ? d.iccid : null), { no_recovery: true }));
	if (modem.at)
		push(chain, (done) => {
			// same ICCID chain as the NCM init step: the 3GPP-generic
			// AT+CRSM READ BINARY on EF-ICCID first — answered either as
			// "+CRSM: 144,0,\"<raw hex>\"" (nibble-swapped EF bytes) or as a
			// vendor translation (Huawei: "^ICCID: <ascii>") — then the
			// vendor-varying fallbacks (Quectel QCCID, Huawei CICCID/^ICCID,
			// 3GPP-ish CCID, MeiG ICCID)
			let iccid_from = (lines) => {
				for (let l in (lines ?? [])) {
					let h = match(trim(l), /"([0-9A-Fa-f]{16,24})"/);

					if (h)
						return hexmod.bytes_to_iccid(hexmod.hex_to_arr(h[1]));

					let d = match(trim(l), /([0-9]{18,20})/);

					if (d)
						return d[1];
				}

				return null;
			};
			let cmds = [ 'AT+QCCID', 'AT+CICCID', 'AT^ICCID', 'AT+CCID', 'AT+ICCID' ];
			let tryi;

			tryi = (i) => {
				if (i >= length(cmds))
					return done(null);

				modem.at.send(cmds[i], (e, r) => {
					let d = e ? null : iccid_from(r?.lines);
					d ? done(d) : tryi(i + 1);
				});
			};

			modem.at.send('AT+CRSM=176,12258,0,0,10', (e, r) => {
				let d = e ? null : iccid_from(r?.lines);
				d ? done(d) : tryi(0);
			});
		});

	first_of(chain, cb);
};

export function read_identity(modem, cb, opts)
{
	let out = { imsi: null, iccid: null, msisdn: null };

	let imsi_chain = [];
	if (modem.uim)
		push(imsi_chain, (done) => read_ef(modem, EF_IMSI, (b) =>
			done(b != null ? substr(swap_nibbles(b), 3) : null)));   // strip len+parity
	// DMS GET_IMSI answers from the firmware's cache: right after a card
	// change that is still the PREVIOUS card's IMSI while the new one is
	// being initialised (HW-seen on an RG650E with a remote SIM, 2026-09-27:
	// EF_IMSI not readable yet, DMS gave the old card's) — and a wrong IMSI
	// matches the old card's wwand_sim. opts.fresh leaves it out.
	// ...unless there is no other way at all: a modem whose UIM cannot read
	// EF_IMSI and that has no AT channel would otherwise have no IMSI.
	// bench fix 2026-11-15: a card served by a reader session NEVER leaves
	// its IMSI in that cache — the cache describes the last LOCAL card
	// (HW-seen on RG502QEA-AA: ICE card's IMSI served for the Pixel's card,
	// a mismatched imsi/iccid pair). Never trust it for a reader card.
	if (modem.dms && !modem.reader_card && (!opts?.fresh || !modem.at))
		push(imsi_chain, (done) => modem.dms.request('GET_IMSI', {}, (e, d) =>
			done((!e && length(d?.imsi ?? '')) ? d.imsi : null), { no_recovery: true }));
	if (modem.at && !modem.reader_card)
		push(imsi_chain, (done) => modem.at.send('AT+CIMI', (e, r) =>
			done(e ? null : at_digits(r?.lines, 14))));

	// A card served over a reader session never appears in the modem's UIM
	// slots, its DMS cache or its AT layer — every modem-side read above
	// describes the last LOCAL card (HW-observed RG502Q-EA, 2026-11-14: the
	// stale local IMSI answered while the reader's card was active). The
	// plugin's info event publishes the reader card's identity (see the rsim
	// plugin's info handler: modem.reader_card); for a reader card it is
	// the honest source, so it wins.
	if (modem.reader_card?.imsi != null)
		push(imsi_chain, (done) => done(modem.reader_card.imsi));

	first_of(imsi_chain, (imsi) => {
		out.imsi = imsi;

		read_iccid(modem, (iccid) => {
			out.iccid = iccid;

			if (!modem.dms)
				return cb(out);

			modem.dms.request('GET_MSISDN', {}, (err, data) => {
				if (!err)
					out.msisdn = data.msisdn;

				cb(out);
			});
		});
	});
};
