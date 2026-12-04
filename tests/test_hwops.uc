// Host tests for hwops.uc: the re-probe of a PCI modem whose driver probe
// failed (pci_reprobe_tick), over stand-in effects and a stand-in clock.
'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as uloop from 'uloop';
import * as hwops from 'wwand/hwops.uc';

let logs = [], writes = [], timers = [], now = 1000, unbound = [], bound = {};
let self = {};
hwops.install(self, {
	log: (lvl, msg) => push(logs, [ lvl, msg ]),
	check_modem: () => null, board: null, board_gpio_ok: () => false,
	pci_fx: {
		unbound: () => unbound,
		bound: (bdf) => !!bound[bdf],
		write: (p, v) => { push(writes, [ p, v ]); return true; },
		timer: (ms, fn) => push(timers, { ms: ms, fn: fn }),
		now: () => now,
	},
});
let fire = () => { for (let t in timers) t.fn(); timers = []; };

unbound = [ { bdf: '0000:01:00.0', id: '105b:e0ab' } ];
self.pci_reprobe_tick();
eq([ writes, logs[0]?.[1] ], [ [], 'PCI modem 0000:01:00.0 (105b:e0ab) has no driver' ],
	'reprobe: first seen -> named, nothing touched yet (its boot, a board helper)');
now += 9;
self.pci_reprobe_tick();
eq(writes, [], 'reprobe: not within the grace');
now += 1;
self.pci_reprobe_tick();
eq(writes, [ [ '/sys/bus/pci/devices/0000:01:00.0/remove', '1' ] ], 'reprobe: after 10 s the device is removed');
fire();
eq(writes[1], [ '/sys/bus/pci/rescan', '1' ], 'reprobe: ... and the bus scanned a second later');
now += 5;
self.pci_reprobe_tick();
eq(length(writes), 2, 'reprobe: the next try waits its pause');
// still unbound: tries 2 and 3, then it is left alone
now += 10; self.pci_reprobe_tick(); fire();
now += 30; self.pci_reprobe_tick(); fire();
eq(length(writes), 6, 'reprobe: three tries in all');
now += 1000; self.pci_reprobe_tick();
now += 1000; self.pci_reprobe_tick();
eq(length(writes), 6, 'reprobe: never a fourth');
eq(length(filter(logs, (l) => index(l[1], 'still has no driver after 3 re-probes') >= 0)), 1,
	'reprobe: giving up is said once');
// off the list but without a driver (removed, the rescan did not find it):
// the count is kept, so its return gets no fresh tries
unbound = [];
self.pci_reprobe_tick();
unbound = [ { bdf: '0000:01:00.0', id: '105b:e0ab' } ];
now += 1000; self.pci_reprobe_tick();
eq(length(writes), 6, 'reprobe: a card that was off the bus and is back unbound gets no fresh tries');
// it got its driver: forgotten, said when it had been re-probed
unbound = [];
bound['0000:01:00.0'] = true;
self.pci_reprobe_tick();
ok(index(logs[length(logs) - 1][1], 'has its driver now') >= 0, 'reprobe: the driver came -> said, state dropped');
// a new failure later starts over with the grace
bound = {};
unbound = [ { bdf: '0000:01:00.0', id: '105b:e0ab' } ];
let nw = length(writes);
self.pci_reprobe_tick();
eq(length(writes), nw, 'reprobe: a later failure gets its grace again');

// between the remove and the rescan the card is off the bus: a tick then keeps its state
logs = []; writes = []; timers = []; unbound = [ { bdf: '0000:02:00.0', id: '14c3:4d75' } ];
self.pci_reprobe_tick(); now += 10; self.pci_reprobe_tick();
eq(length(writes), 1, 'reprobe (pending): removed');
unbound = [];
self.pci_reprobe_tick();
unbound = [ { bdf: '0000:02:00.0', id: '14c3:4d75' } ];
fire();
now += 10; self.pci_reprobe_tick();
eq([ length(writes), writes[2]?.[0] ], [ 3, '/sys/bus/pci/devices/0000:02:00.0/remove' ],
	'reprobe (pending): a tick in the remove/rescan window does not restart its grace');

