// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — QMI NAS service message schema (service 0x03).
// TLV layouts verified against libqmi data/qmi-service-nas.json.

'use strict';

// QmiNasServiceStatus (LTE service status): the "limited service" states mean
// the modem camps on a cell but cannot use it (attach rejected / emergency-only).
// Only the LIMITED states are consumed (0 = none / 2 = available unused).
export const SVC_STATUS_LIMITED = 1;
export const SVC_STATUS_LIMITED_REGIONAL = 3;

// EMM / MM reject cause text (3GPP TS 24.301 §9.9.3.9 / TS 24.008) — the common
// ones seen in the field; unknown codes are shown numerically by the caller
export const REJECT_CAUSE = {
	'2':  'IMSI unknown in HLR',
	'3':  'illegal MS',
	'6':  'illegal ME',
	'7':  'EPS services not allowed',
	'8':  'EPS and non-EPS services not allowed',
	'9':  'UE identity cannot be derived',
	'10': 'implicitly detached',
	'11': 'PLMN not allowed',
	'12': 'tracking area not allowed',
	'13': 'roaming not allowed in this tracking area',
	'14': 'EPS services not allowed in this PLMN',
	'15': 'no suitable cells in tracking area',
	'16': 'MSC temporarily not reachable',
	'17': 'network failure',
	'18': 'CS domain not available',
	'19': 'ESM failure',
	'20': 'MAC failure',
	'21': 'synch failure',
	'22': 'congestion',
	'23': 'UE security capabilities mismatch',
	'24': 'security mode rejected, unspecified',
	'25': 'not authorized for this CSG',
	'26': 'non-EPS authentication unacceptable',
	'33': 'requested service option not subscribed',
	'34': 'service option temporarily out of order',
	'35': 'requested service option not subscribed (35)',
	'39': 'CS service temporarily not available',
	'40': 'no EPS bearer context activated',
	'42': 'severe network failure',
};

// QmiNasNetworkServiceDomain (qmi-enums-nas.h, libqmi 1.38), as the Network
// Reject indication and the system info carry it
export const SERVICE_DOMAIN = { '0': 'none', '1': 'CS', '2': 'PS', '3': 'CS+PS' };

// The CIoT mode the modem was camped in when a registration was refused
// (NETWORK_REJECT_IND TLV 0x12). Not in libqmi 1.38; values from the vendor
// IDL (docs/qmi-beyond-libqmi.md), not yet seen on a modem here. Spelled like
// codec/schema/rat.uc spells the same technologies.
export const CIOT_MODE = { '1': 'lte', '2': 'lte-m', '3': 'nb-iot', '4': 'nb-iot-ntn' };

// QmiNasPsAttachAction (qmi-enums-nas.h:570-571, libqmi 1.38)
export const PS_ATTACH = 1;
export const PS_DETACH = 2;

// QmiNasRegistrationState
export const REG_NOT_REGISTERED = 0;
export const REG_REGISTERED = 1;
export const REG_SEARCHING = 2;
export const REG_DENIED = 3;
export const REG_UNKNOWN = 4;

// QmiNasRadioInterface
export const RADIO_IF_CDMA_1X = 1;
export const RADIO_IF_CDMA_1XEVDO = 2;
export const RADIO_IF_GSM = 4;
export const RADIO_IF_UMTS = 5;
export const RADIO_IF_LTE = 8;
export const RADIO_IF_TD_SCDMA = 9;
export const RADIO_IF_5GNR = 12;

// SSP nr5g_disable_mode values, keyed by `option nr5g_mode` — the same numbers
// as Quectel's AT+QNWPREFCFG="nr5g_disable_mode" (atcmd.uc NR5G_MODE)
export const NR5G_DISABLE = { both: 0, nsa: 1, sa: 2 };

// QmiNasRadioInterface value -> a coarse RAT label (null when unknown/no service)
export function radio_if_name(r)
{
	switch (r) {
	case RADIO_IF_GSM:      return 'GSM';
	case RADIO_IF_UMTS:     return 'UMTS';
	case RADIO_IF_LTE:      return 'LTE';
	case RADIO_IF_TD_SCDMA: return 'TD-SCDMA';
	case RADIO_IF_5GNR:     return 'NR5G';
	case RADIO_IF_CDMA_1X:  return 'CDMA';
	case RADIO_IF_CDMA_1XEVDO: return 'EVDO';
	}

	return null;
};

// `option rat_order` / the settings editor's `rat_order` name <-> the
// QmiNasRadioInterface values of the acquisition order TLVs (Set 0x1E, Get
// 0x1C). The names are the `modes` vocabulary, except that CDMA has to be
// split: the order lists 1x and EVDO apart, the mode mask covers both with one
// name.
export const RAT_ORDER_IDS = {
	cdma1x: RADIO_IF_CDMA_1X, evdo: RADIO_IF_CDMA_1XEVDO, gsm: RADIO_IF_GSM,
	umts: RADIO_IF_UMTS, lte: RADIO_IF_LTE, 'td-scdma': RADIO_IF_TD_SCDMA,
	nr5g: RADIO_IF_5GNR,
};

// Accepted on input, never emitted: libqmi names radio interface 12 '5gnr'
// (QMI_NAS_RADIO_INTERFACE_5GNR nick, generated qmi-enum-types.c, libqmi
// 1.38), so a qmicli user types that. rat_order_names keeps answering 'nr5g',
// the name status and bands use; both spellings in one order are a repeat.
const RAT_ORDER_ALIASES = { '5gnr': 'nr5g' };

// 'nr5g,lte' or [ 'nr5g', 'lte' ] -> [ 12, 8 ]; null for an empty, unknown
// or repeated name — a guessed order would be written to NV. A list may also
// carry an integer: the value rat_order_names left unnamed, handed back as it
// came so an edit of the other entries does not drop it from the modem's order.
// NONE (0) and unknown (-1) may repeat: they are slots, not RATs — a BG96
// reports [0,0,4,8] (HW-read on the ZyXEL LTE3301, BG96MAR02A07M1G,
// 2026-10-30), and refusing it would make its own order unwritable.
export function rat_order_ids(v)
{
	let names = (type(v) == 'array') ? v : split(v ?? '', /[, ]+/);
	let ids = [];

	for (let n in names) {
		// a string test, not `n == ''`: ucode compares loosely, and 0 == ''
		// is true — the BG96's NONE entries were dropped as empty names
		if (type(n) == 'string' && n == '')
			continue;

		let id = (type(n) == 'int')
			? ((n >= -128 && n <= 127) ? n : null)
			: RAT_ORDER_IDS[RAT_ORDER_ALIASES[lc(n)] ?? lc(n)];

		if (id == null || (id > 0 && index(ids, id) >= 0))
			return null;

		push(ids, id);
	}

	return length(ids) ? ids : null;
};

