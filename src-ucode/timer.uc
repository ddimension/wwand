// One-shot timers that free themselves once they fire.
//
// Why this exists: before ucode 115d308a ("uloop: release timers and handles
// once they are finished", 2026-10-10) a one-shot uloop.timer() that fired
// stayed allocated for good, together with its callback closure and
// everything that closure captured, unless the script called cancel() on it.
// ucode 2026.07.09 (the openwrt-25.12 interpreter) lacks the fix; the daemon
// grew 1-3 MB a day there and stayed flat on 2026.12.13. Measured with 20000
// timers on the LTE3301-PLUS, 2027-01-02: 1064 -> 3360 kB RSS with plain
// timers, flat (1108 -> 1148 kB) when the callback cancels its own timer
// (evidence: ddimension/wwand#111).
//
// Contract: once(ms, fn) arms a timer and returns its handle, so a caller can
// still cancel() it before it fires. The handle is cancelled BEFORE fn runs,
// so fn must not rearm it with set(): a timer that is rearmed (a periodic
// poll that calls t.set()) stays on plain uloop.timer(), which does not leak
// because the one object is reused. cancel() on a handle that already fired
// returns false and remaining() -1 on 2026.07.09, 2026.12.13 and the host
// build, so existing cleanup paths that cancel unconditionally stay safe.
import * as uloop from 'uloop';

export function once(ms, fn) {
	let t;
	t = uloop.timer(ms, () => {
		t.cancel();
		fn();
	});
	return t;
};
