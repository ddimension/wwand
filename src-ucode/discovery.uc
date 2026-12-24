// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — sysfs device discovery + control-type detection (target-side).
//
// A modem is matched by one of: explicit cdc control-device path, parent
// netdev name, or stable USB path. From there we decide HOW the modem is
// controlled:
//
//   qmi   — a cdc-wdm control device bound to qmi_wwan
//   mbim  — a cdc-wdm control device bound to cdc_mbim
//   ncm   — NO cdc-wdm; a cdc_ncm/cdc_ether/rndis_host datapath netdev driven
//           over an AT tty (the AT port is the control channel)
//   ppp   — NO cdc-wdm and NO data netdev; only serial/ACM ports. Such a modem
//           has to be mode-switched to a richer usbnet mode before wwand can
//           manage it (daemon.uc drives that one-time switch).
//
// Everything here is host-testable: sysfs access goes through an injected `fx`
// (glob/readlink/lsdir/access/read); default_fx() wraps the real fs module.

'use strict';

import { glob, readlink, lsdir, access, open, realpath } from 'fs';
import * as atcmd from 'wwand.atcmd';
import * as qmit from 'wwand_io';

// datapath drivers that mean "no rich control protocol — driven over AT"
// Drivers whose control is AT rather than a rich protocol. `huawei_cdc_ncm` is
// a CDC-NCM driver that ALSO registers a cdc-wdm node (it includes both
// cdc_ncm.h and cdc-wdm.h; kernel drivers/net/usb/huawei_cdc_ncm.c) — so the
// presence of a cdc-wdm says nothing about the protocol on its own, and reading
// the driver is the only honest answer. Field-reported 2026-08-30: without this
// entry the device fell through to the old qmi guess and got CTL SYNC.
const NCM_DRIVERS = {
	cdc_ncm: true, cdc_ether: true, rndis_host: true, huawei_cdc_ncm: true,
};

// does this driver's control channel carry AT rather than a rich protocol?
// (the NCM_DRIVERS table, shared with protocol_of)
export function is_at_driver(drv)
{
	return NCM_DRIVERS[drv] ?? false;
};

// fs-backed effects; tests inject a fake object with the same method shape.
export function default_fx()
{
	return {
		glob:     (...p) => glob(...p),
		readlink: (p) => readlink(p),
		realpath: (p) => realpath(p),
		lsdir:    (p) => lsdir(p),
		access:   (p) => access(p) == true,
		// { link_id, parentdev } of a wwan-framework link, or null (wwand_io
		// wwan_info; absent from an older .so)
		wwan_info: (n) => (type(qmit.wwan_info) == 'function') ? qmit.wwan_info(n) : null,
		// one QRTR name-server lookup: [ { service, instance, node, port } ],
		// or null when the address family is missing (no qrtr in the kernel)
		qrtr_servers: (ms) => {
			let h = qmit.qrtr_open?.();

			if (!h)
				return null;

			let list = h.qdiscover(ms);

			h.close();

			return list;
		},
		read:     (p) => {
			let f = open(p, 'r');

			if (!f)
				return null;

			let data = f.read('all');
			f.close();

			return data;
		},
	};
};

function basename(p)
{
	return (p != null) ? substr(p, rindex(p, '/') + 1) : null;
}

// bound driver of a cdc-wdm control device (accepts a bare name or /dev/... path)
export function driver_of(cdc_name, fx)
{
	fx = fx ?? default_fx();

	let name = basename(cdc_name);
	let drv = fx.readlink(sprintf('/sys/class/usbmisc/%s/device/driver', name));

	return drv ? basename(drv) : null;
};

// map a kernel wwan-framework control port (wwan0qmi0 / wwan0mbim0) to its
// control protocol via /sys/class/wwan/<name>/type. 'qmi' | 'mbim' | null.
function wwan_port_protocol(name, fx)
{
	let type = uc(trim(sprintf('%s', fx.read(sprintf('/sys/class/wwan/%s/type', name)) ?? '')));

	return (type == 'QMI') ? 'qmi' : (type == 'MBIM') ? 'mbim' : null;
}

// Quectel's vendor pcie_mhi driver predates the kernel wwan class. It exposes
// its control character devices through /sys/class/mhi_uci_q instead, named
// "mhi_" + the channel name + the controller index — the index only from the
// SECOND controller on (mhi_uci.c:752-761 in 1.3.8, :766-774 in 1.6.0). The
// channel names are fixed in its table: "QMI0" and "MBIM" (mhi_init.c:
// 1790-1794, both versions; checked 2026-10-05). So controller 0 gives
// mhi_QMI0 / mhi_MBIM, controller 1 gives mhi_QMI01 / mhi_MBIM1 — the digits
// after the channel name are the controller, and a trailing "0" of "QMI0" is
// not one.
const MHI_UCI_CONTROL = /^mhi_(QMI0|MBIM)([0-9]*)$/;

// { protocol, controller } for a vendor MHI control-port name, else null
export function mhi_uci_control(name)
{
	let m = match(name ?? '', MHI_UCI_CONTROL);

	if (!m)
		return null;

	return { protocol: (m[1] == 'MBIM') ? 'mbim' : 'qmi',
	         controller: length(m[2]) ? +m[2] : 0 };
};

function legacy_mhi_protocol(name)
{
	return mhi_uci_control(name)?.protocol;
}

// A vendor fork of qmi_wwan speaks QMI just the same: Quectel ships qmi_wwan_q
// (the driver our wwand-datapath-rmnet_nss add-on exists for), and the family
// keeps growing. Matching the prefix rather than a fixed list matters now that
// an unrecognised driver REFUSES the modem instead of falling back to a guess —
// a missing name used to cost nothing and now costs the whole modem.
function is_qmi_driver(drv)
{
	return drv == 'qmi_wwan' || substr(drv ?? '', 0, 9) == 'qmi_wwan_';
}

// control protocol of a modem control DEVICE, or null if unknown.
export function protocol_of(device, fx)
{
	fx = fx ?? default_fx();

	// kernel wwan-framework control node (PCIe/MHI, some USB): the bound driver
	// is mhi-pci-generic / wwan, NOT qmi_wwan/cdc_mbim, so the protocol lives in
	// the port type file, not the driver. (Without this an MBIM-only MHI modem
	// like the RM520N on PCIe wrongly falls through to the qmi default and the
	// daemon runs QMI CTL SYNC against an MBIM port -> sync timeout.)
	let base = basename(sprintf('%s', device ?? ''));
	let legacy = legacy_mhi_protocol(base);

	if (legacy)
		return legacy;

	if (substr(base, 0, 4) == 'wwan') {
		let p = wwan_port_protocol(base, fx);

		if (p)
			return p;
	}

	let drv = driver_of(device, fx);

	if (is_qmi_driver(drv))
		return 'qmi';

	if (drv == 'cdc_mbim')
		return 'mbim';

	// cdc_ncm / cdc_ether: no rich control protocol — driven over AT (NCM).
	// rndis_host is the RNDIS variant of the same AT-controlled datapath.
	if (NCM_DRIVERS[drv])
		return 'ncm';

	return null;
};