// --- an MHI modem held in its bootloader: SoC reset, then the re-probe ------
{
	let L = [], W = [], T = [], t = 5000, ub = [], regs = {}, bar0w = [];
	let s = {};
	hwops.install(s, {
		log: (lvl, msg) => push(L, [ lvl, msg ]),
		check_modem: () => null, board: null, board_gpio_ok: () => false,
		pci_fx: {
			unbound: () => ub,
			bound: () => false,
			write: (p, v) => { push(W, [ p, v ]); return true; },
			timer: (ms, fn) => push(T, { ms: ms, fn: fn }),
			now: () => t,
			bar0: (bdf, off, val) => {
				if (val != null) { push(bar0w, [ bdf, off, val ]); return 0; }
				return regs[bdf]?.[sprintf('%d', off)];
			},
		},
	});
	let fire2 = () => { for (let x in T) x.fn(); T = []; };

	// MHIVER 1.0, BHI at 0x100: the T99W175 as read on 2026-12-04
	regs['0000:01:00.0'] = { '8': 0x01000000, '40': 0x100 };
	ub = [ { bdf: '0000:01:00.0', id: '105b:e0ab' } ];
	s.pci_reprobe_tick(); t += 10; s.pci_reprobe_tick();
	eq([ bar0w, W ], [ [ [ '0000:01:00.0', 0xb0, 1 ] ], [] ],
		'mhi: the SoC reset is requested first, nothing removed yet');
	ok(index(L[length(L) - 1][1], 'SoC reset requested, re-probe in 60 s') >= 0, 'mhi: ...and said');
	t += 59; s.pci_reprobe_tick();
	eq(length(W), 0, 'mhi: no re-probe while it boots');
	t += 1; s.pci_reprobe_tick(); fire2();
	eq(W, [ [ '/sys/bus/pci/devices/0000:01:00.0/remove', '1' ], [ '/sys/bus/pci/rescan', '1' ] ],
		'mhi: removed and rescanned 60 s after the reset');
	eq(length(bar0w), 1, 'mhi: one reset per try, not one per tick');

	// still unbound after that: the next try resets again first
	t += 10; s.pci_reprobe_tick();
	eq([ length(bar0w), length(W) ], [ 2, 2 ], 'mhi: the next try starts with a reset again');

	// all ones: a card that has not booted (the boot-time case) -> plain re-probe
	L = []; W = []; bar0w = [];
	regs['0000:03:00.0'] = { '8': 0xffffffff, '40': 0xffffffff };
	ub = [ { bdf: '0000:03:00.0', id: '105b:e0ab' } ];
	s.pci_reprobe_tick(); t += 10; s.pci_reprobe_tick();
	eq([ length(bar0w), W[0] ], [ 0, [ '/sys/bus/pci/devices/0000:03:00.0/remove', '1' ] ],
		'mhi: a card reading all ones gets the plain remove, no reset');

	// another kind of modem (no MHI version there) -> plain re-probe
	bar0w = []; W = [];
	regs['0000:04:00.0'] = { '8': 0x00000005, '40': 0x0 };
	ub = [ { bdf: '0000:04:00.0', id: '14c3:4d75' } ];
	s.pci_reprobe_tick(); t += 10; s.pci_reprobe_tick();
	eq([ length(bar0w), W[0]?.[0] ], [ 0, '/sys/bus/pci/devices/0000:04:00.0/remove' ],
		'mhi: a non-MHI modem is never written to');
}

// --- a SoC reset that cannot be written: said, and the try goes on ----------
{
	let L = [], W = [], t = 7000;
	let s = {};
	hwops.install(s, {
		log: (lvl, msg) => push(L, [ lvl, msg ]),
		check_modem: () => null, board: null, board_gpio_ok: () => false,
		pci_fx: {
			unbound: () => [ { bdf: '0000:05:00.0', id: '105b:e0ab' } ],
			bound: () => false,
			write: (p, v) => { push(W, [ p, v ]); return true; },
			timer: (ms, fn) => null,
			now: () => t,
			bar0: (bdf, off, val) => (val != null) ? null : { '8': 0x01000000, '40': 0x100 }[sprintf('%d', off)],
		},
	});
	s.pci_reprobe_tick(); t += 10; s.pci_reprobe_tick();
	ok(length(filter(L, (l) => index(l[1], 'could not be written; re-probing without it') >= 0)) == 1,
		'mhi: a failed SoC reset write is said');
	eq(W[0], [ '/sys/bus/pci/devices/0000:05:00.0/remove', '1' ],
		'mhi: ...and the remove follows at once, not after the boot wait');
}

