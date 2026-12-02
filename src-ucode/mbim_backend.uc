// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — native-MBIM protocol backend.
//
// The MBIM implementations of the protocol-neutral telemetry operations, the
// MBIM sibling of qmi_backend.uc. Each op takes the MBIM session client `mc`
// (mbim_client.uc — `mc.command(schema, name, kind, args, cb, opts)`) plus a
// callback, and returns data already normalized into the SAME shapes the QMI
// backend / NAS schema produce (modem `self.signal` and `self.cells`), so the
// daemon's modem_signal / modem_cells surface either backend unchanged. An op
// never touches modem `self` state.
//
// Signal metrics come in two MBIM flavors, mirrored to the two QMI unit
// conventions the daemon already renders:
//   - self.signal  (QMI GET_SIGNAL_INFO): RSRP/RSSI in whole dBm, SNR in 0.1 dB.
//     MBIM v2 Signal State reports CODED indices -> converted here.
//   - self.cells   (QMI GET_CELL_LOCATION_INFO): every metric in 0.1 dB units.
//     MBIM Base Stations Info uses TWO conventions in one message: LTE metrics
//     are signed dBm/dB, NR metrics are unsigned coded indices. Both are
//     converted to 0.1 dB units here. Reading NR with LTE's rule is what
//     ddimension/wwand#30 turned up.
//
// There is no native MBIM carrier-aggregation CID, so there is no get_ca here —
// CA stays passthrough/AT in the core.

'use strict';

import * as struct from 'struct';
import * as mbim from 'wwand.codec.mbim';
import * as hexmod from 'wwand.codec.hex';
import * as bc from 'wwand.codec.mbim_schema.basic_connect';
import * as ext from 'wwand.codec.mbim_schema.ms_basic_connect_ext';
import * as fibocom from 'wwand.codec.mbim_schema.fibocom';
import * as compal from 'wwand.codec.mbim_schema.compal';
import * as nasmod from 'wwand.codec.schema.nas';
import * as atcmd from 'wwand.atcmd';

// --- native MBIM MS UICC Low Level Access (eSIM/APDU) ------------------------
// Service UUID + CIDs and buffer layouts verified against libmbim 1.32
// (mbim-service-ms-uicc-low-level-access + the generated builder) and the lpac
// mbim apdu driver. A `uicc-ref-byte-array` field is a [length, offset] pair
// (swapped) in the fixed region with the bytes appended (4-byte padded) in the
// variable region, the offset absolute from the start of the InformationBuffer.
const UICC_SERVICE = 'c2f6588e-f037-4bc9-8665-f4d44bd09367';
const UICC_CID_OPEN_CHANNEL = 2;
const UICC_CID_CLOSE_CHANNEL = 3;
const UICC_CID_APDU = 4;
const UICC_CID_RESET = 6;
const UICC_PASS_THROUGH_DISABLE = 0;   // modem resumes normal UICC use after reset
// OUR OWN CHANNEL GROUP, not lpac's. The group is a tag the modem keeps per
// logical channel, and CLOSE_CHANNEL with Channel 0 closes every channel of
// one group (Microsoft, "MB low level UICC access", MBIM_MS_SET_UICC_CLOSE_
// CHANNEL) — the way to free channels a crashed run left open, which
// otherwise stay taken until the card resets and end in
// NO_LOGICAL_CHANNELS. lpac 2.3.0 opens with group 1 (driver/apdu/mbim.c,
// open_channel_set_new(..., 0, 1)); sharing it, our clean-up would close a
// channel lpac is in the middle of using. Any other value will do; 0x7777
// ("ww") is ours.
const UICC_CHANNEL_GROUP = 0x7777;

// the MS UICC failure statuses (Microsoft, "MB low level UICC access", Status
// codes; 0x8743000N), by decimal value as the client reports them
const UICC_STATUS = {
	'2269315073': 'no_logical_channels',      // 0x87430001: MANAGE CHANNEL refused
	'2269315074': 'select_failed',            // 0x87430002: the application is not there
	'2269315075': 'invalid_logical_channel',  // 0x87430003: not opened by OPEN_CHANNEL
};
const UICC_SECURE_MESSAGING_NONE = 0;
const UICC_CLASS_BYTE_INTER_INDUSTRY = 1;

// zero-pad a byte string up to the next 4-byte boundary
function pad4(s)
{
	for (let need = (4 - length(s) % 4) % 4; need > 0; need--)
		s += chr(0);

	return s;
}

// --- AT over MBIM (Fibocom / Compal vendor CID) ------------------------------
// A drop-in AT engine (same { send, run_sequence, close } contract as the tty
// engine in atcmd.uc) that tunnels each AT line over a vendor MBIM CID instead
// of a serial port — for MBIM modems whose dedicated cdc-wdm AT port is absent
// or dead. Unlike the streaming tty, the vendor CID is request/response: one
// COMMAND carries the AT line, one COMMAND_DONE returns the whole modem reply,
// so a single round trip yields the complete { lines } result.

// parse a raw AT response blob into the same `lines` array the tty engine yields
// (atcmd.uc finish): CR/LF split, trim, drop blanks + the command echo, stop at
// OK/ERROR/+CME|CMS ERROR. Returns { err, lines } (err null on OK).
function at_parse_response(cmd, blob)
{
	let lines = [];

	// normalize CR-only and CRLF to LF, then split
	let norm = replace(replace(sprintf('%s', blob ?? ''), /\r\n/g, '\n'), /\r/g, '\n');

	for (let line in split(norm, '\n')) {
		line = trim(line);

		if (line == '' || line == cmd)     // skip blanks and echo
			continue;

		if (line == 'OK')
			return { err: null, lines: lines };

		if (line == 'ERROR' || line == 'COMMAND NOT SUPPORT')
			return { err: { error: 'ERROR' }, lines: lines };

		let m = match(line, /^\+(CME|CMS) ERROR: *(.*)$/);

		if (m)
			return { err: { error: lc(m[1]), code: m[2] }, lines: lines };

		push(lines, line);
	}

	// no terminator seen: return what we have (best-effort, like a short read)
	return { err: null, lines: lines };
}

// make_at_engine(mc, vendor, log): vendor is 'fibocom' (default) or 'compal'.
// Returns a duck-typed AT engine; `log(level, msg)` hears its init steps. A modem that does not expose the vendor CID NAKs the
// COMMAND -> command_raw yields an mbim error -> send() reports it, exactly like
// a no-AT tty modem, so callers degrade gracefully.
export function make_at_engine(mc, vendor, log)
{
	let schema = (vendor == 'compal') ? compal : fibocom;
	let cmd_type = (schema.AT_CMD_KIND == 'query') ? mbim.CMD_QUERY : mbim.CMD_SET;

	let self = {};

	self.send = function(cmd, cb, o) {
		// the request InformationBuffer is the bare AT line, CR-terminated
		let req = cmd + '\r';

		mc.command_raw(schema.service, schema.CID_AT_COMMAND, req, (err, info) => {
			if (err)
				return cb ? cb(err, null) : null;

			let r = at_parse_response(cmd, info);

			if (cb)
				cb(r.err, { lines: r.lines });
		}, { cmd_type: cmd_type, timeout: o?.timeout });
	};

	// the tty engine's runner, setting steps included: sending a step object
	// as if it were a command line put its JSON on the wire
	self.run_sequence = function(cmds, done) {
		atcmd.run_sequence(self, log ?? (() => null), cmds, done);
	};

	self.close = () => null;

	return self;
};

