// wwand tests — shared data-context helpers (context_common.uc).
// The zero-rx accumulator + threshold used identically by the QMI/MBIM/NCM
// contexts; the per-backend context suites exercise it end-to-end, this pins
// the shared unit's edge cases directly.

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as cc from 'wwand/context_common.uc';
import { writefile } from 'fs';

// --- zero_rx_limit_ms --------------------------------------------------------

eq(cc.zero_rx_limit_ms({ zero_rx_timeout: 30 }, null), 30000, 'limit: seconds -> ms');
eq(cc.zero_rx_limit_ms({}, null), 21600000, 'limit: default 6h when unset');
eq(cc.zero_rx_limit_ms({ zero_rx_timeout: 0 }, null), 0, 'limit: 0 disables');
eq(cc.zero_rx_limit_ms({ zero_rx_timeout: 30 }, { zero_rx_ms: 8 }), 8,
	'limit: timing override wins over config');
eq(cc.zero_rx_limit_ms({ zero_rx_timeout: 30 }, { zero_rx_ms: 0 }), 0,
	'limit: timing override of 0 disables');

// --- bearer_lost_polls -------------------------------------------------------

eq(cc.bearer_lost_polls({}, null), 3, 'polls: default 3');
eq(cc.bearer_lost_polls({ bearer_poll_count: 5 }, null), 5, 'polls: config raises it');
eq(cc.bearer_lost_polls({ bearer_poll_count: 2 }, null), 2,
	'polls: 2 is allowed — the shortest run that is still two observations');
eq(cc.bearer_lost_polls({ bearer_poll_count: 3 }, { empty_status_polls: 9 }), 9,
	'polls: timing override wins over config');

// The floor exists because the rx condition does NOT confirm death on its own:
// an IDLE bearer has a frozen counter exactly like a dead one. At 1 a single
// unparsed status answer on a quiet link would drop a working connection, so
// 1 and 0 are lifted to 2 rather than obeyed (ddimension/wwand#25).
eq(cc.bearer_lost_polls({ bearer_poll_count: 1 }, null), 2, 'polls: 1 is lifted to the floor');
eq(cc.bearer_lost_polls({ bearer_poll_count: 0 }, null), 2, 'polls: 0 does not disable it');
eq(cc.bearer_lost_polls({ bearer_poll_count: -4 }, null), 2, 'polls: negative lands on the floor');
eq(cc.bearer_lost_polls({ bearer_poll_count: 'zwei' }, null), 2,
	'polls: a non-number lands on the floor instead of NaN-comparing forever');

// --- rx_stall_watch ----------------------------------------------------------

// healthy link: the cumulative counter keeps rising -> never trips
let w = cc.rx_stall_watch({ limit_ms: () => 100, interval_ms: 50 });
eq(w.feed(10), null, 'watch: first sample never trips');
eq(w.feed(20), null, 'watch: rising counter, no stall');
eq(w.feed(30), null, 'watch: still rising');

// stall: counter stands still; trips once accumulated stall >= limit
w = cc.rx_stall_watch({ limit_ms: () => 100, interval_ms: 50 });
eq(w.feed(100), null, 'stall: prime the baseline');
eq(w.feed(100), null, 'stall: +50ms, below 100 limit');
eq(w.feed(100), 100, 'stall: +50ms reaches 100 -> trips with stalled_ms');

// a single rise mid-stall resets the accumulator
w = cc.rx_stall_watch({ limit_ms: () => 100, interval_ms: 50 });
w.feed(5); w.feed(5);            // stalled 50ms
eq(w.feed(6), null, 'reset: one rise clears the accumulator');
eq(w.feed(6), null, 'reset: +50ms again, back below limit');
eq(w.feed(6), 100, 'reset: only trips after a fresh full stall window');

// a counter that jumps past the threshold in one sample still counts as a rise
w = cc.rx_stall_watch({ limit_ms: () => 100, interval_ms: 200 });
eq(w.feed(1000), null, 'jump: big first value is a rise, not a stall');
eq(w.feed(1000), 200, 'jump: single stalled interval over-limit trips');

