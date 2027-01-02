# Gotchas — things that look right and are not

Every entry here cost someone a debugging session, and every one of them looks
correct until it is checked against a source. That is the admission criterion:
this file is not for facts, it is for **beliefs that survive casual inspection
and are wrong**. A plain fact belongs in `reference.md` or `architecture.md`.

Each entry states the plausible belief, what is actually true, and **the evidence
that settles it** — a file and line someone can re-read, not an assertion. If you
find yourself writing "I think" or "presumably", you are not ready to add the
entry yet.

---

## Kernel / datapath

### rmnet flags are assigned when you set them
**Wrong.** `rmnet_changelink()` applies them MASKED:

```c
port->data_format &= ~flags->mask;
port->data_format |= flags->flags & flags->mask;
```

So a mask covering only the bits you want merely ADDS them. Correcting a link
from v5 to v1 with `mask == flags` leaves the v5 checksum bits standing and the
port goes on misparsing. Use a mask covering every format bit wwand owns
(`RMNET_FLAGS_MASK` in `netlink.uc`).

*Evidence:* `drivers/net/ethernet/qualcomm/rmnet/rmnet_config.c`, checked against
6.18.41. Note the create path differs: `rmnet_newlink()` starts from
`RMNET_FLAGS_INGRESS_DEAGGREGATION` and then applies the same masked update, so a
freshly created child and a corrected one are NOT bit-identical for a bit outside
the mask.

### An RTM_NEWLINK changelink only needs the attributes you want to change
**Wrong.** `rmnet_rtnl_validate()` runs on a change as well as on a create and
rejects a message without `IFLA_RMNET_MUX_ID` with `EINVAL` — the flags are never
reached. Send the MAP id the link CURRENTLY has (read it back with
`rmnet_mux_id`), never the config's: on the adopt path the two can disagree, and
a format correction must not remap a live channel.

### The QMAP flags belong to the mux child
**Wrong.** They live on the PARENT: one `port->data_format` per `real_dev`,
shared by every child. This is why a daemon restart that adopts children
inherits the previous run's format, and why correcting one child corrects them
all.

### `DAP_QMAPV5` is 8
**Wrong.** libqmi 1.38.0 has `QMAPV4 = 0x08` and `QMAPV5 = 0x09`. With 8 as
"v5" every v5 request asked for QMAP v4; the RG650E declined it, and the
fallback to plain QMAP was written down as a firmware quirk of that modem. It was
our bug.

*Evidence:* `src/libqmi-glib/qmi-enums-wda.h:78-82` (libqmi 1.38.0); the ladder
in `codec/schema/wda.uc` now spells all of v1..v5 so 5-means-v1 cannot be misread
again.

### A modem that ACKs SET_DATA_FORMAT has changed format
**Wrong while a data session is up.** The modem accepts the request and keeps
the old format; the downlink then goes silent before it even reaches the USB
parent, so it does not look like a demux problem. Every context on that modem
has to go down (`ifdown` is enough; a modem reset is the bigger hammer).

*Evidence:* HW-observed on the RG650E, 2026-08-30 — v5→v1 on a live session gave
`parent rx +0`; after `ifdown`/`ifup` the same configuration passed 4/4.

### An aggregation ratio below 1 means aggregation is off
**Wrong — it means the counters are not comparable.** Every parent frame carries
at least one child packet, so a mean below one is impossible. It happens when the
child is younger than its parent (any recreation) because these are lifetime
counters. Report nothing rather than a "0.00" that reads as a measurement.

### Never send CTL SYNC over the QMI-over-MBIM passthrough
It resets the modem's embedded QMI state and kills the live MBIM data session.
HW-proven on the EG06. Structurally blocked in `qmi_over_mbim.send`.

---

### A STOP_NETWORK that answered success has ended the session
**Not on every firmware.** A Sierra MC7710 (SWI9200X_03.05.29) acknowledges
the stop and keeps the LTE default bearer up: packet status still reads
`connected`, with the same address, and every later START_NETWORK goes
unanswered (newer firmware says NO_EFFECT) until a radio cycle. So a dial
asks GET_PACKET_SERVICE_STATUS first and adopts a running session (unmuxed,
alone on the modem), an unanswered dial still cycles the radio as the safety
net, and wwand never stops a live session for its own bookkeeping.

It is NOT client-ID exhaustion, though it looks like it: uqmi run beside wwand
reports "Failed to connect to service" because wwand reads the same cdc-wdm
and swallows uqmi's CTL answer — the modem had in fact allocated the CID.

*Evidence:* deborah-3, 2026-10-04 — with wwand stopped and uqmi alone, status
`connected` and the "stopped" address after the acknowledged stop; wwand's
CID log showed every release acknowledged and at most two WDS clients. Guarded
in `tests/test_context` ("adopt-running", "dial-when-idle") and
`tests/test_daemon` ("unanswered dial", "reset of a pending setup").

---

### A netdev's `device` link shows which bus the modem is on
**Only after resolving it.** The link the kernel writes is short and relative:
`../../../3-1:1.4` for a usbnet netdev, `../../../mhi0_IP_HW0` for an mhi_net
one. The USB interface token happens to be in the first; for MHI the link names
the MHI client device and nothing above it, so a `readlink` never shows the
PCI address — the netdev hangs off the MHI client, whose parent is the
controller, whose parent is the PCI function. `netlink.ep_type_number` read the
link text and so could not have recognised a real MHI modem as PCIe; its test
used a full path no kernel writes. Resolve the link (`realpath`) and match
that; keep the link text as a second candidate.

*Evidence:* `drivers/net/mhi_net.c:363` (SET_NETDEV_DEV on the MHI client),
`drivers/bus/mhi/host/init.c:1254-1260` (the parent chain), linux 6.18.41;
the usbnet short form HW-seen on the RG650E. Guarded in `tests/test_datapath`
("the link text alone cannot tell an MHI netdev's bus") (2026-10-04).

---

### A PCIe modem comes back by itself after `AT+CFUN=1,1`, like a USB one
**Not on every board.** A USB modem leaves the bus when it reboots and
enumerates again. A PCIe modem stays on the bus, and its driver has to bring the
function back. `mtk_t7xx` (Fibocom FM350-GL) does that with an ACPI reset,
`_RST` or `MRST._RST`, and on a desktop board with an M.2 adapter that fails: the
driver logs `_RST method not found`, `t7xx_mode` stays `reset`, the `/dev/wwan0*`
nodes stay and every write fails with ENODEV. And "just rescan it" is not the
cure it looks like: a PCI remove + rescan brought the modem back in two of six
tries (once at 60 s after the reboot, once at 108 s after an earlier rescan at
10 s) and failed at 8+50 s, 71+113 s, 170 s and 176 s — the driver stuck in
`reset` or the probe ending in `read poll timeout -110`. A bus reset and a
driver rebind failed as well. Each failure left the modem lost until the box
was power-cycled. So wwand's own reset paths do not reboot such a modem's
firmware; its reset is a radio cycle. Raw AT/QMI commands stay unfiltered.
`reset_method` in sysfs narrows the case down: it lists `acpi` exactly when the
device has `_RST`, the method the driver's FLDR path calls. It cannot show
`MRST._RST`, the PLDR path's.

*Evidence:* `drivers/net/wwan/t7xx/t7xx_modem_ops.c:195-210` (FLDR/PLDR through
ACPI), `drivers/pci/pci-acpi.c:960-966` (`acpi` = `_RST` present), linux
6.18.55; HW-measured on an ASRock J3455M with an FM350-GL
(81600.0000.00.29.23.06_GC, `reset_method` = `bus`), 2026-11-30. Handled by
`hwops.firmware_reset_strands` and `modem_mbim` `self.reset`; guarded in
`tests/test_modem_mbim` ("strands: …") and `tests/test_daemon`.

### A PCIe modem listed on the bus can still be one wwand never sees