// open a logical channel to `aid_hex` (ISD-R for eSIM). cb(err, { channel,
// select_response }). `mc` is the MBIM session client (mbim_client.uc).
// `opts` goes to command_raw: `no_recovery` for a discovery open (sim.uc),
// whose refusal is an answer about the card, not about the channel.
export function uicc_open_channel(mc, aid_hex, cb, opts)
{
	let aid = hexmod.hex_to_bin(aid_hex);
	// [ AppIdLength, AppIdOffset(=16), SelectP2Arg(0), ChannelGroup(1) ] + AppId
	let info = struct.pack('<IIII', length(aid), 16, 0, UICC_CHANNEL_GROUP) + pad4(aid);

	mc.command_raw(UICC_SERVICE, UICC_CID_OPEN_CHANNEL, info, (err, resp) => {
		// NAMED, with the card's answer: the two MS failure statuses say WHERE
		// the open failed, and the info buffer still carries the SW1 SW2 of
		// the MANAGE CHANNEL or SELECT (Microsoft, MBIM_MS_UICC_OPEN_CHANNEL_
		// INFO, checked 2026-10-14). A log of "status 2269315074" said neither.
		if (err) {
			let raw = err.info;
			let out = { error: err.error, status: err.status };

			if (err.status != null && UICC_STATUS[sprintf('%d', err.status)])
				out.reason = UICC_STATUS[sprintf('%d', err.status)];

			if (raw != null && length(raw) >= 4) {
				let st = struct.unpack('<I', substr(raw, 0, 4))[0];

				out.sw = sprintf('%02X%02X', st & 0xff, (st >> 8) & 0xff);
			}

			return cb(out, null);
		}

		if (length(resp) < 16)
			return cb({ error: 'uicc_short' }, null);

		let status  = struct.unpack('<I', substr(resp, 0, 4))[0];
		let channel = struct.unpack('<I', substr(resp, 4, 4))[0];
		let rlen    = struct.unpack('<I', substr(resp, 8, 4))[0];
		let roff    = struct.unpack('<I', substr(resp, 12, 4))[0];
		let sel = (roff && rlen && roff + rlen <= length(resp)) ? substr(resp, roff, rlen) : '';

		// AN MBIM SUCCESS IS NOT YET AN OPEN CHANNEL. Status is the SELECT's
		// SW1 SW2 "in that byte order" (BYTE[2] — SW1 the low byte of the
		// u32, as in the APDU answer), success being 90 00 or 91 XX, and
		// "if Channel is 0, then the operation failed" (Microsoft, MB low
		// level UICC access, MBIM_MS_UICC_OPEN_CHANNEL_INFO, checked
		// 2026-10-14). A failed select was taken for a channel, and the eSIM
		// layer then talked to channel 0 — the basic channel.
		//
		// Status 0 with a channel is let through: lpac 2.3.0 never reads this
		// field (driver/apdu/mbim.c, the open path), so a firmware that leaves
		// it empty has worked with the reference client and is not known to
		// mean anything else.
		let sw1 = status & 0xff, sw2 = (status >> 8) & 0xff;

		if (!channel || (status != 0 && sw1 != 0x90 && sw1 != 0x91))
			return cb({ error: 'uicc_select', channel: channel,
			            sw: sprintf('%02X%02X', sw1, sw2) }, null);

		cb(null, { channel: channel, select_response: hexmod.bin_to_hex(sel), status: status });
	}, { ...(opts ?? {}), keep_info: true });
};

// transmit `apdu_hex` on `channel`. cb(err, response_hex) where the response
// carries the card data followed by SW1 SW2 (reconstructed from the MBIM Status
// field, exactly as lpac does — the QMI SEND_APDU path returns SW inline too).
export function uicc_apdu(mc, channel, apdu_hex, cb)
{
	let cmd = hexmod.hex_to_bin(apdu_hex);
	// [ Channel, SecureMessaging, ClassByteType, CommandLength, CommandOffset(=20) ] + Command
	let info = struct.pack('<IIIII', channel, UICC_SECURE_MESSAGING_NONE,
		UICC_CLASS_BYTE_INTER_INDUSTRY, length(cmd), 20) + pad4(cmd);

	mc.command_raw(UICC_SERVICE, UICC_CID_APDU, info, (err, resp) => {
		if (err)
			return cb(err, null);

		if (length(resp) < 12)
			return cb({ error: 'uicc_short' }, null);

		let status = struct.unpack('<I', substr(resp, 0, 4))[0];
		let rlen   = struct.unpack('<I', substr(resp, 4, 4))[0];
		let roff   = struct.unpack('<I', substr(resp, 8, 4))[0];
		let data = (roff && rlen && roff + rlen <= length(resp)) ? substr(resp, roff, rlen) : '';

		// append SW1 SW2 from the status word (low byte, then high byte)
		let full = data + chr(status & 0xff) + chr((status >> 8) & 0xff);

		cb(null, hexmod.bin_to_hex(full));
	});
};

// close a logical channel. cb(err)
export function uicc_close_channel(mc, channel, cb)
{
	let info = struct.pack('<II', channel, UICC_CHANNEL_GROUP);

	mc.command_raw(UICC_SERVICE, UICC_CID_CLOSE_CHANNEL, info, (err) => cb(err ?? null));
};

// close every channel of OUR group (Channel 0 = by group): what an earlier
// run left open. Nothing open answers success with 90 00. cb(err)
export function uicc_close_group(mc, cb, opts)
{
	let info = struct.pack('<II', 0, UICC_CHANNEL_GROUP);

	mc.command_raw(UICC_SERVICE, UICC_CID_CLOSE_CHANNEL, info, (err) => cb(err ?? null), opts);
};

// UICC reset — power-cycle the card at MBIM level (the "apply" after an eSIM
// profile switch on a pure-MBIM modem). PassThroughAction=disable: reset the
// card and let the modem resume normal UICC operation. Verified vs libmbim
// 1.32 (Reset since 1.26; set = PassThroughAction u32, response =
// PassThroughStatus u32). cb(err)
export function uicc_reset(mc, cb)
{
	let info = struct.pack('<I', UICC_PASS_THROUGH_DISABLE);

	mc.command_raw(UICC_SERVICE, UICC_CID_RESET, info, (err) => cb(err ?? null));
};

// --- native MBIM multi-slot (MS BCE SYS_CAPS / SLOT_INFO_STATUS / -----------
// --- DEVICE_SLOT_MAPPINGS) — the sim.uc slot fallback for pure-MBIM modems ---

// MbimUiccSlotState → the QMI-shaped card vocabulary sim.uc surfaces
const SLOT_STATES = {
	'0': { card: 'unknown' },
	'1': { card: 'absent' },                    // powered off, no card
	'2': { card: 'present' },                   // powered off
	'3': { card: 'absent' },
	'4': { card: 'present' },                   // occupied, card not ready yet
	'5': { card: 'present' },
	'6': { card: 'error' },
	'7': { card: 'present', is_euicc: true },   // eSIM, active profile
	'8': { card: 'present', is_euicc: true },   // eSIM, no active profile
};

// slot list in the exact shape sim.uc's QMI GET_SLOT_STATUS path produces.
// SYS_CAPS gives the slot count, DEVICE_SLOT_MAPPINGS the active slot of
// executor 0, SLOT_INFO_STATUS (sequential, 0-based) the per-slot card state.
// The native CIDs carry no per-slot ICCID/EID — those stay null (the caller
// may fill the active slot's identity from the modem info).
// Ask MS Basic Connect Extensions how many cellular stacks this modem has and
// how many may run at once — the question QMI has no message for. Standalone,
// because on a modem that carries the QMI-over-MBIM passthrough the slot list
// comes from QMI-UIM and slot_status() below is never reached, which would
// otherwise leave the only exact source unread.
export function sys_caps(mc, cb)
{
	mc.command(ext, 'SYS_CAPS', 'query', {}, (err, caps) => {
		if (err || !caps)
			return cb(err ?? { error: 'unsupported' }, null);

		cb(null, {
			number_of_executors: caps.number_of_executors ?? null,
			number_of_slots: caps.number_of_slots ?? null,
			concurrency: caps.concurrency ?? null,
			modem_id: caps.modem_id ?? null,
		});
	});
};