// Whether wwand may write over the order `ids` the modem holds: not when it
// has a slot QMI cannot name (NONE 0, unknown -1). A BG96 lists eMTC and
// NB-IoT that way ([0,0,4,8] with nwscanseq 020301), refuses a set carrying
// them (DEVICE_UNSUPPORTED), and a set without them re-sorts its IoT scan
// sequence (HW-read on the ZyXEL LTE3301, BG96MAR02A07M1G, 2026-10-30) —
// there the vendor command (AT+QCFG="nwscanseq") is the only lossless way.
export function rat_order_writable(ids)
{
	return length(filter(ids ?? [], (id) => type(id) != 'int' || id <= 0)) == 0;
};

// Whether the order `have` the modem reports holds the configured `want`: it
// STARTS with it. A firmware may list the RATs it supports but was not given
// behind the configured ones — an RG500Q-EA set to nr5g,lte reads back
// nr5g,lte,umts over QMI while AT+QNWPREFCFG="rat_order_pref" says NR5G:LTE
// (ddimension/wwand#95, 2026-11-21). Those trail every configured RAT, so the
// configured order is in force; an exact comparison warned about it forever
// and had the init rewrite the order (NV) at every start.
export function rat_order_holds(have, want)
{
	if (type(have) != 'array' || type(want) != 'array' || length(have) < length(want))
		return false;

	for (let i = 0; i < length(want); i++)
		if (have[i] != want[i])
			return false;

	return true;
};

// [ 12, 8 ] -> [ 'nr5g', 'lte' ]; a value without a name stays a number, so a
// read-back shows what the modem holds instead of dropping it
export function rat_order_names(ids)
{
	let byid = {};

	for (let n, id in RAT_ORDER_IDS)
		byid[id] = n;

	return map(ids ?? [], (id) => byid[id] ?? id);
};

// QmiNasRatModePreference bits — config 'modes' string maps onto these
export const MODE_BITS = {
	cdma:       (1 << 0) | (1 << 1),
	gsm:        (1 << 2),
	umts:       (1 << 3),
	lte:        (1 << 4),
	'td-scdma': (1 << 5),
	nr5g:       (1 << 6),
};

export const MODE_ALL = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) |
                        (1 << 4) | (1 << 5) | (1 << 6);

// QmiNasNetworkSelectionPreference
export const NETWORK_SELECTION_AUTOMATIC = 0;
export const NETWORK_SELECTION_MANUAL = 1;

// QmiNasNetworkStatus bitmask (Network Scan → Network Information element).
// Verified against libqmi 1.38 qmi-enums-nas.h.
export const NET_STATUS_CURRENT_SERVING = (1 << 0);
export const NET_STATUS_AVAILABLE       = (1 << 1);
export const NET_STATUS_FORBIDDEN       = (1 << 4);

// NR subcarrier spacing as the cell-lock messages carry it (IDL-OP13
// nas_nr5g_scs_enum_type, not in libqmi 1.38), keyed by kHz — the unit
// `option lock_5g` and AT+QNWLOCK use. Enum 1 set over QMI reads back as 30
// over AT on the RG502Q-EA (2026-11-17).
export const NR5G_SCS = { '15': 0, '30': 1, '60': 2, '120': 3, '240': 4 };

// the NR cell of SET/GET_NR5G_CELL_CONFIG: the band is a 512-bit mask, eight
// u64 words, band n = bit n-1 counted from the first word (n78 set this way
// reads back as band 78 over AT on the RG502Q-EA, 2026-11-17)
const NR5G_CELL_IDENTITY = { pci: 'u16', scs: 'u32', arfcn: 'u32',
	band1: 'u64', band2: 'u64', band3: 'u64', band4: 'u64',
	band5: 'u64', band6: 'u64', band7: 'u64', band8: 'u64' };

// field specs shared verbatim across the get/indication message pairs below
// (the messages differ only in id and, for serving system, the lac/cell/tac
// TLV ids, which stay inline)
const SERVING_SYSTEM_F = { t: 0x01, f: {
	registration:     'u8',
	cs_attach:        'u8',
	ps_attach:        'u8',
	selected_network: 'u8',
	radio_ifs:        { n: 'u8', of: 'u8' },
} };
const ROAMING_F = { t: 0x10, f: 'u8' };
// the network description is a u8-length-prefixed string (some modems GSM-7-bit
// pack the name — decoded in modem._update_serving); 'lstring' strips the
// length byte that a plain 'string' would leak in as a leading control char
const CURRENT_PLMN_F = { t: 0x12, f: { mcc: 'u16', mnc: 'u16', description: 'lstring' } };
const SIGNAL_INFO_F = {
	gsm_rssi:  { t: 0x12, f: 'i8' },
	wcdma:     { t: 0x13, f: { rssi: 'i8', ecio: 'i16' } },
	lte:       { t: 0x14, f: { rssi: 'i8', rsrq: 'i8', rsrp: 'i16', snr: 'i16' } },
	nr5g:      { t: 0x17, f: { rsrp: 'i16', snr: 'i16' } },
	nr5g_rsrq: { t: 0x18, f: 'i16' },
};