// disabled watch (limit 0) never trips no matter how long it stalls
w = cc.rx_stall_watch({ limit_ms: () => 0, interval_ms: 60000 });
eq(w.feed(1), null, 'disabled: no trip #1');
eq(w.feed(1), null, 'disabled: no trip #2');
eq(w.feed(1), null, 'disabled: no trip #3');

// reset() clears state so a reconnect starts fresh
w = cc.rx_stall_watch({ limit_ms: () => 100, interval_ms: 50 });
w.feed(7); w.feed(7);
w.reset();
eq(w.feed(7), null, 'reset(): baseline re-primed after reconnect');
eq(w.feed(7), null, 'reset(): +50ms below limit again');

// A counter that goes BACKWARDS is a reset or a source change, not a stall.
// Two ways it happens for real: the WDS per-call statistics restart at zero on
// every new call, and the QMI monitor reads the kernel netdev instead whenever
// the WDS rx is zero — two cumulative counters over different spans. Read as a
// stall (what `total > last` did until 2026-09-12) the accumulator keeps
// climbing while traffic flows, and fires a modem reset at a healthy link.
w = cc.rx_stall_watch({ limit_ms: () => 100, interval_ms: 50 });
eq(w.feed(50000), null, 'backwards: prime a high baseline (netdev-cumulative)');
eq(w.feed(12), null, 'backwards: a drop is a counter reset, not a stall');
eq(w.feed(24), null, 'backwards: and the new counter keeps counting from there');
eq(w.feed(24), null, 'backwards: a real stall on the new counter starts at zero');
eq(w.feed(24), 100, 'backwards: ...and still trips after a full window');

// the regression in one line: after a drop, a RISING counter must never trip
w = cc.rx_stall_watch({ limit_ms: () => 100, interval_ms: 50 });
w.feed(50000);
let tripped = null;
for (let n = 1; n <= 10; n++)
	tripped = w.feed(n) ?? tripped;
eq(tripped, null, 'backwards: ten rising samples below the old high-water mark never trip');

// an idle link — neither rx nor tx moves — is not a stall (wwand#112: an
// unused RM500Q interface, rx 8 tx 8, was reset after 6 h)
w = cc.rx_stall_watch({ limit_ms: () => 100, interval_ms: 50 });
tripped = null;
for (let n = 0; n < 20; n++)
	tripped = w.feed(8, 8) ?? tripped;
eq(tripped, null, 'idle: rx and tx both still never trips');

// tx moving while rx stands still starts the clock, and it runs on from there
// even when tx stops again
w = cc.rx_stall_watch({ limit_ms: () => 100, interval_ms: 50 });
eq(w.feed(8, 8), null, 'unanswered: prime');
eq(w.feed(8, 8), null, 'unanswered: idle, clock not running');
eq(w.feed(8, 9), null, 'unanswered: tx moved, rx did not -> +50ms');
eq(w.feed(8, 9), 100, 'unanswered: clock keeps running without further tx, trips');

// rx moving disarms: the next unanswered send starts a fresh window
w = cc.rx_stall_watch({ limit_ms: () => 100, interval_ms: 50 });
w.feed(8, 8); w.feed(8, 9);           // armed, 50ms
eq(w.feed(9, 9), null, 'disarm: an answer clears the stall');
eq(w.feed(9, 9), null, 'disarm: idle again, nothing counts');
eq(w.feed(9, 9), null, 'disarm: still idle');
eq(w.feed(9, 10), null, 'disarm: a new send starts at 50ms');
eq(w.feed(9, 10), 100, 'disarm: ...and trips a full window after it');

// reset() forgets the tx baseline: the first sample after it is no send
w = cc.rx_stall_watch({ limit_ms: () => 100, interval_ms: 50 });
w.feed(8, 8); w.feed(8, 9);
w.reset();
eq(w.feed(8, 500), null, 'reset tx: prime after reconnect');
eq(w.feed(8, 500), null, 'reset tx: the new tx baseline is no send');
eq(w.feed(8, 500), null, 'reset tx: still idle');