export function slot_status(mc, cb)
{
	mc.command(ext, 'SYS_CAPS', 'query', {}, (err, caps) => {
		if (err)
			return cb(err, null);

		let n = caps?.number_of_slots ?? 0;

		if (n < 1)
			return cb({ error: 'unsupported' }, null);

		// SYS_CAPS answers what QMI cannot be asked: how many cellular stacks
		// this modem has and how many may run at once. We only need the slot
		// count here, but throwing the rest away would discard the only exact
		// source either protocol has for it — hand it to the caller.
		mc._multisim_caps = {
			number_of_executors: caps?.number_of_executors ?? null,
			number_of_slots: n,
			concurrency: caps?.concurrency ?? null,
			modem_id: caps?.modem_id ?? null,
		};

		mc.command(ext, 'DEVICE_SLOT_MAPPINGS', 'query', {}, (merr, mapping) => {
			let active = merr ? null : mapping?.slots?.[0];
			let out = [];
			let step;

			step = (i) => {
				if (i >= n)
					return cb(null, out);

				mc.command(ext, 'SLOT_INFO_STATUS', 'query', { slot_index: i }, (serr, si) => {
					let st = serr ? null : SLOT_STATES[sprintf('%d', si?.state ?? 0)];

					push(out, {
						physical: i + 1,
						card: st?.card ?? 'unknown',
						active: (active != null) ? (i == active) : false,
						logical_slot: (active != null && i == active) ? 1 : null,
						iccid: null,
						is_euicc: !!st?.is_euicc,
						eid: null,
					});

					step(i + 1);
				});
			};

			step(0);
		});
	});
};

// switch executor 0 to `physical` (1-based): DEVICE_SLOT_MAPPINGS set, built
// raw (the codec encode has no array vocabulary): MapCount=1, one
// [offset=12, size=4] ref pair, then the 4-byte MbimSlot struct. Mirrors the
// sim.uc idempotency guard: already-active slot → { unchanged: true }.
export function slot_switch(mc, physical, cb)
{
	mc.command(ext, 'DEVICE_SLOT_MAPPINGS', 'query', {}, (gerr, mapping) => {
		if (!gerr && mapping?.slots?.[0] == physical - 1)
			return cb(null, { unchanged: true });

		let info = struct.pack('<IIII', 1, 12, 4, physical - 1);

		mc.command_raw(ext.service, ext.commands.DEVICE_SLOT_MAPPINGS.cid, info,
			(err) => cb(err ?? null, null));
	});
};

// --- native MBIM default LTE attach context (MS BCE LTE_ATTACH_CONFIG, CID 3) -
// The MBIM equivalent of the QMI attach-profile write (context.uc
// ensure_attach_profile): programs the APN the modem uses for its *autonomous*
// EPS attach, which happens before any CONNECT. Without it a pure-MBIM modem
// attaches on its stored / carrier-default attach context, and a mismatched
// attach APN gets the whole attach rejected (LIMSRV) before contexts connect.

// get_lte_attach_config(mc, cb): cb(err, { contexts: [ { ip_type, roaming,
// source, access_string, user_name, password, compression, auth_protocol } ] }).
// The modem returns three contexts (one per roaming condition) for the SIM.
export function get_lte_attach_config(mc, cb)
{
	mc.command(ext, 'LTE_ATTACH_CONFIG', 'query', {}, (err, data) => cb(err, data));
};

// set_lte_attach_config(mc, contexts, cb): overwrite the default attach contexts.
// `contexts` must hold exactly three (home/partner/non-partner) or the modem
// rejects the Set. Built raw (no ms-struct-array encode in the codec), mirroring
// slot_switch; the Set response (CONFIG_INFO) is ignored beyond its status.
export function set_lte_attach_config(mc, contexts, cb)
{
	let info = ext.encode_set_lte_attach_config(contexts);

	mc.command_raw(ext.service, ext.commands.LTE_ATTACH_CONFIG.cid, info,
		(err) => cb(err ?? null));
};

// --- native MBIM SMS service (uuid_sms, verified vs libmbim 1.32) ------------
// The SMS service has NO storage selector (READ/DELETE act on the modem's
// configured SMS store), unlike the QMI WMS path — so this is the fallback for
// pure-MBIM firmware without the passthrough. PDU format only (no CDMA).
export const SMS_SERVICE = '533fbeeb-14fe-4467-9f90-33a223e56c3f';
export const SMS_CID_READ = 2;
const SMS_CID_DELETE = 4;
const SMS_FORMAT_PDU = 0;
const SMS_FLAG_ALL = 0;
const SMS_FLAG_INDEX = 1;

function _u(buf, p) { return (p + 4 <= length(buf)) ? struct.unpack('<I', substr(buf, p, 4))[0] : 0; }

// the records of an SMS Read response or notification (same layout) ->
// [ { index, status, pdu } ]. WHERE THE PDU OFFSET COUNTS FROM is not
// settled: libmbim reads it from the start of the RECORD (mbim-message.c:710,
// called with the record's offset from mbim-sms.c:75, 1.32), and the EG06
// answered with it counted from the start of the BUFFER — the messages read
// that way were the same ones its QMI passthrough listed (HW-validated
// 2026-07-25, commit 1bde1da). A response uses one way for all its
// records, so the choice is made for the response: the reading under which
// every PDU lies inside the buffer and overlaps no record header (16 octets
// each). The record-based one (the standard) when it qualifies, the
// buffer-based one otherwise; with neither, the records are skipped — a
// guess per record could hand back the bytes of another one.
export function sms_records(resp)
{
	let count = _u(resp, 4), recs = [];

	for (let i = 0; i < count; i++) {
		let off = _u(resp, 8 + i * 8);             // ref pair: [offset, size]

		push(recs, { off: off, index: _u(resp, off), status: _u(resp, off + 4),
		             poff: _u(resp, off + 8), psize: _u(resp, off + 12) });
	}

	let ok_under = (pos) => {
		for (let r in recs) {
			let at = pos(r);

			if (at + r.psize > length(resp))
				return false;

			for (let h in recs)
				if (at < h.off + 16 && at + r.psize > h.off)
					return false;
		}

		return true;
	};

	let rel = (r) => r.off + r.poff, abs = (r) => r.poff;
	let pos = ok_under(rel) ? rel : ok_under(abs) ? abs : null;

	return pos ? map(recs, (r) => ({ index: r.index, status: r.status,
		pdu: hexmod.bin_to_hex(substr(resp, pos(r), r.psize)) })) : [];
};

// sms_read_all(mc, cb): read every stored PDU. cb(err, [{ index, status, pdu }]).
// Response (MbimSmsRead, PDU): Format(u32), MessagesCount(u32), then a
// ref-struct-array — MessagesCount [offset,size] pairs, each pointing to a
// MbimSmsPduReadRecord { MessageIndex(u32), MessageStatus(u32),
// PduData ref-byte-array [offset,size] }. All offsets are from the buffer start.
export function sms_read_all(mc, cb)
{
	let info = struct.pack('<III', SMS_FORMAT_PDU, SMS_FLAG_ALL, 0);

	mc.command_raw(SMS_SERVICE, SMS_CID_READ, info, (err, resp) => {
		if (err)
			return cb(err, null);

		cb(null, sms_records(resp));
	});
};