// bound driver of a datapath netdev (basename of /sys/class/net/<n>/device/driver)
export function netdev_driver(netdev, fx)
{
	fx = fx ?? default_fx();

	if (!netdev)
		return null;

	let drv = fx.readlink(sprintf('/sys/class/net/%s/device/driver', netdev));

	return drv ? basename(drv) : null;
};

// control classification by NETDEV driver — this is how an NCM modem (which has
// no cdc-wdm) is recognised. qmi_wwan/cdc_mbim netdevs still resolve their
// control through the cdc-wdm (protocol_of); only the NCM drivers are terminal.
export function control_of_netdev(netdev, fx)
{
	let drv = netdev_driver(netdev, fx);

	if (is_qmi_driver(drv))
		return 'qmi';

	if (drv == 'cdc_mbim')
		return 'mbim';

	if (NCM_DRIVERS[drv])
		return 'ncm';

	return null;
};

// '/dev/cdc-wdm0' -> 'wwan0'
export function netdev_for_device(device, fx)
{
	fx = fx ?? default_fx();

	let name = basename(device);

	// the vendor MHI data netdev is "rmnet_mhi" + the CONTROLLER index
	// (mhi_netdev_quectel.c:2669-2670 in 1.3.8, :2667 in 1.6.0) — the same
	// index the control port carries, for QMI and MBIM alike
	let mhi = mhi_uci_control(name);

	if (mhi) {
		let netdev = sprintf('rmnet_mhi%d', mhi.controller);

		if (fx.access(sprintf('/sys/class/net/%s', netdev)))
			return netdev;
	}

	// USB cdc-wdm: the datapath netdev is a sibling under the same USB interface
	let nets = fx.lsdir(sprintf('/sys/class/usbmisc/%s/device/net', name));

	if (length(nets ?? []))
		return nets[0];

	// kernel wwan-framework control node (PCIe/MHI): the data netdev sits under
	// the SAME wwan device as the control port — e.g. wwan0mbim0 and the wwan0
	// netdev both resolve to .../mhiN/wwan/wwan0. Match the netdev whose device
	// path equals the control port's. (HW-confirmed on a T99W175/DELL X55 on
	// mhi-pci-generic: without this the MBIM datapath had no netdev and netifd
	// failed to claim the interface -> DEVICE_CLAIM_FAILED.)
	if (substr(name, 0, 4) == 'wwan') {
		let devdir = fx.realpath(sprintf('/sys/class/wwan/%s/device', name));

		// ONE wwan device can carry several netdevs: its default link and the
		// session links the `wwan` datapath creates (netlink.uc
		// setup_wwan_links), which take the stable names. The parent is the
		// default link, which the kernel reports as link id 0 (wwand_io
		// wwan_info). Taking the first in name order picked a session link
		// once they were named wwand0/wwims. Without the helper the lowest
		// ifindex stands in: the driver registers the default link at probe,
		// before any session link can exist.
		if (devdir) {
			let best = null, best_idx = null;

			for (let path in (fx.glob('/sys/class/net/*') ?? [])) {
				let nd = basename(path);

				if (fx.realpath(sprintf('/sys/class/net/%s/device', nd)) != devdir)
					continue;

				if (fx.wwan_info?.(nd)?.link_id === 0)
					return nd;

				let idx = fx.read ? +trim(fx.read(sprintf('/sys/class/net/%s/ifindex', nd)) ?? '') : 0;

				if (best == null || (idx > 0 && (best_idx == null || idx < best_idx))) {
					best = nd;
					best_idx = (idx > 0) ? idx : null;
				}
			}

			if (best)
				return best;
		}

		// mhi_net does NOT hang its netdev off the wwan device: the control
		// ports live at .../mhiN/wwan/wwanN while the data channels are
		// siblings at .../mhiN/mhiN_IP_HW0 (hardware-accelerated) and
		// .../mhiN_IP_SW0 (software path). So widen the search to the shared
		// mhiN parent and take the hardware channel. (Quectel RM520N-GL on a
		// BPi-R4: exact-match found nothing and the QMI datapath was skipped.)
		let m = devdir ? match(devdir, /^(.*\/mhi[0-9]+)(\/|$)/) : null;

		if (m) {
			let root = m[1], fallback = null;

			for (let path in (fx.glob('/sys/class/net/*') ?? [])) {
				let nd = basename(path);
				let rp = fx.realpath(sprintf('/sys/class/net/%s/device', nd));

				if (!rp || substr(rp, 0, length(root) + 1) != root + '/')
					continue;

				if (match(rp, /_IP_HW[0-9]+$/))
					return nd;

				fallback = fallback ?? nd;
			}

			if (fallback)
				return fallback;
		}
	}

	return null;
};

// 'wwan0' -> '/dev/cdc-wdm0'
export function device_for_netdev(netdev, fx)
{
	fx = fx ?? default_fx();

	let paths = fx.glob(sprintf('/sys/class/net/%s/device/usbmisc/cdc-wdm*', netdev),
	                    sprintf('/sys/class/net/%s/lower_*/device/usbmisc/cdc-wdm*', netdev));

	if (!length(paths ?? []))
		return null;

	return sprintf('/dev/%s', basename(paths[0]));
};

// cdc-wdm interface basename -> its USB device id ('3-1', '1-1.2', …) or null.
// The `device` symlink of a cdc-wdm points at the USB *interface* (…/3-1:1.4);
// the parent USB device (…/3-1) carries the iSerial. Strip the ':<cfg>.<if>'.
export function usb_device_of(name, fx)
{
	fx = fx ?? default_fx();

	let dev = fx.readlink(sprintf('/sys/class/usbmisc/%s/device', name));

	if (dev == null)
		return null;

	let m = match(basename(dev), /^([0-9]+-[0-9.]+):/);

	return m ? m[1] : null;
};

// The QMI/MBIM cdc-wdm on the SAME USB device as an NCM-driver netdev
// (basename, 'cdc-wdm0'), or null — also null when `netdev` is not an NCM
// datapath at all. One modem can expose an ECM/RNDIS function beside its QMI
// one: the ZTE MF286DMODULE (19d2:1485) has qmi_wwan on if5 (qmi_wwan.c:1329,
// 6.18.41) and its reporter saw the same modem listed a second time as NCM
// (ddimension/wwand#4, 2026-12-24). That netdev is not a second modem, and the
// AT-driven NCM path is the weaker way to drive it — the same ranking
// preferred_wwan_port applies to a wwan device's ports. A huawei_cdc_ncm wdm is
// the NCM modem's own AT channel (protocol 'ncm'), so it never counts here.
export function rich_control_sibling(netdev, fx)
{
	fx = fx ?? default_fx();

	if (!netdev || !NCM_DRIVERS[netdev_driver(netdev, fx)])
		return null;

	let dev = fx.readlink(sprintf('/sys/class/net/%s/device', netdev));
	let m = dev ? match(basename(dev), /^([0-9]+-[0-9.]+):/) : null;

	if (!m)
		return null;

	for (let path in (fx.glob('/sys/class/usbmisc/cdc-wdm*') ?? [])) {
		let name = basename(path);

		if (usb_device_of(name, fx) != m[1])
			continue;

		let proto = protocol_of(sprintf('/dev/%s', name), fx);

		if (proto == 'qmi' || proto == 'mbim')
			return name;
	}

	return null;
};