export default {
	service: 0x03,
	messages: {
		REGISTER_INDICATIONS: {
			id: 0x0003,
			req: {
				system_selection_preference: { t: 0x10, f: 'u8' },
				serving_system_events:       { t: 0x13, f: 'u8' },
				network_time:                { t: 0x17, f: 'u8' },
				system_info:                 { t: 0x18, f: 'u8' },
				signal_info:                 { t: 0x19, f: 'u8' },
				// libqmi 1.38 "Network Reject Information": the indication on,
				// and whether a system info indication that differs only in
				// its reject cause is held back
				network_reject:              { t: 0x21, f: { enable: 'u8', suppress_system_info: 'u8' } },
				// The rest is not in libqmi 1.38 (docs/qmi-beyond-libqmi.md).
				// A firmware answers MissingArgument (17) when it knows NONE
				// of the TLVs in a request, so these go in requests of their
				// own (modem.uc _arm_nas_indications): 0x28 accepted by the
				// RG502Q-EA, EG06-E, BG96, BM806U-E1 and RG650E-EU, the four
				// above it by the RG650E-EU alone (HW-read 2026-11-16).
				lte_cphy_ca:                 { t: 0x28, f: 'u8' },
				lte_cphy_ca_aggregated:      { t: 0x54, f: 'u8' },
				nr5g_bwp_info:               { t: 0x5D, f: 'u8' },
				nr5g_cell_freq_info:         { t: 0x62, f: 'u8' },
				nr5g_ca_sig_info:            { t: 0x66, f: 'u8' },
			},
			resp: {},
		},

		// A registration the network refused, pushed as it happens: the cause
		// (TS 24.008 / 24.301 value, REJECT_CAUSE above), the domain and the
		// radio interface. libqmi 1.38 "Network Reject" (indication 0x0068)
		// defines 0x01-0x03, 0x10 and 0x11. 0x12, 0x14 and 0x15 are beyond it
		// (vendor IDL, docs/qmi-beyond-libqmi.md): the CIoT mode camped in,
		// whether the attempt counter reached its maximum, and who started
		// the procedure (0 the UE, 1 the network).
		NETWORK_REJECT_IND: {
			id: 0x0068,
			ind: {
				radio_if:       { t: 0x01, f: 'u8' },
				service_domain: { t: 0x02, f: 'u8' },
				reject_cause:   { t: 0x03, f: 'u8' },
				plmn:           { t: 0x10, f: { mcc: 'u16', mnc: 'u16', mnc_pcs_digit: 'u8' } },
				ciot_mode:      { t: 0x12, f: 'u32' },
				max_attempts:   { t: 0x14, f: 'u8' },
				proc_type:      { t: 0x15, f: 'u32' },
			},
		},

		// Carrier-aggregation changes, pushed. None of these is in libqmi 1.38
		// (docs/qmi-beyond-libqmi.md). wwand uses them as a TRIGGER to read
		// the carrier list again (modem.uc _ca_changed) and does not rely on
		// a single field; the few declared are fixed-width scalars of the
		// vendor IDL, for the debug log. The three LTE ones arrive on the
		// RG650E-EU (HW-seen 2026-11-16); the NR ones have not been seen.
		// THE AGGREGATED BANDWIDTH IS NOT IN MHZ: that modem reported 400,
		// 300, 200, 100 as SCells went — the count of resource blocks would
		// fit (100 per 20 MHz carrier), which is a guess. The SCell of 0x0082
		// has the layout GET_LTE_CPHY_CA_INFO answers in its TLV 0x10 (8
		// bytes on the RG502Q-EA, 2026-11-16).
		// 0x0082 and 0x00C3 come with registration TLV 0x28, 0x0132 with
		// 0x54, 0x015B with 0x66, 0x0153 with 0x62, 0x013F with 0x5D.
		LTE_CPHY_CA_IND: {
			id: 0x0082,
			ind: {
				scell:             { t: 0x01, f: { pci: 'u16', earfcn: 'u16', state: 'u32' } },
				aggregated_dl_bw: { t: 0x14, f: 'u16' },
				scells_configured: { t: 0x15, f: 'u16' },
			},
		},
		LTE_CPHY_CA_AGG_DL_BW_IND: {
			id: 0x00C3,
			ind: {
				aggregated_dl_bw: { t: 0x10, f: 'u16' },
				scells_configured: { t: 0x11, f: 'u16' },
			},
		},
		LTE_CPHY_CA_AGGREGATED_IND: {
			id: 0x0132,
			ind: {
				aggregated_dl_bw: { t: 0x12, f: 'u16' },
			},
		},
		NR5G_CA_SIG_INFO_IND: {
			id: 0x015B,
			ind: {
				configured: { t: 0x10, f: 'u8' },
			},
		},
		NR5G_SERVING_CELL_FREQ_INFO_IND: { id: 0x0153, ind: {} },
		NR5G_RRC_BWP_INFO_IND:           { id: 0x013F, ind: {} },

		// NOTE the MNC-PCS-digit TLV has a DIFFERENT id in the response (0x27)
		// and the indication (0x29) — one of the several request/response id
		// splits this service has. A single field, not an array: it qualifies
		// the one PLMN in 0x12. Without it the serving MNC is a bare integer
		// and 310/030 is indistinguishable from 310/30 — two operators — which
		// is what the operator line rendered. libqmi 1.38 qmi-service-nas.json,
		// (Get) Serving System output.
		GET_SERVING_SYSTEM: {
			id: 0x0024,
			req: {},
			resp: {
				serving_system: SERVING_SYSTEM_F,
				roaming:      ROAMING_F,
				current_plmn: CURRENT_PLMN_F,
				mnc_pcs_digit: { t: 0x27, f: {
					mcc: 'u16', mnc: 'u16', includes_pcs_digit: 'u8' } },
				lac:          { t: 0x1C, f: 'u16' },
				cell_id:      { t: 0x1D, f: 'u32' },
				lte_tac:      { t: 0x24, f: 'u16' },
			},
		},

		SERVING_SYSTEM_IND: {
			id: 0x0024,
			ind: {
				serving_system: SERVING_SYSTEM_F,
				roaming:      ROAMING_F,
				current_plmn: CURRENT_PLMN_F,
				mnc_pcs_digit: { t: 0x29, f: {
					mcc: 'u16', mnc: 'u16', includes_pcs_digit: 'u8' } },
				lac:          { t: 0x1D, f: 'u16' },
				cell_id:      { t: 0x1E, f: 'u32' },
				lte_tac:      { t: 0x25, f: 'u16' },
			},
		},

		// Network Time / NITZ — the operator-pushed clock, armed via
		// REGISTER_INDICATIONS network_time. Lets a router with no RTC set its
		// clock from the cellular network. Verified vs libqmi qmi-service-nas.json
		// (msg 0x004C): Universal Time 0x01 sequence {year u16, month/day/hour/
		// minute/second/day_of_week u8}, Timezone Offset 0x10 gint8 (offset from
		// UTC in 15-minute increments), Daylight Savings Adjustment 0x11 u8 (hours
		// of DST already folded into the reported time), Radio Interface 0x12 gint8.
		NETWORK_TIME_IND: {
			id: 0x004C,
			ind: {
				universal_time: { t: 0x01, f: {
					year: 'u16', month: 'u8', day: 'u8',
					hour: 'u8', minute: 'u8', second: 'u8', day_of_week: 'u8' } },
				timezone_offset: { t: 0x10, f: 'i8' },
				dst_adjustment:  { t: 0x11, f: 'u8' },
				radio_interface: { t: 0x12, f: 'i8' },
			},
		},

		// NAS event report — the per-event telemetry channel (distinct from the
		// coarse REGISTER_INDICATIONS toggles). We enable RF Band Information so a
		// band change (carrier aggregation reshuffle, band-steer) is pushed live
		// instead of only surfacing at the next cell poll. Verified vs libqmi
		// qmi-service-nas.json msg 0x0002:
		//   Set Event Report input  RF Band Information 0x11 (guint8 enable),
		//                           Registration Reject Reason 0x12 (guint8 enable).
		//   Event Report indication RF Band Information 0x11 = guint8-count array of
		//                           { radio_interface gint8, active_band guint16,
		//                             active_channel guint16 };
		//                           Registration Reject Reason 0x12 sequence
		//                           { service_domain u8, reject_cause u16 }.
		SET_EVENT_REPORT: {
			id: 0x0002,
			req: {
				rf_band_info:  { t: 0x11, f: 'u8' },
				reject_reason: { t: 0x12, f: 'u8' },
			},
			resp: {},
		},

		EVENT_REPORT_IND: {
			id: 0x0002,
			ind: {
				rf_band_info: { t: 0x11, f: { n: 'u8', of: {
					radio_interface: 'i8', band: 'u16', channel: 'u16' } } },
				reject_reason: { t: 0x12, f: { service_domain: 'u8', reject_cause: 'u16' } },
			},
		},

		// Perform Network Scan — the COPS=? equivalent: the modem sweeps the
		// visible PLMNs and returns the operator list. Slow (seconds); the
		// caller passes a long timeout. Verified against libqmi 1.38
		// qmi-service-nas.json (msg 0x0021):
		//   request  Network Type 0x10 (guint8 QmiNasNetworkScanType) — optional;
		//            an empty request scans every RAT.
		//   response Network Information 0x10 = guint16-count array of
		//            { mcc:u16, mnc:u16, network_status:u8, description }. The
		//            description is u8-length-prefixed on the wire (as the
		//            serving-system Current PLMN name is) → 'lstring'; confirmed
		//            against the libqmi test-generated.c NAS Network Scan buffer.
		//   response Radio Access Technology 0x11 = the RAT per PLMN (gint8).
		//   response Network Scan Result 0x13 = guint32 QmiNasNetworkScanResult
		//            (since libqmi 1.24): 0 SUCCESS, 1 ABORT, 2 RADIO_LINK_FAILURE
		//            (qmi-enums-nas.h:493-495, 1.38.0). A modem may answer the
		//            scan with QMI success and an EMPTY operator list: HW-seen on
		//            an RG502QEA (NR7101, 2026-09-12) for a scan fired while the
		//            data session was being torn down and rebuilt — 180 s, no
		//            operators, no error. The same modem listed three operators
		//            over NAS ten minutes later. Which of the two happened is
		//            only knowable from this TLV, and we were discarding it.
		// PS-domain attach or detach while the radio stays on (libqmi 1.38
		// qmi-service-nas.json "Attach Detach" 0x0023, since 1.20): input TLV
		// 0x10 Action, guint8 QmiNasPsAttachAction — 1 attach, 2 detach
		// (qmi-enums-nas.h:570-571); output only the operation result.
		ATTACH_DETACH: {
			id: 0x0023,
			req: {
				action: { t: 0x10, f: 'u8' },
			},
			resp: {},
		},

		NETWORK_SCAN: {
			id: 0x0021,
			// 0x11 / 0x13 and resp 0x17 / 0x1C are not in libqmi 1.38: IDL-OP13
			// (nas_perform_network_scan_req/resp_msg_v01), listed in
			// docs/qmi-beyond-libqmi.md. scan_type u32: 0 PLMN, 2 mode
			// preference, 3 PCI; lte_band_pref u64, bit n-1 = band n, for this
			// scan only. Type 3 is refused (70) by the RG502Q-EA and the
			// RG650E-EU in every state tried (2026-11-21), so the pci_info
			// decode below follows the IDL and has not seen a modem's answer.
			req: {
				network_type: { t: 0x10, f: 'u8' },
				scan_type:    { t: 0x11, f: 'u32' },
				lte_band_pref:{ t: 0x13, f: 'u64' },
			},
			resp: {
				// 0x17: up to 5 cells { freq, pci, global cell id, PLMNs } and
				// ONE signal block for the whole set
				pci_info: { t: 0x17, f: {
					cells: { n: 'u8', of: {
						freq: 'u32', pci: 'u16', global_cell_id: 'u32',
						plmn: { n: 'u8', of: { mcc: 'u16', mnc: 'u16', pcs: 'u8' } },
					} },
					rsrp: 'i16', rsrp_rx0: 'i16', rsrp_rx1: 'i16',
					rsrq: 'i16', rsrq_rx0: 'i16', rsrq_rx1: 'i16',
				} },
				// 0x1C: SIB2 upperLayerIndication-r15 per entry of 0x10, 0xFF for
				// a non-LTE PLMN; HW 2026-11-21 RG502Q-EA: 0, 0xFF, 0xFF
				sib2_upper_layer: { t: 0x1C, f: { n: 'u8', of: 'u8' } },
				network_information: { t: 0x10, f: { n: 'u16', of: {
					mcc: 'u16', mnc: 'u16', network_status: 'u8', description: 'lstring' } } },
				radio_access_technology: { t: 0x11, f: { n: 'u16', of: {
					mcc: 'u16', mnc: 'u16', radio_interface: 'i8' } } },
				// which listed MNCs are three digits. 310/030 and 310/30 are
				// different operators and arrive identically in TLV 0x10, so a
				// UI choosing from this list could not round-trip the one with
				// the leading zero. NOTE the size prefix is u16 here, unlike Set
				// Preferred Networks' 0x11 which is u8 (libqmi 1.38, Network
				// Scan output 0x12).
				mnc_pcs_digit: { t: 0x12, f: { n: 'u16', of: {
					mcc: 'u16', mnc: 'u16', includes_pcs_digit: 'u8' } } },
				scan_result: { t: 0x13, f: 'u32' },
			},
		},

		// Get/Set the 3GPP preferred-networks list (the QMI-native equivalent of
		// AT+CPOL / EF 6F60 PLMNwAcT). Verified against libqmi 1.38 qmi-service-
		// nas.json (0x0026/0x0027, since 1.30): TLV 0x10 = guint16-count array of
		// { mcc:u16, mnc:u16, rat:u16 }, where `rat` is the same AcT bitmask as
		// EF 6F60 (0x8000 UTRAN, 0x4000 E-UTRAN, 0x0800 NG-RAN, 0x0080 GSM). Set
		// also takes TLV 0x12 "Clear Previous" (guint8 bool).
		GET_PREFERRED_NETWORKS: {
			id: 0x0026,
			resp: {
				preferred_networks: { t: 0x10, f: { n: 'u16', of: {
					mcc: 'u16', mnc: 'u16', rat: 'u16' } } },
				// which of the entries above carry a third MNC digit — the
				// read-back is advertised as a cross-verification of the
				// write, and without this it cannot tell 310/030 from 310/30
				// any better than the write could. Same common-ref as Set's
				// 0x11, so the same u8-prefixed array (libqmi 1.38, Get
				// Preferred Networks output 0x12).
				mnc_pcs_digit: { t: 0x12, f: { n: 'u8', of: {
					mcc: 'u16', mnc: 'u16', includes_pcs_digit: 'u8' } } },
			},
		},

		SET_PREFERRED_NETWORKS: {
			id: 0x0027,
			req: {
				preferred_networks: { t: 0x10, f: { n: 'u16', of: {
					mcc: 'u16', mnc: 'u16', rat: 'u16' } } },
				// A 3-DIGIT MNC IS NOT KNOWABLE FROM THE NUMBER. 310/030 and
				// 310/30 are different operators and both arrive here as the
				// integer 30, so without this TLV the modem writes whichever
				// its own default assumes — and reads it back the same way, so
				// nothing downstream can tell either. Per-entry here (MCC, MNC,
				// includes-PCS-digit), unlike SSP's plain flag: libqmi 1.38
				// common-ref "NAS MNC PCS Digit Include Status", size prefix
				// u8.
				mnc_pcs_digit: { t: 0x11, f: { n: 'u8', of: {
					mcc: 'u16', mnc: 'u16', includes_pcs_digit: 'u8' } } },
				clear_previous: { t: 0x12, f: 'u8' },
			},
			resp: {},
		},

		// NOTE: request and response TLV ids DIFFER for several fields
		// (usage 0x21/0x1F, ext lte 0x24/0x23, nr5g sa 0x2F/0x2C, nsa
		// 0x30/0x2D) — verified against libqmi 1.38 qmi-service-nas.json
		SET_SYSTEM_SELECTION_PREFERENCE: {
			id: 0x0033,
			req: {
				mode_preference:   { t: 0x11, f: 'u16' },
				band_preference:   { t: 0x12, f: 'u64' },
				roaming_preference:{ t: 0x14, f: 'u16' },
				lte_band_preference:{ t: 0x15, f: 'u64' },
				network_selection: { t: 0x16, f: { mode: 'u8', mcc: 'u16', mnc: 'u16' } },
				// whether the MNC in 0x16 above is three digits. A plain flag here,
				// not the per-entry array Set Preferred Networks takes — libqmi 1.38
				// qmi-service-nas.json, Set System Selection Preference input 0x1A,
				// format guint8. Without it a manual selection of 310/030 goes out
				// as 310/30, a different operator.
				mnc_pcs_digit: { t: 0x1a, f: 'u8' },
				// QmiNasChangeDuration: 0 = until power cycle, 1 = permanent
				change_duration:   { t: 0x17, f: 'u8' },
				// QmiNasRadioInterface per entry (gint8 in libqmi 1.38 —
				// signed: its "unknown" is -1), most preferred first — the RATs the
				// modem scans; one enabled in mode_preference but missing
				// here may never be acquired (ddimension/wwand#75)
				acquisition_order: { t: 0x1E, f: { n: 'u8', of: 'i8' } },
				usage_preference:  { t: 0x21, f: 'u32' },
				ext_lte_band: { t: 0x24, f: {
					mask_low: 'u64', mask_mid_low: 'u64',
					mask_mid_high: 'u64', mask_high: 'u64' } },
				nr5g_sa_band: { t: 0x2F, f: {
					m0: 'u64', m1: 'u64', m2: 'u64', m3: 'u64',
					m4: 'u64', m5: 'u64', m6: 'u64', m7: 'u64' } },
				nr5g_nsa_band: { t: 0x30, f: {
					m0: 'u64', m1: 'u64', m2: 'u64', m3: 'u64',
					m4: 'u64', m5: 'u64', m6: 'u64', m7: 'u64' } },
				// NOT IN LIBQMI 1.38: 0x2B "NR5G Band Preference", the one mask
				// for SA and NSA that GET reports in 0x28. The id is from the
				// IDL encoder table (IDL-8T: the NR mask aggregate sits at 0x2B,
				// 0x2F and 0x30 here, at 0x28, 0x2C and 0x2D in the GET; the
				// OP13 header's comment order is off by two in this message).
				// Sent only to a firmware whose GET has 0x28 and not 0x2C/0x2D:
				// a T99W175 on F0.0.0.3.0.GC.003 acknowledges 0x2F/0x30 and
				// keeps its mask, takes 0x2B and holds it over a radio cycle
				// (HP EliteBook, 2026-12-06)
				nr5g_band: { t: 0x2B, f: {
					m0: 'u64', m1: 'u64', m2: 'u64', m3: 'u64',
					m4: 'u64', m5: 'u64', m6: 'u64', m7: 'u64' } },
				// which 5G flavour is switched off: 0 none, 1 SA, 2 NSA (NR5G_DISABLE
				// below). NOT IN libqmi 1.38. Read side is GET 0x2B; the pair was
				// HW-measured on the RG502Q-EA and the RG650E-EU (2026-11-13): 0x2B
				// follows AT+QNWPREFCFG="nr5g_disable_mode" on both, 0 -> 1 -> 0.
				nr5g_disable_mode: { t: 0x2E, f: 'u32' },
			},
			resp: {},
		},

		GET_SYSTEM_SELECTION_PREFERENCE: {
			id: 0x0034,
			req: {},
			resp: {
				mode_preference:   { t: 0x11, f: 'u16' },
				band_preference:   { t: 0x12, f: 'u64' },
				roaming_preference:{ t: 0x14, f: 'u16' },
				lte_band_preference:{ t: 0x15, f: 'u64' },
				network_selection: { t: 0x16, f: 'u8' },
				acquisition_order: { t: 0x1C, f: { n: 'u8', of: 'i8' } },
				usage_preference:  { t: 0x1F, f: 'u32' },
				disabled_modes:    { t: 0x22, f: 'u16' },
				ext_lte_band: { t: 0x23, f: {
					mask_low: 'u64', mask_mid_low: 'u64',
					mask_mid_high: 'u64', mask_high: 'u64' } },
				nr5g_sa_band: { t: 0x2C, f: {
					m0: 'u64', m1: 'u64', m2: 'u64', m3: 'u64',
					m4: 'u64', m5: 'u64', m6: 'u64', m7: 'u64' } },
				nr5g_nsa_band: { t: 0x2D, f: {
					m0: 'u64', m1: 'u64', m2: 'u64', m3: 'u64',
					m4: 'u64', m5: 'u64', m6: 'u64', m7: 'u64' } },
				// NOT IN LIBQMI 1.38: 0x28 "NR5G Band Preference", one mask
				// for SA and NSA alike, the form before 0x2C/0x2D split it —
				// marked deprecated in the vendor IDL (network_access_service_v01,
				// OnePlus 13 tree, IDL-OP13 in docs/qmi-beyond-libqmi.md), same
				// mask type as 0x2C/0x2D (8 x u64, bit n-1 = band n). A Foxconn
				// T99W175 on F0.0.0.3.0.GC.003 answers with it and without
				// 0x2C/0x2D; read only (HP EliteBook, 2026-12-06)
				nr5g_band: { t: 0x28, f: {
					m0: 'u64', m1: 'u64', m2: 'u64', m3: 'u64',
					m4: 'u64', m5: 'u64', m6: 'u64', m7: 'u64' } },
				// see SET 0x2E above; absent on a firmware without the setting
				nr5g_disable_mode: { t: 0x2B, f: 'u32' },
			},
		},

		GET_CELL_LOCATION_INFO: {
			id: 0x0043,
			req: {},
			// decoded subset: LTE serving + intra-frequency neighbours and
			// NR5G serving cell (rsrp/rsrq/snr values are in 0.1 dB units)
			resp: {
				lte_intra: { t: 0x13, f: {
					ue_idle:           'u8',
					plmn:              'plmn',
					tac:               'u16',
					global_cell_id:    'u32',
					earfcn:            'u16',
					serving_cell_id:   'u16',
					resel_priority:    'u8',
					s_non_intra_search:'u8',
					thresh_serving_low:'u8',
					s_intra_search:    'u8',
					cells: { n: 'u8', of: {
						pci:    'u16',
						rsrq:   'i16',
						rsrp:   'i16',
						rssi:   'i16',
						srxlev: 'i16',
					} },
				} },
				// inter-frequency LTE neighbours: a list of frequencies, each
				// carrying its own neighbour-cell list. These are the extra
				// cells qmicli --nas-get-cell-location-info shows on top of the
				// intra-frequency set above.
				lte_inter: { t: 0x14, f: {
					ue_idle: 'u8',
					freqs: { n: 'u8', of: {
						earfcn:         'u16',
						thresh_low:     'u8',
						thresh_high:    'u8',
						resel_priority: 'u8',
						cells: { n: 'u8', of: {
							pci:    'u16',
							rsrq:   'i16',
							rsrp:   'i16',
							rssi:   'i16',
							srxlev: 'i16',
						} },
					} },
				} },
				lte_timing_advance: { t: 0x1E, f: 'u32' },
				nr5g_arfcn:         { t: 0x2E, f: 'u32' },
				nr5g_cell: { t: 0x2F, f: {
					plmn:           'plmn',
					tac:            'u24be',
					global_cell_id: 'u64',
					pci:            'u16',
					rsrq:           'i16',
					rsrp:           'i16',
					snr:            'i16',
				} },
			},
		},

		// RF band information: the band, channel and DL bandwidth of every
		// radio interface in use — the one QMI read that names the NR leg's
		// bandwidth (there is no NR CPHY CA info). Verified against libqmi 1.38
		// qmi-service-nas.json (msg 0x0031): List 0x01 and Extended List 0x11
		// (since 1.26; channel widened to guint32 for NR-ARFCN) are guint8-count
		// arrays of { radio_interface gint8, active_band guint16 QmiNasActiveBand,
		// active_channel }; Bandwidth List 0x12 (since 1.26) is a guint8-count
		// array of { radio_interface gint8, bandwidth guint32 QmiNasDLBandwidth }.
		// Wire shape HW-read on the RG502Q-EA and the T99W175 (LTE, 2026-11-13).
		GET_RF_BAND_INFO: {
			id: 0x0031,
			req: {},
			resp: {
				bands: { t: 0x01, f: { n: 'u8', of: {
					radio_if: 'i8', band: 'u16', channel: 'u16' } } },
				bands_ext: { t: 0x11, f: { n: 'u8', of: {
					radio_if: 'i8', band: 'u16', channel: 'u32' } } },
				bandwidths: { t: 0x12, f: { n: 'u8', of: {
					radio_if: 'i8', bandwidth: 'u32' } } },
			},
		},

		// LTE carrier-aggregation info: serving PCell + active SCells with
		// EARFCN, DL bandwidth (QmiNasDLBandwidth: 0=1.4 1=3 2=5 3=10 4=15
		// 5=20 MHz) and band. Preferred bandwidth source; some modems answer
		// INFO_UNAVAILABLE and the caller falls back to AT+QCAINFO. Verified
		// against libqmi 1.38 qmi-service-nas.json (msg 0x00AC).
		GET_LTE_CPHY_CA_INFO: {
			id: 0x00AC,
			req: {},
			resp: {
				pcell: { t: 0x13, f: {
					pci:          'u16',
					earfcn:       'u16',
					dl_bandwidth: 'u32',
					band:         'u16',
				} },
				scells: { t: 0x15, f: { n: 'u8', of: {
					pci:          'u16',
					earfcn:       'u16',
					dl_bandwidth: 'u32',
					band:         'u16',
					state:        'u32',
					cell_index:   'u8',
				} } },
			},
		},

		// System info — used for the EMM registration reject cause and the
		// limited-service flag when a modem camps but the attach is rejected
		// (e.g. cause 33 on an IPv4-only attach). The reject cause lives inside
		// the big "LTE System Info v2" sequence TLV; we model only the fixed
		// leading fields up to reject_cause and ignore the trailing ones.
		// EN-DC (5G NSA dual connectivity) on or off in the modem. libqmi 1.38
		// qmi-service-nas.json "Get ENDC Config" 0x00E8: Enabled 0x10 and
		// Immediate SCG Release 0x11, both guint8.
		GET_ENDC_CONFIG: {
			id: 0x00E8,
			req: {},
			resp: {
				enabled:               { t: 0x10, f: 'u8' },
				immediate_scg_release: { t: 0x11, f: 'u8' },
			},
		},

		// Cell locks (cell_lock.uc, dialect `qmi`): service acquisition limited
		// to the listed cells. None of these is in libqmi 1.38; ids, TLVs and
		// widths are IDL-OP13 (docs/qmi-beyond-libqmi.md), the wire measured on
		// the RG502Q-EA and RG650E-EU (2026-11-17). Both Quectels keep ONE lock
		// state behind QMI and AT+QNWLOCK: a lock set here reads back there,
		// and survives a modem reset when "save_ctrl" says so.
		// Two LTE generations: 0x00AF/0x00D7 carry the frequency as u16, the
		// IDL marks them deprecated, and the RG502Q-EA has only those;
		// 0x00D8/0x015A carry it as u32 (an EARFCN above 65535). The RG650E-EU
		// answers both. An empty list is the unlock; `enforce` 1 applies it at
		// once instead of at the next power cycle. The list is u8-counted
		// (IDL max 60; the read of an unlocked modem is 0x10 = 00).
		SET_CELL_LOCK_CONFIG: {
			id: 0x00AF,
			req: {
				cell_list: { t: 0x01, f: { n: 'u8', of: { pci: 'u16', freq: 'u16' } } },
				enforce:   { t: 0x10, f: 'u8' },
			},
			resp: {},
		},
		GET_CELL_LOCK_CONFIG: {
			id: 0x00D7,
			req: {},
			resp: {
				cell_list: { t: 0x10, f: { n: 'u8', of: { pci: 'u16', freq: 'u16' } } },
			},
		},
		SET_CELL_CONFIG: {
			id: 0x00D8,
			req: {
				cell_list: { t: 0x01, f: { n: 'u8', of: { pci: 'u16', freq: 'u32' } } },
				enforce:   { t: 0x10, f: 'u8' },
			},
			resp: {},
		},
		GET_CELL_CONFIG: {
			id: 0x015A,
			req: {},
			resp: {
				cell_list: { t: 0x10, f: { n: 'u8', of: { pci: 'u16', freq: 'u32' } } },
			},
		},
		// NR: type 0 one cell (0x10/0x11 identity), 1 an ARFCN list, 2 unlock,
		// 3 several PCIs. The identity is { pci u16, scs u32 enum (NR5G_SCS),
		// arfcn u32, band mask 8 × u64, bit n-1 = band n } — 74 bytes. The
		// RG502Q-EA takes it and reads it back as AT+QNWLOCK="common/5g",
		// <pci>,<arfcn>,<scs kHz>,<band>; an unlock with nothing locked is
		// error 3 (Internal) there. The RG650E-EU answers the read with 94
		// (NotSupported).
		SET_NR5G_CELL_CONFIG: {
			id: 0x010E,
			req: {
				type:          { t: 0x01, f: 'u32' },
				cell_identity: { t: 0x10, f: NR5G_CELL_IDENTITY },
			},
			resp: {},
		},
		GET_NR5G_CELL_CONFIG: {
			id: 0x010F,
			req: {},
			resp: {
				type:          { t: 0x10, f: 'u32' },
				cell_identity: { t: 0x11, f: NR5G_CELL_IDENTITY },
			},
		},

		GET_SYSTEM_INFO: {
			id: 0x004D,
			req: {},
			resp: {
				// QmiNasServiceStatus: 0 none, 1 limited, 2 available,
				// 3 limited-regional
				lte_service_status: { t: 0x14, f: {
					status: 'u8', true_status: 'u8' } },
				lte_sys_info: { t: 0x19, f: {
					domain_valid: 'u8', domain: 'u8',
					srv_cap_valid: 'u8', srv_cap: 'u8',
					roaming_valid: 'u8', roaming: 'u8',
					forbidden_valid: 'u8', forbidden: 'u8',
					lac_valid: 'u8', lac: 'u16',
					cid_valid: 'u8', cid: 'u32',
					reject_valid: 'u8', reject_domain: 'u8', reject_cause: 'u8',
				} },
				// libqmi 1.30+ qmi-service-nas.json "Get System Info": the LTE cell
				// offers 5G NSA (an EN-DC anchor; 0x4E "EUTRA with NR5G
				// availability"), and the network restricts dual connectivity
				// (0x4F "DCNR restriction Info"), both guint8 booleans
				nr5g_available:  { t: 0x4E, f: 'u8' },
				dcnr_restricted: { t: 0x4F, f: 'u8' },
			},
		},

		GET_SIGNAL_INFO: {
			id: 0x004F,
			req: {},
			resp: SIGNAL_INFO_F,
		},

		SIGNAL_INFO_IND: {
			id: 0x0051,
			ind: SIGNAL_INFO_F,
		},

		// The NAS 1.0-era signal message: old stacks (HW-observed on the
		// Huawei E182E, 2026-08-30) reject GET_SIGNAL_INFO with
		// "Invalid QMI command" but answer this. TLV layouts verified against
		// libqmi 1.38 data/qmi-service-nas.json ("Get Signal Strength"
		// 0x0020, since 1.0). RSSI/ECIO lists are u16-counted {value,
		// radio_if} pairs; RSRQ is a {value, radio_if} sequence; LTE SNR /
		// LTE RSRP are bare gint16. The 0x14 SINR is EVDO-only — never read
		// for LTE.
		GET_SIGNAL_STRENGTH: {
			id: 0x0020,
			req: {},
			resp: {
				rssi_list: { t: 0x11, f: { n: 'u16', of: { rssi: 'u8', radio_if: 'i8' } } },
				ecio_list: { t: 0x12, f: { n: 'u16', of: { ecio: 'u8', radio_if: 'i8' } } },
				rsrq:      { t: 0x16, f: { rsrq: 'i8', radio_if: 'i8' } },
				lte_snr:   { t: 0x17, f: 'i16' },
				lte_rsrp:  { t: 0x18, f: 'i16' },
			},
		},
	},
};