// Message Store Status (CID 5, notification): Flag, MessageIndex
// (mbim-service-sms.json:177-190, libmbim 1.32); NEW_MESSAGE = 1 << 1
// (mbim-enums.h:986-990)
export const SMS_CID_STORE_STATUS = 5;
export const SMS_FLAG_NEW_MESSAGE = 2;

export function sms_store_status(info)
{
	return (length(info ?? '') >= 8) ? { flag: _u(info, 0), index: _u(info, 4) } : null;
};


// sms_delete(mc, index, cb): delete one stored message by index.
export function sms_delete(mc, index, cb)
{
	let info = struct.pack('<II', SMS_FLAG_INDEX, +index);

	mc.command_raw(SMS_SERVICE, SMS_CID_DELETE, info, (err) => cb(err ?? null));
};

// --- USSD (MBIM USSD service, libmbim 1.32 mbim-service-ussd.json:8-37) ------
// One CID, set + notification, no query. Set: Action, DataCodingScheme,
// Payload ref-byte-array; response and notification: Response, SessionState,
// DataCodingScheme, Payload. The DCS is the 23.038 CBS byte itself (unlike
// QMI's), the payload packed GSM7 or UCS2 big-endian as the DCS says
// (ModemManager mm-broadband-modem-mbim.c:8447-8510, 1.25.95), at most 160
// octets.
export const USSD_SERVICE = 'e550a0c8-5e82-479e-82f7-10abf4c3351f';
export const USSD_CID = 1;
export const USSD_ACTION_INITIATE = 0;
export const USSD_ACTION_CONTINUE = 1;
export const USSD_ACTION_CANCEL = 2;
// MbimUssdResponse (mbim-enums.h:1024-1031)
export const USSD_RESPONSE = [ 'no_action_required', 'action_required', 'terminated_by_network',
	'other_local_client', 'operation_not_supported', 'network_timeout' ];

export function ussd_encode_set(action, dcs, payload)
{
	let p = payload ?? '';
	let pad = (4 - (length(p) % 4)) % 4;

	return struct.pack('<IIII', action, dcs ?? 0, length(p) ? 16 : 0, length(p)) + p +
		substr('\x00\x00\x00', 0, pad);
};

// response or notification -> { response, response_name, session_state,
// dcs, payload } (payload a binary string); null when too short
export function ussd_decode(info)
{
	if (length(info ?? '') < 20)
		return null;

	let r = _u(info, 0), off = _u(info, 12), len = _u(info, 16);

	return {
		response: r,
		response_name: USSD_RESPONSE[r] ?? sprintf('%d', r),
		session_state: _u(info, 4),
		dcs: _u(info, 8),
		payload: (len && off + len <= length(info)) ? substr(info, off, len) : '',
	};
};

export function ussd_set(mc, action, dcs, payload, cb)
{
	mc.command_raw(USSD_SERVICE, USSD_CID, ussd_encode_set(action, dcs, payload), (err, resp) =>
		cb(err ?? null, err ? null : ussd_decode(resp)), { timeout: 100000 });
};

// --- MBIM Auth: the card's AKA run by the modem --------------------------------
//
// The modem sends the AUTHENTICATE to the USIM itself and answers with RES,
// IK and CK, so a host gets an AKA without a logical channel of its own —
// the route for a modem whose APDU transport cannot open one.
//
// Verified against libmbim 1.32.0:
//   UUID  src/libmbim-glib/mbim-uuid.c uuid_auth -> 1d2b5ff7-0aa1-48b2-aa52-50f15767174e
//   CID   src/libmbim-glib/mbim-cid.h MBIM_CID_AUTH_AKA = 1, _AKAP = 2
//   Body  data/mbim-service-auth.json: a QUERY. "Aka" query = Rand[16],
//         Autn[16]; "Akap" adds NetworkName (string, offset + length);
//         response = Res[16], ResLen (guint32), IntegratingKey[16],
//         CipheringKey[16], Auts[14]
//   Status src/libmbim-glib/mbim-errors.h: AUTH_INCORRECT_AUTN = 35,
//         AUTH_SYNC_FAILURE = 36 (the AUTS rides the answer), AUTH_AMF_NOT_SET = 37
export const AUTH_SERVICE = '1d2b5ff7-0aa1-48b2-aa52-50f15767174e';
export const AUTH_CID_AKA = 1;
export const AUTH_CID_AKAP = 2;
const AUTH_STATUS = { '35': 'mac', '36': 'sync', '37': 'amf' };
const AUTH_RESPONSE_LEN = 16 + 4 + 16 + 16 + 14;

// rand/autn binary (16 bytes each); network_name only for AKAP (AKA')
export function auth_request(rand, autn, network_name)
{
	let info = rand + autn;

	if (network_name == null)
		return info;

	let s = mbim.utf16le_encode(network_name);

	// the string's data follows the 40-byte fixed part; an empty one is (0, 0)
	return info + struct.pack('<II', length(s) ? 40 : 0, length(s)) + pad4(s);
};

// the answer as hex, in the shape wwand-ims's USIM path returns (ue/aka.uc
// parse_authenticate): { res, ck, ik } on success, { sync: true, auts } on a
// sequence failure; null for a buffer too short to be one
export function auth_response(resp, sync)
{
	if (length(resp ?? '') < AUTH_RESPONSE_LEN)
		return null;

	// AN ALL-ZERO AUTS IS NO RESYNC. A real one is SQN_MS xor AK || MAC-S
	// (TS 33.102 6.3.3); a Fibocom FM350-GL (81600.0000.00.29.23.06_GC)
	// answers a challenge with a made-up AUTN — which the card refuses at the
	// MAC check, before any sequence number — with status 36 and fourteen
	// zero bytes (HW-observed on the J3455 box, 2026-11-30). Passed on, an IMS
	// client would answer the network with a resync that cannot verify.
	if (sync) {
		let auts = substr(resp, 52, 14);

		return (auts == '\0\0\0\0\0\0\0\0\0\0\0\0\0\0')
			? { error: 'no_auts' }
			: { sync: true, auts: hexmod.bin_to_hex(auts) };
	}

	let res_len = struct.unpack('<I', substr(resp, 16, 4))[0];

	// RES is 4..16 bytes (TS 33.102 6.3.2); anything else is no answer
	if (res_len < 4 || res_len > 16)
		return null;

	return {
		res: hexmod.bin_to_hex(substr(resp, 0, res_len)),
		ik:  hexmod.bin_to_hex(substr(resp, 20, 16)),
		ck:  hexmod.bin_to_hex(substr(resp, 36, 16)),
	};
};

// cb(err, result). A MAC or AMF failure is an answer about the challenge,
// not about the channel: it comes back as { error: 'mac' | 'amf' } and does
// not count against the control channel (no_recovery).
export function auth_aka(mc, rand_hex, autn_hex, network_name, cb)
{
	let akap = (network_name != null);

	mc.command_raw(AUTH_SERVICE, akap ? AUTH_CID_AKAP : AUTH_CID_AKA,
		auth_request(hexmod.hex_to_bin(rand_hex), hexmod.hex_to_bin(autn_hex), network_name),
		(err, resp) => {
			if (err) {
				let why = (err.status != null) ? AUTH_STATUS[sprintf('%d', err.status)] : null;

				if (why == 'sync') {
					let r = auth_response(err.info, true);

					if (!r)
						return cb({ error: 'short' });

					return r.error ? cb(r) : cb(null, r);
				}

				return cb(why ? { error: why } : { error: err.error, status: err.status });
			}

			let r = auth_response(resp, false);

			cb(r ? null : { error: 'short' }, r);
		}, { cmd_type: mbim.CMD_QUERY, name: akap ? 'AKAP' : 'AKA',
		     keep_info: true, no_recovery: true, timeout: 20000 });
};