// wireless-style stable device path (same convention as `wifi-device option
// path`): the modem's physical device path relative to /sys/devices — anchored
// at the controller, valid across enumeration order and across USB/PCIe/MHI.
// `class_link` is a /sys/class/.../device link; for a USB function the resolved
// INTERFACE dir (…/3-1:1.4) has its trailing interface component dropped so the
// path names the USB *device* (…/usb3/3-1). null when unresolvable.
// A device claim made by a FOREIGN proto handler, normalised to the same shape
// sysfs_path_of() returns (and that wwand stores in `option path`), so the two
// can be compared at all. The stock handlers use two different spellings:
//
//   uqmi / umbim  `option devpath`  an ABSOLUTE sysfs path, used directly as a
//                                   glob base: "$devpath"/usbmisc/cdc-wdm*
//   wwan.sh       `option bus`      a USB bus id, looked up under
//                                   /sys/bus/usb/devices/<bus>
//
// Returns null for anything that does not resolve under /sys/devices — an
// unresolvable claim must not silently match every modem.
export function claim_path(raw, fx)
{
	if (raw == null || trim(raw) == '')
		return null;

	fx = fx ?? default_fx();

	let p = trim(raw);

	// no leading slash -> a bus id rather than a path
	if (substr(p, 0, 1) != '/')
		p = sprintf('/sys/bus/usb/devices/%s', p);

	// resolve the symlink when the device is present; fall back to the literal
	// spelling so a claim on absent hardware still blocks by text
	let real = (fx.realpath ? fx.realpath(p) : null) ?? p;
	let m = match(real, /^\/sys\/devices\/(.+)$/);

	if (!m)
		return null;

	let out = replace(m[1], /\/+$/, '');
	let parts = split(out, '/');

	// same interface-component trim as sysfs_path_of, so ".../3-1:1.4" and
	// ".../3-1" name the same USB device
	if (match(parts[-1], /^[0-9]+-[0-9.]+:[0-9.]+$/))
		out = join('/', slice(parts, 0, length(parts) - 1));

	return (out != '') ? out : null;
};

// do two hardware paths name the same device? A claim on a USB device also
// covers its functions (and vice versa), so a component-boundary prefix match
// in EITHER direction counts — `.../usb1/1-1` and `.../usb1/1-1/1-1.2` are the
// same physical modem seen at different depths.
export function same_hw_path(a, b)
{
	if (a == null || b == null || a == '' || b == '')
		return false;

	if (a == b)
		return true;

	let pa = split(a, '/'), pb = split(b, '/');
	let n = (length(pa) < length(pb)) ? length(pa) : length(pb);

	for (let i = 0; i < n; i++)
		if (pa[i] != pb[i])
			return false;

	// Common prefix, one deeper. That is only the SAME hardware if the extra
	// component is part of the same device -- an MHI/PCI child, say. A USB
	// device id ("1-1.2" under "1-1") is NOT: "1-1" is then a hub port and
	// "1-1.2" a separate modem hanging off it, so treating them as one made a
	// foreign claim on either blocklist the other, and wwand refused a modem
	// nobody had claimed.
	//
	// The interface case this prefix rule was written for is already handled
	// before we get here: both claim_path() and sysfs_path_of() trim the
	// ":<config>.<interface>" component, so a claim on "1-1:1.4" and one on
	// "1-1" arrive as the same string and match exactly.
	let deeper = (length(pa) > length(pb)) ? pa[n] : ((length(pb) > length(pa)) ? pb[n] : null);

	if (deeper != null && match(deeper, /^[0-9]+-[0-9]+(\.[0-9]+)*$/))
		return false;

	return true;
};

export function sysfs_path_of(class_link, fx)
{
	fx = fx ?? default_fx();

	let real = fx.realpath ? fx.realpath(class_link) : null;

	if (real == null)
		return null;

	let p = replace(real, /^\/sys\/devices\//, '');

	if (p == real)
		return null;

	let parts = split(p, '/');

	if (match(parts[-1], /^[0-9]+-[0-9.]+:[0-9.]+$/))
		p = join('/', slice(parts, 0, length(parts) - 1));

	return p;
};

// The bus a modem's control device hangs on, for the reset handling that
// depends on it (hwops.firmware_reset_strands):
//   { bus: 'usb', path: '1-1.3' }
//   { bus: 'pci', bdf: '0000:04:00.0', driver: 'mtk_t7xx', reset_method: [ 'bus' ] }
// or null when the device is unknown. Read while the device is PRESENT: a USB
// modem that vanished has no sysfs left to read.
//
// A USB modem sits below a PCI device too — its xHCI controller — so the walk
// goes from the device UPWARD and the first bus device it meets decides; a
// walk from the root would call every USB modem a PCI one and judge it by its
// host controller.
//
// `reset_method` is the PCI core's own list (pci.c, 6.18.55). It names `acpi`
// exactly when the device's ACPI node has `_RST` (pci_dev_acpi_reset,
// pci-acpi.c:960-966, 6.18.55) — the device-level reset mtk_t7xx's FLDR path
// calls. Its PLDR path calls `MRST._RST`, which this list cannot show.
export function attachment(device, fx)
{
	fx = fx ?? default_fx();

	let name = basename(device ?? '');

	if (!name)
		return null;

	let link = sprintf('/sys/class/usbmisc/%s/device', name);

	if (fx.readlink(link) == null)
		link = sprintf('/sys/class/wwan/%s/device', name);

	let real = fx.realpath ? fx.realpath(link) : null;

	if (real == null)
		return null;

	let parts = split(real, '/');

	for (let i = length(parts) - 1; i > 0; i--) {
		let c = parts[i];

		if (match(c, /^[0-9]+-[0-9]+(\.[0-9]+)*$/))
			return { bus: 'usb', path: c };

		if (match(c, /^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9]$/)) {
			let dir = join('/', slice(parts, 0, i + 1));
			let rm = trim(fx.read(dir + '/reset_method') ?? '');

			return {
				bus: 'pci',
				bdf: c,
				driver: basename(fx.readlink(dir + '/driver')),
				reset_method: (rm != '') ? split(rm, ' ') : [],
			};
		}
	}

	return null;
};