// QmiNasActiveBand -> human-readable band name (generated from libqmi 1.38
// qmi-enums-nas.h QmiNasActiveBand — the enum is NOT contiguous, e.g.
// EUTRAN_18..21 = 143..146 while EUTRAN_33..40 = 135..142). Used for the
// rf-band log + status. Keys quoted: ucode rejects numeric literal keys.
export const ACTIVE_BAND_NAMES = {
	'0': 'CDMA BC0',
	'1': 'CDMA BC1',
	'2': 'CDMA BC2',
	'3': 'CDMA BC3',
	'4': 'CDMA BC4',
	'5': 'CDMA BC5',
	'6': 'CDMA BC6',
	'7': 'CDMA BC7',
	'8': 'CDMA BC8',
	'9': 'CDMA BC9',
	'10': 'CDMA BC10',
	'11': 'CDMA BC11',
	'12': 'CDMA BC12',
	'13': 'CDMA BC13',
	'14': 'CDMA BC14',
	'15': 'CDMA BC15',
	'16': 'CDMA BC16',
	'17': 'CDMA BC17',
	'18': 'CDMA BC18',
	'19': 'CDMA BC19',
	'40': 'GSM 450',
	'41': 'GSM 480',
	'42': 'GSM 750',
	'43': 'GSM 850',
	'44': 'GSM 900 (ext)',
	'45': 'GSM 900',
	'46': 'GSM-R 900',
	'47': 'GSM 1800',
	'48': 'GSM 1900',
	'80': 'UMTS 2100 (B1)',
	'81': 'UMTS 1900 (B2)',
	'82': 'UMTS 1800 (B3)',
	'83': 'UMTS AWS (B4)',
	'84': 'UMTS 850 (B5)',
	'85': 'UMTS 800 (B6)',
	'86': 'UMTS 2600 (B7)',
	'87': 'UMTS 900 (B8)',
	'88': 'UMTS 1700 (B9)',
	'90': 'UMTS 1500 (B11)',
	'91': 'UMTS 850 JP (B19)',
	'120': 'LTE B1',
	'121': 'LTE B2',
	'122': 'LTE B3',
	'123': 'LTE B4',
	'124': 'LTE B5',
	'125': 'LTE B6',
	'126': 'LTE B7',
	'127': 'LTE B8',
	'128': 'LTE B9',
	'129': 'LTE B10',
	'130': 'LTE B11',
	'131': 'LTE B12',
	'132': 'LTE B13',
	'133': 'LTE B14',
	'134': 'LTE B17',
	'135': 'LTE B33',
	'136': 'LTE B34',
	'137': 'LTE B35',
	'138': 'LTE B36',
	'139': 'LTE B37',
	'140': 'LTE B38',
	'141': 'LTE B39',
	'142': 'LTE B40',
	'143': 'LTE B18',
	'144': 'LTE B19',
	'145': 'LTE B20',
	'146': 'LTE B21',
	'147': 'LTE B24',
	'148': 'LTE B25',
	'149': 'LTE B41',
	'150': 'LTE B42',
	'151': 'LTE B43',
	'152': 'LTE B23',
	'153': 'LTE B26',
	'154': 'LTE B32',
	'155': 'LTE B125',
	'156': 'LTE B126',
	'157': 'LTE B127',
	'158': 'LTE B28',
	'159': 'LTE B29',
	'160': 'LTE B30',
	'161': 'LTE B66',
	'162': 'LTE B250',
	'163': 'LTE B46',
	'164': 'LTE B27',
	'165': 'LTE B31',
	'166': 'LTE B47',
	'167': 'LTE B48',
	'168': 'LTE B71',
	'200': 'TD-SCDMA A',
	'201': 'TD-SCDMA B',
	'202': 'TD-SCDMA C',
	'203': 'TD-SCDMA D',
	'204': 'TD-SCDMA E',
	'205': 'TD-SCDMA F',
	'250': 'NR n1',
	'251': 'NR n2',
	'252': 'NR n3',
	'253': 'NR n5',
	'254': 'NR n7',
	'255': 'NR n8',
	'256': 'NR n20',
	'257': 'NR n28',
	'258': 'NR n38',
	'259': 'NR n41',
	'260': 'NR n50',
	'261': 'NR n51',
	'262': 'NR n66',
	'263': 'NR n70',
	'264': 'NR n71',
	'265': 'NR n74',
	'266': 'NR n75',
	'267': 'NR n76',
	'268': 'NR n77',
	'269': 'NR n78',
	'270': 'NR n79',
	'271': 'NR n80',
	'272': 'NR n81',
	'273': 'NR n82',
	'274': 'NR n83',
	'275': 'NR n84',
	'276': 'NR n85',
	'277': 'NR n257',
	'278': 'NR n258',
	'279': 'NR n259',
	'280': 'NR n260',
	'281': 'NR n261',
	'282': 'NR n12',
	'283': 'NR n25',
	'284': 'NR n34',
	'285': 'NR n39',
	'286': 'NR n40',
	'287': 'NR n65',
	'288': 'NR n86',
	'289': 'NR n48',
	'290': 'NR n14',
	'291': 'NR n13',
	'292': 'NR n18',
	'293': 'NR n26',
	'294': 'NR n30',
	'295': 'NR n29',
	'296': 'NR n53',
	'297': 'NR n46',
	'298': 'NR n91',
	'299': 'NR n92',
	'300': 'NR n93',
	'301': 'NR n94',
};

export function active_band_name(v)
{
	return ACTIVE_BAND_NAMES[sprintf('%d', v)] ?? sprintf('band %d', v);
};