// limit can change between samples (live config edit): honoured immediately
let lim = 100;
w = cc.rx_stall_watch({ limit_ms: () => lim, interval_ms: 50 });
w.feed(9); w.feed(9);            // stalled 50ms, limit 100 -> no trip yet
lim = 40;                        // shrink the window
eq(w.feed(9), 100, 'live-limit: shrunk threshold trips on the next sample');

// --- apply_iface_id: prefix from the network, identifier from the config -----
//
// The control-protocol path of `option ip6ifaceid`. Some networks rotate the
// interface identifier on a live bearer while the prefix stays put, which kills
// every source-restricted route and firewall rule pinned to the address; a
// fixed identifier inside the same /64 is legitimate on 3GPP, where the whole
// /64 belongs to this UE (RFC 6459 5.2).

// the plain case: /64 kept, host part replaced
eq(cc.apply_iface_id('2001:db8:1:2:aaaa:bbbb:cccc:dddd', '::1'),
	'2001:db8:1:2:0:0:0:1', 'iface_id: prefix kept, identifier replaced');
eq(cc.apply_iface_id('2001:db8:1:2:aaaa:bbbb:cccc:dddd', '::1234:5678'),
	'2001:db8:1:2:0:0:1234:5678', 'iface_id: multi-group identifier');

// EMPTY IS THE DEFAULT AND MUST CHANGE NOTHING. netifd's own ip6ifaceid
// defaults to ::1; ours must not, or an upgrade silently renumbers every
// existing installation.
eq(cc.apply_iface_id('2001:db8:1:2:aaaa:bbbb:cccc:dddd', ''),
	'2001:db8:1:2:aaaa:bbbb:cccc:dddd', 'iface_id: empty leaves the address alone');
eq(cc.apply_iface_id('2001:db8:1:2:aaaa:bbbb:cccc:dddd', null),
	'2001:db8:1:2:aaaa:bbbb:cccc:dddd', 'iface_id: unset leaves the address alone');

// the kernel generation modes name something the kernel does to an address it
// GENERATES — meaningless for one handed to us, and honoured on the RA path
for (let m in [ 'eui64', 'random', 'stable', 'EUI64' ])
	eq(cc.apply_iface_id('2001:db8:1:2:aaaa:bbbb:cccc:dddd', m),
		'2001:db8:1:2:aaaa:bbbb:cccc:dddd',
		sprintf('iface_id: kernel mode %s does not rewrite a pushed address', m));

// A COMPRESSED input must not be split naively. The QMI/MBIM codec and the NCM
// byte decoder all emit the uncompressed eight-group form, but
// ncm_vendors.parse_cgpaddr passes the modem's v6 slot through verbatim and a
// modem may well print `::` there — splitting that on ':' would build the
// address out of the wrong groups.
eq(cc.apply_iface_id('2001:db8:1:2::1', '::42'),
	'2001:db8:1:2:0:0:0:42', 'iface_id: compressed address expands correctly');
// seven groups written out, so `::` stands for exactly ONE zero: the prefix is
// 2001:db8:0:2 and not 2001:db8:0:0 — the whole reason this must not be split
// on ':' without expanding first
eq(cc.apply_iface_id('2001:db8::2:0:0:0:1', '::7'),
	'2001:db8:0:2:0:0:0:7', 'iface_id: :: in the middle expands by position');

// garbage in any position leaves the address untouched rather than producing a
// plausible-looking wrong one
eq(cc.apply_iface_id('2001:db8:1:2:aaaa:bbbb:cccc:dddd', 'garbage'),
	'2001:db8:1:2:aaaa:bbbb:cccc:dddd', 'iface_id: non-address value ignored');
eq(cc.apply_iface_id('2001:db8:1:2:aaaa:bbbb:cccc:dddd', '::zzzz'),
	'2001:db8:1:2:aaaa:bbbb:cccc:dddd', 'iface_id: non-hex identifier ignored');