// PCI modems whose driver probe failed: functions of class 0x0d40xx (a
// cellular controller, pci_ids.h PCI_CLASS_WIRELESS_* 0x0d, subclass 0x40;
// the T99W175 and the FM350-GL report 0x0d4000) with no driver bound, while
// a PCIe modem driver IS registered (mhi-pci-generic, mtk_t7xx) — without
// one, an unbound modem is just an unsupported one. Such a function stays
// on the bus with nothing to tell wwand it exists: no control port appears,
// no hotplug follows. [ { bdf, id } ] (id 'vvvv:dddd'), [] when none.
//
// The measured case: a modem powered on while it was already listed (the HP
// EliteBook's slot power cycle) is probed within milliseconds, reads all
// ones ("BHI offset: 0xffffffff is out of range", "failed to prepare MHI
// controller") and is left without a driver; once it has booted, a remove
// and a rescan probe it fine (T99W175, OpenWrt r0-6896c32 / 6.18.64,
// 2026-12-03). hwops.pci_reprobe_tick acts on this list.
const PCI_MODEM_DRIVERS = [ 'mhi-pci-generic', 'mtk_t7xx' ];

export function pci_unbound_modems(fx)
{
	fx = fx ?? default_fx();

	if (!length(filter(PCI_MODEM_DRIVERS, (d) => fx.access('/sys/bus/pci/drivers/' + d))))
		return [];

	let out = [];

	for (let dir in fx.glob('/sys/bus/pci/devices/*') ?? []) {
		if (!match(trim(fx.read(dir + '/class') ?? ''), /^0x0d40/))
			continue;

		if (fx.readlink(dir + '/driver') != null)
			continue;

		let hex = (f) => replace(trim(fx.read(dir + '/' + f) ?? ''), /^0x/, '');

		push(out, { bdf: basename(dir), id: sprintf('%s:%s', hex('vendor'), hex('device')) });
	}

	return out;
};

// /dev node ('/dev/cdc-wdm0', '/dev/wwan0qmi0', a bare basename) -> the
// wireless-style stable anchor for `option path`: the short USB id for a
// usbmisc control node ('1-1.3.4'), the full sysfs path for a wwan-framework
// control port, null when unresolvable (the caller keeps the raw device then).
// Used by the migration so a modem is anchored on hardware, not on an
// enumeration-order-dependent /dev node.
export function path_of_device(dev, fx)
{
	fx = fx ?? default_fx();

	let name = substr(dev ?? '', rindex(dev ?? '', '/') + 1);

	if (name == '')
		return null;

	// cdc-wdm (QMI/MBIM control and the huawei_cdc_ncm AT channel)
	if (fx.readlink(sprintf('/sys/class/usbmisc/%s/device', name)) != null)
		return usb_device_of(name, fx);

	// wwan-framework control ports (PCIe/MHI)
	if (fx.readlink(sprintf('/sys/class/wwan/%s/device', name)) != null)
		return sysfs_path_of(sprintf('/sys/class/wwan/%s/device', name), fx);

	return null;
};

// does the candidate's full sysfs path (relative to /sys/devices) fall under
// the configured wireless-style path? Exact device dir or any parent (a user
// may pin just the controller/port prefix).
function full_path_matches(cfg_path, cand_path)
{
	if (cand_path == null)
		return false;

	return cand_path == cfg_path ||
	       substr(cand_path, 0, length(cfg_path) + 1) == cfg_path + '/';
};

// USB device id ('3-1') -> its iSerial string (trimmed) or null.
export function usb_serial_of(usbid, fx)
{
	fx = fx ?? default_fx();

	if (!usbid)
		return null;

	let s = fx.read(sprintf('/sys/bus/usb/devices/%s/serial', usbid));

	return (s != null) ? trim(s) : null;
};

// USB vendor identity for a discovered device: the numeric ids the kernel
// matches drivers on, plus the manufacturer string when the device carries one.
//
// Asked for on ddimension/wwand#11 and #10, and it earns its place on a
// multi-modem box: with two sticks the netdev names and /dev nodes shuffle
// between boots, while `12d1:1506` does not — it is the one field that says
// WHICH modem a `present` entry is without cross-referencing sysfs by hand.
//
// Every part is optional. A composite behind a hub, a driver that exports no
// manufacturer string, a path that vanished between listing and reading: each
// yields null rather than dropping the entry.
export function usb_vendor_of(usbid, fx)
{
	fx = fx ?? default_fx();

	if (!usbid)
		return { vendor_id: null, product_id: null, manufacturer: null };

	let rd = (a) => {
		let v = fx.read(sprintf('/sys/bus/usb/devices/%s/%s', usbid, a));

		return (v != null && length(trim(v))) ? trim(v) : null;
	};

	return {
		vendor_id: rd('idVendor'),
		product_id: rd('idProduct'),
		manufacturer: rd('manufacturer'),
	};
};

// USB iSerial -> '/dev/cdc-wdmX' | null. Matches ONLY when exactly one physical
// USB device carries that serial (several cdc-wdm nodes on the *same* modem are
// fine — grouped by USB device); an empty/duplicated serial across two modems is
// ambiguous and returns null so the caller falls back to a topological anchor.
export function device_for_serial(serial, fx)
{
	fx = fx ?? default_fx();

	if (serial == null || serial == '')
		return null;

	let byusb = {};   // usbid -> first matching /dev/cdc-wdmX

	for (let path in (fx.glob('/sys/class/usbmisc/cdc-wdm*') ?? [])) {
		let name = basename(path);
		let usbid = usb_device_of(name, fx);

		if (usbid == null || usb_serial_of(usbid, fx) != serial)
			continue;

		if (byusb[usbid] == null)
			byusb[usbid] = sprintf('/dev/%s', name);
	}

	let ids = keys(byusb);

	return (length(ids) == 1) ? byusb[ids[0]] : null;
};

// kernel `wwan` framework control ports (PCIe/MHI, and some USB modems): the
// class dir holds one device per port — wwanXqmiN / wwanXmbimN / wwanXatN — with
// the char device at /dev/<name> and the port type in the `type` file
// ("QMI"/"MBIM"/"AT"/"QCDM"/…). Returns the QMI/MBIM CONTROL ports only (AT is
// resolved separately by atcmd.find_mhi_at). [ { name, protocol } ].
function wwan_control_ports(fx)
{
	let out = [];

	for (let path in (fx.glob('/sys/class/wwan/*') ?? [])) {
		let name = basename(path);
		let proto = wwan_port_protocol(name, fx);

		if (proto)
			push(out, { name: name, protocol: proto });
	}

	return out;
}

// Pick the control port to bind on a kernel-`wwan` modem. One modem exposes
// SEVERAL ports on the same wwan device — an MHI board shows wwan0qcdm0,
// wwan0mbim0 and wwan0qmi0 — and the kernel attaches them in its own order, so
// whichever hotplug fires first is not a choice, it is an accident. Observed on
// a BPi-R4: mbim attached before qmi, and first-come binding took the weaker
// channel.
//
// QMI wins over MBIM: it is the backend wwand drives natively, while the MBIM
// path tunnels QMI over it anyway. qcdm never appears here — it is a diagnostic
// port and wwan_port_protocol() only reports qmi/mbim.
//
// Ports are grouped by the `wwanN` prefix the kernel builds the names from, so
// a second modem (wwan1*) is never considered a sibling of the first.
// The sibling control port of a given protocol on the SAME kernel-wwan device.
// A PCIe/MHI modem publishes QMI, MBIM and QCDM as separate nodes of one
// device, so a QMI-driven modem can still reach the MBIM channel — which is
// where Quectel's AT pipe lives (see atcmd_mbim.uc). Returns null for a USB
// modem: there is no wwan device to have siblings on.
export function wwan_sibling_port(name, protocol, fx)
{
	fx = fx ?? default_fx();

	let base = basename(name ?? '');
	let m = match(base, /^(wwan[0-9]+)/);

	if (!m)
		return null;

	for (let p in wwan_control_ports(fx)) {
		if (p.name == base)
			continue;

		if (substr(p.name, 0, length(m[1])) == m[1] && p.protocol == protocol)
			return sprintf('/dev/%s', p.name);
	}

	return null;
};

