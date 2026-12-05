// Host tests for wwand_io.spawn(): the signal state a spawned command starts
// with. The daemon runs under uloop, which ignores SIGPIPE, and an ignored
// signal survives execve; spawn() has to hand the child the default back, or
// a shell and lpac whose stdout the eSIM bridge has closed keep running on
// EPIPE instead of ending.
'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as fs from 'fs';

let io = require('wwand_io');

// the low 32 bits of a /proc/<pid>/status signal set (SIGPIPE is bit 12)
let sigset = (txt, name) => {
	let m = match(txt ?? '', regexp('\n' + name + ':\\s*([0-9a-f]+)'));
	return m ? hex(substr(m[1], -8)) : null;
};
const PIPE = 1 << 12;

// what uloop does to the daemon
signal('SIGPIPE', 'ignore');
ok((sigset(fs.readfile('/proc/self/status'), 'SigIgn') & PIPE) != 0,
	'precondition: SIGPIPE ignored in this process, as uloop leaves the daemon');

let h = io.spawn([ '/bin/sh', '-c', 'cat /proc/self/status' ]);
ok(h != null, 'spawn: started');

let out = '';
for (let i = 0; i < 300; i++) {
	let r = h.read();
	if (r === false)
		break;
	if (r)
		out += r;
	else
		sleep(10);
}
h.close();

let ign = sigset(out, 'SigIgn'), blk = sigset(out, 'SigBlk');
ok(ign != null, 'child: its status was read');
eq(ign & PIPE, 0, 'child: SIGPIPE back at its default, not inherited as ignored');
eq(blk, 0, 'child: no signal blocked');

done('test_io_spawn');