eq(cc.apply_iface_id('10.0.0.1', '::1'), '10.0.0.1', 'iface_id: an IPv4 string is left alone');
eq(cc.apply_iface_id('2001:db8:1:2:3', '::1'), '2001:db8:1:2:3',
	'iface_id: a truncated literal is not "fixed" into something else');
eq(cc.apply_iface_id(null, '::1'), null, 'iface_id: no address, nothing to do');

// --- values that must be REFUSED, not quietly turned into some address ------
//
// Each of these produced a plausible-looking wrong address before, which is the
// worst failure mode for an option nobody re-reads after setting it once.

// an all-zero identifier is <prefix>:: — the subnet-router ANYCAST address,
// which is not a host address at all
for (let z in [ '::', '::0', '1::', '0:0:0:0::' ])
	eq(cc.apply_iface_id('2001:db8:1:2:aaaa:bbbb:cccc:dddd', z),
		'2001:db8:1:2:aaaa:bbbb:cccc:dddd',
		sprintf('iface_id: all-zero identifier %s is refused (anycast)', z));

// a whole address in the identifier field: keeping only its low half would hide
// the operator's mistake and hand out an address they never asked for. netifd
// refuses the same thing for its own ip6ifaceid (interface.c:1021-1023).
for (let a in [ 'fe80::1', '2001:db8::1', '::1:2:3:4:5' ])
	eq(cc.apply_iface_id('2001:db8:1:2:aaaa:bbbb:cccc:dddd', a),
		'2001:db8:1:2:aaaa:bbbb:cccc:dddd',
		sprintf('iface_id: %s has a network part and is refused', a));

// `::` must compress AT LEAST ONE group (RFC 4291 2.2). Eight groups plus a
// `::` is malformed, and the address side is the one that can carry it:
// ncm_vendors.parse_cgpaddr passes the modem's text through verbatim.
eq(cc.apply_iface_id('2001:db8:1:2:aaaa:bbbb:cccc:dddd::', '::1'),
	'2001:db8:1:2:aaaa:bbbb:cccc:dddd::',
	'iface_id: a redundant :: makes the address malformed -> left alone');
eq(cc.apply_iface_id('::1:2:3:4:5:6:7:8', '::1'), '::1:2:3:4:5:6:7:8',
	'iface_id: ...same when the :: is leading');

// and the legitimate compressed spellings still work
eq(cc.apply_iface_id('2001:db8:1:2::1', '::42'), '2001:db8:1:2:0:0:0:42',
	'iface_id: a real compression is still accepted');


// --- keep_stable_v6: an identifier change is not an address change -----------
//
// Some firmware hands back a different low 64 bits on every settings query
// while prefix/gateway/DNS stay put (RG502Q); adopting each one renumbers the
// interface on every poll. Lived as a local closure in context_monitor_qmi.uc,
// so the MBIM refresh — whose comment claimed parity with it — had none.

eq(cc.keep_stable_v6({ addr: '2001:db8::2', plen: 64 },
                     { addr: '2001:db8::dead:beef', plen: 64, mtu: 1500 }).addr,
	'2001:db8::2', 'keep_stable_v6: same /64, the configured address is kept');

eq(cc.keep_stable_v6({ addr: '2001:db8::2', plen: 64 },
                     { addr: '2001:db9::2', plen: 64 }).addr,
	'2001:db9::2', 'keep_stable_v6: a different prefix IS a new address');

eq(cc.keep_stable_v6({ addr: '2001:db8::2', plen: 64 },
                     { addr: '2001:db8::2', plen: 56 }).plen,
	56, 'keep_stable_v6: a changed prefix length is a new address');

eq(cc.keep_stable_v6(null, { addr: '2001:db8::2', plen: 64 }).addr,
	'2001:db8::2', 'keep_stable_v6: nothing to compare against -> take it');