// --- Intel USB Profile: the modem's USB composition, as text --------------------
//
// One command, CID 1, a SET: a u32 byte length and that many bytes of UTF-16LE
// text out, the same shape back (Wireshark epan/dissectors/packet-mbim.c,
// UUID_INTEL_USB_PROFILE / MBIM_CID_INTC_USBPROFILE, whose length variable is
// `at_len` — an AT-like text command; the UUID from B. Mork's mbim.pl, taken
// from Telit's xN930 MBIM command specification, an Intel XMM module). No
// public source documents the commands themselves, so this is a channel, not
// a schema: the text goes out as given and the answer comes back as text.
// Listed by a Fibocom FM350-GL with CID 1 (DEVICE_SERVICES, 2026-11-30).
export const USB_PROFILE_SERVICE = 'fa142322-166b-4fd9-89f0-99be90ae8e3d';
export const USB_PROFILE_CID = 1;

export function usb_profile_request(text)
{
	let s = mbim.utf16le_encode(text ?? '');

	return struct.pack('<I', length(s)) + s;
};

// the answer's text, or null for a buffer whose length does not fit it
export function usb_profile_response(resp)
{
	if (length(resp ?? '') < 4)
		return null;

	let n = struct.unpack('<I', substr(resp, 0, 4))[0];

	if (n > length(resp) - 4 || n % 2)
		return null;

	return mbim.utf16le_decode(substr(resp, 4, n));
};

// cb(err, text). A refusal is the modem's answer about the command, not about
// the channel: no_recovery.
export function usb_profile(mc, text, cb)
{
	mc.command_raw(USB_PROFILE_SERVICE, USB_PROFILE_CID, usb_profile_request(text), (err, resp) => {
		if (err)
			return cb(err);

		let r = usb_profile_response(resp);

		cb((r == null) ? { error: 'short' } : null, r);
	}, { name: 'USBPROFILE', no_recovery: true, timeout: 10000 });
};

// --- MS Host Shutdown: the host is about to power down -------------------------
//
// libmbim 1.32.0: uuid_ms_host_shutdown 883b7c26-985f-43fa-9804-27d7fb80959c,
// MBIM_CID_MS_HOST_SHUTDOWN_NOTIFY = 1, a SET with an empty body
// (data/mbim-service-ms-host-shutdown.json). Microsoft's purpose for it is
// that the modem gets the chance to finish its own writes before the power
// goes — the clean shutdown a router reboot otherwise never gives it.
export const HOST_SHUTDOWN_SERVICE = '883b7c26-985f-43fa-9804-27d7fb80959c';
export const HOST_SHUTDOWN_CID_NOTIFY = 1;

export function host_shutdown(mc, cb)
{
	mc.command_raw(HOST_SHUTDOWN_SERVICE, HOST_SHUTDOWN_CID_NOTIFY, '', (err) => cb(err ?? null),
		{ name: 'NOTIFY', no_recovery: true, timeout: 3000 });
};

// how many neighbour cells to ask the modem for (BASE_STATIONS_INFO caps)
const MAX_CELLS = 16;

// MBIM coded-value conversions (MS-MBIM signal coding):
//   RSSI  index 0..31 -> dBm = -113 + 2*index   (99 = unknown)
//   RSRP  index 0..127 -> dBm = index - 157      (0xFFFFFFFF = unknown)
//   SNR   index 0..127 -> dB  = index/2 - 23.5   (0xFFFFFFFF = unknown)
// Both are 3GPP report buckets, so index 0 is "below the floor" and the top
// index is "at or above the ceiling" — a saturated reading, NOT a missing one.
const UNKNOWN_U32 = 0xFFFFFFFF;

// Base Stations Info NR offsets — WHOLE dB steps (libmbim 1.32.0,
// mbimcli-ms-basic-connect-extensions.c:1410-1412). Do NOT share these with
// the Signal State helpers below: that message codes SNR in HALF-dB steps and
// has no RSRQ at all, so the only thing genuinely common between the two is
// the index space itself.
const NR_RSRP_OFFSET = -156;
const NR_RSRQ_OFFSET = -43;
const NR_SINR_OFFSET = -23;

// Ceiling on the index itself, not a plausibility bound on the dB it maps to.
// These are 7-bit report indices — libmbim bounds the Signal State ones at
// exactly that width (mbimcli-basic-connect.c:1879,1884) though it leaves the
// cell ones unbounded — so a word above 127 is not a reading in any of the
// three mappings, whatever the sentinel says. (The cell offsets below are NOT
// the Signal State encoding, so this is the width they share and not much
// else.) The H5000M in ddimension/wwand#30 sends signed physical values in
// these fields, which as unsigned words land near 2^32 and would otherwise be
// published as astronomic signal levels.
const NR_CODED_MAX = 127;

// LTE cell metrics are read signed, so the 0xFFFFFFFF unknown arrives as -1
const LTE_METRIC_UNKNOWN = -1;

function rssi_dbm(idx)
{
	return (idx != null && idx != bc.RSSI_UNKNOWN) ? (-113 + 2 * idx) : null;
}

// Signal State RSRP. The index is OFF BY ONE from the obvious reading: 3GPP's
// report mapping spends index 0 on "below the floor", so index 1 IS the floor
// (-156 dBm) and the dBm is coded-157, not coded-156. That convention is why
// the two encodings in this file disagree by one step and must stay apart.
// libmbim spells the offset out — `-157 + rsrp` (1.32.0,
// mbimcli-basic-connect.c:1882) — and wwand had -156, so every MBIM RSRP read
// one dB optimistic. Found while checking the cell decoders for
// ddimension/wwand#30, 2026-09-22.
//
// What is NOT copied from there is the guard beside it, `if (rsrp >= 127)
// unknown` (:1879). 127 is the top bucket, "at or above -30 dBm" — and -157+127
// is exactly -30, so libmbim's own formula covers it. Collapsing it to unknown
// is a display choice in a CLI; on a router it would blank the signal bars at
// the moment the signal is best. The domain check below rejects the sentinel
// and anything outside the 7-bit index space, and nothing else.
//
// Index 0 IS read as no reading, though, and that is not a display choice:
// "below -156 dBm" is under the floor at which a UE can camp on a cell at all,
// so a serving cell reported there is a cell the modem did not measure. An
// RM520N showed exactly that: sig_lte=[rsrp -157 snr -23.5] for hours on an
// NR SA registration with no LTE carrier in use, the indexes behind both 0
// (evidence: ddimension/wwand#30, 2026-09-24).
function rsrp_dbm(coded)
{
	return (coded != null && coded > 0 && coded <= NR_CODED_MAX) ? (coded - 157) : null;
}

// Signal State SNR in 0.1 dB units to match QMI self.signal snr (rendered /10
// by the daemon). Same off-by-one, in half-dB steps: `-23.5 + snr * 0.5`
// (mbimcli-basic-connect.c:1887), top bucket 127 = 40.0 dB. Note this is NOT
// the Base Stations Info SINR encoding, which steps in whole dB — see
// NR_SINR_OFFSET.
//
// Index 0 ("below -23 dB") is no reading for the same reason as RSRP's: no
// serving cell is decoded there, and the same #30 log showed it beside a live
// NR RSRP of -74 dBm — a placeholder, not a measurement.
function snr_tenths(coded)
{
	return (coded != null && coded > 0 && coded <= NR_CODED_MAX) ? (coded * 5 - 235) : null;
}

// "26201" / "262001" -> "262/01" (matching the QMI 'plmn' decode: "mcc/mnc")
function plmn_str(provider_id)
{
	if (!provider_id || length(provider_id) < 4)
		return null;

	return sprintf('%s/%s', substr(provider_id, 0, 3), substr(provider_id, 3));
}