// A sibling port of the same kernel-`wwan` device by its raw `type` file, for
// the port kinds wwan_port_protocol() deliberately does not report. The only
// caller today is diag resolution ('QCDM'): wwan_control_ports() filters to
// QMI/MBIM on purpose (a qcdm node must never be picked as a CONTROL port —
// the comment on preferred_wwan_port() below says why), so a second, narrower
// lookup is cheaper than loosening that filter and re-filtering everywhere.
//
// `type` values come from the kernel's wwan_port_types[].name —
// "AT", "MBIM", "QMI", "QCDM", "FIREHOSE", "XMMRPC", "FASTBOOT", "ADB", "MIPC"
// (drivers/net/wwan/wwan_core.c:305-344, 6.18.41), and the node name carries
// the matching .devsuf (wwan0qcdm0). mhi_wwan_ctrl maps the MHI "DIAG" channel
// to WWAN_PORT_QCDM (mhi_wwan_ctrl.c:264, 6.18.41).
// Matched case-insensitively.
// Returns '/dev/<node>' or null.
export function wwan_port_by_type(name, wanted, fx)
{
	fx = fx ?? default_fx();

	let m = match(basename(name ?? ''), /^(wwan[0-9]+)/);

	if (!m)
		return null;

	let want = uc(wanted ?? '');

	for (let path in sort(fx.glob('/sys/class/wwan/*') ?? [])) {
		let node = basename(path);

		if (substr(node, 0, length(m[1])) != m[1])
			continue;

		let t = uc(trim(sprintf('%s', fx.read(sprintf('/sys/class/wwan/%s/type', node)) ?? '')));

		if (t == want)
			return sprintf('/dev/%s', node);
	}

	return null;
};

export function preferred_wwan_port(name, fx)
{
	fx = fx ?? default_fx();

	let m = match(name ?? '', /^(wwan[0-9]+)/);

	if (!m)
		return name;

	let best = null;

	for (let p in wwan_control_ports(fx)) {
		if (substr(p.name, 0, length(m[1])) != m[1])
			continue;

		if (p.protocol == 'qmi')
			return p.name;          // nothing outranks it

		if (p.protocol == 'mbim' && !best)
			best = p.name;
	}

	return best ?? name;
};

// enumerate the modem control devices physically present now — cdc-wdm nodes
// (qmi/mbim), wwan-framework control ports (PCIe/MHI) and NCM datapath netdevs —
// each with USB id and iSerial read pre-open from sysfs. Powers the LuCI
// "detected modems" picker. IMEI is NOT read here (needs opening the modem); the
// daemon fills it in for managed modems.
export function list_present(fx)
{
	fx = fx ?? default_fx();

	let out = [];

	for (let path in (fx.glob('/sys/class/usbmisc/cdc-wdm*') ?? [])) {
		let name = basename(path);
		let usbid = usb_device_of(name, fx);

		push(out, {
			kind: 'cdc-wdm',
			device: sprintf('/dev/%s', name),
			protocol: protocol_of(sprintf('/dev/%s', name), fx),
			usb_path: usbid,
			path: sysfs_path_of(sprintf('/sys/class/usbmisc/%s/device', name), fx),
			serial: usb_serial_of(usbid, fx),
			...usb_vendor_of(usbid, fx),
		});
	}

	// PCIe/MHI (and some USB) modems expose QMI/MBIM over the kernel wwan
	// framework instead of a cdc-wdm node. No pre-open iSerial for MHI/PCIe —
	// identity is read after opening the modem (the post-open gate).
	for (let p in wwan_control_ports(fx)) {
		push(out, {
			kind: 'wwan',
			device: sprintf('/dev/%s', p.name),
			protocol: p.protocol,
			path: sysfs_path_of(sprintf('/sys/class/wwan/%s/device', p.name), fx),
			serial: null,
			// PCIe/MHI has no USB identity to read. The keys are still present
			// and null: a consumer that switches on `kind` to know which fields
			// exist is a consumer that breaks on the next transport.
			vendor_id: null, product_id: null, manufacturer: null,
		});
	}

	// Legacy Quectel PCIe/MHI control ports. These are not members of the
	// kernel wwan class, but they carry the same QMI/MBIM protocols.
	for (let path in (fx.glob('/sys/class/mhi_uci_q/mhi_QMI*',
	                         '/sys/class/mhi_uci_q/mhi_MBIM*') ?? [])) {
		let name = basename(path);
		let proto = legacy_mhi_protocol(name);

		if (!proto)
			continue;

		push(out, {
			kind: 'mhi-uci',
			device: sprintf('/dev/%s', name),
			protocol: proto,
			path: sysfs_path_of(path, fx),
			serial: null,
			vendor_id: null, product_id: null, manufacturer: null,
		});
	}

	// an NCM netdev beside a QMI/MBIM cdc-wdm of the same USB device is that
	// modem again, listed above (rich_control_sibling)
	for (let path in (fx.glob('/sys/class/net/*') ?? [])) {
		let netdev = basename(path);

		if (!NCM_DRIVERS[netdev_driver(netdev, fx)] || rich_control_sibling(netdev, fx))
			continue;

		let dev = fx.readlink(sprintf('/sys/class/net/%s/device', netdev));
		let m = dev ? match(basename(dev), /^([0-9]+-[0-9.]+):/) : null;
		let usbid = m ? m[1] : null;

		push(out, {
			kind: 'ncm',
			netdev: netdev,
			protocol: 'ncm',
			usb_path: usbid,
			path: sysfs_path_of(sprintf('/sys/class/net/%s/device', netdev), fx),
			serial: usb_serial_of(usbid, fx),
			...usb_vendor_of(usbid, fx),
		});
	}

	return out;
};

// IMEI digits that identify a device (TAC+serial, 14) — drops the check digit /
// IMEISV software-version. Local to discovery so this layer keeps no upward
// dependency on modem_common (which has the same helper for the post-open gate).
function imei14(s)
{
	return substr(replace(sprintf('%s', s ?? ''), /[^0-9]/g, ''), 0, 14);
}