// SUB-BYTE PREFIXES. The comparison walked whole octets only (plen/8), so a
// /65 was judged on its first 64 bits and two addresses in DIFFERENT /65
// networks read as an identifier change — the one case where keeping the old
// address is exactly wrong. Raised by Codex review, 2026-09-19.
eq(cc.keep_stable_v6({ addr: '2001:db8::0:0:0:2', plen: 65 },
                     { addr: '2001:db8:0:0:8000::2', plen: 65 }).addr,
	'2001:db8:0:0:8000::2', 'keep_stable_v6: /65 sees the 65th bit flip');

eq(cc.keep_stable_v6({ addr: '2001:db8::0:0:0:2', plen: 65 },
                     { addr: '2001:db8::0:0:0:99', plen: 65 }).addr,
	'2001:db8::0:0:0:2', 'keep_stable_v6: /65 within the same network still holds');

// --- v6_prefix: the network part, host bits cleared --------------------------
//
// A source-restricted route's source field is a PREFIX. netifd passes it
// straight through to RTA_SRC — it masks an IPv4 destination and a delegated
// prefix, but never this one — so handing it a host address with a length
// stapled on put the wrong value in the field. The kernel masks before storing,
// which is why the installed route looked right and this went unnoticed
// (ddimension/wwand#31).

// every boundary, including the ones inside a group where an off-by-one in the
// shift would still look plausible
let all_ones = 'ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff';
let boundaries = {
	'0':   '0:0:0:0:0:0:0:0',
	'1':   '8000:0:0:0:0:0:0:0',
	'15':  'fffe:0:0:0:0:0:0:0',
	'16':  'ffff:0:0:0:0:0:0:0',
	'17':  'ffff:8000:0:0:0:0:0:0',
	'63':  'ffff:ffff:ffff:fffe:0:0:0:0',
	'64':  'ffff:ffff:ffff:ffff:0:0:0:0',
	'65':  'ffff:ffff:ffff:ffff:8000:0:0:0',
	'127': 'ffff:ffff:ffff:ffff:ffff:ffff:ffff:fffe',
	'128': 'ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff',
};

for (let plen, want in boundaries)
	eq(cc.v6_prefix(all_ones, +plen), want, sprintf('v6_prefix: /%s boundary', plen));

eq(cc.v6_prefix('00e5:0000:0000:0000:0000:0000:0000:0001', 16), 'e5:0:0:0:0:0:0:0',
	'v6_prefix: leading zeroes parse, and the output is canonical');

eq(cc.v6_prefix('2408:844f:1521:e53a:20ce:e172:c052:1c79', 64),
	'2408:844f:1521:e53a:0:0:0:0', 'v6_prefix: /64 keeps the network half');
eq(cc.v6_prefix('2408:844f:1521:e53a:20ce:e172:c052:1c79', 56),
	'2408:844f:1521:e500:0:0:0:0',
	'v6_prefix: a length inside a group masks that group, not just whole ones');
eq(cc.v6_prefix('2408:844f:1521:e53a:20ce:e172:c052:1c79', 128),
	'2408:844f:1521:e53a:20ce:e172:c052:1c79',
	'v6_prefix: /128 is the address itself');
eq(cc.v6_prefix('2408:844f:1521:e53a:20ce:e172:c052:1c79', 0),
	'0:0:0:0:0:0:0:0', 'v6_prefix: /0 is the unspecified address');
eq(cc.v6_prefix('2001:db8::1', 64), '2001:db8:0:0:0:0:0:0',
	'v6_prefix: a compressed literal expands first');
eq(cc.v6_prefix('2001:db8:1:2:3:4:5:6', 48), '2001:db8:1:0:0:0:0:0',
	'v6_prefix: /48 clears from the fourth group on');

// an address already ON its prefix boundary must come back unchanged, or the
// masking would be changing something it has no business changing
eq(cc.v6_prefix('2408:844f:1521:e53a:0:0:0:0', 64), '2408:844f:1521:e53a:0:0:0:0',
	'v6_prefix: an already-masked address is left as it is');

