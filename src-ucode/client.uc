// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — generic QMI service client with request/response correlation.
//
// let c = client.create(hub, schema, cid);
// c.request('GET_MODEL', {}, (err, data) => { ... }, { timeout: 10000 });
// c.on('PACKET_SERVICE_STATUS_IND', (data, dec) => { ... });
// c.destroy();
//
// The callback receives (err, data):
//   err  null on success, else { error: 'timeout'|'send'|'qmi'|'proto',
//        result?, code? } — code is the QMI error number for 'qmi' errors.
//   data unpacked response TLVs (also passed on qmi errors, some responses
//        carry TLVs like verify-retry counts alongside a failure result).
//
// Timeouts replace the old shell `timeout -s KILL N uqmi ...` wrapper; the
// per-request on_error hook feeds the recovery ladder's error counter.

'use strict';

import * as uloop from 'uloop';
import { once as timer_once } from 'wwand.timer';
import * as tlv from 'wwand.codec.tlv';
import * as qmux from 'wwand.codec.qmux';

const DEFAULT_TIMEOUT = 10000;

export function create(hub, schema, cid, hooks)
{
	let self = {
		service: schema.service,
		cid: cid,
		schema: schema,
		pending: {},
		handlers: {},
		next_txn: 1,
		ind_by_id: {},
		// set by destroy() before it runs a single callback; request() reads it
		destroyed: false,
	};

	// index indication messages by id for dispatch
	for (let name, msg in schema.messages)
		if (msg.ind)
			self.ind_by_id[sprintf('%d', msg.id)] = name;

	// allocate a transaction id that is not already in flight. The id space wraps
	// (CTL 1..0xff — a single byte — else 1..0xffff). Skipping live txns prevents
	// a wrapped id from overwriting a still-pending request, which would leak that
	// request's timeout timer and let its later firing delete the NEW pending slot
	// (corrupting response correlation). Returns null only when every id is in
	// flight — unreachable in practice (the modem answers or times out long before
	// tens of thousands of requests stack up).
	let alloc_txn = () => {
		let txn_max = (schema.service == 0) ? 0xff : 0xffff;

		for (let tries = 0; tries < txn_max; tries++) {
			let txn = self.next_txn;
			self.next_txn = (txn >= txn_max) ? 1 : txn + 1;

			if (self.pending[sprintf('%d', txn)] == null)
				return txn;
		}

		return null;
	};

	let send_msg;

	self.request = function(name, args, cb, opts) {
		// A destroyed client takes no new requests, and this is where the
		// "cancellation family" is closed once instead of at every caller.
		// destroy() reports `cancelled` to each pending callback; a callback
		// that treats an error as "carry on" then issued its next request from
		// INSIDE that loop, while the hub was still live. The frame went out
		// and a timeout timer was armed — and the pending entry it created was
		// wiped a moment later by the very loop that had called it. So the
		// response could never be dispatched, while the timer still fired and
		// reported a protocol timeout on a client that no longer exists,
		// straight into the recovery error counter. Seconds after a teardown,
		// on hardware that was fine.
		if (self.destroyed) {
			if (cb)
				cb({ error: 'cancelled' }, null);

			return false;
		}

		let msg = schema.messages[name];

		if (!msg) {
			if (cb)
				cb({ error: 'proto', detail: sprintf('no such message %s', name) }, null);

			return false;
		}

		// A value the schema cannot carry is the caller's error, answered as
		// one. tlv.pack throws on it (struct.pack refuses NaN, a string or a
		// number outside the field's width, 300 in a u8), and a throw here
		// lands in a ubus handler or a uloop callback, where it ends the
		// event loop and with it the daemon (ucode lib/ubus.c :2610-2614,
		// dfc64d4). A plugin op passing a ubus caller's `id: "x"` on was
		// enough (wwand-ims answer/hangup, 2026-12-05).
		let payload;

		try {
			payload = tlv.pack(msg.req, args);
		}
		catch (e) {
			if (cb)
				cb({ error: 'invalid_argument', detail: sprintf('%s: %s', name, e) }, null);

			return false;
		}

		return send_msg(name, msg, payload, cb, opts);
	};

	// request_raw: a message this schema does not describe, its TLV bytes
	// given as they go on the wire (`wwandctl qmi`, ubus modem_qmi_raw).
	// cb(err, data, tlvs) as for request(); `tlvs` is the response's TLV
	// bytes undecoded, and a response that fails the result check still
	// carries them — the payload of a refusal is what such a caller is
	// looking at.
	self.request_raw = function(msg_id, payload, cb, opts) {
		if (self.destroyed) {
			if (cb)
				cb({ error: 'cancelled' }, null);

			return false;
		}

		return send_msg(sprintf('raw 0x%04x', msg_id), { id: msg_id, resp: {} }, payload ?? '', cb, opts);
	};

	// the half of a request after its payload is built; the destroyed check
	// stays with each caller, BEFORE it builds anything
	send_msg = (name, msg, payload, cb, opts) => {
		let txn = alloc_txn();

		if (txn == null) {
			if (cb)
				cb({ error: 'busy', detail: 'no free transaction id' }, null);

			return false;
		}

		let frame = qmux.encode(schema.service, cid, txn, msg.id, payload);

		// opts.no_recovery: don't feed the recovery error counter for this
		// request (optional reads / user ops that legitimately fail on some
		// modems must not climb the reboot ladder)
		let no_rec = opts?.no_recovery;

		// hub.send: true = sent, false = failed, 'held' = not even tried —
		// the hub knows the destination is stuck and has already counted the
		// attempt that found out (qmi_over_qrtr.uc self.send). A held request
		// fails like a failed one, but is not one more protocol error: a
		// service that sits out one long command would otherwise collect a
		// counter's worth of them from the telemetry it skipped meanwhile.
		let sent = hub.send(frame);

		if (!sent || sent === 'held') {
			if (hooks?.on_error && !no_rec && sent !== 'held')
				hooks.on_error(self, 'send', name);

			if (cb)
				cb({ error: 'send' }, null);

			return false;
		}

		let p = { name: name, msg: msg, cb: cb, no_recovery: no_rec };

		p.timer = timer_once(opts?.timeout ?? DEFAULT_TIMEOUT, () => {
			delete self.pending[sprintf('%d', txn)];

			if (hooks?.on_error && !no_rec)
				hooks.on_error(self, 'timeout', name);

			if (cb)
				cb({ error: 'timeout' }, null);
		});

		self.pending[sprintf('%d', txn)] = p;

		return true;
	};

	self.on = function(ind_name, cb) {
		self.handlers[ind_name] = self.handlers[ind_name] ?? [];
		push(self.handlers[ind_name], cb);
	};

	self.dispatch = function(dec) {
		if (dec.kind == 'response') {
			let key = sprintf('%d', dec.txn);
			let p = self.pending[key];

			if (!p)
				return;

			delete self.pending[key];
			p.timer.cancel();

			let data = tlv.unpack(p.msg.resp, dec.tlvs);
			let err = null;

			// a TLV claimed more bytes than the frame carried: the decode is
			// corrupt, so the payload can't be trusted even if a result TLV
			// happened to parse. Treat as a protocol error, never as data.
			if (data._truncated)
				err = { error: 'proto', detail: 'truncated response' };
			else if (data._result == null)
				err = { error: 'proto', detail: 'missing result tlv' };
			else if (data._result.result != 0)
				err = { error: 'qmi', result: data._result.result, code: data._result.error };

			// Reaching this point means a well-formed QMUX response carrying OUR
			// transaction id came back: the modem speaks QMI on this node. That
			// is a strictly weaker fact than `!err` and a different question —
			// a service error (or an unparsable payload) still answers "is this
			// the right protocol", which is all the hardware gate asks.
			if (hooks?.on_answer)
				hooks.on_answer(self);

			if (err && hooks?.on_error && !p.no_recovery)
				hooks.on_error(self, err.error, p.name);
			else if (!err && hooks?.on_success)
				hooks.on_success(self);

			if (p.cb)
				p.cb(err, data, dec.tlvs);

			return;
		}

		if (dec.kind == 'indication') {
			let name = self.ind_by_id[sprintf('%d', dec.msg_id)];

			if (!name)
				return;

			let data = tlv.unpack(schema.messages[name].ind, dec.tlvs);

			for (let cb in (self.handlers[name] ?? []))
				cb(data, dec);
		}
	};

	// cancel all pending requests, detach from hub (does not release the CID
	// on the modem — that is the owner's job via CTL RELEASE_CID)
	//
	// The ORDER is the load-bearing part. Refuse further requests and detach
	// from the hub before running a single callback, and take the pending map
	// away from the loop first, so a callback can neither reach the wire nor
	// add an entry to the map being iterated (see request()).
	self.destroy = function() {
		if (self.destroyed)
			return;

		self.destroyed = true;
		hub.unregister(self);

		let pend = self.pending;
		self.pending = {};

		for (let key, p in pend) {
			p.timer.cancel();

			if (p.cb)
				p.cb({ error: 'cancelled' }, null);
		}
	};

	hub.register(self);

	return self;
};