// The 2G/3G names for a class mask without LTE or 5G, the highest generation
// first — or null. WITHOUT THEM A FALLBACK TO 2G READ AS LTE: a Huawei ME906s
// that lost LTE and re-registered on GPRS/EDGE (available 0x03,
// 2026-11-18) gave no mode, the caller rightly keeps the last known one on
// a failed read, and status said "LTE" for hours on an EDGE link.
function legacy_mode(dc)
{
	if (dc & (ext.DATA_CLASS_HSDPA | ext.DATA_CLASS_HSUPA))
		return 'HSPA';
	if (dc & ext.DATA_CLASS_UMTS)
		return 'UMTS';
	if (dc & ext.DATA_CLASS_EDGE)
		return 'EDGE';
	if (dc & ext.DATA_CLASS_GPRS)
		return 'GSM';

	return null;
}

// get_signal(mc, cb): per-RAT signal from Signal State, normalized to the QMI
// self.signal shape { lte:{rssi,rsrq,rsrp,snr}, nr5g:{rsrp,snr} }, or cb(null).
// That layout has no per-RAT RSRQ, so lte.rsrq is null.
//
// v1/v2-COMPATIBLE, not v2-only, and the name of the schema entry oversells it:
// wwand negotiates no MBIMEx version (mbim_client.open()), so a conforming
// device answers the v1 Signal State — which is the first 20 bytes, identical
// in both, with no RsrpSnr tail. The query is empty either way, and the loop
// below simply finds nothing, leaving the RSSI-only line at the end. A device
// that volunteers the v2 tail is read in full. So this degrades rather than
// misparses; what it does NOT do is prove the device speaks v2.
//
// cb(signal, blank): `blank` lists the RATs whose RsrpSnr entry carried no
// reading at all (both indexes 0, see rsrp_dbm) and was therefore left out —
// so the caller can log the placeholder instead of a -157 dBm cell.
//
// `data_class` (optional) is the registration's available class mask: an
// RSSI-only reading belongs to the generation the modem is on. Filed under
// LTE regardless, an ME906s on EDGE showed "LTE rssi -89 dBm" (2026-11-18).
// Unknown, or LTE/5G in the mask, keeps it under `lte`.
export function get_signal(mc, cb, data_class)
{
	mc.command(bc, 'SIGNAL_STATE_V2', 'query', {}, (err, data) => {
		if (err || !data)
			return cb(null);

		let out = {};
		let blank = [];
		let rssi = rssi_dbm(data.rssi);

		for (let e in (data.rsrp_snr ?? [])) {
			let st = +(e.system_type ?? 0);
			let rsrp = rsrp_dbm(e.rsrp);
			let snr = snr_tenths(e.snr);

			// an entry with no reading is left out either way; only the
			// all-zero placeholder is NAMED, because that is what the log
			// line says it saw (the unknown marker is not a placeholder)
			if (rsrp == null && snr == null) {
				if (e.rsrp == 0 && e.snr == 0) {
					if (st & ext.DATA_CLASS_LTE)
						push(blank, 'lte');
					if (st & (ext.DATA_CLASS_5G_NSA | ext.DATA_CLASS_5G_SA))
						push(blank, 'nr5g');
				}
				continue;
			}

			if (st & ext.DATA_CLASS_LTE)
				out.lte = { rssi: rssi, rsrq: null, rsrp: rsrp, snr: snr };

			if (st & (ext.DATA_CLASS_5G_NSA | ext.DATA_CLASS_5G_SA))
				out.nr5g = { rsrp: rsrp, snr: snr };
		}

		// RSSI present but no LTE RsrpSnr entry — still surface the RSSI, under
		// the generation it was measured on (the shape QMI's SIGNAL_INFO fills:
		// `gsm_rssi`, `wcdma.rssi`)
		let gen = legacy_mode(data_class ?? 0);

		if (!out.lte && !out.nr5g && rssi != null && gen != null &&
		    !(data_class & (ext.DATA_CLASS_LTE | ext.DATA_CLASS_5G_NSA | ext.DATA_CLASS_5G_SA))) {
			if (gen == 'GSM' || gen == 'EDGE')
				out.gsm_rssi = rssi;
			else
				out.wcdma = { rssi: rssi };
		}
		else if (!out.lte && rssi != null)
			out.lte = { rssi: rssi, rsrq: null, rsrp: null, snr: null };

		return cb(length(out) ? out : null, blank);
	});
};

// LTE cell metrics: signed, already in dBm/dB, unknown = 0xFFFFFFFF read
// signed, i.e. -1 (libmbim 1.32.0, mbimcli-ms-basic-connect-extensions.c:
// 1207-1212 PRINT_VALIDATED_INT compares against (gint32)invalid, applied to
// rsrp/rsrq at :1346-1347). -1 is not a reading a cell can produce anyway —
// RSRQ tops out near -3 dB — but it was being published as one.
function lte_metric(v)
{
	return (v != null && v != LTE_METRIC_UNKNOWN) ? v * 10 : null;
}

// NR cell metrics are NOT dBm. They are coded indices with a fixed offset —
// RSRP = v-156 dBm, RSRQ = v-43 dB, SINR = v-23 dB, unknown = 0xFFFFFFFF
// (libmbim 1.32.0, mbimcli-ms-basic-connect-extensions.c:1410-1412 via
// PRINT_VALIDATED_SCALED_UINT at :1214-1219). LTE in the same message is the
// other convention (:1346), which is how this came to be read as dBm for both.
//
// The signal path in this very file already had it right (rsrp_dbm/snr_tenths
// above decode SIGNAL_STATE's NR indices) — so wwand was publishing the same
// modem's NR RSRP two different ways depending on which message it came from.
// Reported in ddimension/wwand#30 by miku2365 (H5000M), 2026-09-22.
// ...and then the hardware answered the question this refusal was standing in
// for. miku2365 ran mbimcli with --device-open-ms-mbimex-v3 (ddimension/wwand#30,
// 2026-09-23) and it printed RSRP -266 dBm, RSRQ -783 dB, SINR 212 dB. Inverting
// libmbim's own transform — `((gint32)number) + scale`, 1.32.0
// mbimcli-ms-basic-connect-extensions.c:1214-1219 — gives the words actually on
// the wire: -110, -740, 235. None of them is a 7-bit index, and -110 dBm is
// exactly what an RSRP reads on a weak 5G cell.
//
// So the firmware fills the NR block the way the spec defines the LTE one. That
// is not a wild guess about this vendor: libmbim prints LTE rsrp/rsrq with
// PRINT_VALIDATED_INT (signed, no offset, :1346-1347) three dozen lines above
// printing the NR ones with PRINT_VALIDATED_SCALED_UINT (:1410-1412). Two
// conventions in one message is the trap this whole decoder was rewritten for;
// this modem simply fell into the other half of it.
//
// Refusing the word outright was right while its meaning was unknown and is
// wrong now — for RSRP. Before 2026-09-22 wwand published `raw * 10` here and
// was accidentally CORRECT on this hardware; f51beb2 replaced that with silence.
// So: a word that reads as a NEGATIVE i32 is taken as a direct value, and only
// when it lands in the very dB domain the coded mapping can produce — the two
// encodings have to describe the same physical range, so the offset defines the
// bound and no separate plausibility table is needed.
//
// RSRQ AND SINR STAY REFUSED, deliberately. -740 is outside the coded domain
// under every scale that would make it a dB figure (-74, -7.4, -740), and 235 is
// positive, so neither can be read without inventing a unit for it. A wrong
// number on a signal page is worse than a missing one, and the measurement that
// would settle them — the same cell's SIGNAL_STATE decode at the same moment —
// has been asked for.
function as_i32(v)
{
	return (v >= 0x80000000) ? (v - 0x100000000) : v;
}