// refusals: a caller gets null and decides, rather than a plausible wrong answer
eq(cc.v6_prefix('nonsense', 64), null, 'v6_prefix: unparsable -> null');
eq(cc.v6_prefix(null, 64), null, 'v6_prefix: no address -> null');
eq(cc.v6_prefix('2001:db8::1', 129), null, 'v6_prefix: a length past 128 -> null');
eq(cc.v6_prefix('2001:db8::1', -1), null, 'v6_prefix: ...and a negative one');
eq(cc.v6_prefix('10.0.0.1', 64), null, 'v6_prefix: an IPv4 literal is not ours');

// THE LENGTH IS CHECKED AS TEXT. `+x` on a non-numeric string is NaN, and every
// comparison against NaN is false — so a range check written the obvious way
// would let garbage through and return the address UNMASKED, which is the one
// outcome this function must never produce.
eq(cc.v6_prefix('2001:db8::1', '64'), '2001:db8:0:0:0:0:0:0',
	'v6_prefix: a decimal string length is what ubus hands over, and is accepted');
eq(cc.v6_prefix('2001:db8::1', 64.0), '2001:db8:0:0:0:0:0:0',
	'v6_prefix: ...as is an integral float, which prints the same');
eq(cc.v6_prefix('2001:db8::1', 'sixty-four'), null,
	'v6_prefix: a non-numeric length is refused, not coerced to NaN and ignored');
eq(cc.v6_prefix('2001:db8::1', true), null,
	'v6_prefix: a boolean is refused rather than becoming /1');
eq(cc.v6_prefix('2001:db8::1', 64.5), null,
	'v6_prefix: a fraction is refused rather than truncating');
eq(cc.v6_prefix('2001:db8::1', null), null, 'v6_prefix: a missing length is refused');

// --- the IP family the connection asks for ----------------------------------
//
// THE SIM IS THE MORE SPECIFIC STATEMENT. A subscription that only answers on
// IPv4 says that about itself, not about the interface it happens to be
// dialled through — and on a box with two cards and one interface there is no
// interface value that can be right for both. The stopgap was a global
// `pdp_type 'ipv4'`, which costs the other card its IPv6
// (ddimension/wwand#35).
//
// The default lives here too. Eight readers each spelled
// `config.pdp_type ?? 'ipv4v6'` by hand, which is how two of them come to
// disagree and how a ninth comes to be written without the override at all.

eq(cc.effective_pdp({ config: { pdp_type: 'ipv4' } }), 'ipv4',
	'pdp: the interface value, when the card says nothing');
eq(cc.effective_pdp({ config: {} }), 'ipv4v6',
	'pdp: ...and dual stack when nobody said');
eq(cc.effective_pdp({}), 'ipv4v6', 'pdp: no config at all is still a default');

// the PD flag an AT path asks for: tri-state, and nothing on an IPv4 connection
eq(cc.pd_want({ ipv6_pd: true }, 'ipv4v6'), 1, 'pd_want: on');
eq(cc.pd_want({ ipv6_pd: false }, 'ipv6'), 0, 'pd_want: off is an instruction too');
eq(cc.pd_want({}, 'ipv4v6'), null, 'pd_want: unset leaves the profile alone');
eq(cc.pd_want({ ipv6_pd: true }, 'ipv4'), null, 'pd_want: no IPv6, nothing to delegate');

eq(cc.effective_pdp({ config: { pdp_type: 'ipv4v6' },
	modem: { active_sim: { pdp_type: 'ipv4' } } }), 'ipv4',
	'pdp: THE CARD WINS — that is the whole point of the per-SIM override');
eq(cc.effective_pdp({ config: { pdp_type: 'ipv4' },
	modem: { active_sim: { pdp_type: 'ipv4v6' } } }), 'ipv4v6',
	'pdp: ...in both directions, so one card keeps its IPv6 while the other does not');

// a modem whose firmware crashes on IPv6 (modem_quirks ipv4_only) gets ipv4
// whatever the interface or the card says
eq(cc.effective_pdp({ config: { pdp_type: 'ipv4v6' }, modem: { info: { model: 'MC7710' } } }), 'ipv4',
	'pdp: an ipv4-only modem resolves dual stack to ipv4');
