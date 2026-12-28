// wwand tests — a pinned PLMN (`option mcc`/`mnc`) the modem is not
// registered on is a `network_selection` warning in status: the selection's
// read-back says "manual", yet a firmware may register elsewhere when the
// pinned network refuses the card (evidence: ddimension/wwand#4).

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as uloop from 'uloop';
import * as config from 'wwand/config.uc';
import * as daemon_mod from 'wwand/daemon.uc';

uloop.init();

let d = daemon_mod.create({
	deps: {
		log: (level, msg) => null,
		resolve_control: (cfg) => null,
	},
});

let net = (o) => config.parse({ network: {
	m0: { '.type': 'wwand_modem', usb_path: '3-1', ...(o ?? {}) },
} });

d.apply_config(net({ mcc: '222', mnc: '88' }));

let entry = d.modems.m0;

ok(entry != null, 'modem entry exists');

let fake = {
	info: { model: 'MF286DMODULE' },
	config: entry.cfg,
	reg: { registration: 1, radio_ifs: [ 8 ], plmn: { mcc: 222, mnc: 1, description: 'TIM ' } },
	stop: () => null,
};

entry.modem = fake;

let warns = () => filter(d.status().modems.m0.config_warnings ?? [], (x) => x.check == 'network_selection');

let w = warns();

eq(length(w), 1, 'a modem registered off the pinned PLMN warns');
ok(index(w[0]?.message ?? '', '222/88') >= 0 && index(w[0]?.message ?? '', '222/01 (TIM)') >= 0,
	'...naming the pinned and the registered network');

fake.reg.plmn = { mcc: 222, mnc: 88 };
eq(length(warns()), 0, 'on the pinned PLMN: no warning');

// the PLMN is compared by value, a number or a string alike,
// so a pin written with a leading zero matches
fake.reg.plmn = { mcc: 222, mnc: 88 };
fake.config = { ...entry.cfg, mnc: '088' };
eq(length(warns()), 0, 'mnc "088" matches 88');
fake.config = entry.cfg;

fake.reg = { registration: 2, plmn: { mcc: 222, mnc: 1 } };
eq(length(warns()), 0, 'not registered: no verdict');

// limited service: camped on a cell, so a PLMN and a radio, but searching
fake.reg = { registration: 2, radio_ifs: [ 8 ], plmn: { mcc: 222, mnc: 50 } };
eq(length(warns()), 0, 'camped while searching (limited service): no verdict');

fake.reg = { registration: 1, radio_ifs: [ 8 ], plmn: { mcc: 222, mnc: 1 } };
fake._cfg_plmn_busy = true;
eq(length(warns()), 0, 'while the selection runs: no verdict');
fake._cfg_plmn_busy = false;

fake.reg.plmn = null;
eq(length(warns()), 0, 'PLMN not known: no verdict');

fake.reg.plmn = { mcc: 222, mnc: 1 };
fake.config = { ...entry.cfg, mcc: null, mnc: null };
eq(length(warns()), 0, 'no pin: no warning');

done('test_plmn_mismatch');