// Some modems publish their IMEI AS the USB iSerial → `option imei` can match
// PRE-OPEN like `serial`. Matches only when a present modem's iSerial normalises
// to the same 14 IMEI digits, both full 14 (so a short vendor serial or the dummy
// '0123456789ABCDEF' never false-hits). Others fall through to the post-open gate.
export function device_for_imei(imei, fx)
{
	fx = fx ?? default_fx();

	let want = imei14(imei);

	if (length(want) < 14)
		return null;

	let byusb = {};

	for (let path in (fx.glob('/sys/class/usbmisc/cdc-wdm*') ?? [])) {
		let name = basename(path);
		let usbid = usb_device_of(name, fx);

		if (usbid == null || imei14(usb_serial_of(usbid, fx)) != want)
			continue;

		if (byusb[usbid] == null)
			byusb[usbid] = sprintf('/dev/%s', name);
	}

	let ids = keys(byusb);

	return (length(ids) == 1) ? byusb[ids[0]] : null;
};

// NCM counterpart of device_for_imei (IMEI published as the iSerial), matched on
// the datapath netdev's USB parent.
export function ncm_netdev_for_imei(imei, fx)
{
	fx = fx ?? default_fx();

	let want = imei14(imei);

	if (length(want) < 14)
		return null;

	let byusb = {};

	for (let path in (fx.glob('/sys/class/net/*') ?? [])) {
		let netdev = basename(path);

		if (!NCM_DRIVERS[netdev_driver(netdev, fx)])
			continue;

		let dev = fx.readlink(sprintf('/sys/class/net/%s/device', netdev));
		let m = dev ? match(basename(dev), /^([0-9]+-[0-9.]+):/) : null;
		let usbid = m ? m[1] : null;

		if (usbid == null || imei14(usb_serial_of(usbid, fx)) != want)
			continue;

		if (byusb[usbid] == null)
			byusb[usbid] = netdev;
	}

	let ids = keys(byusb);

	return (length(ids) == 1) ? byusb[ids[0]] : null;
};

// path -> '/dev/cdc-wdmX' | null. Accepts BOTH forms: the bare USB id
// ('1-1.2', legacy) and the wireless-style full sysfs path
// ('platform/…/usb3/3-1', works for PCIe/MHI too — recognized by a '/').
export function device_for_usb_path(usb_path, fx)
{
	fx = fx ?? default_fx();

	let full = index(usb_path, '/') >= 0;

	for (let path in (fx.glob('/sys/class/usbmisc/cdc-wdm*') ?? [])) {
		let name = basename(path);
		let link = sprintf('/sys/class/usbmisc/%s/device', name);

		if (full) {
			if (full_path_matches(usb_path, sysfs_path_of(link, fx)))
				return sprintf('/dev/%s', name);

			continue;
		}

		let dev = fx.readlink(link);

		if (dev == null)
			continue;

		// devpath looks like ../../../1-1.2:1.4 — match the usb device part.
		// return the cdc-wdm regardless of driver (qmi_wwan or cdc_mbim); the
		// mode is determined later when the device is opened/probed
		if (index(dev, sprintf('/%s:', usb_path)) >= 0 || index(dev, sprintf('/%s/', usb_path)) >= 0)
			return sprintf('/dev/%s', name);
	}

	// PCIe/MHI (and some USB): the wwan-framework control node. MHI uses the full
	// sysfs-path form; the bare-id form is matched too for USB wwan modems.
	// A modem that publishes BOTH a QMI and an MBIM port gets the QMI one, the
	// same rule preferred_wwan_port() applies to hotplug — and here it is not a
	// matter of taste: the kernel's qcom-sdx55m profile (Dell RM500Q-GL) carries
	// its data on IP_HW0 for mhi_net and has no IP_HW0_MBIM channel
	// (pci_generic.c:308-322, Linux 6.18.55), so an MBIM session there connects
	// and moves no packets (HW-observed on the J3455, 2026-12-13). Taking the
	// first port in glob order picked wwan1mbim0, which sorts before wwan1qmi0.
	let mbim_hit = null;

	for (let p in wwan_control_ports(fx)) {
		let link = sprintf('/sys/class/wwan/%s/device', p.name);
		let hit = false;

		if (full) {
			hit = full_path_matches(usb_path, sysfs_path_of(link, fx));
		}
		else {
			let dev = fx.readlink(link);

			hit = dev != null &&
			      (index(dev, sprintf('/%s:', usb_path)) >= 0 || index(dev, sprintf('/%s/', usb_path)) >= 0);
		}

		if (!hit)
			continue;

		if (p.protocol == 'qmi')
			return sprintf('/dev/%s', p.name);

		mbim_hit ??= sprintf('/dev/%s', p.name);
	}

	if (mbim_hit)
		return mbim_hit;

	// Quectel's vendor MHI stack uses the older mhi_uci_q class instead of the
	// kernel wwan class. Match its stable full sysfs path the same way.
	for (let path in (fx.glob('/sys/class/mhi_uci_q/mhi_QMI*',
	                         '/sys/class/mhi_uci_q/mhi_MBIM*') ?? [])) {
		let name = basename(path);

		if (full && full_path_matches(usb_path, sysfs_path_of(path, fx)))
			return sprintf('/dev/%s', name);
	}

	return null;
};

// scan the interfaces of a USB device for a cdc_ncm/cdc_ether/rndis datapath
// netdev (an NCM modem exposes no cdc-wdm, so this is the only way to find it
// from a usb_path). '1-1.2' -> 'wwan0' | null
export function ncm_netdev_for_usb_path(usb_path, fx)
{
	fx = fx ?? default_fx();

	let full = index(usb_path, '/') >= 0;

	for (let path in (fx.glob('/sys/class/net/*') ?? [])) {
		let netdev = basename(path);

		if (!NCM_DRIVERS[netdev_driver(netdev, fx)])
			continue;

		let link = sprintf('/sys/class/net/%s/device', netdev);

		if (full) {
			if (full_path_matches(usb_path, sysfs_path_of(link, fx)))
				return netdev;

			continue;
		}

		let dev = fx.readlink(link);

		if (dev == null)
			continue;

		if (index(dev, sprintf('/%s:', usb_path)) >= 0 || index(dev, sprintf('/%s/', usb_path)) >= 0)
			return netdev;
	}

	return null;
};

// USB iSerial -> an NCM datapath netdev (no cdc-wdm), matched on the netdev's
// USB parent. Unique physical match only, like device_for_serial.
export function ncm_netdev_for_serial(serial, fx)
{
	fx = fx ?? default_fx();

	if (serial == null || serial == '')
		return null;

	let byusb = {};

	for (let path in (fx.glob('/sys/class/net/*') ?? [])) {
		let netdev = basename(path);

		if (!NCM_DRIVERS[netdev_driver(netdev, fx)])
			continue;

		let dev = fx.readlink(sprintf('/sys/class/net/%s/device', netdev));

		if (dev == null)
			continue;

		let m = match(basename(dev), /^([0-9]+-[0-9.]+):/);
		let usbid = m ? m[1] : null;

		if (usbid == null || usb_serial_of(usbid, fx) != serial)
			continue;

		if (byusb[usbid] == null)
			byusb[usbid] = netdev;
	}

	let ids = keys(byusb);

	return (length(ids) == 1) ? byusb[ids[0]] : null;
};