// WHICH CONVENTION THIS CELL USES, decided ONCE from RSRP and applied to all
// three fields. Deciding per field was wrong and the second hardware sample
// proved it: on 2026-09-24 the same H5000M reported RSRP -120 (direct) alongside
// SINR 60, and 60 lands INSIDE the 7-bit index space — so a per-field rule read
// it as an index and published 37.0 dB while the QMI-over-MBIM passthrough and
// SIGNAL_STATE both said 13-14 dB at that moment. A firmware does not mix the two
// conventions inside one struct; RSRP is the field whose SIGN settles which one
// it is, so it decides for the struct.
function nr_convention(rsrp)
{
	// NO RSRP IS NOT EVIDENCE OF THE ODD CONVENTION — the spec is the default,
	// and only a negative RSRP argues against it. A modem that cannot measure
	// RSRP this instant (the 0xFFFFFFFF sentinel, a measurement gap) may still
	// report valid RSRQ and SINR indices, and refusing them here discarded two
	// good readings for the absence of a third. The hole this leaves
	// is narrow by construction: a firmware using the direct convention sends
	// RSRP as its primary measurement, so the sentinel and that convention
	// practically do not co-occur.
	if (rsrp == null || rsrp == UNKNOWN_U32)
		return 'coded';

	if (rsrp <= NR_CODED_MAX)
		return 'coded';

	let s = as_i32(rsrp);

	// negative and inside the domain: the direct convention. Anything else is a
	// word neither reading explains, which IS evidence the struct is not to be
	// trusted — so the dependent fields get nothing (null, distinct from both
	// conventions above).
	return (s < 0 && s >= NR_RSRP_OFFSET && s <= NR_RSRP_OFFSET + NR_CODED_MAX)
		? 'direct' : null;
}

function nr_metric(v, offset)
{
	if (v == null || v == UNKNOWN_U32)
		return null;

	// the spec path: a 7-bit report index
	if (v <= NR_CODED_MAX)
		return (v + offset) * 10;

	let s = as_i32(v);

	// a direct physical value, accepted only inside the domain the index
	// mapping spans (offset .. offset + 127) and only where the sign settles
	// that it cannot be an index at all.
	//
	// `s < 0` IS REDUNDANT TODAY AND STAYS. With these three offsets the widest
	// domain ends at +104, and we only get here when the word is already above
	// 127, so a non-negative reading fails the upper bound on its own. It is kept
	// because it encodes the actual rule rather than an arithmetic accident of
	// the current constants: only a negative word can be one of these direct
	// values, and a fourth metric with a larger offset would silently start
	// admitting positive words the moment this line went away.
	if (s < 0 && s >= offset && s <= offset + NR_CODED_MAX)
		return s * 10;

	return null;
}

// map one MBIM LTE cell (serving or neighbour) into a QMI lte_intra.cells[]
// entry (metrics in 0.1 dB units; rssi/srxlev unavailable)
function lte_cell(c)
{
	return {
		pci:    c.pci,
		rsrq:   lte_metric(c.rsrq),
		rsrp:   lte_metric(c.rsrp),
		rssi:   null,
		srxlev: null,
	};
}

// get_cells(mc, cb): serving + neighbour cell info from Base Stations Info,
// normalized to the QMI self.cells shape (lte_intra + nr5g_cell/nr5g_arfcn), or
// cb(null) when the modem reports neither an LTE nor an NR serving cell.
export function get_cells(mc, cb)
{
	mc.command(ext, 'BASE_STATIONS_INFO', 'query', {
		max_gsm_count: 0, max_umts_count: 0, max_tdscdma_count: 0,
		max_lte_count: MAX_CELLS, max_cdma_count: 0, max_nr_count: MAX_CELLS,
	}, (err, data) => {
		if (err || !data)
			return cb(null);

		let cells = {};
		let lte = data.lte_serving;

		if (lte) {
			let list = [ lte_cell(lte) ];
			let inter = {}, order = [];

			// a neighbour on another EARFCN is an inter-frequency cell, as
			// lte_inter carries them for QMI; one whose EARFCN the modem leaves
			// out (0xFFFFFFFF: the T99W175 for every neighbour, 2026-11-21)
			// can only be shown on the serving layer
			for (let n in (data.lte_neighbors ?? [])) {
				let e = n.earfcn;

				if (e == null || e == 0xFFFFFFFF || e == lte.earfcn) {
					push(list, lte_cell(n));
					continue;
				}

				let k = sprintf('%d', e);

				if (!inter[k]) {
					inter[k] = { earfcn: e, cells: [] };
					push(order, k);
				}

				push(inter[k].cells, lte_cell(n));
			}

			if (length(order))
				cells.lte_inter = { freqs: map(order, (k) => inter[k]) };

			cells.lte_intra = {
				plmn:            plmn_str(lte.provider_id),
				tac:             lte.tac,
				global_cell_id:  lte.cell_id,
				earfcn:          lte.earfcn,
				serving_cell_id: lte.pci,
				cells:           list,
			};
		}

		let nr = (data.nr_serving ?? [])[0];

		if (nr) {
			let nr_conv = nr_convention(nr.rsrp);

			cells.nr5g_arfcn = nr.nrarfcn;
			cells.nr5g_cell = {
				plmn:           plmn_str(nr.provider_id),
				tac:            nr.tac,
				global_cell_id: nr.nci,
				pci:            nr.pci,
				// ONE decision for the struct (nr_convention). In `direct`
				// mode only RSRP is published: it is corroborated (-110 and
				// -120 dBm on a weak 5G cell, two samples) and its sign is what
				// identified the convention in the first place. RSRQ and SINR
				// get no reading under that convention because none has ever
				// been corroborated — -740 and -930 are outside every scale that
				// would make them a dB figure, and 60 would read as 37 dB where
				// two independent sources said 13. Refused for want of evidence,
				// not for want of a rule; the measurement that would settle them
				// has been asked for (ddimension/wwand#30).
				rsrq:           (nr_conv == 'coded') ? nr_metric(nr.rsrq, NR_RSRQ_OFFSET) : null,
				rsrp:           nr_metric(nr.rsrp, NR_RSRP_OFFSET),
				snr:            (nr_conv == 'coded') ? nr_metric(nr.sinr, NR_SINR_OFFSET) : null,
			};
		}

		return cb(length(cells) ? cells : null);
	});
};