// --- the same modem while mhi-pci-generic still holds it ---------------------
{
	let L = [], W = [], T = [], t = 9000, ub = [], mb = [], regs = {}, bar0w = [];
	let s = {};
	hwops.install(s, {
		log: (lvl, msg) => push(L, [ lvl, msg ]),
		check_modem: () => null, board: null, board_gpio_ok: () => false,
		pci_fx: {
			unbound: () => ub,
			bound: () => false,
			mhi_bound: () => mb,
			write: (p, v) => { push(W, [ p, v ]); return true; },
			timer: (ms, fn) => push(T, { ms: ms, fn: fn }),
			now: () => t,
			bar0: (bdf, off, val) => {
				if (val != null) { push(bar0w, [ bdf, off, val ]); return 0; }
				return regs[bdf]?.[sprintf('%d', off)];
			},
		},
	});

	// EE register at BHI 0x100 + 0x28 = 0x128 (296)
	regs['0000:01:00.0'] = { '8': 0x01000000, '40': 0x100, '296': 2 };
	mb = [ '0000:01:00.0' ];
	s.pci_reprobe_tick(); t += 100; s.pci_reprobe_tick();
	eq(W, [], 'bound: a modem in mission mode is left alone');
	ok(!s.pci_recovering('0000:01:00.0'), 'bound: ...and is not being recovered');

	// SBL: a boot passes through it, so only a stay of 30 s counts
	regs['0000:01:00.0']['296'] = 1;
	s.pci_reprobe_tick();
	ok(s.pci_recovering('0000:01:00.0'), 'bound: SBL seen -> the daemon\'s power cycle waits');
	t += 20; s.pci_reprobe_tick();
	eq(W, [], 'bound: not within 30 s of SBL');
	regs['0000:01:00.0']['296'] = 2; s.pci_reprobe_tick();
	regs['0000:01:00.0']['296'] = 1; t += 20; s.pci_reprobe_tick();
	eq(W, [], 'bound: leaving SBL restarts the count');
	t += 30; s.pci_reprobe_tick();
	eq(W[0], [ '/sys/bus/pci/drivers/mhi-pci-generic/unbind', '0000:01:00.0' ],
		'bound: held in SBL for 30 s -> unbound');
	eq(bar0w, [ [ '0000:01:00.0', 0xb0, 1 ] ], 'bound: ...and the SoC reset at once, whatever its class');
	eq([ length(T), T[0]?.ms ], [ 1, 60000 ], 'bound: the re-probe timed for 60 s later');
	ok(s.pci_recovering('0000:01:00.0'), 'bound: still being recovered');

	// unbound and listed meanwhile: nothing more until the timer
	mb = []; ub = [ { bdf: '0000:01:00.0', id: '105b:e0ab' } ];
	t += 30; s.pci_reprobe_tick();
	eq([ length(bar0w), length(W) ], [ 1, 1 ], 'bound: no second reset or remove while it boots');
	let tm = T; T = []; for (let x in tm) x.fn();
	eq(W[1], [ '/sys/bus/pci/devices/0000:01:00.0/remove', '1' ], 'bound: removed when the timer fires');
	tm = T; T = []; for (let x in tm) x.fn();
	eq(W[2], [ '/sys/bus/pci/rescan', '1' ], 'bound: ...and the bus scanned');

	// a daemon that stops meanwhile leaves the bus alone
	{
		let L2 = [], W2 = [], cancelled = 0, t2 = 100, s2 = {};
		let regs2 = { '8': 0x01000000, '40': 0x100, '296': 1 };
		hwops.install(s2, {
			log: (lvl, msg) => push(L2, msg), check_modem: () => null, board: null, board_gpio_ok: () => false,
			pci_fx: {
				unbound: () => [], bound: () => false, mhi_bound: () => [ '0000:06:00.0' ],
				write: (p, v) => { push(W2, p); return true; },
				timer: (ms, fn) => ({ cancel: () => { cancelled++; } }),
				now: () => t2,
				bar0: (bdf, off, val) => (val != null) ? 0 : regs2[sprintf('%d', off)],
			},
		});
		s2.pci_reprobe_tick(); t2 += 30; s2.pci_reprobe_tick();
		s2.cancel_reset_fallbacks();
		eq(cancelled, 1, 'bound: stopping the daemon cancels the pending re-probe timer');
	}

	// the probe failed again: the next try, with its own SoC reset first
	t += 50; s.pci_reprobe_tick();
	eq(length(bar0w), 2, 'bound: a failed probe gets the next try, reset first');

	// bounded, whatever happens to it
	t += 600;
	ok(!s.pci_recovering('0000:01:00.0'), 'bound: the hold on the daemon ends after 600 s');
}

done('test_hwops');