When a slot is powered on while its card is already listed (the HP
EliteBook 850 G7's WWAN power cycle with the EC driver in the kernel), the
modem's driver probes it within milliseconds, before the card has booted:
it reads all ones, fails (`mhi-pci-generic`: "BHI offset: 0xffffffff is out
of range", "failed to prepare MHI controller", error -34) and leaves the
function without a driver (T99W175, OpenWrt r0-6896c32 / 6.18.64,
2026-12-03). No control port appears, so no hotplug reaches wwand, which
waits for a modem that is on the bus. A remove and a rescan once the card
is up probe it fine (up 6 s later there). wwand does exactly that for a
cellular-class PCI function without a driver, three times at most
(`hwops.uc` `pci_reprobe_tick`, `discovery.uc` `pci_unbound_modems`). It is
not the firmware-reset case above: there `mtk_t7xx` stays bound, and a
rescan rarely helped.

### An MHI modem stuck in its bootloader comes back with a power cycle
**Not on the HP EliteBook, and it needs no power cycle at all.** `mhi-pci-generic`
powers a device up only from PBL or mission mode, never from SBL
(`MHI_POWER_UP_CAPABLE`, `drivers/bus/mhi/host/internal.h:77`, 6.18.55). A PCI
reset of the T99W175 there (the PCI core tries the slot's ACPI `_RST` first, and
the driver's own recovery ends in `pci_try_reset_function()`) lets the modem
reach SBL before the power-up 3 s later, which is refused ("SECONDARY
BOOTLOADER is not a valid EE for power on"), and the modem stays in SBL: a
remove and rescan, a driver bind minutes later and a warm reboot all find it
there, and the EC power cycle of the slot (the board's `power_switch`) left it
off the bus entirely. What brought it back, three times out of three: the MHI
SoC reset request (bit 0 at BAR0 + 0xb0, `internal.h:15-16`) written while NO
driver was bound, and a probe 60 s later, which found it in mission mode. The
same SoC reset with the failed controller still bound (`/sys/bus/mhi/devices/mhi0/soc_reset`)
ended in SBL again. wwand does this itself (`hwops.uc` `pci_reprobe_tick`: a
bound function in SBL for 30 s is unbound; an unbound function that answers
as MHI gets the SoC reset before the remove and rescan), and holds the vanished-modem
power cycle off meanwhile (`hwops.uc` `pci_recovering`). An upstream patch that
admits SBL as the starting state ("bus: mhi: host: allow SBL as initial EE",
linux-arm-msm, 2023-05-30) was discussed but not merged.

*Evidence:* T99W175 (105b:e0ab) on the HP EliteBook 850 G7, OpenWrt r0-22c74e2
/ 6.18.66, 2026-12-04: `echo 1 > reset` → SBL in three runs; SoC reset bound →
SBL; SoC reset unbound + bind after 60 s → "Power on setup success", MBIM up;
wwand's own recovery: SBL at +0 s, released at +30 s, SoC reset, rescan at +90 s,
both interfaces CONNECTED at +105 s, no power cycle.

### A PCIe modem is switched off when the host shuts down
**Only if the platform can switch it, and on OpenWrt x86 that may not be the
case.** A USB modem loses its power with the port. A PCIe/M.2 modem is fed by
the board, and what cuts it is the platform's ACPI power resource for the slot
(`_OFF`), not the modem's driver: `mhi-pci-generic` only stops MHI and puts the
function into D3hot on shutdown, and MBIM's MS Host Shutdown (which wwand's init
script sends, `host_shutdown`) only tells the modem to save its state — the
power stays on either way. On an HP EliteBook 850 G7 the WWAN power resource
(`\_SB.PCI0.RP03.PXP_`) switches through the embedded controller, and OpenWrt's
x86 kernel is built without the EC driver: its `_OFF` then skips its whole body,
the EC bit that cuts the slot (EC RAM 0xEA bit 2) is never set, and the modem
runs on through `reboot` and `poweroff`. A modem that hung stays hung until the
EC itself is reset — on the EliteBook by holding the power button for 30 s.
The cure is a kernel with `CONFIG_ACPI_EC=y`, not anything wwand can send.

*Evidence:* `drivers/bus/mhi/host/pci_generic.c:1500-1504` (`mhi_pci_shutdown`),
linux 6.18.55; `# CONFIG_ACPI_EC is not set` in OpenWrt's
`target/linux/generic/config-6.18` with no x86 override, read 2026-11-14 on
SNAPSHOT r38189; HW-measured on the EliteBook with a Foxconn T99W175 that day
(EC region not registered, `PXP._ON`/`_OFF` without effect, the hung modem back
only after the 30-s power-off), and the 30-s press needed again after
shutdowns (user, 2026-12-03).

### MBIM sessions are 802.1q VLANs on the modem's netdev
**Only on `cdc_mbim`.** There the driver maps the VLAN id to the session id
(`drivers/net/usb/cdc_mbim.c`), and wwand's `vlan` datapath builds on that.
`mtk_t7xx` (FM350-GL) registers its netdevs `ARPHRD_NONE` and
`NETIF_F_VLAN_CHALLENGED`, and 8021q refuses them before it looks at any id:
`8021q: VLANs not supported on device` (`mhi_wwan_mbim` is `ARPHRD_RAWIP`, refused
by the same check). Its sessions are links of their own, created under the wwan
DEVICE (`IFLA_PARENT_DEV_NAME` + `IFLA_WWAN_LINK_ID`) — the `wwan` datapath. Two
more traps follow: the parent of such a modem is not "the netdev on the device"
once session links exist (it is link id 0), and the link id is the slot —
`t7xx` overwrites it when a second link takes an id in use.
`mhi_wwan_mbim` gets the same datapath, with one catch: its data-path
session is the link id plus a per-controller base, 112 for three Foxconn
SDX72 models (`mhi_wwan_mbim.c:98-105,567`, linux 6.18.55) — those stay on
the old path until the offset is modelled; and its wwan device hangs on the
MHI controller, whose IP_HW0_MBIM channel names the driver (`netlink.uc`
`wwan_driver`, `wwan_session_ok`).

*Evidence:* `net/8021q/vlan.c:133-136`, `drivers/net/wwan/t7xx/t7xx_netdev.c:235,251`,
`drivers/net/wwan/wwan_core.c:915-1000`, `t7xx_netdev.c:297-303`, linux 6.18.55; HW-seen on an FM350-GL,
2026-11-30 (VLAN ids 1 and 2 refused; a `type wwan linkid 1` link created).
Guarded in `tests/test_datapath` ("wwan: …").

### An MBIM modem scans for networks over MBIM
**Not while it is connected, and it may not need to.** `VISIBLE_PROVIDERS` is
allowed to answer `Busy` whenever a PDP context is active (Microsoft,
oid-wwan-visible-providers), and a Fibocom FM350-GL does, at once, for the
full and the restricted scan alike. Idle, its MBIM scan took 266 s — past
Microsoft's 200 s worst case — while `AT+COPS=?` answered in 55 s during a live
connection. ModemManager scans over AT first for the same reason and uses MBIM
only without an AT port (mm-broadband-modem-mbim.c, main 2c0ecd7). And a
`modem_mbim_raw` experiment cannot settle it: that path stops at 120 s, and an
MBIM answer after the timeout is dropped without a log line
(`mbim_client.uc` on_message).

*Evidence:* windows-driver-docs 7fd40ad (oid-wwan-visible-providers,
mb-miniport-driver-performance-requirements); HW-measured on the J3455 box,
FM350-GL 81600.0000.00.29.23.06_GC, 2026-12-01.

### A client id is enough to tell QMI clients apart
**Not on QRTR.** Over QMUX the client id is in every frame. Over QRTR there is
no QMUX header: a service tells its clients apart by the SOURCE (node, port) of
their datagrams, so one socket is one client whatever cid the hub hands out.
The first QRTR hub (#46) gave every client of a service one cid on one socket,
and passed its hardware test, because that test had one IPv4 session — wwand
runs several WDS clients at once (the modem's own, one per IP family and
attempt), and on one socket they share the modem-side session, IP family and
mux binding. One socket per emulated ALLOCATE_CID, as the kernel's own QMI
clients do (`net/qrtr/qmi_interface.c`, a socket per `qmi_handle`).

*Evidence:* `include/uapi/linux/qrtr.h` (no client field anywhere), linux
6.18.41; `context.uc` activate_family (a fresh WDS client per family and
attempt). Guarded in `tests/test_qmi_over_qrtr` ("...and a socket each")
(2026-10-04).

---

### `/sys/bus/usb/devices/$DEVPATH` addresses a USB interface
**Neither half of that is true, and both were believed at once** in the E182E
hotplug binder.

`/sys/bus/usb/devices/` holds only FLAT kobject names — `3-1`, `3-1:1.1` — as
symlinks into `/sys/devices`. A `$DEVPATH`-shaped path
(`platform/soc@0/.../usb3/3-1`) never appears there, so a guard built from
`${DEVPATH#/devices/}` matches nothing at all and falls through every time.

The obvious repair is wrong too: an interface is not a SIBLING of its device,
so `/sys$DEVPATH:1.1` does not exist either. It is a CHILD:

```
/sys/bus/usb/devices/3-1:1.1 -> /sys/devices/platform/.../usb3/3-1/3-1:1.1
                                                             ^^^^ inside 3-1
```

So the addressable forms are `/sys$DEVPATH/${DEVPATH##*/}:1.1` or the flat
`/sys/bus/usb/devices/${DEVPATH##*/}:1.1`.

Two more things a USB hotplug script has to know, both of which bit here:

- **`PRODUCT` is exported on interface uevents, not just the device one.**
  `usb_uevent()` handles `is_usb_interface(dev)` explicitly and emits `PRODUCT`
  from the parent device's descriptor. A `case "$PRODUCT"` match with no
  `DEVTYPE=usb_device` gate therefore fires once per interface on top of once
  for the device.
- **`new_id` is not idempotent.** `usb_store_new_id()` kzallocs a `usb_dynid`
  and `list_add_tail()`s it with no duplicate check, so every write appends
  another entry to the driver's list.

*Evidence:* `drivers/usb/core/driver.c` (6.18.41) for both kernel claims; the
sysfs shapes HW-checked on a MikroTik Chateau 5G, 2026-09-05. Guarded by
`tests/test_hotplug_e182e`, which asserts the path shapes separately from the
behaviour so a kernel layout change says which one moved (2026-09-05).

### Every OpenWrt build can install a source-specific IPv6 route
**No — it is a build option, and at least one in-tree target turns it off.**
The IPv6 default route the proto shim asks for carries a source prefix
(`default from <addr>/<plen> via <gw>`), which is what uqmi's `qmi.sh` builds
line for line. The kernel needs `CONFIG_IPV6_SUBTREES` for that, exposed as
`KERNEL_IPV6_SUBTREES` in `config/Config-kernel.in` and itself depending on
`IPV6_MULTIPLE_TABLES`. `target/linux/airoha/*/config-6.18` has
`# CONFIG_IPV6_SUBTREES is not set`.

Where it is off, netifd reports the route in `ubus call network.interface.X
status` and the kernel does not have it. Nothing logs an error, the interface
comes up, addresses are configured, and IPv6 has no default route. `ip -6 route
show table all` shows neither the default nor a `from` entry.

The escape hatch is `option sourcefilter '0'` on the interface (ModemManager's
name and semantics), which installs a plain default instead.

*Evidence:* HW-measured by a reporter on ImmortalWrt 25.12-SNAPSHOT,
mediatek/filogic (ddimension/wwand#8, 2026-09-06). Adding the default by hand
**with the gateway wwand reports** worked and pinged; the same route with a
`from` prefix was never installed; `option sourcefilter '0'` made netifd install
`default via … proto static` and IPv6 worked. So the gateway was fine and the
source filter was the whole problem. Note this hits **stock uqmi identically**
on such a build.

### An "UNTRUSTED signature" from the feed means the key is wrong
**Not on openwrt-25.12, where it usually means there is no signature to check.**
That branch signs the package INDEX and nothing else: `SIGN_EACH_PACKAGE` does
not exist in its `config/Config-build.in`, and its `include/package-pack.mk`
carries no `--sign` at all. Per-package signing arrived after 25.12 and lives
only on snapshot/master.

The practical consequence is only visible when you bypass the index:

- `apk add <name>=<version>` over a configured feed works on both branches —
  the index is signed on both, and a package listed in a trusted index is
  trusted by its hash.
- `apk add ./file.apk` works on snapshot and **always** fails on 25.12, for any
  feed including OpenWrt's own. `--allow-untrusted` is the normal answer there,
  not a symptom of a broken key.

*Evidence:* `apk verify` on one router, same keys, same apk 3.0.5 — the
snapshot build of a package says `OK`, the 25.12 build of the same package and
version says `UNTRUSTED signature` (2026-09-06). That looks exactly like a key
mismatch and is not one; the CI passes the same `PRIVATE_KEY` to every matrix
entry, and the difference is upstream capability. Diagnosed wrongly here first,
as "the 25.12 branch of the feed is unusable" — it is not.

## Telemetry / signal

### A value the serving-cell read provides can be filled in once and left alone
**Wrong wherever nothing else provides it — it then freezes for the life of the
session.** `fill_signal_from_serving()` fills a gap but does not overwrite, which
is correct while the family's own signal command owns the value and wrong when
there is no such command. A stale *good* reading is worse than none: a flat line
on the live graph reads as a stable link while the real value moves, and it is
the one fault a graph hides instead of showing.

Two telemetry families sit in that position. **MeiG** polls `AT+CESQ`, which
carries rsrp and rsrq and **no SINR field at all**, so its SINR can only ever
come from the `AT+MENG` serving read. **Quectel** polls
`AT+QRSRP?`/`QRSRQ?`/`QSINR?`, which is right until a module refuses all three
and `AT+QENG` becomes the only source (ddimension/wwand#19, EC200A). Huawei's
`^HCSQ?` carries the full set and keeps ownership unless it is itself retired;
Fibocom's signal step is `AT+CSQ` alone, so its serving read already owned the
block.

`refresh` therefore takes a **set of field names** as well as a boolean: MeiG
owns `snr` and nothing else, because its rsrp/rsrq from CESQ are real and better
left alone.

*Evidence:* driven against the real command formats — the modem reports SINR 20
then SINR 3, and the display stayed at 20 across both reads. Pinned in
`test_ncm` ("follows the modem down"); with ownership removed those two checks
fail and nothing else does.

### A vendor AT command that answers ERROR is harmless noise
**Wrong on a polling loop.** The telemetry loops ask 21 different vendor
commands, most specific to one manufacturer's AT set, and `atcmd` logs every
error at `warn` — deliberately, so a silent line-drop cannot hide a failure. An
unimplemented command on the fast loop therefore writes a warn line **per
second, forever**, and burns a serial round-trip each time on a port that has
other work. A Quectel EC200A on a RUT200 produced four of them per second and
drowned the log (ddimension/wwand#19).

A per-manufacturer gate cannot fix this, and the same report proves it: the
EC200A **is** a Quectel, and `AT+QENG="servingcell"` — gated on exactly that
manufacturer — works on it. The Q-command set is not one set; it varies by
module.

So `telemetry_at()` keeps a per-command memory: **three consecutive bare
`ERROR`s** retire a command for that AT channel, with one notice naming it. Read
the log that way — three warn lines then silence is the mechanism working, not
the modem recovering.

Three, and only a *bare* `ERROR`, for two reasons that are both mistakes already
made here:

- Retiring on the **first** error is how `AT^CHIPTEMP` was disabled for a whole
  session when the command *form* was wrong rather than the command absent
  (ddimension/wwand#12). Any success resets the count.
- `+CME ERROR: <n>` is a runtime condition (SIM not ready, no network) and a
  timeout may mean the port is wedged. Neither says the firmware lacks the
  command, and a bare ERROR on either side of one is **not** a streak — counting
  through them would retire on evidence that is not about the firmware at all.

Timeouts have their own, slower count. **Five timeouts of one command** retire
it too (`AT_RETIRE_SILENT_AFTER`), but a timeout only counts when the port
answered some *other* command since that one last went silent — an RG520N-EB
behind an MHI DUN bridge never answered `AT+QENG="servingcell"` while `AT+CSQ`
answered on the same port (ddimension/wwand#56). A separate telemetry port
(`at2`) that answers **nothing** for 20 consecutive commands
(`AT_PORT_DEAD_AFTER`) is closed instead, and telemetry falls back to the
control channel (ddimension/wwand#60); both are re-probed on the next modem
init.

The memory is cleared with the AT channel (`close_at`), so a re-open after a
protocol switch or a re-enumeration probes again from scratch.

### A cell lock is gone once you remove it from the config
**Wrong — nothing releases it.** `cell_lock_commands()` only ever emits a lock
when one is *configured*, so deleting `lock_4g` sends nothing and the modem stays
locked to whatever it was last given, searching for a cell that may not be there.
With `lock_persist` the lock is in modem NV and survives reboots and `AT+CFUN`
resets too: the config says "no lock", the hardware says "locked", and there is
no way to say otherwise short of AT by hand.

`cell_lock.sync` asks the modem and releases a lock the config does not
request, in whichever dialect the modem answers (`cell_lock.uc` `DIALECTS`,
QMI included); on the Quectel AT dialect a release is followed by `save_ctrl`
because the lock being cleared may have been persisted by an *earlier* config.
A QMI modem runs it from `config_check`; MBIM and NCM reach it through
`modem_common.run_at_init`.

*Evidence:* HW-found on an NR7101 pinned to EARFCN 1300 / PCI 246, a cell not
receivable at that site — permanent `"servingcell","SEARCH"`, `+CGATT: 0`,
unchanged by removing `lock_4g` and restarting. Releasing it attached within
seconds on EARFCN 6300, Telekom.de, rsrp -60 (2026-09-11).

## ucode

### `require()` shares module instances with the importer
**Wrong.** A plain script pulled in with `require()` gets its OWN copies of
everything it imports, so module-level mutable state — a registry, a cache — is
invisible across that boundary, and silently so. This is why the datapath
plug-ins RETURN their implementation instead of registering it.

### A module-level `export function f() {…}` can end with `}`
**Wrong on the OpenWrt parser.** It must end with `};` — the newer host-built
ucode is lenient, so `run_tests.sh` does NOT catch this. Sanity-import changed
modules on the target after deploying.

### `n == ''` tells an empty string from everything else
**Not for `0`.** ucode compares loosely, as JS does: `0 == ''` is true, so a
loop that skips empty names with `if (n == '') continue;` also skips the
integer 0. It dropped a BG96's NONE slots from its RAT acquisition order
(`[0,0,4,8]` went out as `[4,8]`, nas.uc `rat_order_ids`, HW-seen 2026-10-30).
Test the type when a value may be a number: `type(n) == 'string' && n == ''`.

### `\s` inside a bracket matches whitespace, as in JS
**Wrong.** ucode regexes are POSIX ERE. ucode translates `\s`, `\d`, `\w` OUTSIDE
a bracket expression, but inside one the backslash is literal, so `[:\s]` is
":", "\" or the letter "s": `match("+CREG ", /^\+?(CREG)[:\s]/)` is null, and
`"+CREGs"` matches (host ucode and ucode-2026.07.09~b885dd0f, NR7101,
2026-11-21). It sat unnoticed in atcmd.uc and modem_ncm.uc because real lines
carry the `:`. wwand-esim-transfer's cookie parser lost every cookie name with
an "s" in it, and a test named its cookie `SID`. Write the POSIX class:
`[:[:space:]]`, `[^=;[:space:]]`. `tools/check-ucode-pitfalls.py` fails on the
pattern.

### Self-referencing arrow functions work like in JS
**Wrong.** No hoisting: a `let` arrow that references itself (recursion,
reschedule) throws "Can't access lexical declaration before initialization" at
RUNTIME. Forward-declare: `let f; f = () => {…}`.

### ucode frees what refers to itself
**Not by default.** Reference counting frees the rest; a cycle needs the
collector, and the ucode CLI starts it only with `-g <interval>` (main.c
`vm->gc_interval`, default 0, ucode 2026.07.09). A forward-declared
`let f; f = () => … f() …` closure is such a cycle: in a loop of 20000,
`gc('count')` ends at 20006 without the collector and at 13 with it (host and
NR7101, 2026-12-28). In a daemon that is a leak for the lifetime of the
process: ~30 MB a day, until the NR7101 had 2 MB left (ddimension/wwand#111).
`main.uc run_daemon` runs a full `gc()` from a 60 s timer and `wwandctl
collectd` one per round; any other long-running ucode program needs the same.

**And not with `gc('start')`.** The started collector runs between any two
instructions. Under ucode 2026.12.13 on the Chateau the daemon died 10-90 s after
each start with it, without a message, while the same build with `gc()` from a
timer ran clean (2026-12-29). The NR7101 on ucode 2026.07.09 had run a day with
`gc('start', 0)` without a fault, so a test on one box proves nothing here.
Collect from a timer, where the event loop calls in with nothing on the stack.

### A one-shot `uloop.timer()` is freed once it fired
**Not before ucode 115d308a** ("uloop: release timers and handles once they are
finished", 2026-10-10). Every uloop timer holds a reference to itself while it
is registered, and until that commit only `cancel()` and `delete()` dropped it:
a timer that fired stayed allocated for good, with its callback closure and
everything that closure captured. `gc()` does not help, it is not a cycle.
ucode 2026.07.09, the openwrt-25.12 interpreter, lacks the fix. 20000 one-shot
timers took a test process from 1064 to 3360 kB there, and stayed flat at
1136 kB on 2026.12.13 and at 1108 -> 1148 kB on 2026.07.09 when the callback
cancelled its own timer (LTE3301-PLUS and LTE3301-M209, 2027-01-02). The daemon
grew 1-3 MB a day on every 25.12 box (ddimension/wwand#111).
Use `once()` from `wwand.timer`, which cancels the timer as it fires. A timer
that its own code rearms with `set()` is one reused object and stays on
`uloop.timer()`, marked `// rearmed:` on its line.
`tools/check-ucode-pitfalls.py` fails on an unmarked one.

### A string decoder that passes every test you have is a correct decoder
**Only for the inputs you tried, and ASCII is the trap.** `codec/mbim.uc`'s
`utf16le_decode` did `chr(c & 0xff)`, discarding the high byte of every UTF-16
code unit. ASCII survives that untouched, so every operator name, device name
and APN anyone had looked at came through perfectly — for months, across a full
wire-buffer test suite built from captures that were all ASCII.

It took a China Broadcasting SIM to show it (ddimension/wwand#8):

    中国广电  ->  U+4E2D U+56FD U+5E7F U+7535
              ->  chr(0x2D) chr(0xFD) chr(0x7F) chr(0x35)
              ->  "-ý\x7f5"   which reaches a terminal or a JSON reader as  -5

And it cost the reporter an extra round, because the reply told him the junk
name came from his modem: the mangling is indistinguishable from a modem
answering badly, and "the modem is lying" is the cheaper explanation to reach
for. Note `chr()` is byte-oriented in ucode — `chr(0x4E2D)` gives `0xff`, not a
character — so encoding needs the same care in reverse.

**Any codec test whose fixtures are all ASCII has not tested the codec.** Put
one multi-byte string in each direction.

---

## LuCI

### A `null` in an `E()` children array is skipped
**Not on openwrt-25.12, where it paints the word "null" into the page.** That
branch's `dom.append` tests the wrong thing:

    // openwrt-25.12, luci.js:1382
    else if (children !== null && children !== undefined)   // the ARRAY
        node.appendChild(document.createTextNode(`${children[i]}`));

    // master, after 7b02b9add
    else if (children[i] !== null && children[i] !== undefined)   // the MEMBER

`children` is the array and is always truthy, so every null MEMBER falls through
to `createTextNode(String(null))`. Fixed upstream on 2026-05-11 by `7b02b9add`
("luci-base: fix \"null\" text appearing in modal") and **not backported** — the
branches have diverged, so 25.12 still has it.

The consequence is that a conditional child written the obvious way —
`(function(){ if (!x) return null; return E(...); })()` inside a children array
— is invisible on master and prints `null` on the release users actually run.
Return `''` instead: an empty text node, invisible on both.

Found the expensive way (ddimension/luci-app-wwand#6): reported as "displays
null", answered once with an unrelated PLMN fix that was also real, retested,
still there — and only settled when the reporter sent a DOM-inspector shot
pinning the stray `#text` node inside the Cell lock section. Grepping our own
source for the visible string would never have found it; the string is LuCI's.


### Wrapping a widget from `renderWidget()` is harmless
**It is not, and the code comment that said so was wrong for weeks.** Returning
the super's node inside a container —

```js
return E('div', {}, [ node, hint ]);   // WRONG
```

— breaks `getUIElement()` for that option. It resolves with
`map.findElement('id', cbid)` and then `dom.findClassInstance(node)`, and
**findClassInstance walks UPWARDS** through `parentNode` until it finds a bound
class. An extra parent changes what that walk reaches, so the option resolves to
an instance that is not its widget. For a `form.Flag` the next thing that
happens is `Flag.formvalue()` calling `isChecked()` on it, which throws and
takes the whole modal save with it.

Append into the node instead:

```js
node.appendChild(hint);
return node;                            // RIGHT
```

*Evidence:* measured in the browser on OpenWrt 25.12-SNAPSHOT with
`luci-base 26.246.70755` — for the one wrapped option both
`cbid.network.wan.at2_external` and `widget.cbid.network.wan.at2_external`
resolved to an instance without `isChecked`, while every unwrapped flag on the
same form (`lowpower`, `location`, `defaultroute`, `peerdns`, …) resolved to a
`Checkbox` (ddimension/luci-app-wwand#3, 2026-09-06). A careful reading of
`getUIElement` had concluded the opposite, twice — it looks only at the id, and
the id does not move. The walk does.

### `E('td', {}, someString)` escapes the string
**Wrong — it renders it as MARKUP.** In `dom.append` a bare string child is
assigned through `innerHTML` (luci.js:1394-1396, checked 2026-09-10); only an ARRAY child becomes a
`createTextNode` (:1382-1383). So `E('td', {}, [ str ])` escapes and
`E('td', {}, str)` does not.

Anything the modem, the network, the SIM or a carrier profile supplied must go in
as an array. Wrapping an unsafe `E('span', {}, str)` inside a safe table helper
does not help: the string was assigned through that span's `innerHTML` before the
helper ever saw it.

---

## Release / packaging / tooling

### `git rev-parse v1.5.2` gives you the commit
**Wrong for an annotated tag** — it gives the tag OBJECT's sha. Pinning that as
`PKG_SOURCE_VERSION` produces a different tarball than the commit does and the
hash check fails, even though git peels the tag on checkout and the source tree
is identical. Use `git rev-parse v1.5.2^{commit}`.

### `scripts/update-hashes.sh` succeeded because it printed no error
**Check the Makefile actually changed.** It has an all-or-nothing gate: if ANY
package fails to fetch, it writes no Makefile at all and exits non-zero — so
unrelated packages failing means your hash was computed and discarded. And if you
pipe it (`| tail`), the exit status you see is the pipe's, not the script's.

### `apk upgrade <pkg>` upgrades that package
**Not reliably.** On two of the four test routers it reported success and
upgraded nothing, leaving a base package at r49 with its backends at r28 — a mix
that is not supportable. `apk add "<pkg>=<version>"` with the explicit version
works. Always read the installed versions back afterwards.

### A test router that cannot fetch packages means the build is not published
**Check the default route first.** A box whose WAN is the modem has no route at
all when that interface is administratively down, and apk then fails for EVERY
repository — including `downloads.openwrt.org`. That symptom was misread as "CI
has not built this architecture yet" on 2026-08-30; the build had been ready for
an hour.

### `tar cf - -C $STAGING . | ssh box 'tar xf - -C /'` only writes the files
**It writes the DIRECTORY it was told to archive, too — including `/`.** `tar`
stores an entry for `.` itself, carrying that directory's mode and ownership, and
extracting into `/` applies both to the root directory. A staging tree built with
`mktemp -d` is mode 0700 and owned by the developer's uid, so `/` becomes
`drwx------ 1000:1000`.

Root keeps working — it bypasses the permission check — so ssh, ping and the
running daemon all look healthy. Everything NOT running as root loses the ability
to traverse `/`: ubus clients cannot reach the socket, rpcd and the web interface
die, and `ubus list` answers "Failed to connect to ubus" while `pgrep ubusd`
shows it alive and sleeping with 30 open fds. Done on the Chateau, 2026-08-31.

**Naming the subtrees instead of `.` is NOT enough.** The entries `usr`, `etc`,
`lib`, `etc/init.d` carry their staging owner and mode the same way, and busybox
`tar` run as root applies them to the device's own directories: hwtest's
`stage.sh` did exactly that, and every test device ended up with `/usr`, `/etc`
and `/lib` owned by the developer's uid and mode 0775 (found 2026-10-30; a LuCI
deploy of `-C root usr` did the same that day). Pass `--owner=0 --group=0
--numeric-owner` AND strip group/other write from the staging tree (`chmod -R
go-w`), or extract somewhere that is not `/`; hwtest's `stage.sh` now checks its
own archive for both. Afterwards,
`find / -xdev \( -uid <yours> -o -gid <yours> \)` finds what was mis-owned; the
same trap applies to every earlier `-C <dir>` deploy in this repo's instructions,
which is why `/usr/share/ucode/wwand` had been owned by a foreign uid for weeks
without anyone noticing (mode 0775 there, so nothing broke).

### NSS offload is on once rmnet_nss is loaded and the children are adopted
**Two more things have to be true, and neither is visible from wwand.**

The vendor driver decides whether a child gets an NSS context ONCE, when it
creates it: `qmi_wwan_q` calls `nss_cb->nss_create(qmap_net)` in its USB probe.
Load `rmnet_nss` afterwards and the children exist, traffic flows, and every
packet goes through the CPU — nothing fails, the offload is simply absent.
wwand logs it at probe time because it cannot fix it: the answer was captured
before wwand saw the device. That is a property of the STOCK driver; turning the
single attempt into a bounded delayed-work retry removes the ordering
requirement entirely (kuncy7/aw1000-nss-builder carries such a patch for
quectel-qmi-wwan), but it is a kernel-module change and no wwand package can
apply it.

Second, on an NSS build the ECM has to accelerate raw-IP flows at all: the ECM
in the Julius EDMA tree no longer enables `ECM_INTERFACE_RAWIP_ENABLE`, so rmnet
flows are not accelerated unless it is turned back on. Reported from an
Arcadyan AW1000 (IPQ807x, RG500Q-EA), 2026-09-03.

So "rmnet_nss is loaded, the children are adopted, the link is up" is not the
same as "the datapath is offloaded", and the difference costs throughput
silently. Check the NSS side before concluding wwand is the problem.

### A vendor QMAP child is found by its name, or else by the parent's MAC
**Neither survives a wwand restart.** `qmi_wwan_q` names its children
`<parent>_<n>`, and wwand renames them to the context's `wwandN` on the first
start, so the second start finds no `_1` under any stem. The probe declined
there, `auto` fell through to a datapath that cannot serve that parent, and
every retry ended in `mux_backend_unavailable` (ddimension/wwand#78, AW1000 +
RG500Q-EA, 2026-11-04). The MAC was the fallback and is not an identity either:
stock Quectel copies the parent's address onto each child, while the XT-Martinez
variant adds the channel to the last octet (qmi_wwan_q.c:1375-1378), so an exact
compare refused the real child.

What does survive is the parent link. The driver registers each child with
`SET_NETDEV_DEV(qmap_net, &real_dev->dev)` (qmi_wwan_q.c:1361; `pcie_mhi`
does the same, mhi_netdev_quectel.c:1615), so `/sys/class/net/<child>/device`
points at the parent netdev, and kernfs builds that link from the current names
on every read (fs/kernfs/symlink.c:56-125, 6.18.41): it follows either rename.
Mainline rmnet and qmimux children set no parent, so the link is also what tells
the two apart. The MAC stays as the fallback when no link can be read, compared
on its first five octets.

### Upgrading luci-app-wwand makes browsers fetch the new JS
**No. The cache-busting token is luci-base's version, not the app's.** `luci.js`
appends `?v=${env.resource_version}` to every resource it loads — app views
included — and `resource_version` is the *luci-base* version
(`?v=26.239.42882~e60322b`). Upgrade only `luci-app-wwand` and that token does
not move, so a browser holding the old `view/wwand/modems.js` keeps serving it
under heuristic freshness and never asks the server, even though uhttpd has a new
ETag and Last-Modified for it.

The symptom is a page built from a MIX: old JS against a new daemon, new ACL and
new ubus surface. It presents as the app misbehaving — up to "cannot save any
change" — with nothing wrong on the box. Verified on the sponsor's WH3000 Pro
(2026-09-01) after an app-only r23 → r24 upgrade; the served file matched the
package byte for byte and every ubus method the page calls was granted.

Clearing `/tmp/luci-indexcache*` and `/tmp/luci-modulecache` does NOT help: those
are the server's own caches. The browser needs a hard reload (Ctrl-Shift-R) or a
site-data clear. So when someone reports odd LuCI behaviour right after a package
update, ask for that FIRST — before reading the JS for a bug that is not there.

### A test suite that prints "0 failures" ran all its checks
**Not if the chain died.** The scenario-driven suites run one scenario at a
time, each starting the next from its own completion. mockhub `die()`s on a
message no handler covers; that exception leaves the uloop callback, uloop.run()
returns early — and the summary still reads 0 failures, because no check ever
FAILED, they simply never ran. `test_modem` reported 83 of its 213 checks that
way, and the only visible symptom was a number nobody was comparing against
anything. The `die()` message itself never reached the output.

Every chained suite now asserts `current == length(scenarios)` after the loop
(test_context asserts its pump finished rather than running out of iterations).
When a suite's count drops, that is the first thing to check — and a new
scenario against a minimal-service mock is the usual cause, since base_handlers
carries only what most scenarios need.

### A basename `grep` proves a file is listed in a build or packaging list
**Wrong.** It also matches comments and prose. Use `tools/check-packaging.py`,
which parses the lists — and note that its first two versions had false positives
of their own, for the same reason in reverse (a `)` inside a comment, and a
pattern that ran past the end of a variable into the prose after it).

### A load-bearing test proves the guard is right
**No — it proves the guard and the test agree.** The cancellation guard in the
settings-refresh walk checked `err.error == 'cancelled'`, and its unit test
injected exactly that. The test passed, and it failed when the guard was removed,
so it looked like proof. But `context.uc`'s `fetch_settings` WRAPS the client
error as `{ stage: 'settings', err }`, so the guard never matched in production
and the test was describing an interface that does not exist (2026-08-31).

Reverting the fix to see the test go red is necessary and not sufficient. The
fixture also has to be the shape the real caller passes. When a callback is
reached through a wrapper, read the wrapper — do not infer the shape from the
guard you just wrote.

### `client.destroy()` is a quiet operation
**It is not: it fails every pending request SYNCHRONOUSLY, with the hub still
live.** So a callback that treats "error" as "carry on" issues its next request
on a client mid-destruction, and arms timers after teardown's cancellation pass
has already run. That is one bug class with many instances — a slot switch, an
NV profile write and a data-session START were all reachable this way. The
convention that works is a captured generation plus one `torn_down(err, client)`
helper, applied at once; fixing instances one at a time is how each fix came to
introduce the next hole (2026-08-30/31).

**The AT engine is different**, and worth knowing so it is not "fixed" too:
`atcmd.close()` cancels the timer, nulls the active command and clears the queue
WITHOUT invoking pending callbacks, so the AT chains cannot resume this way.

### INVALID_PROFILE means the profile index does not exist
**Not necessarily — on an old stack it means "I do not do profile WRITES".**
The Huawei E182E (Qualcomm 8200A, firmware 2009-11-13) answers every
`WDS MODIFY_PROFILE` with QMI protocol error 10, and then answers
`GET_PROFILE_SETTINGS` on that very index without complaint, one request later.
The index is real, readable and dial-able; only writing it is unimplemented.

wwand used to take the write's verdict as final and drop `3gpp-profile` from
START_NETWORK. The modem then failed the dial with call end reason 11 (internal
error) after ~36 s, every time. So the read now revokes the flag
(`context.uc` `check_pdp_type`): a profile that can be read exists
(HW-observed, sponsor box 2026-09-09).

### START_NETWORK's inline APN TLV is enough, so the profile write is optional
**It is not enough on such a modem — the APN has to actually be IN the context.**
This is the other half of the same bug, and the half that really kept the E182E
offline. With the correct APN passed inline and the correct profile index sent,
the dial still failed with reason 11; the modem's `AT+CGDCONT?` showed the index
still carrying the vendor preset (`internet`, for a SIM that needs
`internet.globe.com.ph`). Writing the APN over `AT+CGDCONT` into **the same index
the dial asks for** connected it immediately.

Hence the AT fallback in `context.uc` (`at_define_context`), which fires only
when QMI refused the write. Two things about it are load-bearing:
- **The cid must equal `profile.index`**, the number that goes to START_NETWORK
  as `profile_3gpp`. Defining cid 1 and dialling profile 2 looks correct in the
  log and never connects.
- **The AT reply is not the verdict.** This hardware answers so late that wwand
  books the answer as an unsolicited line and the send reports a timeout, while
  the write has landed — visible as `urc[at]: +CGDCONT: 1,...` carrying the new
  APN right after `AT+CGDCONT? -> error: timeout`. Gating the dial on that reply
  would throw away a write that worked.

### A stricter field pattern is the safe choice for a parser
**Not when the row is all-or-nothing.** `parse_gtccinfo` matched the whole
GTCCINFO row with one regex and skipped any line that did not match. The sinr
slot accepted `[0-9A-Fa-f]*`, so a row reading `-6` failed the match and was
dropped **entirely** — mcc, mnc, tac, cid, earfcn, pci, rsrp and rsrq went with
it, the serving cell stayed empty, and `fill_signal_from_serving` therefore left
`signal.lte` empty too. `registration.rat` was null for the same reason.

The failure mode is the inversion that makes it worth remembering: **sinr is
negative exactly when the cell is weak**, so the serving-cell block went blank
precisely in the situation its numbers are wanted for. On a healthy cell
everything parsed, which is why it survived so long. Field-observed on an
FM350-GL at RSRP -115 dBm (sponsor box, 2026-09-10):

    1,4,515,3,BF7E,0022F5D68,2460,251,,,-6,25,25,0

`numtok` had always accepted `/^-?[0-9]+$/` — only the row pattern refused, so
the value layer was never the problem. When one pattern gates a whole record,
every field it describes has to admit the full range that field can actually
carry; a slot that is too strict does not degrade that field, it deletes the
record.

### An empty signal panel means the modem is not registered
**It means we have no RSRP — a different claim, and often a false one.** The
status page drew signal only from `lte.rsrp` / `nr5g.rsrp` and otherwise printed
"no signal (modem not registered)", while the Serving cell panel beside it read
`registered` from the registration block for the same modem. Both were on screen
at once (sponsor box, 2026-09-10).

The generic `rssi` is the common floor and for some modems it is all there is:
the FM350-GL on NCM, the EG06 on native MBIM (`telemetry_mbim.uc:64`) and any
QMI modem camped on 2G/3G report it alone. Two of the three modems on that one
box hit the dead end, on two different backends. Registration is what the
registration block says (`fmt.regShort`); the absence of a measurement is not
evidence about it.

### `ip6ifaceid` is one option, so it is one mechanism
**It is two, because the kernel splits them, and one of them is refusable.**
An IPv6 address reaches a cellular interface by two entirely different routes,
and pinning the interface identifier means something different on each:

- the modem hands the address over the control protocol (QMI/MBIM/NCM) and wwand
  pushes it to netifd. Nothing in the kernel generated that address, so nothing
  in the kernel can influence it — the substitution happens in
  `context_common.apply_iface_id()` as the settings are assembled.
- the modem sends RAs and the kernel forms the address. Now the identifier is
  the kernel's, and only the kernel can set it.

For the second, `IFLA_INET6_TOKEN` is the mechanism and it beats everything else
(`addrconf_prefix_rcv()` checks it before stable-privacy and EUI-64,
addrconf.c:2911-2924, 6.18.41). Three things about it are easy to get wrong:

- **`addr_gen_mode` is not a substitute.** It selects eui64/none/stable/random,
  never a *chosen* identifier — and `stable_privacy` hashes
  `secret + prefix + perm_addr + dad_count` (addrconf.c:3389-3393, 6.18.41), so it moves with the
  prefix *and* with the MAC.
- **There is no sysctl for the token** (`/proc/sys/net/ipv6/conf/<if>/` has
  `addr_gen_mode` and `stable_secret`, no `token`), and ucode's `rtnl` module
  cannot encode it either — its `af_spec.inet6` table carries only `mode`,
  `flags`, `conf`. Hence the raw-netlink helper in `wwand_io.so`, for the same
  reason `IFLA_RMNET_FLAGS` lives there.
- **A raw-IP link cannot take one at all.** `inet6_set_iftoken()` rejects
  `IFF_NOARP` with "Device does not do neighbour discovery" (addrconf.c:5920, 6.18.41) —
  and every rmnet/raw-IP cellular link is `IFF_NOARP`. It also needs `accept_ra`
  on and router solicitations enabled. So on those modems the option only works
  through the control-protocol path, and the refusal has to be logged in those
  terms or it looks like a bug.

The ordering question — can the token be set before IPv6 is enabled on the link?
— was measured rather than reasoned: **yes**, it can be set while
`disable_ipv6` is still 1, it survives the 1→0 transition and it survives a link
down/up (netns against 6.18.41, 2026-09-10). The sysctl marks the `inet6_dev`
disabled, it does not destroy it. That is what lets wwand set the identifier
before the first RA can arrive. A re-enumerated netdev is a different matter: a
fresh `inet6_dev` starts with `token = in6addr_any` (addrconf.c:452, 6.18.41), so it must
be re-applied on every bring-up.

**And the default is empty, not `::1`.** netifd's own `ip6ifaceid` defaults to
`::1`; copying that would silently renumber every existing installation on
upgrade.

## Testing a LuCI change in a browser: the `?v=` is not the one you can see

Deploying a fixed `.js` to the router and reloading the page is **not** enough,
and checking the file over HTTP is not proof that the page is running it.

LuCI appends a cache-buster to every resource it loads —
`…/view/wwand/modems.js?v=26.249.67624~9aff465-1789158346`. The value is keyed
on the **LuCI build**, not on the file's mtime, so replacing the file on disk
does not change the URL and the browser keeps serving its cached copy until that
cache entry is evicted. It differs per box (242 and 245 carry three different
values between them), and a `<script src>` you can read from the document is
usually a *different* resource with a *different* value — which is the trap:

- fetching the unversioned URL succeeds, is uncached, returns the new file, and
  proves nothing;
- fetching a `?v=` guessed from some other `<script src>` also returns the new
  file, from a cache entry the page never reads;
- both look like confirmation, and the page keeps running the old code.

The reliable way is to ask what the page actually requested — in Claude-in-Chrome
that is `read_network_requests` with a url pattern — take that exact URL, refetch
it with `{cache:'reload'}`, and then hard-reload the page. Without the refetch a
hard reload alone was not enough either.

Measured twice on 2026-09-12: a status.js fix and a modems.js fix each looked
"not applied" on hardware and each turned out to be applied and cached. Neither
was a code defect. Budget the cache check **before** concluding a deployed change
does not work.

## A source `.uc` dropped into a bytecode tree kills the daemon, and imports fine first

`docs/STATUS.md` and the repo guide both warn that a production build ships the
ucode tree **precompiled**, and that a module file starting with a shebang is
bytecode while a source module starts with `// SPDX`. What they did not say is
what happens if you deploy a handful of source files over that tree, and how
convincingly it looks fine on the way there.

Measured on 2026-09-12, deploying six changed modules to a Chateau running the
packaged (bytecode) build:

- `ucode -L /usr/share/ucode -e 'import * as x from "wwand.<module>"'` **passed
  for every one of the six**, individually, on the target;
- the daemon then died on start with `Type error: left-hand side is not a
  function` and `exit_code: 254`, respawning every five seconds;
- the identical six files ran correctly on an NR7101 whose tree is all source.

So the per-module import check does not cover it — it proves the file parses,
not that the tree it joins is consistent. Two consequences worth planning
around:

- **Back up before you deploy.** `cd /usr/share/ucode/wwand && tar cf
  /root/uc-backup/vorher.tar <the files you are about to replace>` turns the
  recovery into one command. Restoring the bytecode and restarting brought the
  box back with both contexts connected.
- **Check what the target runs first**, per box, before deciding how to test:
  `head -c 20 /usr/share/ucode/wwand/<any>.uc`. `// SPDX` = source, safe to
  patch file-by-file. `#!/usr/bin/env ucode` = bytecode: test the change there
  through a package build, not a file drop.

## An MBIM modem answers a command it does not support
**Not every one: a Huawei ME906s IGNORES a command for a service it does not
list.** Firmware 11.617.00.00.11 (ZyXEL LTE3301, 2026-11-17) lists eleven
services in `DEVICE_SERVICES` — neither MS Basic Connect Extensions nor the QMI
passthrough among them — and sent nothing back, no status, no function error,
to the MBIMEx version query, a passthrough `GET_VERSION_INFO` and the LTE attach
configuration. Each sat until its timeout: 10 + 15 + 25 s of every bring-up, and
every timeout a vote on the recovery ladder against a channel that worked. The
RM520N-GL did the same to an unlisted vendor service (atcmd_mbim.uc `attach`),
so it is not one firmware's oddity. The list is mandatory Basic Connect and
every device answers it; `mbim_client` reads it after OPEN and refuses an
unlisted command locally (`refuse_unlisted`).

## A QMI modem with a UIM service has logical channels, and an AT port has `CCHO`
**Not the Huawei E392** (firmware 11.433.59.00.192, Chateau, 2026-11-19). Its
UIM service sends APDUs (`SEND_APDU` 0x3B) but has no channel message:
`LOGICAL_CHANNEL` 0x3F answers `InvalidArgument` for any AID,
`OPEN_LOGICAL_CHANNEL` 0x42 and Get Supported Messages 0x1E `InvalidQmiCommand`.
Its AT port has `CRSM` and nothing else for the card — no `CSIM`, `CCHO`,
`CGLA`. The APDU probe saw an AT port and chose `at` (its probe is "is there a
port", because an AT open on a plain SIM cannot be told from a modem without
the command), and every channel open then failed, so IMS-AKA never ran. The
card itself does channels: MANAGE CHANNEL through `SEND_APDU` returns one, and
the modem passes a CLA with the channel number untouched (CLA 01 without the
QMI channel TLV, and CLA 00 with it). That is the `qmi_apdu` transport in
`sim.uc`; a real open that AT refuses on a port that never opened a channel
falls back to it.

## A modem switched into its MBIM USB configuration answers MBIM
**Not the ME906s when it goes there straight from its ECM configuration.** The
kernel picks configuration 2 (CDC-ECM) at enumeration; `echo 3 >
bConfigurationValue` binds cdc_mbim, and the first such switch after power-up
left the function mute — mbimcli's MBIM_OPEN went unanswered as well, so not a
wwand defect. Going through the unconfigured state, `echo 0` then `echo 3`,
answered at once, at boot as well as later, in five of five boots (LTE3301,
2026-11-17). The test box does that in a local hotplug script; wwand does not
choose USB configurations.

## One MBIM message, two encodings — and a firmware may pick the wrong one

`BASE_STATIONS_INFO` carries LTE and NR cells in the same reply and encodes them
**differently**. libmbim 1.32.0 prints the LTE `rsrp`/`rsrq` with
`PRINT_VALIDATED_INT` — signed, no offset, plain dBm
(`mbimcli-ms-basic-connect-extensions.c:1346-1347`) — and forty lines later
prints the NR ones with `PRINT_VALIDATED_SCALED_UINT`, an unsigned 7-bit report
index plus an offset (`:1410-1412`). Both are correct; they are simply two
conventions in one message, and a decoder that assumes one of them is wrong half
the time.

A Quectel-based H5000M fills the NR block the way the spec defines the **LTE**
one (`ddimension/wwand#30`, 2026-09-23/24). You can prove that from a user's
paste without any access to the box, by inverting libmbim's own transform —
`((gint32)number) + scale`, the macro at `:1214-1219`:

| `mbimcli --device-open-ms-mbimex-v3` printed | scale | word on the wire |
|---|---|---|
| RSRP −266 dBm | −156 | **−110** |
| RSRQ −783 dB  | −43  | **−740** |
| SINR 212 dB   | −23  | **235**  |

−110 dBm is what an RSRP reads on a weak 5G cell. The other two fit no scale
that makes them a dB figure, and wwand publishes nothing for them rather than a
number nobody can check.

**The trap that cost the most here was deciding per FIELD.** A second sample had
`SINR 60`, which lands *inside* the index range, so a per-field rule read it as
index 60 and published 37.0 dB while two independent sources said 13–14 dB at
that same moment. A firmware does not mix the two conventions inside one struct;
RSRP is the field whose SIGN settles which one it is, so it decides for the whole
cell (`mbim_backend.uc nr_convention`). Note also the asymmetry that makes the
sign usable: an index is unsigned 0…127, and a dBm reading is negative. Nothing
else in the struct separates them.

## The ladder means a decoder can be dead code on the box you are debugging

Telemetry metrics are fetched down a ladder — for cells it is QMI-over-MBIM
passthrough → native MBIM `BASE_STATIONS_INFO` → `AT+QENG` — and the winner is
per modem, chosen by `backend.uc choose`. So a modem that speaks the passthrough
never runs the native MBIM cell decoder at all.

Two days of argument in `ddimension/wwand#30` were spent reasoning about that
decoder for a reporter whose own `status` output said:

```
cells: answered by qmi
```

Every cell figure he had ever posted came from QMI. The decoder under discussion
had never produced a number on his box — which is also why his values looked
plausible and internally consistent while the raw MBIM words did not.

**Ask which rung won before reasoning about a decoder.** `backend.uc choose`
announces the winner once, when it changes, at notice level — `cells: answered by
qmi`. It is a LOG line and **not** a `status` field, so on a box whose log has
rotated the question needs a restart or an inference from the telemetry line.
That is itself a status gap by the rule in `extending.md` § 8a, and a candidate
for a field; until then, ask for the log line explicitly rather than assuming.
A claim about a user's numbers that skips this question is a claim about the
wrong code.

## "The QMI passthrough pushes no indications" is true of NAS, not of the passthrough

The EG06 and the RM520N accept NAS `REGISTER_INDICATIONS` over the
QMI-over-MBIM passthrough and then never push a NAS indication that way
(HW finding 2026-08). For a year that was written down as a property of the
passthrough — "request/response only" — and it nearly settled whether a remote
SIM could work on an MBIM modem: UIM Remote runs entirely on indications (the
modem announces connect, power-up, reset and every APDU as one), so on that
belief it could not.

It can. On the GL-X3000 (RM520N-GL, firmware RM520NGLAAR03A03M4G), with
`uim_remote_service_enable` switched on, the modem pushed every UIM Remote
indication over the passthrough: connect, power-up, and 431 APDUs of one
session through wwand-rsim, the modem reading the remote card's identity
(HW-observed 2026-09-27).

**Which indications come over the passthrough is per service and per
firmware.** Try the service before concluding from another one;
`wwandctl rsim MODEM probe` says whether the modem offers UIM Remote at all,
and a session says the rest.

## A failed setup of a `no_proto_task` handler is retried by netifd

**Not by itself — the interface just stays pending, with the error on it.**
Only a link or availability change (`interface_check_state`) or an
ifdown/ifup moves it.
`proto_ext_task_finish` tears a failed setup down only when the handler has no
`PROTO_FLAG_NO_TASK` (`proto-ext.c:147-152`, netifd 2026.07.08), so after the
shim's `return 1` nothing in netifd runs setup again: every
`proto_notify_error` branch works like a block, not only the one that sends
`proto_block_restart`. The shim's comments said "retried every 60 s" for
RADIO_HELD and "keep retrying" for WAITING_MODEM; neither was ever true. The
retry is the daemon's (the reconnect engine, and the `registered` path that
resets a stuck-pending interface and kicks it).

The companion belief: **`autostart=false` means somebody ran `ifdown`.** A
handler's `proto_block_restart` clears it too (`proto-ext.c:547-550`), and so
does every `down` wwand issues. The in-memory marker for our own downs did not
survive a daemon restart, so an interface the shim had blocked — sim_blocked
while an eSIM profile switch left the modem cardless for a moment — was parked
as "administratively down" after one (HW-seen on 245, 2026-09-27: autostart
false, errors `[RADIO_HELD]`). `daemon.uc operator_down` now decides on
evidence, and on that ONLY: the operator's ifdown is recorded by
`context_down` (in a state file); a cleared autostart without that record is
not the operator's, whatever errors the interface carries (the NR7101, 242,
2026-09-27: no error at all after a restart, both interfaces parked by the
former "no `wwand` error = operator" fallback). A `wwand` error on the
interface is the shim's trace — an ifdown
clears no errors (`interface_set_down`); an ifup clears them only on an
interface that is down (`interface_set_up`, `interface.c:1332-1350`), and
reaching IFEV_UP does. The operator's ifdown is therefore recorded even when
there is no context to take down, and by the shim itself when the daemon is
not there to hear it.

And the record only helps while it is whole. **"The file is there, so it can
be trusted"** is the next belief that looks right: an in-place write truncates
first, so a daemon killed between the truncate and the write (or a full
tmpfs) leaves an empty file, and an empty record read as "nothing recorded"
revives every operator ifdown it held. The daemon replaces the file whole
(`netlink.uc default_fx.write_atomic`: beside it, then `rename(2)`) and
trusts it only when its own JSON array is at the head (`daemon.uc
admin_record_complete`); anything else is read for its names and treated like
the first start after an upgrade. Re-reading before the rewrite is not enough
either: the shim's append can land between the daemon's read and its rename
and go to the file the rename replaces, so both sides take a flock on
`admin_downs.lock` (`daemon.uc admin_locked`, `files/wwand-proto.sh
proto_wwand_teardown`).

**"The radio is on again, the modem woke it."** On MBIM there are two radio
switches, and they are independent: DMS SET_OPERATING_MODE over the QMI
passthrough, and the Basic Connect Radio State. Undoing one leaves the other
off. A DMS low power also outlives the modem object that set it — a daemon
restart — so the object that wakes the radio does not necessarily know what
parked it; `modem_mbim.uc set_opmode` wakes DMS too until this object has set
it itself (`_dms_unknown`), and an unheld init asks DMS once and switches a
low power left by an earlier daemon online (`step_register`).

### An AT port that opens is a modem that answers
**Wrong.** After power-up, a re-enumeration or a slot switch the FM350-GL's AT
port is open while the modem behind it is not ready: AT+CGMI and AT+CGMM answer
ERROR, and sometimes CGMM answers with the manufacturer. An identity read at that
moment made the modem `generic` for the whole session — no slot recipe, no band
command — until it was deleted and re-added. wwand now asks ATI until it answers
with content (at most 30 s, `ready_timeout`) before the identity, fills a missing
part from the last bring-up or from the USB id, and treats a CGMM equal to CGMI
as no model.

*Evidence:* ddimension/wwand#45, reporter logs 2026-09-29/30 (`vendor recipe:
generic — no manufacturer and model ?`, `cgmi -, cgmm FM350-GL`, `cgmm Fibocom
Wireless Inc.`); #32 for the same refusal after a slot switch.

## `SOCK_NONBLOCK` makes a QRTR send non-blocking

**Wrong.** The kernel counts DATA packets per destination (node, port) and, once
ten are unconfirmed, puts the sender to sleep until the remote answers with
RESUME_TX — `wait_event_interruptible`, which never looks at `O_NONBLOCK` or
`MSG_DONTWAIT` (`net/qrtr/af_qrtr.c` `qrtr_tx_wait` :288-291, `qrtr_sendmsg`
:961, linux 6.18.41). A modem service that stops answering therefore freezes
the sender inside `sendto()`: in wwand that was the whole event loop — no ubus,
no timers, no request timeout. The counter belongs to the kernel's node, not to
the socket, so it outlives the process; only a modem or MHI reset clears it.
And a `while (errno == EINTR)` retry around such a send is what made the daemon
"ignore" SIGTERM: the signal woke the wait, the loop went straight back in, and
uloop never got to act on it. `wwand-io.c qmit_qsend` now bounds the wait with
a one-shot SIGALRM and answers `'blocked'`; the hub (`qmi_over_qrtr.uc`) stops
sending to that service until it answers again.

*Evidence:* ddimension/wwand#61 (RG520N-EB on an IPQ5018, frozen after 7–8 h,
SIGTERM ignored, a restarted daemon stuck in INIT_SERVICES until a modem reset).

## An acknowledged QMI reset is a reset

**Wrong.** DMS resets only from offline, so every QMI reset in the tree is
offline → reset — and an EG25-G (EG25GGBR07A08M2G) answered the reset with
success and did not perform it, any number of times, over QMI and over AT
(`AT+CFUN=1,1` OK, no re-enumeration). It was left offline, and from offline it
refused every other mode with INVALID_TRANSITION (60): online, low power,
persistent low power, factory test; `AT+CFUN=0/1/4` gave CME ERROR 4, CFUN read
7. The ladder made it worse — its opmode cycle is refused the same way, its
reset is the one that does not happen, and the reboot at its end did not cut
the modem's USB power on that box. wwand now checks after a reset that the
modem left the bus or is no longer offline, and a bring-up that finds it
offline resets it and, if it stays, says *stuck offline* instead of climbing
(`modem_init_qmi.uc reset_out_of_offline`, `modem.uc watch_reset`).

*Evidence:* HW, RPi4 + EG25-G, 2026-11-07: DMS SET_OPERATING_MODE from 3 →
0/1/2/6 answered `0x0001/0x003c`, → 4 answered success, mode read back 3, no
USB disconnect within 60 s; a Pi reboot and a hub-port disable left it offline.

## A called `(a ?? b.c)(…)` misplaces the stack

Calling a parenthesized `??` whose right operand is a member expression
(`b.c`, a module or an object property), while the left operand is SET,
leaves the interpreter's stack one slot off. No error; a neighbouring value
is simply wrong:

| form | result |
|---|---|
| `let r = (a ?? b.c)(w);` | `r` is **null**, the call's value lands in another local |
| bare statement `(a ?? b.c)(w);` | the next local is **overwritten** (null, or NaN after arithmetic) |
| `return (a ?? b.c)(w)` / arrow body | correct |
| identifier on the right (`(a ?? print)`) or left operand null | correct |

Identical on the host ucode and on ucode-2026.07.09~b885dd0f (RG650E/245,
2026-10-10; the table is that run). Because the fallback path works, a test
that only exercises the fallback passes. Found three times:
- the netifd device detour in deps.uc got a null cursor (assignment form, 2026-10-04);
- daemon probe_euicc's state object was null in its callback (bare form, 2026-10-01 —
  worked around then without the cause);
- hwops.modem_reset read its `wait` back as NaN (bare form, 2026-10-10).

Write it as two statements (`let mk = a ?? b.c; mk(w);`), as transport.uc
already did. `tools/check-ucode-pitfalls.py` fails on every called
parenthesized `??` that is not a `return` / arrow body, and runs in
`run_tests.sh`.

## An MBIM modem's PACKET_STATISTICS counts the traffic
**Not the ME906s: every counter is zero while its netdev moves data**
(11.617.00.00.11, 2026-11-18). The MBIM zero-rx watchdog read only that
answer, so it saw a frozen 0 and would have reset the modem once
`zero_rx_timeout` (6 h) ran out; `wwandctl` showed "down 0 bytes". The MBIM
context now does what the QMI monitor does for QMAP-offloaded modems: an rx of
zero sends it to the kernel's counters, and whichever source first shows a
packet is kept for the connection (`context_mbim.uc sample_stats`).

## A v1 MBIM answer is shorter than the v2 one
**Not when it carries strings.** MBIMEx v2 APPENDS `PreferredDataClasses` to
REGISTER_STATE, and a decoder that reads the field whenever the buffer is long
enough reads a v1 answer's DataBuffer there: an ME906s (no MBIMEx) gave
0x00360032 — UTF-16 "2", "6", the start of its provider id "26202". The fixed
part ends where the lowest referenced offset begins, and `codec/mbim.uc
decode_info` now reads every field past that point as absent.