// the AT port on the same USB device as an NCM datapath netdev. Reuses the
// atcmd port table/heuristic against the netdev's USB parent (device/..).
export function tty_for_netdev(fx, netdev, override)
{
	if (override != null && override != '')
		return override;

	if (!netdev)
		return null;

	return atcmd.find_tty(fx, null, null, sprintf('/sys/class/net/%s/device/..', netdev));
};

// the AT/serial port on a bare USB device (PPP-only: no netdev to anchor to)
export function tty_for_usb_path(fx, usb_path, override)
{
	if (override != null && override != '')
		return override;

	if (!usb_path)
		return null;

	// full wireless-style path vs bare USB id (see device_for_usb_path)
	let base = (index(usb_path, '/') >= 0)
		? sprintf('/sys/devices/%s', usb_path)
		: sprintf('/sys/bus/usb/devices/%s', usb_path);

	return atcmd.find_tty(fx, null, null, base);
};

// enumerate EVERY manageable modem on the host: cdc-wdm control devices AND
// NCM datapath netdevs (which have no cdc-wdm). Shapes:
//   { device: '/dev/cdc-wdmN', protocol: 'qmi'|'mbim' }
//   { netdev: 'wwanN', protocol: 'ncm', tty: '/dev/ttyUSBn'|null }
export function list_devices(fx)
{
	fx = fx ?? default_fx();

	let found = [];

	for (let path in (fx.glob('/sys/class/usbmisc/cdc-wdm*') ?? [])) {
		let name = basename(path);
		let proto = protocol_of(name, fx);

		if (proto)
			push(found, { device: sprintf('/dev/%s', name), protocol: proto });
	}

	for (let path in (fx.glob('/sys/class/mhi_uci_q/mhi_QMI*',
	                         '/sys/class/mhi_uci_q/mhi_MBIM*') ?? [])) {
		let name = basename(path);
		let proto = legacy_mhi_protocol(name);

		if (proto)
			push(found, { device: sprintf('/dev/%s', name), protocol: proto });
	}

	// NCM modems: a cdc_ncm/cdc_ether/rndis_host netdev. These drivers never
	// back a cdc-wdm themselves, but the same USB device can carry a QMI/MBIM
	// one beside them; that modem is already listed above (rich_control_sibling).
	for (let path in (fx.glob('/sys/class/net/*') ?? [])) {
		let netdev = basename(path);

		if (!NCM_DRIVERS[netdev_driver(netdev, fx)] || rich_control_sibling(netdev, fx))
			continue;

		push(found, {
			netdev: netdev,
			protocol: 'ncm',
			tty: tty_for_netdev(fx, netdev, null),
		});
	}

	return found;
};

// resolve a modem config to its cdc-wdm control device (null for NCM/PPP modems,
// which have none — the caller falls back to the netdev/tty).
export function resolve_modem_device(cfg, fx)
{
	fx = fx ?? default_fx();

	// stable identity first: a pinned USB iSerial follows the modem across
	// re-enumeration and port changes. Unique physical match only; an absent or
	// ambiguous serial falls through to the topological anchors below.
	if (cfg.serial) {
		let dev = device_for_serial(cfg.serial, fx);

		if (dev)
			return dev;
	}

	// a pinned IMEI is normally verified post-open, but modems that publish their
	// IMEI as the iSerial can be matched pre-open here too — same effect as serial.
	if (cfg.imei) {
		let dev = device_for_imei(cfg.imei, fx);

		if (dev)
			return dev;
	}

	// a control node is ALWAYS an absolute /dev path — only then does an existing
	// `device` resolve to itself. (Guarding on the leading '/' matters: a bare
	// netdev name like 'wwan0' can spuriously pass fx.access depending on the
	// daemon's cwd, which would make the daemon try to open "wwan0" as a device.)
	if (cfg.device && substr(cfg.device, 0, 1) == '/' && fx.access(cfg.device))
		return cfg.device;

	// a `device` that is NOT an absolute /dev node is a netdev name
	// (wwan0 / wwan0mN) — resolve it like `netdev`, so `option device 'wwan0'`
	// works (mirrors how the compat layer reads an interface `device`). The
	// parent netdev carries the cdc-wdm, so strip any mux suffix first.
	if (cfg.device && substr(cfg.device, 0, 1) != '/') {
		let base = match(cfg.device, /^(wwan[0-9]+)(m[0-9]+)?$/);
		let dev = device_for_netdev(base ? base[1] : cfg.device, fx);

		if (dev)
			return dev;
	}

	if (cfg.netdev)
		return device_for_netdev(cfg.netdev, fx);

	if (cfg.usb_path)
		return device_for_usb_path(cfg.usb_path, fx);

	return null;
};

export function resolve_netdev(cfg, device, fx)
{
	if (cfg.netdev)
		return cfg.netdev;

	return device ? netdev_for_device(device, fx) : null;
};

