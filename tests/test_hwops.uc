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

done('test_hwops');