eq(cc.effective_pdp({ config: { pdp_type: 'ipv4' },
	modem: { info: { model: 'MC7710' }, active_sim: { pdp_type: 'ipv6' } } }), 'ipv4',
	'pdp: ...and a card asking IPv6 alone too');
eq(cc.effective_pdp({ config: { pdp_type: 'ipv4v6' }, modem: { info: { model: 'EM7455' } } }), 'ipv4v6',
	'pdp: another Sierra keeps what was configured');

// an override that is absent, empty or null must fall THROUGH, not win as a
// blank: conn_cfg treats both as "not overridden"
eq(cc.effective_pdp({ config: { pdp_type: 'ipv6' },
	modem: { active_sim: { pdp_type: null } } }), 'ipv6',
	'pdp: a null override falls through to the interface');
eq(cc.effective_pdp({ config: { pdp_type: 'ipv6' },
	modem: { active_sim: { pdp_type: '' } } }), 'ipv6',
	'pdp: an empty one likewise');
eq(cc.effective_pdp({ config: { pdp_type: 'ipv6' }, modem: { active_sim: {} } }), 'ipv6',
	'pdp: and a card with no opinion at all');

// a card with an override and an interface that never spelled one out
eq(cc.effective_pdp({ config: {}, modem: { active_sim: { pdp_type: 'ipv4' } } }), 'ipv4',
	'pdp: the card can also be the ONLY statement there is');

// THE LOGIN GOES WITH THE APN. A card with its own APN and no login must not
// borrow the interface's, which was written for the interface's APN (HW-seen
// on 245, 2026-09-27: a Telekom APN attached with an M2M card's CHAP login).
{
	let iface = { apn: 'm2m', auth: 'chap', username: 'gdsp', password: 'gdsp' };
	let own = { config: iface, modem: { active_sim: { apn: 'internet.telekom' } } };

	eq([ cc.conn_cfg(own, 'apn'), cc.conn_cfg(own, 'auth'), cc.conn_cfg(own, 'username'),
	     cc.conn_cfg(own, 'password') ], [ 'internet.telekom', null, null, null ],
	   'login: a card with its own APN brings its own login — none here — not the interface\'s');

	let with_login = { config: iface, modem: { active_sim: { apn: 'x', auth: 'pap', username: 'u' } } };

	eq([ cc.conn_cfg(with_login, 'auth'), cc.conn_cfg(with_login, 'username'), cc.conn_cfg(with_login, 'password') ],
	   [ 'pap', 'u', null ], 'login: ...and its own fields, without mixing in the interface\'s password');

	let pin_only = { config: iface, modem: { active_sim: { pincode: '1234' } } };

	eq([ cc.conn_cfg(pin_only, 'apn'), cc.conn_cfg(pin_only, 'username') ], [ 'm2m', 'gdsp' ],
	   'login: a card without an APN of its own dials the interface\'s APN with its login');
}

// --- tx_queue_stats / tx_stall_watch -----------------------------------------
{
	let root = '/tmp/wwand-test-txq';
	system(sprintf('rm -rf %s; mkdir -p %s/wq0/queues/tx-0 %s/wq0/queues/tx-1 %s/wq0/queues/rx-0 %s/wq0/statistics %s/nq0/queues/rx-0',
		root, root, root, root, root, root));
	writefile(root + '/wq0/queues/tx-0/tx_timeout', '3\n');
	writefile(root + '/wq0/queues/tx-1/tx_timeout', '2\n');
	writefile(root + '/wq0/statistics/tx_packets', '1234\n');

	eq(cc.tx_queue_stats('wq0', root), { timeouts: 5, tx_packets: 1234 },
	   'tx_queue_stats: timeouts summed over the tx queues, with tx_packets');
	eq(cc.tx_queue_stats('nq0', root), null, 'tx_queue_stats: no tx queue is null, not 0');
	eq(cc.tx_queue_stats('gone', root), null, 'tx_queue_stats: a missing netdev is null');
	eq(cc.tx_queue_stats('../x', root), null, 'tx_queue_stats: a path in the name is refused');
	system('rm -rf ' + root);
}

