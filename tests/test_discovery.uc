// wwand tests — control-type detection (discovery.uc) + the daemon's PPP-only
// mode-switch decision.
//
// discovery is exercised against a faked sysfs (lib/fakefx.uc extended with
// readlink/lsdir/access) covering every control type:
//   qmi/mbim  — a cdc-wdm control device, classified by its bound driver
//   ncm       — a cdc_ncm datapath netdev with NO cdc-wdm (AT-controlled)
//   ppp       — only a serial port (mode-switch candidate)
//   re-detect — a ppp-only USB device that, after a mode switch, re-enumerates
//               with a cdc-wdm -> resolve_control now reports qmi
// Plus a daemon-level check that a ppp-only modem triggers exactly one usbnet
// mode switch and builds no modem object (there is no PPP dialer).

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as uloop from 'uloop';
import * as fakefx from './lib/fakefx.uc';
import * as mockhub from './lib/mockhub.uc';
import * as discovery from 'wwand/discovery.uc';
import * as config from 'wwand/config.uc';
import * as daemon_mod from 'wwand/daemon.uc';

// --- 1. cdc-wdm QMI ---------------------------------------------------------

let qmi_fx = fakefx.create({
	present: { '/dev/cdc-wdm0': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/qmi_wwan' },
	dirs: { '/sys/class/usbmisc/cdc-wdm0/device/net': [ 'wwan0' ] },
});

let c1 = discovery.resolve_control({ device: '/dev/cdc-wdm0', tty: null }, qmi_fx);
eq(c1.protocol, 'qmi', 'cdc-wdm qmi_wwan -> qmi');
eq(c1.device, '/dev/cdc-wdm0', 'qmi: control device');
eq(c1.netdev, 'wwan0', 'qmi: netdev from device/net');

// --- 1b. `option device` holding a NETDEV name (network-native migration form) -
// a `device` that is not a /dev control node is resolved as a netdev, so a bare
// `option device 'wwan0'` (what the migration writes) binds the modem.
let dev_netdev_fx = fakefx.create({
	present: { '/sys/class/net/wwan0/device/usbmisc/cdc-wdm0': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/qmi_wwan' },
	dirs: { '/sys/class/usbmisc/cdc-wdm0/device/net': [ 'wwan0' ] },
});
let cdn = discovery.resolve_control({ device: 'wwan0', tty: null }, dev_netdev_fx);
eq(cdn?.device, '/dev/cdc-wdm0', 'device=wwan0 (netdev name) resolves to the cdc-wdm');
eq(cdn?.protocol, 'qmi', 'device=netdev-name classified by driver');
eq(cdn?.netdev, 'wwan0', 'device=netdev-name: netdev derived');
// a muxed name strips its mN suffix to the parent netdev
let cdm = discovery.resolve_control({ device: 'wwan0m1', tty: null }, dev_netdev_fx);
eq(cdm?.device, '/dev/cdc-wdm0', 'device=wwan0m1 strips mux suffix -> parent netdev resolves');

// a control node is only an ABSOLUTE /dev path: a bare netdev name that happens
// to pass fx.access (cwd-dependent on real HW) must NOT be opened as a device —
// it still resolves via the netdev. (Regression: on an MBIM box access('wwan0')
// was true, so the daemon tried to open "wwan0" and the modem went ABSENT.)
let dev_access_fx = fakefx.create({
	present: {
		'wwan0': true,   // access('wwan0') is true here
		'/sys/class/net/wwan0/device/usbmisc/cdc-wdm0': true,
	},
	links: { '/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/cdc_mbim' },
	dirs: { '/sys/class/usbmisc/cdc-wdm0/device/net': [ 'wwan0' ] },
});
eq(discovery.resolve_modem_device({ device: 'wwan0' }, dev_access_fx), '/dev/cdc-wdm0',
	'device=wwan0 resolves via netdev even when access(wwan0) is true');

// --- 1e. stable USB-iSerial anchor (option serial) --------------------------
// A pinned iSerial resolves the modem's cdc-wdm via its USB device parent,
// independent of the /dev index or netdev name (the RG650E reports '99efe861').
let serial_fx = fakefx.create({
	present: { '/sys/class/usbmisc/cdc-wdm0': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device': '../../../3-1:1.4',
	         '/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/qmi_wwan' },
	files: { '/sys/bus/usb/devices/3-1/serial': '99efe861\n' },
	dirs: { '/sys/class/usbmisc/cdc-wdm0/device/net': [ 'wwan0' ] },
});
eq(discovery.device_for_serial('99efe861', serial_fx), '/dev/cdc-wdm0',
	'serial: iSerial resolves the cdc-wdm device');
eq(discovery.resolve_modem_device({ serial: '99efe861' }, serial_fx), '/dev/cdc-wdm0',
	'serial: resolve_modem_device binds by iSerial alone');
let cser = discovery.resolve_control({ serial: '99efe861', tty: null }, serial_fx);
eq(cser?.protocol, 'qmi', 'serial: control type still auto-detected (qmi)');
eq(cser?.device, '/dev/cdc-wdm0', 'serial: resolve_control device via serial');
eq(discovery.device_for_serial('deadbeef', serial_fx), null,
	'serial: unknown iSerial does not match');
// serial precedence: a stale /dev index in `device` is overridden by the serial
eq(discovery.resolve_modem_device({ serial: '99efe861', device: '/dev/cdc-wdm9' }, serial_fx),
	'/dev/cdc-wdm0', 'serial: pinned iSerial overrides a stale device index');

// --- 1f. ambiguous serial -> null (falls back to a topological anchor) ------
let dup_fx = fakefx.create({
	present: { '/sys/class/usbmisc/cdc-wdm0': true, '/sys/class/usbmisc/cdc-wdm1': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device': '../../../3-1:1.4',
	         '/sys/class/usbmisc/cdc-wdm1/device': '../../../4-1:1.4' },
	files: { '/sys/bus/usb/devices/3-1/serial': 'SAME\n',
	         '/sys/bus/usb/devices/4-1/serial': 'SAME\n' },
});
eq(discovery.device_for_serial('SAME', dup_fx), null,
	'serial: same iSerial on two USB devices is ambiguous -> null');
// several cdc-wdm on ONE modem (e.g. qmi+mbim) is NOT ambiguous -> still binds
let multi_fx = fakefx.create({
	present: { '/sys/class/usbmisc/cdc-wdm0': true, '/sys/class/usbmisc/cdc-wdm1': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device': '../../../3-1:1.4',
	         '/sys/class/usbmisc/cdc-wdm1/device': '../../../3-1:1.6' },
	files: { '/sys/bus/usb/devices/3-1/serial': 'UNIQUE\n' },
});
ok(discovery.device_for_serial('UNIQUE', multi_fx) != null,
	'serial: two cdc-wdm on one modem still bind (grouped by USB device)');

// --- 1g. list_present: enumerate detected control devices for the picker ----
let present_fx = fakefx.create({
	present: { '/sys/class/usbmisc/cdc-wdm0': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device': '../../../3-1:1.4',
	         '/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/qmi_wwan' },
	files: { '/sys/bus/usb/devices/3-1/serial': '99efe861\n' },
});
let present = discovery.list_present(present_fx);
eq(length(present), 1, 'list_present: one control device found');
eq(present[0].device, '/dev/cdc-wdm0', 'list_present: device path');
eq(present[0].protocol, 'qmi', 'list_present: protocol auto-detected');
eq(present[0].serial, '99efe861', 'list_present: iSerial read pre-open');
eq(present[0].usb_path, '3-1', 'list_present: usb device id');

// One modem with a QMI cdc-wdm AND an ECM/RNDIS netdev on the same USB device
// (ZTE MF286DMODULE, ddimension/wwand#4): listed once, as QMI; the NCM netdev
// of a DIFFERENT device is still its own modem.
let sib_fx = fakefx.create({
	present: { '/sys/class/usbmisc/cdc-wdm0': true, '/sys/class/net/usb0': true,
	           '/sys/class/net/usb1': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device': '../../../1-1:1.5',
	         '/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/qmi_wwan',
	         '/sys/class/net/usb0/device': '../../../1-1:1.0',
	         '/sys/class/net/usb0/device/driver': '/sys/bus/usb/drivers/rndis_host',
	         '/sys/class/net/usb1/device': '../../../2-1:1.0',
	         '/sys/class/net/usb1/device/driver': '/sys/bus/usb/drivers/cdc_ether' },
});
eq(discovery.rich_control_sibling('usb0', sib_fx), 'cdc-wdm0',
	'sibling: an RNDIS netdev beside a QMI cdc-wdm names that cdc-wdm');
eq(discovery.rich_control_sibling('usb1', sib_fx), null,
	'sibling: an NCM netdev on another USB device has none');
eq(discovery.rich_control_sibling('cdc-wdm0', sib_fx), null,
	'sibling: a control node is not an NCM netdev');
let sib_present = discovery.list_present(sib_fx);
eq(length(sib_present), 2, 'list_present: the QMI modem once, the other NCM modem once');
eq(sib_present[0]?.device, '/dev/cdc-wdm0', 'list_present: the shared device is listed as its cdc-wdm');
eq(sib_present[1]?.netdev, 'usb1', 'list_present: the lone NCM netdev stays listed');
let sib_devs = discovery.list_devices(sib_fx);
eq(map(sib_devs, (d) => d.device ?? d.netdev), [ '/dev/cdc-wdm0', 'usb1' ],
	'list_devices: the cdc-wdm and the lone NCM netdev, not the sibling netdev');
// behind a hub (1-1.2), and the negative cases: a huawei_cdc_ncm wdm is the NCM
// modem's own AT channel, and a netdev that is not a USB interface has no sibling
let sib2_fx = fakefx.create({
	present: { '/sys/class/usbmisc/cdc-wdm0': true, '/sys/class/usbmisc/cdc-wdm1': true,
	           '/sys/class/net/usb0': true, '/sys/class/net/usb1': true,
	           '/sys/class/net/eth9': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device': '../../../1-1.2:1.4',
	         '/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/cdc_mbim',
	         '/sys/class/net/usb0/device': '../../../1-1.2:1.0',
	         '/sys/class/net/usb0/device/driver': '/sys/bus/usb/drivers/cdc_ether',
	         '/sys/class/usbmisc/cdc-wdm1/device': '../../../2-1:1.1',
	         '/sys/class/usbmisc/cdc-wdm1/device/driver': '/sys/bus/usb/drivers/huawei_cdc_ncm',
	         '/sys/class/net/usb1/device': '../../../2-1:1.1',
	         '/sys/class/net/usb1/device/driver': '/sys/bus/usb/drivers/huawei_cdc_ncm',
	         '/sys/class/net/eth9/device': '../../../0000:01:00.0',
	         '/sys/class/net/eth9/device/driver': '/sys/bus/pci/drivers/cdc_ether' },
});
eq(discovery.rich_control_sibling('usb0', sib2_fx), 'cdc-wdm0',
	'sibling: an MBIM cdc-wdm behind a hub (1-1.2) counts');
eq(discovery.rich_control_sibling('usb1', sib2_fx), null,
	'sibling: a huawei_cdc_ncm wdm is the NCM modem itself, not a richer control');
eq(discovery.rich_control_sibling('eth9', sib2_fx), null,
	'sibling: a netdev without a USB interface link has none');

// Quectel's vendor PCIe driver exposes legacy mhi_uci_q character devices,
// not kernel-wwan ports. QMI0 maps to the corresponding rmnet_mhi0 parent.
let legacy_mhi_fx = fakefx.create({
	present: {
		'/dev/mhi_QMI0': true,
		'/sys/class/mhi_uci_q/mhi_QMI0': true,
		'/sys/class/net/rmnet_mhi0': true,
	},
});
let cmhi = discovery.resolve_control({ device: '/dev/mhi_QMI0' }, legacy_mhi_fx);
eq(discovery.protocol_of('/dev/mhi_MBIM0', legacy_mhi_fx), 'mbim',
	'legacy MHI: MBIM control port is not classified as QMI');
eq(cmhi?.protocol, 'qmi', 'legacy MHI: mhi_QMI0 classified as QMI');
eq(cmhi?.netdev, 'rmnet_mhi0', 'legacy MHI: QMI0 maps to rmnet_mhi0');
let legacy_present = discovery.list_present(legacy_mhi_fx);
eq(length(legacy_present), 1, 'legacy MHI: listed as one present modem');
eq(legacy_present[0]?.device, '/dev/mhi_QMI0', 'legacy MHI: control device path');
eq(legacy_present[0]?.protocol, 'qmi', 'legacy MHI: list reports QMI');
let legacy_mhi_path = 'pci0001:00/0001:00:00.0/0001:01:00.0/mhi_QMI0';
let legacy_path_fx = {
	glob: (p) => (p == '/sys/class/mhi_uci_q/mhi_QMI*')
		? [ '/sys/class/mhi_uci_q/mhi_QMI0' ] : [],
	realpath: (p) => (p == '/sys/class/mhi_uci_q/mhi_QMI0')
		? '/sys/devices/' + legacy_mhi_path : null,
	readlink: (p) => null,
};
eq(discovery.device_for_usb_path(legacy_mhi_path, legacy_path_fx), '/dev/mhi_QMI0',
	'legacy MHI: saved full sysfs path resolves after restart');

// The driver names a control port "mhi_" + channel ("QMI0" / "MBIM") + the
// controller index from the SECOND controller on, and the data netdev
// "rmnet_mhi" + that index (mhi_uci.c:766-774, mhi_init.c:1790-1794,
// mhi_netdev_quectel.c:2667 in 1.6.0). The digits after QMI0 are the
// controller, not the channel's own "0".
let mhi2_fx = fakefx.create({ present: {
	'/sys/class/net/rmnet_mhi0': true, '/sys/class/net/rmnet_mhi1': true,
} });
eq(discovery.netdev_for_device('/dev/mhi_QMI01', mhi2_fx), 'rmnet_mhi1',
	'legacy MHI: the second controller\'s QMI port maps to rmnet_mhi1, not rmnet_mhi01');
eq(discovery.netdev_for_device('/dev/mhi_MBIM', mhi2_fx), 'rmnet_mhi0',
	'legacy MHI: an MBIM control port maps to its controller\'s netdev too');
eq(discovery.netdev_for_device('/dev/mhi_MBIM1', mhi2_fx), 'rmnet_mhi1',
	'legacy MHI: ...on the second controller as well');
eq([ discovery.mhi_uci_control('mhi_QMI_debug'), discovery.mhi_uci_control('mhi_DIAG'),
     discovery.mhi_uci_control('mhi_QMI7') ], [ null, null, null ],
	'legacy MHI: names the driver does not make for a control port are not one');

// --- 1h. pre-open IMEI match (modems that publish IMEI as the iSerial) -------
let imei_fx = fakefx.create({
	present: { '/sys/class/usbmisc/cdc-wdm0': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device': '../../../2-1:1.3',
	         '/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/qmi_wwan' },
	files: { '/sys/bus/usb/devices/2-1/serial': '351234567890123\n' },   // iSerial == IMEI
	dirs: { '/sys/class/usbmisc/cdc-wdm0/device/net': [ 'wwan0' ] },
});
eq(discovery.device_for_imei('351234567890123', imei_fx), '/dev/cdc-wdm0',
	'imei: matches pre-open when the iSerial IS the IMEI');
eq(discovery.device_for_imei('3512345678901288', imei_fx), '/dev/cdc-wdm0',
	'imei: IMEISV config matches the IMEI iSerial (first 14)');
eq(discovery.resolve_modem_device({ imei: '351234567890123' }, imei_fx), '/dev/cdc-wdm0',
	'imei: resolve_modem_device binds pre-open via IMEI-as-iSerial');

// a short vendor serial (RG650E) never false-hits a configured IMEI
let short_fx = fakefx.create({
	present: { '/sys/class/usbmisc/cdc-wdm0': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device': '../../../3-1:1.4' },
	files: { '/sys/bus/usb/devices/3-1/serial': '99efe861\n' },
});
eq(discovery.device_for_imei('350000000000000', short_fx), null,
	'imei: a short vendor serial does not false-match an IMEI');

// the EG06 dummy iSerial (0123456789ABCDEF) never false-hits either
let dummy_fx = fakefx.create({
	present: { '/sys/class/usbmisc/cdc-wdm0': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device': '../../../4-1:1.4' },
	files: { '/sys/bus/usb/devices/4-1/serial': '0123456789ABCDEF\n' },
});
eq(discovery.device_for_imei('868759030540985', dummy_fx), null,
	'imei: the EG06 dummy iSerial does not false-match an IMEI');

// --- 2. cdc-wdm MBIM --------------------------------------------------------

let mbim_fx = fakefx.create({
	present: { '/dev/cdc-wdm0': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/cdc_mbim' },
	dirs: { '/sys/class/usbmisc/cdc-wdm0/device/net': [ 'wwan0' ] },
});

let c2 = discovery.resolve_control({ device: '/dev/cdc-wdm0', tty: null }, mbim_fx);
eq(c2.protocol, 'mbim', 'cdc-wdm cdc_mbim -> mbim');
eq(c2.device, '/dev/cdc-wdm0', 'mbim: control device');

// config protocol pin overrides auto-detection (device still resolved)
let c2p = discovery.resolve_control({ device: '/dev/cdc-wdm0', protocol: 'qmi', tty: null }, mbim_fx);
eq(c2p.protocol, 'qmi', 'protocol pin overrides driver classification');

// ...and the overridden reading is kept. Not an error — that is what a pin is
// for — but it records that a second opinion exists, which an AT-driven backend
// needs: on a QMI/MBIM modem pinned to NCM the AT port answers perfectly well,
// so its answer is consistent with the pin being wrong and cannot be treated as
// proof of the protocol (modem_ncm refuses to arm hardware recovery on it).
eq(c2p.pinned_over, 'mbim', 'a contradicted pin records what the driver said');

let c2q = discovery.resolve_control({ device: '/dev/cdc-wdm0', protocol: 'mbim', tty: null }, mbim_fx);
eq(c2q.pinned_over, null, 'a pin that AGREES with the driver contradicts nothing');

let c2n = discovery.resolve_control({ device: '/dev/cdc-wdm0', tty: null }, mbim_fx);
eq(c2n.pinned_over, null, 'no pin, nothing overridden');

// --- 2b. a cdc-wdm whose driver is AT-controlled, and the unknown case -------
// huawei_cdc_ncm is a CDC-NCM driver that ALSO registers a cdc-wdm, so the mere
// presence of a control node says nothing about the protocol. Field-reported
// 2026-08-30: this device was classified as QMI, wwand demanded wwand-qmi and
// then ran CTL SYNC against it until the recovery ladder power-cycled a modem
// that was never broken.
let huawei_fx = fakefx.create({
	present: { '/dev/cdc-wdm0': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/huawei_cdc_ncm' },
	dirs: { '/sys/class/usbmisc/cdc-wdm0/device/net': [ 'wwan0' ] },
});
let chw = discovery.resolve_control({ device: '/dev/cdc-wdm0', tty: null }, huawei_fx);
eq(chw.protocol, 'ncm', 'cdc-wdm huawei_cdc_ncm -> ncm, not qmi');
eq(chw.unknown, false, 'huawei: identified, so not flagged unknown');

// is_at_driver: the gate for using a control cdc-wdm as the AT channel
eq(discovery.is_at_driver('huawei_cdc_ncm'), true, 'is_at_driver: huawei_cdc_ncm');
eq(discovery.is_at_driver('rndis_host'), true, 'is_at_driver: rndis_host');
eq(discovery.is_at_driver('cdc_ether'), true, 'is_at_driver: cdc_ether');
eq(discovery.is_at_driver('cdc_ncm'), true, 'is_at_driver: cdc_ncm');
eq(discovery.is_at_driver('qmi_wwan'), false, 'is_at_driver: qmi_wwan is not AT');
eq(discovery.is_at_driver('cdc_mbim'), false, 'is_at_driver: cdc_mbim is not AT');
eq(discovery.is_at_driver(null), false, 'is_at_driver: null driver');

// A standalone cdc_wdm is a CDC "device management" channel (subclass DMM) whose
// payload the spec leaves vendor-defined, so the driver name says nothing about
// the protocol. Such a device normally pairs it with an AT-driven netdev — and
// THAT is the answer, exactly as the stock stack would have it. An
// unidentifiable control node must therefore not end the search.
let dm_plus_ncm_fx = fakefx.create({
	present: { '/dev/cdc-wdm0': true, '/sys/class/net/wwan0': true },
	links: {
		'/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/cdc_wdm',
		'/sys/class/net/wwan0/device/driver': '/sys/bus/usb/drivers/cdc_ncm',
	},
	dirs: { '/sys/class/usbmisc/cdc-wdm0/device/net': [ 'wwan0' ] },
});
let cdm2 = discovery.resolve_control({ device: '/dev/cdc-wdm0', tty: null }, dm_plus_ncm_fx);
eq(cdm2.protocol, 'ncm', 'unidentified DM channel + cdc_ncm netdev -> ncm');
eq(cdm2.unknown ?? false, false, 'DM+ncm: answered, not refused');

// ...but with nothing else to go on it still comes back unknown, so the daemon
// can refuse it by name instead of reporting the modem as merely absent
let dm_only_fx = fakefx.create({
	present: { '/dev/cdc-wdm0': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/cdc_wdm' },
});
let cdm3 = discovery.resolve_control({ device: '/dev/cdc-wdm0', tty: null }, dm_only_fx);
eq(cdm3.unknown, true, 'DM channel alone -> still unknown');
eq(cdm3.driver, 'cdc_wdm', 'DM channel alone: driver named for the refusal');

// An unidentified control node plus a TTY must NOT become a mode-switch
// candidate. The PPP branch means "only a serial port and nothing else"; a
// device that already exposes a management channel is not that, whatever else
// it also has. Getting this wrong is worse than the qmi guess it replaced —
// that at least talked to the control node, while this would send AT switch
// commands at a modem that is merely unlisted.
let dm_plus_tty_fx = fakefx.create({
	present: { '/dev/cdc-wdm0': true, '/dev/ttyUSB2': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/cdc_wdm' },
});
let cdt = discovery.resolve_control({ device: '/dev/cdc-wdm0', tty: '/dev/ttyUSB2' }, dm_plus_tty_fx);
eq(cdt.protocol, null, 'unknown control + tty: not classified as ppp');
eq(cdt.unknown, true, 'unknown control + tty: refused, not mode-switched');

// A VENDOR FORK of qmi_wwan still speaks QMI. Quectel's qmi_wwan_q is the
// driver our own rmnet_nss datapath add-on exists for, so refusing it would have
// broken exactly the QSDK boxes that add-on serves — and it would have been a
// regression introduced BY the no-guessing change, since the old fallback
// happened to carry it. The prefix is matched, not a fixed list.
let vendor_fx = fakefx.create({
	present: { '/dev/cdc-wdm0': true },
	links: {
		'/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/qmi_wwan_q',
		'/sys/class/net/wwan0/device/driver': '/sys/bus/usb/drivers/qmi_wwan_q',
	},
	dirs: { '/sys/class/usbmisc/cdc-wdm0/device/net': [ 'wwan0' ] },
});
let cvq = discovery.resolve_control({ device: '/dev/cdc-wdm0', tty: null }, vendor_fx);
eq(cvq.protocol, 'qmi', 'vendor fork qmi_wwan_q -> qmi');
eq(cvq.unknown, false, 'vendor fork: identified, not refused');
eq(discovery.control_of_netdev('wwan0', vendor_fx), 'qmi',
	'vendor fork classified from the netdev too');

// ...and a driver we genuinely do not know stays UNKNOWN rather than becoming
// QMI by default. Guessing is what caused the above; "unknown" is the honest
// answer and the daemon refuses the modem with a note instead of driving it.
let alien_fx = fakefx.create({
	present: { '/dev/cdc-wdm0': true },
	links: { '/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/some_vendor_thing' },
	dirs: { '/sys/class/usbmisc/cdc-wdm0/device/net': [ 'wwan0' ] },
});
let cal = discovery.resolve_control({ device: '/dev/cdc-wdm0', tty: null }, alien_fx);
eq(cal.protocol, null, 'unknown driver -> no protocol guess');
eq(cal.unknown, true, 'unknown driver -> flagged so the daemon can refuse it');
eq(cal.driver, 'some_vendor_thing', 'unknown driver is reported so it can be added');

// a pin still wins: an operator who knows better is not blocked by our table
let calp = discovery.resolve_control({ device: '/dev/cdc-wdm0', protocol: 'ncm', tty: null }, alien_fx);
eq(calp.protocol, 'ncm', 'unknown driver: `option protocol` overrides');
eq(calp.unknown, false, 'unknown driver: a pin clears the unknown flag');
eq(calp.pinned_over, null,
	'unknown driver: a pin contradicts nothing, because the driver said nothing');

// --- 3. NCM netdev (no cdc-wdm) ---------------------------------------------

let ncm_fx = fakefx.create({
	present: {
		// AT port sibling on the netdev's USB parent
		'/sys/class/net/wwan0/device/../3-1:1.3/ttyUSB2': true,
	},
	files: {
		'/sys/class/net/wwan0/device/../3-1:1.3/bInterfaceNumber': '03',
	},
	links: {
		'/sys/class/net/wwan0/device/driver': '/sys/bus/usb/drivers/cdc_ncm',
	},
});

let c3 = discovery.resolve_control({ netdev: 'wwan0', tty: null }, ncm_fx);
eq(c3.protocol, 'ncm', 'cdc_ncm netdev -> ncm');
eq(c3.device, null, 'ncm: no cdc-wdm control device');
eq(c3.netdev, 'wwan0', 'ncm: datapath netdev');
eq(c3.pinned_over, null, 'ncm: nothing pinned, nothing contradicted');

// the branch has its own reading too, so a pin away from it is a contradiction
// like any other — and, the case that matters, a pin TO ncm here is not one:
// this is a genuine NCM modem, and it must keep its hardware recovery.
let c3p = discovery.resolve_control({ netdev: 'wwan0', protocol: 'ncm', tty: null }, ncm_fx);
eq(c3p.pinned_over, null, 'ncm: pinning ncm on an ncm netdev contradicts nothing');

let c3q = discovery.resolve_control({ netdev: 'wwan0', protocol: 'qmi', tty: null }, ncm_fx);
eq(c3q.protocol, 'qmi', 'ncm: a pin overrides the netdev reading too');
eq(c3q.pinned_over, 'ncm', 'ncm: ...and the overridden reading is recorded');
eq(c3.tty, '/dev/ttyUSB2', 'ncm: AT tty resolved from the netdev USB parent');

// netdev_driver + control_of_netdev directly
eq(discovery.netdev_driver('wwan0', ncm_fx), 'cdc_ncm', 'netdev_driver reads net/<n>/device/driver');
eq(discovery.control_of_netdev('wwan0', ncm_fx), 'ncm', 'control_of_netdev classifies cdc_ncm as ncm');

// NCM `option device` holding the netdev name (migrated network model) with NO
// serial/imei/netdev anchor — a config rewrite that dropped `serial` (HW-found:
// LuCI save on a Cudy LT300/SLM770A) must still resolve via device-as-netdev
let c3d = discovery.resolve_control({ device: 'wwan0', tty: null }, ncm_fx);
eq(c3d?.protocol, 'ncm', 'device=netdev-name (ncm driver) -> ncm');
eq(c3d?.netdev, 'wwan0', 'device=netdev-name: datapath netdev');
eq(c3d?.device, null, 'device=netdev-name: no control device');

// NCM discovered from a usb_path (scan the USB device's interfaces)
let ncm_fx2 = fakefx.create({
	present: { '/sys/class/net/wwan0': true },
	links: {
		'/sys/class/net/wwan0/device/driver': '/sys/bus/usb/drivers/cdc_ether',
		'/sys/class/net/wwan0/device': '../../../3-1:1.2',
	},
});
let c3b = discovery.resolve_control({ usb_path: '3-1', tty: '/dev/ttyUSB1' }, ncm_fx2);
eq(c3b.protocol, 'ncm', 'usb_path scan finds cdc_ether netdev -> ncm');
eq(c3b.netdev, 'wwan0', 'ncm-by-usbpath: netdev');
eq(c3b.tty, '/dev/ttyUSB1', 'ncm-by-usbpath: tty override honored');

// --- 4. PPP-only (serial ports only) + re-detect after mode switch ----------

let ppp_fx = fakefx.create({
	present: {
		'/sys/bus/usb/devices/3-1/3-1:1.0/ttyUSB0': true,
	},
});

let c4 = discovery.resolve_control({ usb_path: '3-1', tty: null }, ppp_fx);
eq(c4.protocol, 'ppp', 'only serial ports -> ppp (mode-switch candidate)');
eq(c4.device, null, 'ppp: no control device');
eq(c4.netdev, null, 'ppp: no datapath netdev');
eq(c4.tty, '/dev/ttyUSB0', 'ppp: serial port found from usb_path');

// simulate the mode switch: a cdc-wdm now enumerates on the same USB device
ppp_fx.present['/sys/class/usbmisc/cdc-wdm0'] = true;
ppp_fx.present['/dev/cdc-wdm0'] = true;
ppp_fx.links['/sys/class/usbmisc/cdc-wdm0/device'] = '../../../3-1:1.4';
ppp_fx.links['/sys/class/usbmisc/cdc-wdm0/device/driver'] = '/sys/bus/usb/drivers/qmi_wwan';
ppp_fx.dirs['/sys/class/usbmisc/cdc-wdm0/device/net'] = [ 'wwan0' ];

let c4b = discovery.resolve_control({ usb_path: '3-1', tty: null }, ppp_fx);
eq(c4b.protocol, 'qmi', 're-detect: ppp modem re-enumerated as qmi after mode switch');
eq(c4b.device, '/dev/cdc-wdm0', 're-detect: control device now present');
eq(c4b.netdev, 'wwan0', 're-detect: netdev now present');

// nothing present at all -> null (wait for hotplug)
eq(discovery.resolve_control({ usb_path: '9-9', tty: null }, fakefx.create({})), null,
	'nothing present -> null');

// --- 5. list_devices enumerates cdc-wdm AND NCM netdevs ---------------------

let list_fx = fakefx.create({
	present: {
		'/sys/class/usbmisc/cdc-wdm0': true,
		'/sys/class/net/wwan0': true,
		'/sys/class/net/eth0': true,
	},
	links: {
		'/sys/class/usbmisc/cdc-wdm0/device/driver': '/sys/bus/usb/drivers/qmi_wwan',
		'/sys/class/net/wwan0/device/driver': '/sys/bus/usb/drivers/cdc_ncm',
		'/sys/class/net/eth0/device/driver': '/sys/bus/pci/drivers/mvneta',
	},
});

let listed = discovery.list_devices(list_fx);
eq(length(listed), 2, 'list_devices: cdc-wdm + ncm netdev, eth0 filtered out');
eq(listed[0], { device: '/dev/cdc-wdm0', protocol: 'qmi' }, 'list_devices: cdc-wdm qmi entry');
eq(listed[1].netdev, 'wwan0', 'list_devices: ncm netdev entry');
eq(listed[1].protocol, 'ncm', 'list_devices: ncm protocol');

// --- 6. daemon: PPP-only modem -> one-time mode switch, no modem object ------

uloop.init();

let ms_calls = [];

let d = daemon_mod.create({
	deps: {
		log: (level, msg) => null,
		resolve_control: (cfg) => ({ protocol: 'ppp', device: null, netdev: null, tty: '/dev/ttyUSB2' }),
		modeswitch: (o, cb) => { push(ms_calls, o.tty); cb(null, { switched: true, target: 'qmi' }); },
	},
});

d.apply_config(config.parse({
	network: { m0: { '.type': 'wwand_modem', usb_path: '3-1' } },
}));

eq(ms_calls, [ '/dev/ttyUSB2' ], 'ppp-only modem triggers a usbnet mode switch');
ok(!d.modems.m0.modem, 'ppp-only: no modem object is built');

// idempotent: a hotplug re-scan must NOT switch again
d.hotplug('add', 'ttyUSB2');
eq(length(ms_calls), 1, 'usbnet mode switch attempted only once per modem');

// --- 7. daemon: a mode switch that never re-enumerates is flagged (liveness) --
// The reset is fire-and-forget and the switch is once-guarded, so without a
// liveness timeout a modem that never comes back would be silently unmanaged.

// stuck case: resolve_control stays ppp -> no modem is ever built
let stuck_proto = 'ppp';
let ds = daemon_mod.create({
	timing: { modeswitch_liveness_ms: 30 },
	deps: {
		log: (level, msg) => null,
		transport_open: mockhub.create({ handlers: {} }).transport_open,
		resolve_control: (cfg) => (stuck_proto == 'ppp')
			? { protocol: 'ppp', device: null, netdev: null, tty: '/dev/ttyUSB2' }
			: { protocol: 'qmi', device: '/dev/cdc-wdm0', netdev: 'wwan0', tty: null },
		resolve_netdev: (cfg, dev) => 'wwan0',
		modeswitch: (o, cb) => cb(null, { switched: true, target: 'qmi' }),
	},
});

ds.apply_config(config.parse({ network: { m0: { '.type': 'wwand_modem', usb_path: '3-1' } } }));
ok(ds.modems.m0.modeswitch_liveness != null, 'liveness: watchdog armed after the switch');
eq(ds.modems.m0.control_note, null, 'liveness: not flagged before the timeout');

uloop.timer(70, () => {
	eq(ds.modems.m0.control_note, 'mode-switch did not re-enumerate',
		'liveness: stuck switch flagged after the timeout');
	eq(ds.status().modems.m0.control_note, 'mode-switch did not re-enumerate',
		'liveness: status() surfaces the stuck note');

	// recovered case: a fresh modem re-enumerates as qmi before the timeout ->
	// start_modem cancels the watchdog and clears the note
	let recov_proto = 'ppp';
	let dr = daemon_mod.create({
		timing: { modeswitch_liveness_ms: 10000 },
		deps: {
			log: (level, msg) => null,
			transport_open: mockhub.create({ handlers: {} }).transport_open,
			resolve_control: (cfg) => (recov_proto == 'ppp')
				? { protocol: 'ppp', device: null, netdev: null, tty: '/dev/ttyUSB2' }
				: { protocol: 'qmi', device: '/dev/cdc-wdm0', netdev: 'wwan0', tty: null },
			resolve_netdev: (cfg, dev) => 'wwan0',
			modeswitch: (o, cb) => cb(null, { switched: true, target: 'qmi' }),
		},
	});

	dr.apply_config(config.parse({ network: { m0: { '.type': 'wwand_modem', usb_path: '3-1' } } }));
	ok(dr.modems.m0.modeswitch_liveness != null, 'liveness: armed on the recovered daemon too');

	// re-enumeration: resolve_control now reports qmi; hotplug rebuilds the modem
	recov_proto = 'qmi';
	dr.hotplug('add', 'cdc-wdm0');

	eq(dr.modems.m0.modeswitch_liveness, null, 'liveness: watchdog cancelled once a modem is built');
	eq(dr.modems.m0.control_note, null, 'liveness: note cleared on successful re-enumeration');
	ok(dr.modems.m0.modem != null, 'liveness: a real modem object was built after re-enumeration');

	dr.shutdown();
	ds.shutdown();

	// --- 8. a backend whose package is not installed is reported, not crashed --
	// MBIM/NCM ship as separate packages (wwand-mbim / wwand-ncm); load_mbim/
	// load_ncm return null when the package is absent. start_modem must flag it
	// (control_note, surfaced in status) and leave the modem unmanaged instead of
	// throwing on the require() failure.
	let dm = daemon_mod.create({
		deps: {
			log: (level, msg) => null,
			transport_open: mockhub.create({ handlers: {} }).transport_open,
			resolve_control: (cfg) => ({ protocol: 'mbim', device: '/dev/cdc-wdm0', netdev: 'wwan0', tty: null }),
			resolve_netdev: (cfg, dev) => 'wwan0',
			load_mbim: () => null,   // wwand-mbim not installed
		},
	});

	dm.apply_config(config.parse({
		network: { m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' } },
	}));

	ok(!dm.modems.m0.modem, 'missing-pkg: no modem built when wwand-mbim is absent');
	eq(dm.modems.m0.control_note, 'wwand-mbim package not installed',
		'missing-pkg: control_note flags the missing backend package');
	eq(dm.status().modems.m0.control_note, 'wwand-mbim package not installed',
		'missing-pkg: status() surfaces it');

	// an NCM modem with wwand-ncm absent is flagged the same way
	let dn = daemon_mod.create({
		deps: {
			log: (level, msg) => null,
			transport_open: mockhub.create({ handlers: {} }).transport_open,
			resolve_control: (cfg) => ({ protocol: 'ncm', device: null, netdev: 'wwan0', tty: '/dev/ttyUSB2' }),
			resolve_netdev: (cfg, dev) => 'wwan0',
			load_ncm: () => null,   // wwand-ncm not installed
		},
	});

	dn.apply_config(config.parse({ network: { m0: { '.type': 'wwand_modem', usb_path: '3-1' } } }));
	eq(dn.modems.m0.control_note, 'wwand-ncm package not installed',
		'missing-pkg: NCM backend absence flagged too');

	// QMI itself is a separate package now (wwand-qmi); its absence is flagged too
	let dq = daemon_mod.create({
		deps: {
			log: (level, msg) => null,
			transport_open: mockhub.create({ handlers: {} }).transport_open,
			resolve_control: (cfg) => ({ protocol: 'qmi', device: '/dev/cdc-wdm0', netdev: 'wwan0', tty: null }),
			resolve_netdev: (cfg, dev) => 'wwan0',
			load_qmi: () => null,   // wwand-qmi not installed
		},
	});

	dq.apply_config(config.parse({ network: { m0: { '.type': 'wwand_modem', device: '/dev/cdc-wdm0' } } }));
	ok(!dq.modems.m0.modem, 'missing-pkg: no modem built when wwand-qmi is absent');
	eq(dq.modems.m0.control_note, 'wwand-qmi package not installed',
		'missing-pkg: QMI backend absence flagged too');

	dm.shutdown();
	dn.shutdown();
	dq.shutdown();
	uloop.end();
});

uloop.run();

// --- wireless-style sysfs path binding ---------------------------------------
// sysfs_path_of: realpath -> strip /sys/devices/ -> drop the USB interface
// component; matching accepts the full path (exact device dir or a parent
// prefix) beside the legacy bare USB id.
(function() {
	const RG_IF = '/sys/devices/platform/soc/8af8800.usb/xhci-hcd.2.auto/usb3/3-1/3-1:1.4';
	const RG_DEV = 'platform/soc/8af8800.usb/xhci-hcd.2.auto/usb3/3-1';

	let fx = {
		realpath: (p) => (p == '/sys/class/usbmisc/cdc-wdm1/device') ? RG_IF : null,
		glob: (p) => (p == '/sys/class/usbmisc/cdc-wdm*') ? [ '/sys/class/usbmisc/cdc-wdm1' ] : [],
		readlink: (p) => null,
		read: (p) => null,
		lsdir: (p) => null,
		access: (p) => false,
	};

	eq(discovery.sysfs_path_of('/sys/class/usbmisc/cdc-wdm1/device', fx), RG_DEV,
		'path: interface component stripped to the usb device dir');
	eq(discovery.sysfs_path_of('/nope', fx), null, 'path: unresolvable -> null');

	eq(discovery.device_for_usb_path(RG_DEV, fx), '/dev/cdc-wdm1',
		'path: full sysfs path matches the control device');
	eq(discovery.device_for_usb_path('platform/soc/8af8800.usb/xhci-hcd.2.auto/usb3', fx),
		'/dev/cdc-wdm1', 'path: parent prefix matches too');
	eq(discovery.device_for_usb_path('platform/soc/8af8800.usb/xhci-hcd.1.auto/usb1/1-1', fx),
		null, 'path: different port does not match');
	// legacy bare id still goes through the readlink matcher (null here)
	eq(discovery.device_for_usb_path('3-1', fx), null,
		'path: bare id uses the legacy matcher (no readlink in this fx)');
})();

// --- path_of_device: /dev node -> stable anchor (migration) --------------------
(function() {
	const USB_IF = '../../../../devices/platform/soc/11200000.usb/usb1/1-1/1-1.3/1-1.3.4/1-1.3.4:1.2';
	const MHI_DEV = '/sys/devices/platform/soc@0/1c08000.pcie/pci0000:00/0000:01:00.0/mhi0';

	let fx = {
		readlink: (p) => ({
			'/sys/class/usbmisc/cdc-wdm0/device': USB_IF,
			'/sys/class/wwan/wwan0qmi0/device': MHI_DEV,
		})[p],
		realpath: (p) => (p == '/sys/class/wwan/wwan0qmi0/device') ? MHI_DEV : null,
		glob: (p) => [], read: (p) => null, lsdir: (p) => null, access: (p) => false,
	};

	eq(discovery.path_of_device('/dev/cdc-wdm0', fx), '1-1.3.4',
		'path_of_device: usbmisc node -> short usb id');
	eq(discovery.path_of_device('cdc-wdm0', fx), '1-1.3.4',
		'path_of_device: bare basename accepted');
	eq(discovery.path_of_device('/dev/wwan0qmi0', fx),
		'platform/soc@0/1c08000.pcie/pci0000:00/0000:01:00.0/mhi0',
		'path_of_device: wwan port -> full sysfs path');
	eq(discovery.path_of_device('/dev/cdc-wdm7', fx), null,
		'path_of_device: unknown node -> null');
	eq(discovery.path_of_device(null, fx), null,
		'path_of_device: null -> null');
})();

// --- attachment: which bus the control device hangs on ----------------------
// The FM350-GL on the J3455 box (2026-11-30): mtk_t7xx, reset_method `bus`
// only. A USB modem sits below its xHCI controller, a PCI device too — the
// walk from the device upward must meet the USB device first.
(function() {
	const T7 = '/sys/devices/pci0000:00/0000:00:13.3/0000:04:00.0/wwan/wwan0';
	const USB = '/sys/devices/pci0000:00/0000:00:15.0/usb1/1-3/1-3:1.4';
	let rm = 'bus';

	let fx = {
		readlink: (p) => ({
			'/sys/class/usbmisc/cdc-wdm0/device': '../../../1-3:1.4',
			'/sys/devices/pci0000:00/0000:00:13.3/0000:04:00.0/driver': '../../../../bus/pci/drivers/mtk_t7xx',
		})[p],
		realpath: (p) => ({
			'/sys/class/usbmisc/cdc-wdm0/device': USB,
			'/sys/class/wwan/wwan0mbim0/device': T7,
		})[p],
		read: (p) => (p == '/sys/devices/pci0000:00/0000:00:13.3/0000:04:00.0/reset_method') ? rm + '\n' : null,
		glob: (p) => [], lsdir: (p) => null, access: (p) => false,
	};

	eq(discovery.attachment('/dev/wwan0mbim0', fx),
		{ bus: 'pci', bdf: '0000:04:00.0', driver: 'mtk_t7xx', reset_method: [ 'bus' ] },
		'attachment: a PCIe modem names its endpoint, driver and reset methods');
	eq(discovery.attachment('/dev/cdc-wdm0', fx), { bus: 'usb', path: '1-3' },
		'attachment: a USB modem is USB, not its xHCI controller');
	rm = 'acpi bus';
	eq(discovery.attachment('/dev/wwan0mbim0', fx)?.reset_method, [ 'acpi', 'bus' ],
		'attachment: an ACPI _RST shows as `acpi`');
	eq(discovery.attachment('/dev/wwan9at0', fx), null, 'attachment: an unknown node -> null');
})();

// --- a wwan device with session links: the parent is the DEFAULT link -------
// The `wwan` datapath adds links under the same wwan device and gives them the
// stable names. The default link is the one registered at probe — the lowest
// ifindex — whatever the names sort to.
(function() {
	const DEV = '/sys/devices/pci0000:00/0000:00:13.3/0000:04:00.0/wwan/wwan0';
	let fx = {
		readlink: (p) => null,
		realpath: (p) => ({
			'/sys/class/wwan/wwan0mbim0/device': DEV,
			'/sys/class/net/wwan1/device': DEV,
			'/sys/class/net/wwand0/device': DEV,
			'/sys/class/net/wwims/device': DEV,
		})[p],
		read: (p) => ({
			'/sys/class/net/wwan1/ifindex': "3\n",
			'/sys/class/net/wwand0/ifindex': "6\n",
			'/sys/class/net/wwims/ifindex': "7\n",
		})[p],
		glob: (p) => (p == '/sys/class/net/*')
			? [ '/sys/class/net/wwand0', '/sys/class/net/wwims', '/sys/class/net/wwan1' ] : [],
		lsdir: (p) => null, access: (p) => false,
	};

	eq(discovery.netdev_for_device('/dev/wwan0mbim0', fx), 'wwan1',
		'wwan links: without the helper, the lowest ifindex, not the first name');

	// with it, the kernel's own answer: link id 0, whatever the ifindex says
	fx.wwan_info = (n) => ({ wwan1: { link_id: 2 }, wwand0: { link_id: 0 }, wwims: { link_id: 1 } })[n];
	eq(discovery.netdev_for_device('/dev/wwan0mbim0', fx), 'wwand0',
		'wwan links: link id 0 is the default link');
})();

// --- wwan framework (PCIe/MHI) control-device discovery ----------------------
// MHI/PCIe modems expose QMI/MBIM over /dev/wwanXqmiN|mbimN (kernel wwan class),
// not a cdc-wdm node; the AT port is found separately. list_present enumerates
// the QMI/MBIM control ports (AT skipped) and path binding resolves them.
(function() {
	const MHI_DEV = '/sys/devices/platform/soc@0/1c08000.pcie/pci0000:00/0000:00:00.0/0000:01:00.0/mhi0';
	const MHI_PATH = 'platform/soc@0/1c08000.pcie/pci0000:00/0000:00:00.0/0000:01:00.0/mhi0';

	let fx = {
		glob: (p) => (p == '/sys/class/wwan/*')
			? [ '/sys/class/wwan/wwan0qmi0', '/sys/class/wwan/wwan0at0', '/sys/class/wwan/wwan0mbim0' ]
			: [],
		read: (p) => ({
			'/sys/class/wwan/wwan0qmi0/type':  'QMI\n',
			'/sys/class/wwan/wwan0at0/type':   'AT\n',
			'/sys/class/wwan/wwan0mbim0/type': 'MBIM\n',
		})[p],
		realpath: (p) => (p == '/sys/class/wwan/wwan0qmi0/device' ||
		                  p == '/sys/class/wwan/wwan0mbim0/device') ? MHI_DEV : null,
		readlink: (p) => null,
		lsdir: (p) => null,
		access: (p) => false,
	};

	let pres = discovery.list_present(fx);
	eq(length(pres), 2, 'wwan: QMI + MBIM control ports enumerated, AT skipped');
	// the vendor keys are carried on every kind, null where there is no USB
	// device to read them from — a consumer must not have to switch on `kind`
	eq(pres[0], { kind: 'wwan', device: '/dev/wwan0qmi0', protocol: 'qmi', path: MHI_PATH, serial: null,
		vendor_id: null, product_id: null, manufacturer: null },
		'wwan: QMI control device (PCIe/MHI, no pre-open serial or vendor)');
	eq(pres[1].protocol, 'mbim', 'wwan: MBIM control port too');

	// Port PREFERENCE. One MHI modem exposes several control ports on the same
	// wwan device and the kernel attaches them in its own order, so the hotplug
	// that fires first is an accident — on a BPi-R4 mbim attached before qmi and
	// first-come binding took the weaker channel.
	eq(discovery.preferred_wwan_port('wwan0mbim0', fx), 'wwan0qmi0',
		'wwan: an mbim hotplug resolves to the qmi sibling on the same device');
	eq(discovery.preferred_wwan_port('wwan0qmi0', fx), 'wwan0qmi0',
		'wwan: qmi stays qmi');
	eq(discovery.preferred_wwan_port('cdc-wdm0', fx), 'cdc-wdm0',
		'wwan: a cdc-wdm name is not a wwan port and passes through');

	// The diag node of the same wwan device. wwan_control_ports() deliberately
	// reports only QMI/MBIM (a qcdm node must never be picked as a CONTROL
	// port), so a QCDM lookup goes through its own narrower path. The
	// wwand-qlog add-on is the consumer; wwand itself never opens it.
	let fxq = { ...fx,
		glob: (p) => (p == '/sys/class/wwan/*')
			? [ '/sys/class/wwan/wwan0qmi0', '/sys/class/wwan/wwan0qcdm0' ] : [],
		read: (p) => ({
			'/sys/class/wwan/wwan0qmi0/type':  'QMI\n',
			'/sys/class/wwan/wwan0qcdm0/type': 'QCDM\n',
		})[p],
	};
	eq(discovery.wwan_port_by_type('/dev/wwan0qmi0', 'QCDM', fxq), '/dev/wwan0qcdm0',
		'wwan: the diag sibling of a QMI-driven MHI modem is resolvable');
	eq(discovery.wwan_port_by_type('wwan0qmi0', 'qcdm', fxq), '/dev/wwan0qcdm0',
		'wwan: ...matched case-insensitively, bare name or /dev path');
	eq(discovery.wwan_port_by_type('/dev/wwan0qmi0', 'FIREHOSE', fxq), null,
		'wwan: a type this device does not expose is null, not a guess');
	eq(discovery.wwan_port_by_type('/dev/cdc-wdm0', 'QCDM', fxq), null,
		'wwan: a USB modem has no wwan device to have siblings on');
	// and the qcdm node is still not a control port
	eq(length(discovery.list_present(fxq)), 1,
		'wwan: a qcdm node is never enumerated as a control device');

	// a second modem must not be treated as a sibling of the first
	let fx2 = { ...fx,
		glob: (p) => (p == '/sys/class/wwan/*')
			? [ '/sys/class/wwan/wwan0qmi0', '/sys/class/wwan/wwan1mbim0' ] : [],
		read: (p) => ({
			'/sys/class/wwan/wwan0qmi0/type':  'QMI\n',
			'/sys/class/wwan/wwan1mbim0/type': 'MBIM\n',
		})[p],
	};
	eq(discovery.preferred_wwan_port('wwan1mbim0', fx2), 'wwan1mbim0',
		'wwan: wwan1 does not borrow wwan0\'s qmi port');

	// mhi_net datapath: control ports under .../mhi0/wwan/wwan0, data channels
	// as siblings under .../mhi0 — the hardware channel wins over the software one.
	let MHI_ROOT = '/sys/devices/platform/soc/11280000.pcie/pci0003:00/0003:00:00.0/0003:01:00.0/mhi0';
	let fx3 = {
		lsdir: (p) => null,
		glob: (p) => (p == '/sys/class/net/*')
			? [ '/sys/class/net/eth0', '/sys/class/net/mhi_swip0', '/sys/class/net/mhi_hwip0' ]
			: [],
		realpath: (p) => ({
			'/sys/class/wwan/wwan0qmi0/device': MHI_ROOT + '/wwan/wwan0',
			'/sys/class/net/mhi_hwip0/device':  MHI_ROOT + '/mhi0_IP_HW0',
			'/sys/class/net/mhi_swip0/device':  MHI_ROOT + '/mhi0_IP_SW0',
			'/sys/class/net/eth0/device':       '/sys/devices/platform/soc/15100000.ethernet',
		})[p],
	};

	eq(discovery.netdev_for_device('/dev/wwan0qmi0', fx3), 'mhi_hwip0',
		'wwan: mhi_net datapath found via the shared mhi parent, HW channel preferred');

	// software channel only -> still found
	let fx4 = { ...fx3,
		glob: (p) => (p == '/sys/class/net/*')
			? [ '/sys/class/net/eth0', '/sys/class/net/mhi_swip0' ] : [],
	};
	eq(discovery.netdev_for_device('/dev/wwan0qmi0', fx4), 'mhi_swip0',
		'wwan: falls back to the software channel when there is no IP_HW');

	// a netdev of a DIFFERENT mhi instance is not adopted
	let fx5 = { ...fx3,
		glob: (p) => (p == '/sys/class/net/*') ? [ '/sys/class/net/mhi_hwip0' ] : [],
		realpath: (p) => (p == '/sys/class/wwan/wwan0qmi0/device')
			? MHI_ROOT + '/wwan/wwan0'
			: (p == '/sys/class/net/mhi_hwip0/device'
				? replace(MHI_ROOT, /mhi0$/, 'mhi1') + '/mhi1_IP_HW0' : null),
	};
	eq(discovery.netdev_for_device('/dev/wwan0qmi0', fx5), null,
		'wwan: a second MHI instance is not mistaken for the same modem');

	eq(discovery.device_for_usb_path(MHI_PATH, fx), '/dev/wwan0qmi0',
		'wwan: full MHI sysfs path binds to the control device');
	eq(discovery.device_for_usb_path(
		'platform/soc@0/1c08000.pcie/pci0000:00/0000:00:00.0/0000:01:00.0', fx),
		'/dev/wwan0qmi0', 'wwan: parent (PCI function) prefix matches too');
	eq(discovery.device_for_usb_path('platform/nope/mhi9', fx), null,
		'wwan: a different path does not match');

	// the real glob order: wwan1mbim0 sorts before wwan1qmi0. A path anchor
	// must still bind the QMI port — on the qcom-sdx55m profile (Dell RM500Q-GL,
	// J3455 2026-12-13) the MBIM session moves no data at all.
	let fx_order = { ...fx,
		glob: (p) => (p == '/sys/class/wwan/*')
			? [ '/sys/class/wwan/wwan0at0', '/sys/class/wwan/wwan0mbim0', '/sys/class/wwan/wwan0qmi0' ]
			: [],
	};
	eq(discovery.device_for_usb_path(MHI_PATH, fx_order), '/dev/wwan0qmi0',
		'wwan: path binding prefers the QMI port even when MBIM enumerates first');
	let fx_mbim_only = { ...fx,
		glob: (p) => (p == '/sys/class/wwan/*')
			? [ '/sys/class/wwan/wwan0at0', '/sys/class/wwan/wwan0mbim0' ]
			: [],
	};
	eq(discovery.device_for_usb_path(MHI_PATH, fx_mbim_only), '/dev/wwan0mbim0',
		'wwan: path binding takes the MBIM port when there is no QMI one');
})();

// MBIM-only MHI modem (HW-reported: RM520N on PCIe exposes wwan0at0 +
// wwan0mbim0 + wwan0qcdm0, NO wwan0qmi0). protocol_of must read the port type,
// not the mhi-pci-generic driver — otherwise it falls through to the qmi
// default and the daemon runs QMI CTL SYNC against an MBIM port (sync timeout
// -> device_claim_failed).
(function() {
	const MHI_DEV = '/sys/devices/platform/soc@0/1c08000.pcie/pci0000:00/0000:00:00.0/0000:01:00.0/mhi0';

	let fx = {
		glob: (p) => (p == '/sys/class/wwan/*')
			? [ '/sys/class/wwan/wwan0at0', '/sys/class/wwan/wwan0mbim0', '/sys/class/wwan/wwan0qcdm0' ]
			: [],
		read: (p) => ({
			'/sys/class/wwan/wwan0at0/type':   'AT\n',
			'/sys/class/wwan/wwan0mbim0/type': 'MBIM\n',
			'/sys/class/wwan/wwan0qcdm0/type': 'QCDM\n',
		})[p],
		realpath: (p) => (p == '/sys/class/wwan/wwan0mbim0/device') ? MHI_DEV : null,
		readlink: (p) => null,
		lsdir: (p) => null,
		access: (p) => false,
	};

	// the exact call resolve_control makes on the resolved control node:
	eq(discovery.protocol_of('/dev/wwan0mbim0', fx), 'mbim',
		'wwan mbim-only: MHI node resolves to mbim (not the qmi default)');
	eq(discovery.protocol_of('/dev/wwan0qcdm0', fx), null,
		'wwan: a QCDM port is not a control protocol');

	let pres = discovery.list_present(fx);
	eq(length(pres), 1, 'wwan mbim-only: only the MBIM control port is a modem');
	eq(pres[0], { kind: 'wwan', device: '/dev/wwan0mbim0', protocol: 'mbim',
	              path: 'platform/soc@0/1c08000.pcie/pci0000:00/0000:00:00.0/0000:01:00.0/mhi0',
	              serial: null, vendor_id: null, product_id: null, manufacturer: null },
	   'wwan mbim-only: MBIM device + protocol');
})();

// MHI data netdev resolution (HW-confirmed T99W175/DELL X55 layout: the wwan0
// netdev and the wwan0mbim0 control port share the .../mhiN/wwan/wwan0 device
// dir). Without this the MBIM context had no netdev -> DEVICE_CLAIM_FAILED.
(function() {
	const DEVDIR = '/sys/devices/platform/soc/11280000.pcie/pci0003:00/0003:00:00.0/0003:01:00.0/mhi0/wwan/wwan0';

	let fx = {
		lsdir: (p) => null,   // not a USB cdc-wdm
		glob: (p) => (p == '/sys/class/net/*')
			? [ '/sys/class/net/eth0', '/sys/class/net/wwan0', '/sys/class/net/br-lan' ] : [],
		realpath: (p) => ({
			'/sys/class/wwan/wwan0mbim0/device': DEVDIR,
			'/sys/class/net/wwan0/device':       DEVDIR,
			'/sys/class/net/eth0/device':        '/sys/devices/platform/soc/15100000.ethernet',
		})[p],
	};

	eq(discovery.netdev_for_device('/dev/wwan0mbim0', fx), 'wwan0',
		'wwan: MHI data netdev found via the shared wwan device dir');
	eq(discovery.resolve_netdev({}, '/dev/wwan0mbim0', fx), 'wwan0',
		'wwan: resolve_netdev returns the MHI data netdev');
})();

// a cdc-wdm node still classifies by its bound driver (the wwan branch must not
// hijack non-wwan device names)
eq(discovery.protocol_of('/dev/cdc-wdm0', {
	readlink: (p) => (p == '/sys/class/usbmisc/cdc-wdm0/device/driver') ? '/x/cdc_mbim' : null,
}), 'mbim', 'cdc-wdm still classified by driver (not affected by the wwan branch)');

// --- foreign device claims: devpath / bus normalisation ----------------------
//
// The stock handlers bind hardware two ways, and only one of them is a device
// name: uqmi/umbim take `devpath` (an absolute sysfs path used as a glob base)
// and wwan.sh takes `bus` (a USB bus id) — wwan.sh declares no `device` option
// at all. Both must reduce to the same shape sysfs_path_of() produces, or the
// blocklist cannot compare them against a modem.

let cp_fx = {
	realpath: (p) => {
		// a bus id resolves through /sys/bus/usb/devices/<id>
		if (p == '/sys/bus/usb/devices/1-1')
			return '/sys/devices/platform/soc@0/7000000.usb/usb1/1-1';
		if (p == '/sys/bus/usb/devices/nope')
			return null;
		return p;
	},
};

eq(discovery.claim_path('/sys/devices/platform/soc@0/7000000.usb/usb1/1-1', cp_fx),
	'platform/soc@0/7000000.usb/usb1/1-1', 'claim_path: devpath -> /sys/devices-relative');
eq(discovery.claim_path('1-1', cp_fx),
	'platform/soc@0/7000000.usb/usb1/1-1', 'claim_path: bus id resolved through /sys/bus/usb/devices');
// real sysfs nests the interface dir under the device dir: .../1-1/1-1:1.4
eq(discovery.claim_path('/sys/devices/platform/x/usb1/1-1/1-1:1.4', cp_fx),
	'platform/x/usb1/1-1',
	'claim_path: the USB interface component is trimmed, like sysfs_path_of');
eq(discovery.claim_path('nope', cp_fx), null,
	'claim_path: a bus id that resolves nowhere is not comparable');
eq(discovery.claim_path('/etc/passwd', cp_fx), null,
	'claim_path: anything outside /sys/devices is rejected, never a wildcard match');
eq(discovery.claim_path('', cp_fx), null, 'claim_path: empty -> null');
eq(discovery.claim_path(null, cp_fx), null, 'claim_path: null -> null');

// same_hw_path: a claim on a USB device covers its functions and vice versa.
// The FUNCTION case is handled before this function sees anything: claim_path()
// and sysfs_path_of() both trim the ":<config>.<interface>" component, so two
// views of one device arrive as the same string.
ok(discovery.same_hw_path('a/usb1/1-1', 'a/usb1/1-1'), 'same_hw_path: identical');
ok(discovery.same_hw_path('a/usb1/1-1/mhi0', 'a/usb1/1-1'),
	'same_hw_path: a claim on the parent covers a child that is part of it');

// ...but a deeper USB DEVICE id is a different device: "1-1" is a hub port and
// "1-1.2" a separate modem behind it. Treating them as one let a foreign claim
// on either blocklist the other, so wwand refused a modem nobody had claimed.
ok(!discovery.same_hw_path('a/usb1/1-1', 'a/usb1/1-1/1-1.2'),
	'same_hw_path: a device behind a hub is not the hub port');
ok(!discovery.same_hw_path('a/usb1/1-1/1-1.2', 'a/usb1/1-1'),
	'same_hw_path: ... and the other direction');
ok(!discovery.same_hw_path('a/usb1/1-1', 'a/usb1/1-2'),
	'same_hw_path: sibling devices do NOT match');
ok(!discovery.same_hw_path('a/usb1/1-1', 'a/usb3/1-1'),
	'same_hw_path: same leaf under a different controller does not match');
ok(!discovery.same_hw_path(null, 'a/usb1/1-1') && !discovery.same_hw_path('a', null),
	'same_hw_path: null never matches');


// --- usb_vendor_of: which modem is this, without cross-referencing sysfs -----
//
// Asked for on ddimension/wwand#10 and #11. On a two-modem box the netdev
// names and /dev nodes shuffle between boots; the vendor/product pair does
// not, so it is the field that says WHICH stick a `present` entry describes.
(function() {
	const ATTR = {
		'/sys/bus/usb/devices/3-1/idVendor': "12d1\n",
		'/sys/bus/usb/devices/3-1/idProduct': "1506\n",
		'/sys/bus/usb/devices/3-1/manufacturer': "HUAWEI_MOBILE\n",
		// a device that exports the ids but no manufacturer string
		'/sys/bus/usb/devices/2-1/idVendor': "2c7c\n",
		'/sys/bus/usb/devices/2-1/idProduct': "0122\n",
		'/sys/bus/usb/devices/2-1/manufacturer': "   \n",
	};
	let fx = { read: (p) => ATTR[p] ?? null };

	eq(discovery.usb_vendor_of('3-1', fx),
		{ vendor_id: '12d1', product_id: '1506', manufacturer: 'HUAWEI_MOBILE' },
		'vendor: ids and manufacturer, whitespace trimmed');

	// blank is not a value: an all-whitespace attribute must read as absent, or
	// a consumer renders an empty cell and believes the modem reported one
	eq(discovery.usb_vendor_of('2-1', fx),
		{ vendor_id: '2c7c', product_id: '0122', manufacturer: null },
		'vendor: a blank manufacturer is null, not an empty string');

	// no usb anchor at all (PCIe/MHI): the KEYS still exist, so a consumer need
	// not switch on `kind` to know which fields a record has
	eq(discovery.usb_vendor_of(null, fx),
		{ vendor_id: null, product_id: null, manufacturer: null },
		'vendor: no usb id -> every key present and null');

	// a path that vanished between listing and reading
	eq(discovery.usb_vendor_of('9-9', fx),
		{ vendor_id: null, product_id: null, manufacturer: null },
		'vendor: unreadable attributes do not throw');
})();

// a PCI modem whose driver probe failed: class 0x0d40, no driver, a PCIe modem driver registered
(() => {
	let dev = {
		'/sys/bus/pci/devices/0000:01:00.0/class': '0x0d4000\n', '/sys/bus/pci/devices/0000:01:00.0/vendor': '0x105b\n',
		'/sys/bus/pci/devices/0000:01:00.0/device': '0xe0ab\n',
		'/sys/bus/pci/devices/0000:00:1c.0/class': '0x060400\n',
		'/sys/bus/pci/devices/0000:02:00.0/class': '0x0d4000\n',
	};
	let fx = (drivers, bound) => ({
		glob: (p) => (p == '/sys/bus/pci/devices/*') ? [ '/sys/bus/pci/devices/0000:00:1c.0',
			'/sys/bus/pci/devices/0000:01:00.0', '/sys/bus/pci/devices/0000:02:00.0' ] : [],
		read: (p) => dev[p],
		readlink: (p) => (index(bound, p) >= 0) ? '../../../bus/pci/drivers/mhi-pci-generic' : null,
		access: (p) => index(drivers, p) >= 0,
	});
	eq(discovery.pci_unbound_modems(fx([ '/sys/bus/pci/drivers/mhi-pci-generic' ], [ '/sys/bus/pci/devices/0000:02:00.0/driver' ])),
		[ { bdf: '0000:01:00.0', id: '105b:e0ab' } ], 'pci_unbound_modems: the unbound cellular function, not the bridge or a bound one');
	eq(discovery.pci_unbound_modems(fx([], [])), [], 'pci_unbound_modems: no PCIe modem driver registered -> none (an unsupported modem)');
})();

done('test_discovery');