// get_data_mode(mc, cb): data-system mode { mode, lte, nr } (mode LTE/NSA/SA,
// or HSPA/UMTS/EDGE/GSM on a modem registered below LTE) —
// the MBIM analogue of qmi_backend.get_data_mode. Derived from the register
// state's available data classes (MbimDataClass bitmask: LTE / 5G-NSA / 5G-SA).
// REGISTRATION_PARAMETERS carries no data-class field, so the register state's
// class mask is the native-MBIM source. cb(null) on error / no data.
export function get_data_mode(mc, cb)
{
	mc.command(bc, 'REGISTER_STATE', 'query', {}, (err, data) => {
		if (err || data?.available_data_classes == null)
			return cb(null);

		// THE 5G BIT NAMES THE MODE ITSELF: 5G_NSA (0x40) is NR on an LTE
		// anchor, 5G_SA (0x80) NR on the 5G core (MbimDataClass, libmbim
		// 1.32.0 mbim-enums.h). Inferring SA from "NR without the LTE bit" is
		// wrong: a Fibocom FM350-GL on EN-DC reports 0x40 alone — no LTE bit
		// beside it — while AT+COPS? says AcT 13 (E-UTRA-NR dual
		// connectivity), and status read "5G-SA" (2026-12-02). Both 5G bits
		// together read as SA, as ratmod.from_mbim() does: the mask says what
		// is available, so an LTE bit beside SA is not proof of an anchor.
		let dc = data.available_data_classes;
		let nsa = (dc & ext.DATA_CLASS_5G_NSA) != 0;
		let sa = (dc & ext.DATA_CLASS_5G_SA) != 0;
		let lte = (dc & ext.DATA_CLASS_LTE) != 0;
		let nr = nsa || sa;
		let mode = sa ? 'SA' : nsa ? 'NSA' : (lte ? 'LTE' : legacy_mode(dc));

		// an NSA connection always has its LTE anchor, named or not; an SA one
		// has none, whatever the availability mask says beside it (the shape
		// qmi_backend.get_data_mode gives SA)
		if (mode == 'NSA')
			lte = true;
		else if (mode == 'SA')
			lte = false;

		// NO MODE IS NOT A MODE. Returning { mode: null } here reads as a
		// successful answer to every caller — it is a truthy object — so the
		// backend keeps the choice it won and reports "unknown RAT" forever,
		// while a rung further down the ladder could have read the serving cell
		// and known the answer.
		//
		// Reached in the field by CUSTOM alone (0x80000000): libmbim's name for
		// a class that is proprietary or not in the enum, which some modems
		// report for 5G when the MBIM extensions were never negotiated. A
		// Quectel RM520F-GL carried NR5G-SA traffic while reporting exactly
		// that, and wwand showed no RAT at all (ddimension/wwand#30).
		if (mode == null)
			return cb(null);

		cb({ mode: mode, lte: lte, nr: nr });
	});
};

// get_reg_detail(mc, cb): why (not) registered, from the register state —
// { source:'mbim', limited?, reject_cause? } or cb(null) on error. nw_error is
// the 3GPP TS 24.008 reject cause (the clear-text mapping is the core's job);
// a denied registration is flagged as limited service.
export function get_reg_detail(mc, cb)
{
	mc.command(bc, 'REGISTER_STATE', 'query', {}, (err, data) => {
		if (err || !data)
			return cb(null);

		let d = { source: 'mbim' };

		if (data.nw_error != null && data.nw_error != 0)
			d.reject_cause = data.nw_error;

		d.limited = (data.register_state == bc.REGISTER_STATE_DENIED);

		cb(d);
	}, { no_recovery: true });
};

// --- network modes as an MBIM data-class mask ---------------------------------
// MBIM selects the radio technologies through the DataClass of a Register
// State set and, from MBIMEx 2.0 on, reports what it holds as
// PreferredDataClasses. wwand's modes are the NAS mode bits (`option modes`,
// nasmod.MODE_BITS), so these convert both ways. The per-RAT mapping is
// ModemManager's (mm_mbim_data_class_from_modem_mode and
// mm_modem_mode_from_mbim_data_class, mm-modem-helpers-mbim.c:212-283,
// ModemManager 1.24.0). TD-SCDMA has no data class of its own: it is dropped
// on the way out and never read back, so a caller compares only MODES_MBIM.
export const MODES_MBIM = nasmod.MODE_ALL & ~nasmod.MODE_BITS['td-scdma'];

const DC_GSM  = ext.DATA_CLASS_GPRS | ext.DATA_CLASS_EDGE;
const DC_UMTS = ext.DATA_CLASS_UMTS | ext.DATA_CLASS_HSDPA | ext.DATA_CLASS_HSUPA;
const DC_NR   = ext.DATA_CLASS_5G_NSA | ext.DATA_CLASS_5G_SA;
const DC_CDMA = ext.DATA_CLASS_1XRTT | ext.DATA_CLASS_1XEVDO | ext.DATA_CLASS_1XEVDO_REVA |
                ext.DATA_CLASS_1XEVDV | ext.DATA_CLASS_3XRTT | ext.DATA_CLASS_1XEVDO_REVB;

// WHICH STANDARD BIT THE CUSTOM BIT STANDS FOR. Some firmware reports a class
// it supports as CUSTOM plus a free-text name in DEVICE_CAPS, and expects
// CUSTOM back in a set: a Foxconn T99W175 (Snapdragon X55) reports
// "umts, hsdpa, hsupa, lte, 5g-nsa, custom" with the name "5G UWB", and its
// CUSTOM is 5G SA. Sent the standard 5G_SA bit instead, it drops the bit and
// holds "lte, 5g-nsa" afterwards (HW-observed, T99W175.F0.0.0.3.0.GC.003 over
// MBIMEx 2.0, 2026-11-08). The table and the primary/secondary rule are
// ModemManager's (custom_data_classes and mm_mbim_data_class_from_custom_caps,
// mm-modem-helpers-mbim.c:34-66, 1.24.0): the same name means NSA on a modem
// whose caps lack 5G_NSA and SA on one that already lists it. Returns the
// standard bits CUSTOM stands for, 0 when it stands for none we know.
const CUSTOM_CLASSES = [
	[ '5GSA',  ext.DATA_CLASS_5G_SA,  0 ],
	[ '5G',    ext.DATA_CLASS_5G_NSA, ext.DATA_CLASS_5G_SA ],
	[ 'HSPA+', ext.DATA_CLASS_HSDPA | ext.DATA_CLASS_HSUPA, 0 ],
];

export function custom_class(caps_dc, custom)
{
	if (!((caps_dc ?? 0) & ext.DATA_CLASS_CUSTOM))
		return 0;

	let s = sprintf('%s', custom ?? '');

	for (let c in CUSTOM_CLASSES)
		if (index(s, c[0]) >= 0)
			return (caps_dc & c[1]) ? c[2] : c[1];

	return 0;
};

// modes (NAS mode bits) -> the DataClass to send, standard bits only. A mask
// with no technology MBIM can name is 0, which a Register State set reads as
// "any" — the caller must not send that for a configured mode list.
export function data_class_from_modes(modes)
{
	let m = modes ?? 0;
	let dc = 0;

	if (m & nasmod.MODE_BITS.gsm)  dc |= DC_GSM;
	if (m & nasmod.MODE_BITS.umts) dc |= DC_UMTS;
	if (m & nasmod.MODE_BITS.lte)  dc |= ext.DATA_CLASS_LTE;
	if (m & nasmod.MODE_BITS.nr5g) dc |= DC_NR;
	if (m & nasmod.MODE_BITS.cdma) dc |= DC_CDMA;

	return dc;
};

// the same DataClass with the bits CUSTOM stands for replaced by CUSTOM, as
// ModemManager sends it to a modem without a QMI passthrough
// (mm_modem_mbim_denormalize_data_class_mask, mm-modem-helpers-mbim.c:83-91,
// 1.24.0) — null when CUSTOM stands for nothing in dc
export function data_class_custom(dc, caps_dc, custom)
{
	let cc = custom_class(caps_dc, custom);

	return (cc && (dc & cc)) ? ((dc & ~cc) | ext.DATA_CLASS_CUSTOM) : null;
};

// a reported DataClass (PreferredDataClasses) -> NAS mode bits, CUSTOM read as
// the bits it stands for on this modem
export function modes_from_data_class(dc, caps_dc, custom)
{
	let d = dc ?? 0;

	if (d & ext.DATA_CLASS_CUSTOM)
		d = (d & ~ext.DATA_CLASS_CUSTOM) | custom_class(caps_dc, custom);

	let m = 0;

	if (d & DC_GSM)              m |= nasmod.MODE_BITS.gsm;
	if (d & DC_UMTS)             m |= nasmod.MODE_BITS.umts;
	if (d & ext.DATA_CLASS_LTE)  m |= nasmod.MODE_BITS.lte;
	if (d & DC_NR)               m |= nasmod.MODE_BITS.nr5g;
	if (d & DC_CDMA)             m |= nasmod.MODE_BITS.cdma;

	return m;
};