// The central "how is this modem controlled" decision. Returns
//   { protocol, device, netdev, tty }
// or null when nothing is present yet (wait for hotplug). An explicit config
// `protocol` pin overrides the auto-detected protocol (device/netdev/tty are
// still resolved). Decision order:
//   1. a cdc-wdm control device (cfg.device/netdev/usb_path) -> qmi|mbim by
//      driver; netdev = its net; tty resolved later from the device.
//   2. else a cdc_ncm/cdc_ether/rndis netdev (cfg.netdev, or scan the usb_path's
//      interfaces) -> ncm; device = null; tty = the AT port on the same USB dev.
//   3. else only a serial/ACM port -> ppp (mode-switch candidate).
//   4. else null.
export function resolve_control(cfg, fx)
{
	fx = fx ?? default_fx();

	let pin = (cfg.protocol != null && cfg.protocol != 'auto') ? cfg.protocol : null;

	// 1. cdc-wdm control device present?
	let device = resolve_modem_device(cfg, fx);

	// NO fallback protocol. An unrecognised driver means we do not KNOW what
	// this device speaks, and until 1.6.0 that answered 'qmi' — so an unknown
	// cdc-wdm silently became a QMI modem, wwand demanded the wwand-qmi package
	// and then ran CTL SYNC at a device that does not speak QMI. Every request
	// timed out, the protocol-error counter climbed, and the recovery ladder
	// eventually power-cycled a modem that was never broken (field report,
	// 2026-08-30). `option protocol` pins it by hand; the driver is carried
	// along so the refusal can name it.
	let unidentified = null;

	if (device) {
		let detected = protocol_of(device, fx);
		let proto = pin ?? detected;

		if (proto != null)
			return {
				protocol: proto,
				unknown: false,
				// The pin and the driver DISAGREE, and this names what the
				// driver said. It is not an error — pinning exists precisely to
				// override a wrong reading — but it does mean a second opinion
				// is on record, and callers that treat "the modem answered" as
				// proof of the chosen protocol must not accept an answer the
				// contradicted protocol could equally have produced. See
				// modem_ncm, where an AT port answers on QMI modems too.
				pinned_over: (pin != null && detected != null && detected != pin)
					? detected : null,
				driver: driver_of(device, fx),
				device: device,
				netdev: resolve_netdev(cfg, device, fx),
				tty: cfg.tty,
			};

		// An unidentifiable control node is not the end of the search. The
		// standalone cdc_wdm driver binds any CDC interface of subclass DMM —
		// "device management" — and the spec leaves the payload vendor-defined,
		// so the kernel name says nothing beyond "some management channel".
		// Such a device normally pairs that channel with a cdc_ncm/cdc_ether
		// netdev, which IS the answer: an AT-driven NCM modem, exactly what the
		// stock stack would make of it. So hold the unknown and let the netdev
		// branch below have its turn; it is returned only if nothing else fits.
		unidentified = {
			protocol: null,
			// nothing to contradict: the driver had no opinion (and a pin never
			// reaches here — it makes `proto` non-null and returns above)
			pinned_over: null,
			// explicit: "we looked and could not tell", as opposed to a caller
			// that simply never filled the field in. Only this flag refuses the
			// modem, so a hand-built control object keeps working.
			unknown: true,
			driver: driver_of(device, fx),
			device: device,
			netdev: resolve_netdev(cfg, device, fx),
			tty: cfg.tty,
		};
	}

	// 2. an NCM datapath netdev (no cdc-wdm)?
	let netdev = null;

	if (cfg.serial)
		netdev = ncm_netdev_for_serial(cfg.serial, fx);

	if (!netdev && cfg.imei)
		netdev = ncm_netdev_for_imei(cfg.imei, fx);

	if (!netdev && cfg.netdev && NCM_DRIVERS[netdev_driver(cfg.netdev, fx)])
		netdev = cfg.netdev;

	// the migrated network model stores a netdev-name in the modem `device`
	// (there is no /dev control node for NCM) — accept it here too, so a modem
	// whose `serial` anchor got lost (e.g. a config rewrite) still resolves
	if (!netdev && cfg.device && NCM_DRIVERS[netdev_driver(cfg.device, fx)])
		netdev = cfg.device;

	if (!netdev && cfg.usb_path)
		netdev = ncm_netdev_for_usb_path(cfg.usb_path, fx);

	// the netdev an unidentifiable control node pointed at, when that netdev is
	// one of the AT-driven kinds — the standalone-DM-channel case above
	if (!netdev && unidentified?.netdev &&
	    NCM_DRIVERS[netdev_driver(unidentified.netdev, fx)])
		netdev = unidentified.netdev;

	if (netdev) {
		return {
			protocol: pin ?? 'ncm',
			// this branch's own reading is 'ncm' — an AT-driven netdev — so a pin
			// to anything else contradicts it just as branch 1's does
			pinned_over: (pin != null && pin != 'ncm') ? 'ncm' : null,
			device: null,
			netdev: netdev,
			tty: tty_for_netdev(fx, netdev, cfg.tty),
		};
	}

	// 3. ONLY a serial/ACM port -> PPP (needs a usbnet mode switch first).
	// `unidentified` gates it because that precondition is the whole point: a
	// device that already exposes a management channel is not a mode-switch
	// candidate, whatever else it also has. Letting an unknown cdc-wdm reach
	// here would send AT switch commands at a modem that is merely unlisted —
	// worse than the qmi guess this all replaced, which at least spoke to the
	// control node. Refusal (below) is the honest outcome there.
	let tty = cfg.tty ? cfg.tty : (cfg.usb_path ? tty_for_usb_path(fx, cfg.usb_path) : null);

	if (tty && !unidentified) {
		return {
			protocol: pin ?? 'ppp',
			pinned_over: (pin != null && pin != 'ppp') ? 'ppp' : null,
			device: null,
			netdev: null,
			tty: tty,
		};
	}

	// 4. an unidentifiable control device and nothing else to go on: hand it
	// back so the daemon can refuse it BY NAME rather than reporting the modem
	// as merely absent. This is the only path that still answers `unknown`.
	if (unidentified)
		return unidentified;

	// 5. nothing present yet
	return null;
};

// --- QRTR (QMI over the Qualcomm IPC router, ddimension/wwand#46) -----------

// QMI DMS: every modem's QMI stack hosts it, so the node that serves it IS the
// modem. Other nodes on the same bus are the SoC's own (IPA, DPM, ...) and
// serve low-numbered services too; mapping theirs would shadow the modem's.
export const QRTR_SVC_DMS = 2;
export const QRTR_SVC_WDS = 1;

// The modem's node among the servers a lookup returned: `want` if it hosts
// DMS AND WDS, else the first node that does. null = no modem on the bus
// (yet) — NOT "any node", because a node without DMS answers no QMI wwand
// needs. WDS too, because a booting modem registers its services one by one
// and the QMI init reads the service list ONCE (GET_VERSION_INFO,
// modem_init_qmi.uc): a node caught with DMS but before WDS would be brought
// up without a data service. WDA is not required — not every modem has it —
// so a WDA that registers after WDS is still missed until the next init.
export function qrtr_pick_node(servers, want)
{
	let has = {};

	for (let s in (servers ?? []))
		if (s.service == QRTR_SVC_DMS || s.service == QRTR_SVC_WDS)
			(has[sprintf('%d', s.node)] ??= {})[sprintf('%d', s.service)] = true;

	let nodes = [];

	for (let s in (servers ?? []))
		if (has[sprintf('%d', s.node)]?.['2'] && has[sprintf('%d', s.node)]?.['1'] &&
		    index(nodes, s.node) < 0)
			push(nodes, s.node);

	if (want != null)
		return (index(nodes, want) >= 0) ? want : null;

	return length(nodes) ? nodes[0] : null;
};

// Is a QRTR modem there? The node, or null. The presence gate for
// `option device 'qrtr'`: QRTR has no hotplug event and no device node, so a
// modem still booting (services not registered yet) must read as ABSENT and
// be retried by the waiting tick, the way a missing cdc-wdm is — opening a hub
// then would fail every request, and those failures would climb the recovery
// ladder for a modem that is merely late. Blocks for at most `ms`; the name
// server answers in tens of milliseconds (its end-of-list marker ends it).
export function qrtr_probe(want, fx, ms)
{
	fx = fx ?? default_fx();

	return qrtr_pick_node(fx.qrtr_servers?.(ms ?? 300), want);
};

// Is the MHI channel driver of QRTR missing? true only on a box with an MHI
// bus (a PCIe modem) whose kernel has no `qcom_mhi_qrtr` driver registered —
// then no QMI service can ever reach the QRTR bus, and the wait note should
// say what to install rather than look like a modem still booting. The driver
// is not part of wwand-mhi: on some modems binding their IPCR channel stops
// direct QMI from answering (RM551E-GL, ddimension/openwrt-repo#7), so it is
// opt-in (kmod-qrtr-mhi). The name is the driver's (net/qrtr/mhi.c:220, 6.18.55).
export function qrtr_channel_missing(fx)
{
	fx = fx ?? default_fx();

	return fx.access('/sys/bus/mhi') && !fx.access('/sys/bus/mhi/drivers/qcom_mhi_qrtr');
};