{
	let n = 0, p = 100, logs = [], limit = 60;
	let w = cc.tx_stall_watch({
		read: (d) => (d == 'wq0') ? { timeouts: n, tx_packets: p } : null,
		limit_s: () => limit,
		log: (lvl, msg) => push(logs, lvl),
	});

	n = 7;
	eq(w.sample('wq0', 0, 0, true), null, 'tx stall: the first reading is a baseline');
	eq(w.view(0), { netdev: 'wq0', timeouts: 0, stalled_s: null }, 'tx stall: ...older timeouts are not counted');

	n = 8;
	eq(w.sample('wq0', 10, 0, true), null, 'tx stall: a timeout starts a stall');
	eq(logs, [ 'warn' ], 'tx stall: ...logged once');
	n = 9;
	w.sample('wq0', 20, 3, true);
	eq(w.sample('wq0', 30, 3, true), null, 'tx stall: one quiet sample does not end it');
	eq(w.view(30), { netdev: 'wq0', timeouts: 2, stalled_s: 20 }, 'tx stall: status shows count and duration');
	n = 10;
	w.sample('wq0', 40, 3, true);
	n = 11;
	w.sample('wq0', 60, 5, true);
	n = 12;
	eq(w.sample('wq0', 70, 5, true), 'trip', 'tx stall: lasting limit_s trips');
	n = 13;
	eq(w.sample('wq0', 80, 5, true), null, 'tx stall: ...once per stall');
	eq(logs, [ 'warn', 'err' ], 'tx stall: the trip is logged');

	for (let t = 90; t <= 110; t += 10)
		w.sample('wq0', t, 5, true);
	eq(w.view(110).stalled_s, null, 'tx stall: 30 s without a timeout ends it');
	eq(logs[2], 'info', 'tx stall: ...and says so');

	// separate incidents that each recovered are not one long stall: the
	// packets moving in between end each one (a timeout every 20 s)
	logs = [];
	let tripped = 0;
	for (let t = 120; t <= 400; t += 10) {
		if (t % 20 == 0) n++;
		else p += 50;
		if (w.sample('wq0', t, 5, true) == 'trip')
			tripped++;
	}
	eq(tripped, 0, 'tx stall: recovered timeouts with traffic between them never trip');
	ok(length(filter(logs, (l) => l == 'warn')) > 1, 'tx stall: ...each one is its own stall');

	// no session up: counted and reported, never tripped
	let w2 = cc.tx_stall_watch({ read: (d) => ({ timeouts: n, tx_packets: p }), limit_s: () => 30, log: () => null });
	w2.sample('wq0', 0, 0, false);
	tripped = 0;
	for (let t = 10; t <= 100; t += 10) {
		n++;
		if (w2.sample('wq0', t, 0, false) == 'trip')
			tripped++;
	}
	eq([ tripped, w2.view(100).stalled_s ], [ 0, 90 ], 'tx stall: not armed, a stall is reported and never tripped');
	eq(w2.sample('wq0', 110, 0, true), 'trip', 'tx stall: ...and trips once a session is up');

	limit = 0;
	n += 10;
	w.sample('wq0', 410, 5, true);
	n += 10;
	eq(w.sample('wq0', 600, 5, true), null, 'tx stall: limit 0 watches and never trips');

	n = 2;
	eq(w.sample('wq0', 610, 5, true), null, 'tx stall: a counter going backwards is a new netdev, rebased');
	eq(w.view(610).stalled_s, null, 'tx stall: ...with no stall carried over');
	eq(w.sample(null, 620, 5, true), null, 'tx stall: no netdev, nothing to read');
	eq(w.view(620), null, 'tx stall: ...and nothing to report');
}

done('test_context_common');
