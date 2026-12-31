# wwand — current state

_State of 2026-11-27: stable **v1.9.1** (tagged; feed stable pins it, not released yet — the last feed release 2026.11.16 is 1.9.0), main **v1.10.0-dev**.
72 host suites, all green (`cd tests && sh run_tests.sh` — it prints the count,
which moves too often to be worth repeating here)._

This file describes **what is true now**. The dated log of how it got here is
`status-archive.md`; beliefs that looked right and were not are in
`gotchas.md`. Keeping them apart is deliberate: a running log with the current
state buried at the top invites reading a months-old entry as present tense.

## Open threads (2026-11-27) — where the next session picks up

- **The network's APN for a session dialled without one (2026-12-31,
  luci-app-wwand#19).** Under 5G SA there is no EPS attach, so the network's
  default DNN showed nowhere. Interfaces now carry `net_apn`, the APN the modem
  reports for the live session (QMI current settings, MBIMEx v3 Connect answer,
  `+CGCONTRDP`). HW-read 2026-12-31: the J3455's FM350-GL (MBIMEx 3.0,
  interface without an APN) reports the network's `apn.global-m2m.net`, the
  RM500Q-GL (QMI, no APN) and the NR7101's RG502Q (QMI) their APNs. Not
  measured: a T99W175 under 5G SA, the case the issue is about.
- **Configured PLMN on a modem that never registers (2026-12-30).** After the
  J3455's cold start the FM350-GL (MBIM) stood in manual mode with no PLMN
  (`+COPS: 1,255,""`), was rejected by 262/02 (cause 112) and never
  registered, so the MBIM/NCM path, which writes `option mcc`/`mnc` at the
  first registration, never ran. A manual `AT+COPS=1,2,"26201"` registered it
  within seconds. The daemon now writes it after 30 s in REGISTERING
  (`CFG_PLMN_UNREG_MS`).
- **Zero-rx watchdog: an idle link is not a stall (2026-12-30, #112).** The
  J3455's RM500Q interface carried no traffic (`rx 8 tx 8`); after 6 h the
  watchdog reset the modem, the reset took it off the PCIe bus (`mhi-pci-generic
  … Recovery failed: -25`), and the reboot rung then rebooted the box, whose
  other PCIe modems a warm reboot does not bring back.
  `context_common.uc rx_stall_watch` now starts the clock only at the first
  sample where tx moved and rx did not; all three backends pass tx. Not yet
  HW-verified. Still open on that box: the MHI reset killing the RM500Q, and
  the warm reboot losing the PCIe modems.
- **Foxconn cell lock (2026-12-20, #105).** `cell_lock.uc` has a third
  dialect, `foxconn` (`AT^LTE_LOCK` / `AT^NR5G_LOCK`, T99W175 / Telit
  MV31-W), after `qmi`. Its lock applies only after a modem restart, so
  `sync` asks the daemon for one reset once any part of the write went in.
  Built from the Telit guide quoted in the issue; read, write and release
  HW-checked on the J3455's Dell X62 by driving that dialect alone (in normal
  operation the X62 answers `qmi` first, and both see the same lock). Not
  checked: a T99W175 itself, the 5G lock, and that the lock needs the restart.
  2026-12-21: the reporter's T99W175 (pre69) answered `qmi` first, whose NR
  read it refuses, so `lock_5g` was "not applied (qmi)"; `probe` now prefers
  a dialect that can lock 5G when one is configured. His `lock_5g` carried
  the scs as the modem's index (1), not kHz.
- **One USB modem, one listing (#4, 2026-12-24).** The ZTE MF286D showed up
  twice in the modem list, as QMI and as NCM: the same USB device carries an
  ECM/RNDIS netdev beside its qmi_wwan cdc-wdm. `discovery.rich_control_sibling`
  now folds that netdev into the cdc-wdm in `list_present`/`list_devices` and
  in autosetup. Host-tested only (no MF286D here).
  His log (2026-12-24) showed the modem with LTE enabled and an EMPTY LTE band
  mask (`lte_band_preference 0`): he had unticked every band, which we had
  told him meant "all bands" — true only for the FM350. QMI writes it as
  "no band", so the modem stayed on UMTS/GSM. `modem_set_settings` now refuses
  an empty list that would empty a mask the modem holds (`invalid_setting`),
  and drops one for a mask it does not hold (NR on an LTE module). And an
  AT+CEER text without a cause is logged as the modem's last error report,
  not as "registration rejected" ("Client ended call" was a data call's end).
  Open: his manual PLMN 222/88 not holding; first see whether TIM works once
  LTE is back.
- **One restart after an upgrade (2026-12-24, ddimension/wwand-rsim#4).** An
  `apk upgrade` restarted wwand in the middle of the transaction: the new core
  ran with the old wwand-rsim plugin until a manual restart, and logged
  `wwand 1.9.0-r1` because apk writes its database last. Every wwand package
  (base, backends, datapaths, apntest, and the plugins rsim/ipa/qlog/ims/
  simauth in the feed) now calls `files/wwand-upgrade-restart` from its
  post-install: newest call wins, it waits until no apk/opkg runs, and only a
  running wwand is restarted. The feed half goes with the bump to this commit.
  Where the early restart itself comes from was not found (`default_postinst`
  only runs `start`); this makes it harmless, it does not remove it.
- **test_netsel's live-modem chain runs again (2026-12-24).** Its mock had no
  answer for WDS `GET_PROFILE_LIST` (the init's attach-profile lookup), so
  the mock modem either never reached READY, and every check in `run()` (get
  and set settings, scan, PLMN width) was skipped while the suite said green,
  or mockhub died on it: one of the timing flakes that turned CI red. With
  the handler the suite runs 205 checks instead of 131, and a modem that
  never gets READY now fails it.
- **Telemetry units documented (#106, 2026-12-23).** `signal.*.snr` and the
  neighbours' rsrp/rsrq are tenths of a dB (QMI's shape), `cells.serving`
  plain dB, `registration.plmn.mnc` a number and `cells.serving.*.mnc` a
  string or a number by source — written down in reference.md "Units and types" instead of changed,
  since LuCI and every other reader depend on them.
- **Plugins publish ubus objects of their own (2026-12-19).** A plugin's
  `ubus` map is published as `wwand.<name>` (or below it) beside `wwand`, so
  an rpcd ACL can grant a remote client that one object and nothing else —
  the base for wwand-simauth (SIM identity + AKA for an Asterisk host over
  HTTPS). Plugins also get `modem_apdu` and `modem_sim_auth` as deps.
  Plugins also get `ubus_notify` (only through their own objects) and
  `radio_hold`. HW-checked on the J3455 with a throwaway plugin and with
  wwand-simauth: published, a foreign name refused, the rpcd login name
  passed as `ctx.user`, calls and the event stream over uhttpd.
- **Several PCIe modems on one box (2026-12-13).** The J3455 now carries an
  FM350 (mtk_t7xx), a Dell X62 and a Dell RM500Q-GL (mhi-pci-generic), each
  bound by `option path`. Two defects showed up and are fixed: a modem with no
  wwan AT port took the first `/dev/wwan*at*` on the host, so the RM500Q and
  the X62 queued AT on the X62's port and the FM350 was taken for a PPP modem
  (`atcmd.uc find_mhi_at` is now scoped to the modem's own wwan devices); and
  a `path` binding took the MBIM port where a QMI one exists, which on the
  RM500Q connects and moves nothing (`discovery.uc device_for_usb_path` now
  prefers QMI). HW-checked after a cold boot: FM350 and RM500Q (QMI) carry
  data, wwan numbering moved and the bindings held. On that board a modem
  reset or a warm reboot leaves both MHI/t7xx modems dead until power is cut,
  so the RM500Q runs with `rsim_sap_auto 0` (the rsim EFS step resets it); the
  X62 comes back from a `modem_reset` by itself (~20 s), the FM350 never gets
  one (`hwops.firmware_reset_strands`). A third defect, found by hwtest there:
  after a non-destructive restart the FM350 refuses the second ACTIVATE of its
  live session with OperationNotAllowed (28), which wwand retried until the
  ladder's radio cycle dropped the session. `context_mbim.uc query_connect`
  now asks the modem on a 28 and adopts a session it reports activated;
  HW-checked on the J3455 (restart with ping through, hwtest PASS).
- **Attach profile after a card change (2026-12-07).** Right after a card
  change (a remote SIM coming up on the NR7101's RG502Q, 2026-12-06) the
  firmware loads that card's carrier config, rewrites profile 1 itself and
  answers the profile read and write with QMI 81 (EXTENDED_INTERNAL) for about
  15 s. wwand gave up on the first refusal, so the attach went out with the
  carrier config's APN ("service option not subscribed") until a later reapply
  happened to come. `modem.uc reapply_sim` now retries an 81 up to four times,
  `attach_busy` (5 s) apart, then re-attaches as usual; any other error is not
  retried. Host-tested; the HW rerun (rsim relay to the NR7101) is still open.
  The init path (`modem_init_qmi.uc attach_profile_go`) does not retry: 81 was
  seen only after a card change.
- **RAT order and NR bands on the T99W175 (2026-12-06, #75).** On the
  EliteBook's T99W175 (F0.0.0.3.0.GC.003) the firmware accepts EVERY
  acquisition order and keeps its own, one without NR too (it even turns
  `umts,lte` into `lte,umts` on a write, never into the order given). Each try
  re-attached both sessions, and the warning kept advising `option rat_order`.
  Now the first read-back that shows it is remembered on the modem
  (`config_check.uc rat_order_learn`, `rat_order_fixed`): further live sets
  are refused before anything is stopped, the init stops writing, the get says
  `rat_order_writable: false`, and the NR gap is an `info` without the advice.
  The same firmware reports its NR bands only in TLV 0x28 (one mask, the form
  before the SA/NSA split; not in libqmi), so wwand showed none: 0x28 is now
  read when 0x2C/0x2D are absent (`nr5g_bands_combined`). Its band SET over
  libqmi's 0x2F/0x30 was acknowledged and ignored (wwand reported it applied);
  the combined set TLV 0x2B (IDL-8T) is taken and held, so the editor sends
  that to such a firmware. HW-checked there.
- **CI watches itself (2026-12-04).** The host build broke on an upstream
  libubox change (1844187, 2026-11-27: `libubox.pc` configured into the build
  tree, installed from the source tree) and every run from 2026-11-30 tested
  nothing, unnoticed for five days. The CI now builds the host libraries
  in-source, runs nightly against upstream HEAD, and a red run on main or
  stable opens (or comments on) an issue "CI red on <branch>" that the next
  green run closes — it shows up in every issue round.
- **Audit of the rpcd/ubus permissions (2026-12-05).** `modem_plugin` is
  one method for every plugin and rpcd grants methods, not arguments: the
  eSIM-transfer, IPA and remote-SIM roles each reached every plugin's ops,
  among them wwand-ims `mbn_load`/`mbn_read` (any root file in, any path
  out). A call that carries a LuCI session is now checked with rpcd under
  scope `wwand-plugin` (object = plugin, read/write) and ops get
  `ctx.session`; each plugin's ACL grants only itself, and ims/ipa confine
  a login's paths to `/tmp/wwand/`. wwand-ims's read role no longer reads
  `/etc/config/wwand_ims` (SIP passwords): settings are a role of their
  own. HW (NR7101): a session holding the eSIM-transfer grants is refused
  for ims and reaches esim_transfer; root without a session is unchanged.
  Left open: luci-app-wwand-rsim's `exec` patterns take free arguments
  (no shell, but the remote-SIM test can be pointed at any host).
- **Audit of the plugin boundary (2026-12-05).** plugins.uc, its use in
  the daemon and ubus, and the ops of wwand-ims and wwand-ipa. An exception
  in a ubus handler ends uloop (ucode lib/ubus.c, no `ubus.ex_handler`
  registered), so the daemon stops and procd restarts it. Two hooks ran
  plugin code unguarded: `modem_plugin` ops (now `plugin_failed`) and
  `esim_guard` (now refuses on a throw). And `client.request` threw on a
  value its schema cannot carry (wwand-ims `answer`/`hangup` with `id: "x"`
  reached the u8 encoder): it answers `invalid_argument` now, which also
  covers a throw from a plugin's later callbacks. wwand-ims checks the call
  id and `volte` itself. Host-tested; no modem on the bench offers IMSA, so
  the plugin path is not reachable on hardware here. wwand-ipa: paths
  (`safe_path`) and the EID are allowlisted before its shell lines; sound.
- **Audit of the native module (2026-12-05).** `wwand-io.c` and
  `wwand-xfrm.c` read in full; three fixes. A spawned command no longer
  inherits the daemon's ignored SIGPIPE (uloop ignores it, and an ignored
  signal survives execve — the eSIM bridge's shell and lpac ran on after
  their stdout was closed; `test_io_spawn`). `qdiscover` takes only whole
  packets from the QRTR name server. `sa_add` clears the IPsec keys from its
  buffers. Checked and sound: netlink length checks, the BAR access bounds,
  the shell quoting of eSIM codes (`codes_ok`), close-on-exec on every daemon
  fd (live, Chateau). Known and left: a spawn handle whose pid was recycled
  onto another child of the daemon would signal that child (needs a pid wrap;
  the comments now say so).
- **An MHI modem held in its bootloader recovers by itself (2026-12-04).**
  A PCI reset of the T99W175 on the HP EliteBook (ACPI `_RST` first) leaves
  it in SBL, which mhi-pci-generic refuses, and only a deep power-off brought
  it back. Measured: the MHI SoC reset with no driver bound and a probe 60 s
  later does it. `hwops.uc` now unbinds a function held in SBL for 30 s,
  requests the SoC reset through the new `wwand_io.pci_bar0_u32` and rescans
  60 s later; the vanished-modem power cycle waits meanwhile. HW: the
  EliteBook recovered in 105 s with no power cycle; the J3455 (FM350,
  mtk_t7xx) is untouched (hwtest, no regression). Open: the module needs a
  feed build to reach the boxes (hand-built x86 modules on both now, the
  previous ones kept as `wwand_io.so.prev` / `.feed`); `reset_method bus`
  is unmeasured and no longer needed for this.
- **1.9.1 (2026-11-27):** tag `v1.9.1` on stable (2ddc494), fixes from
  main by `cherry-pick -x`: #88, #93, #94, #95, #96, #98, the ME906s MBIM
  refusal, the configured `option mtu`, `protocol 'ppp'` refused, the
  `wwand-qrtr` wait note. Stayed on main: `esim info` (#99), the `qmi_apdu`
  transport (so the E392 has no APDU channel on 1.9.x; stable's reference
  says so), the esim_bridge event arrays, the USSD/SMS listeners on
  `registered`. HW round green on all test devices; #88 and #96 checked on
  the NR7101. Feed stable a2569cb6 pins it and carries openwrt-repo#7
  (`wwand-mhi` without `kmod-qrtr-mhi`, the `wwand-qrtr` package). Open:
  the feed release (`scripts/release-stable.sh`, the user's call).
- **IPAd with the card's own eIM on 3.123 (2026-11-23):** the EG25-G box
  runs `option ipa_mode 'ipad'` + `option ipa '1'` (wwand-ipa/wwand-ipad
  0.2.0_p2) permanently now. The IDEMIA IoT eUICC holds its eIM
  (`eim-vfcl.idemia.io`, TLS by certificate); ipad polls it with that
  configuration alone, no file, no secret on the router (HW-seen: TLS
  session to it over wwand0, `noEimPackageAvailable`). Two core fixes came
  out of it: the bridge's `event_payload` now keeps an array of flat objects
  (ipad's `eims` list was dropped, so `wwandctl ipa` showed no eIM), and
  `sim.uc apdu_send` chains `61xx` on the native QMI UIM and MBIM paths too
  (the EG25-G's QMI UIM hands back a bare `6100`). hwtest `ipa:<modem>`
  checks it on every run.
- **Issue round 2026-11-23 (#95, #96, #98, #99):**
  - #98: raw `modem_apdu send` over AT CGLA / QMI SEND_APDU alone chains
    GET RESPONSE on `61xx` and re-sends on `6Cxx` (`sim.uc apdu_complete`).
  - #99: `modem_esim_info` / `wwandctl esim info` / the status *Card* row:
    GetEUICCInfo2 decoded (Wireshark sgp22 ASN.1, R12) and an SGP.32 probe
    (BF55). Both eUICCs here: SGP.22 2.2.x, BF55 → 6985.
  - #95: `rat_order` counts as held when the modem's order starts with it
    (`nas.uc rat_order_holds`); the RG500Q appends `umts`.
  - #96: no `AT+QMBNCFG="AutoSel",1` at init any more; `carrier set` switches
    AutoSel off on a Quectel, `carrier auto` back on. Likely also the cause of
    the NR7101 profile-list reload below (not re-checked).
  - **Not HW-checked:** the Chateau went unreachable and the EliteBook's name
    stopped resolving during the round; the NR7101 runs packages pre14, so
    single modules from main cannot be mixed in there.
- **eSIM bridge for transfers (2026-11-21):** what the plugin
  ddimension/wwand-esim-transfer needs from the core.
  - `modem_esim` op `discovery` (`smds?`; lpac `profile discovery`, IMEI
    passed when known) → `{ servers }`.
  - `notify` with `seq`: that one notification, removed from the card once
    acknowledged (`notification process -r`). Still listed means not
    delivered.
  - Both arguments are declared on the ubus method (test_ubus).
  - `wwandctl esim discovery [smds]`.
  - Plugin dep `modem_esim`: the guarded path (`esim_managed`,
    `sim_in_use`). Before this, a plugin had only the bare bridge and went
    past both.
  - `parse_lpac_line` keeps an array/object `data` as `data_json`. Before
    this, the notification list (LuCI "Pending notifications", `wwandctl esim
    notifications`) showed only the result line, never the notifications.
  - **Not HW-checked:** discovery and `notify seq`. They need an eUICC in the
    active slot; the RG650E's is in slot 2 of the Chateau fallback.
  - The plugin's read-only USIM probe and its pre-flight check ran on the
    NR7101 over the AT APDU backend: logical channel by partial USIM AID,
    EF_AD, AUTHENTICATE answered 9862. The check stops at "no entitlement
    server known", since none is configured. The plugin and its LuCI page
    stay installed there.
- **ucode: `\s` inside `[...]` is the letter s (2026-11-21).** POSIX ERE:
  - `[:\s]` never matched a space in atcmd.uc / modem_ncm.uc (harmless there,
    real lines carry `:`);
  - fixed to `[:[:space:]]`, gotchas.md;
  - `tools/check-ucode-pitfalls.py` now fails on the pattern.
- **Anchor steering (2026-11-21):** `option
  anchor_steering 'auto'` (steering.uc) scans (QMI PCI scan, refused by both
  our 5G modems → `AT+QSCAN`), locks the LTE primary cell onto a cell of the
  registered network, keeps it once EN-DC shows, releases it on every failure
  and before any recovery rung; volatile (`save_ctrl` 0,0 first). HW on the
  NR7101: moved off a Vodafone-hosted B20 cell onto Telekom 6400/381, EN-DC
  after 39 s; restart → the init released the lock; off → released,
  `save_ctrl` 1,1; on/off by reload restarts nothing. **Not HW-checked:** the
  RSRP/stall release paths (host-tested only), throughput with the n1 leg
  (the NR7101's default route is br-lan), the QMI PCI-scan decode (no modem
  answered type 3), and a voice-call deferral — wwand-ims has no
  `radio_busy` yet. Status page: *Cell layers* + *Anchor steering*.
  Design and measurements: docs/design/anchor-steering.md.
  **TODO: the other supported modems** — read on all test devices but the
  NR7101 (2026-11-21, test commands and QMI reads only; the X3000 blocked,
  the Pi unreachable). Steering only pays on a 5G NSA modem; the 4G ones
  have no anchor to gain.
  - RG650E-EU (Chateau): QMI lock 0x00D8/0x015A, QNWLOCK incl.
    `common/4g_ext`, AT+QSCAN (1-3); QMI PCI scan refused (70) — supported;
    already anchored there, so steering stays idle (HW-checked).
  - Foxconn T99W175 (EliteBook, MBIM + QMI passthrough): QMI lock
    0x00AF/0x00D7 answers over the passthrough, 0x015A 71; QMI PCI scan
    refused (70); its AT port (`ATI`: Qualcomm model 334) knows none of the
    scan/lock commands tried. Lock yes, discovery no. Its GDSP SIM is on
    Vodafone's own B20 6300/409 there, with B7/B3/B1 ranked above B20 (5 vs 3)
    and no cell measured on them — no better Vodafone layer at that site.
    **Built: `AT$QCRSRP?`** (Qualcomm's generic measured-cell list, PCI +
    EARFCN + RSRP; answered by the RG650E-EU, EG06-E, BG96, BM806U-E1 and the
    T99W175, not by the Huawei/MeiG modems) as the third discovery source after
    the QMI PCI scan and QSCAN: no data gap, no PLMN per cell, so such cells
    rank after known own ones. On the T99W175 the QMI PLMN scan (type 0)
    failed (result 1, code 0) after 15 s and cost ~20 s of data; MBIM Base
    Stations Info lists only serving-layer neighbours without EARFCN or PLMN.
    MBIM neighbours with their own EARFCN now go to `lte_inter` (they were
    folded onto the serving layer). HW on the T99W175 (GDSP SIM on Vodafone): QCRSRP →
    lock 6300:334 (QMI 0x00AF over the passthrough), serving after 6 s, no
    EN-DC within 60 s → released, blocked, failed round 1; no packet lost; off
    afterwards, no lock left. Its first run had released a lock that had taken
    ("not serving within 15 s"): the cells were stale because nobody polled
    modem_cells — steering now keeps the fast telemetry running (watch())
    while a lock is pending.
  - 4G only, steering not meaningful: EG06-E (QNWLOCK common/4g + common/lte,
    no QSCAN), BG96 (QNWLOCK common/4g, no QSCAN, QMI scan 48), E392
    (^FREQLOCK frequency only, QMI 71), BM806U-E1 (nothing; QMI 71/48),
    ME906s (^NETSCAN answers but is undocumented in its 2015 AT spec, no lock).
  - MeiG SLM770A (LT300, NCM): `AT^CELLLOCK=<0|1>,<2 WCDMA|3 LTE>,1,<earfcn>,<pci>`
    (release `AT^CELLLOCK=0`) and `AT+CELLINFO=1|2` (serving / neighbours) per
    the Teltonika wiki (rev. 148717), `AT^NETSCAN` answers too — a cell-lock
    dialect for `lock_4g` there, independent of steering.
  - Not read: RM520N-GL (X3000, blocked; likely as the RG650E), FM350
    (swapped out), EG25-G (Pi unreachable).
- **Plugin hook `sim_slot` + dep `sim_switch_slot` (2026-11-21):** a plugin
  can name the physical slot a modem must run on; `sim.boot_slot` asks it
  first, ahead of an ICCID-bound card and `option sim_slot`. For wwand-rsim:
  the RG502Q-EA uses UIM Remote slot 1 only while it runs on physical slot 1
  (with `sim_slot '2'` it powered the remote card down 7 s after its first
  SELECT, for ever). HW on the NR7101: switched to 1 by itself, card read,
  back to 2 when the remote card was switched off, a modem reset stays on 1.
  Plus `deps.sim_bring(ref, iccid, cb)`: the next step towards a card by its
  ICCID (bind_plan: slot, then eSIM profile; not forced), for wwand-rsim's
  `rsim_lend_switch` (a lend of a card the lending modem does not run on,
  and back after) — host-tested, not on hardware yet.
- **Steering across networks (`steer_networks 'allowed'`, 2026-11-21).** HW on
  the GL-X3000 (RM520N-GL, GDSP SIM on Vodafone): a scan, a lock on Telekom
  6400:36 (another network), the card re-registered on 262/01 in ~40 s (the
  connection failure of the move no longer releases it: `steering.moving()`),
  6400:36 was still not serving at 45 s, the next candidate Telekom 3749:389
  served in 4 s and showed EN-DC after 6 s — NR5G-NSA on n78. wwand rebuilt the
  session on its own after the move. **TODO:** (1) a move is "verified" on
  EN-DC alone — add an active data check after a network change (the rx
  counter must move within ~60 s, else release and block the network); today
  only the transmit-stall watchdog (120 s) would notice a network that
  registers the card but carries no data. Could not be shown on that box:
  its v6 GDSP APN passes no data on either network (GDSP's own DNS
  2a00:f88::1 unanswered, also back on Vodafone with steering off). (2) 45 s
  to acquire a cell on another network is tight (~40 s for the registration
  alone); measure more moves before changing it.
- **A named profile vanishes on a Quectel card change (2026-11-21, open):**
  the NR7101's hwtest SIM-slot switch made the modem reload its carrier
  config (`QMBNCFG AutoSel`), which rebuilt the profile list from the MBN
  (cid 1–4) and dropped the hand-made cid 5 that `wwand1` names with `option
  profile '5'` — "invalid profile id" until it was recreated. Not the sweep
  (nothing deleted it). An interface without `option profile` on mux 2+ gets
  its own profile re-created at the next dial; one that names an index has
  no such way back. Same run: `ratorder` read a longer list afterwards
  (`nr5g,lte,umts,gsm,evdo,cdma1x,td-scdma`) and failed "not restored", and
  `esim-slot:wwmodem0` failed twice with an empty slot list on slot 1 —
  both first seen on the NR7101, both after the switch; to look at.
- **Own-profile sweep deleted a named profile (fixed 2026-11-21):** 8e0ade4's sweep kept only interfaces that dial an own
  profile, so `wwand1` with `option profile '5'` lost profile 5
  (`wwand:wwand1`) on the NR7101 and failed with "invalid profile id". Now
  every configured interface and every named index (`'#N'`) is kept
  (qmi_backend.sweep_own_profiles, test_qmi_backend). Profile 5 was recreated
  there with `AT+CGDCONT=5`.
- **Profiles per interface (2026-11-20, #88):** without `option profile`, mux
  0/1 dials the attach profile (the first entry of the modem's LTE attach PDN
  list, `qmi_backend.attach_index`, else 1) and mux 2+ a profile of its own
  named `wwand:<iface>` (`context.uc own_profile`: found by the name, else
  Create Profile; refused → the APN inline, no index). Profiles without the
  name are never written for it; orphaned and duplicate marks go at the next
  registration (`qmi_backend.sweep_own_profiles`). QMI only; NCM keeps cid =
  mux. Plan and measurements: docs/design/dynamic-profiles.md. Host tests
  test_context (own-*), test_modem_common, test_qmi_backend.
- **APDU transport `qmi_apdu` (2026-11-19, 3488705):** QMI `SEND_APDU` alone,
  the logical channel opened / selected / closed by hand (MANAGE CHANNEL,
  SELECT by AID), its number in the CLA — for a UIM service without a channel
  message. Last candidate of `apdu_backend`, and the fallback of a real open
  that an AT port without `CCHO` refuses. HW: the Chateau's Huawei E392 as the
  IMS-only modem (wwand-ims UE: AKA over it, registered, a voice call) next to
  the RG650E for data. **Not HW-verified: the eSIM path over it** (ISD-R,
  no eUICC behind such a modem), and channels above 3. The E392 runs raw_ip
  without QMAP: one PDN, one interface. The GDSP IMS PDN's path MTU is about
  1450 while the E392 pushes 1500 — `option mtu '1400'` there; a lower default
  for `option ims` PDNs is not built.
- **A configured `option mtu` wins over the pushed MTU (2026-11-20).** It came
  second: with `use_pushed_mtu` on (the default) any pushed value above 1280
  replaced it, so the E392's 1500 overrode the 1400 above while the status
  reported 1400; the UE's reg-event SUBSCRIBE timed out at 1500 and went
  through at 1400 (`ctx_settings._apply_mtu`, test_ctx_settings; HW-checked on
  the Chateau: after a restart the daemon sets 1400 itself). `use_pushed_mtu`
  now only decides whether the pushed MTU applies when none is configured, as
  reference.md and the LuCI help said.
- **wwandctl SMS slots (2026-11-20, wwand#94):** `wwandctl sms` prints the part
  list of a multi-part message (`[4,5]`, was `[  0]`); `sms-delete [SM|ME]
  <index>[,<index>...]` sends the storage and a list, so slot 0 (real on QMI)
  is reachable and ME is no longer deleted from SM. LuCI SMS *send* (item 3 of
  the issue) is on the Modem Tools page (luci-app-wwand 4360b41,
  `modem_sms_send`).
- **Inbound SMS and Cell Broadcast, hotplug scripts (2026-11-19):** new
  `sms_rx.uc` + `cbs.uc` — the events `sms` and `cell_broadcast`; Cell
  Broadcast switched per `option cell_broadcast` / `list cb_channels` (default
  the PWS channels), read before written; ubus `modem_cell_broadcast`; every
  event also runs `/etc/hotplug.d/wwand` (hotplug-call, the event in the
  environment). The AT engine now joins the two-line PDU URCs (`+CMT`, `+CBM`,
  `+CDS`). The native MBIM SMS record parser takes the libmbim (record-relative)
  PDU offset where the EG06's buffer-relative one points outside the data.
- **USSD (2026-11-19):** new `ussd.uc` — QMI Voice (native/passthrough), native
  MBIM USSD, `AT+CUSD`; ubus `modem_ussd` (send/cancel/status), `wwandctl
  ussd`, LuCI Modem Tools → USSD, network-initiated ones as the `ussd` event.
  HW: end to end over MBIM on the ME906s (GDSP SIM answers `*#100#`); the
  Huawei takes and gives the AT string as packed GSM7 hex (`AT+CUSD` with
  text: cme UNKNOWN). The QMI path runs on the RG502Q, but no test SIM's
  network answers USSD there (Keepgo: Internal; RG650E Telekom: NoNetworkFound;
  E392 GDSP: SupsFailureCase) — **a QMI reply and a QMI menu (Answer USSD)
  are not HW-verified yet.**
- **SIM PIN change, PIN query on/off from LuCI (2026-11-19):** new ubus
  `modem_sim_pin_change` and `wwandctl pin-change`; `modem_sim_pin_lock` gains
  native MBIM (PIN set ENABLE/DISABLE), `store` and `force`. Both refuse with
  fewer than two attempts left unless forced, and a change on a card whose PIN
  query is off is refused before anything is sent. The configured PIN follows
  a change and a PUK entry (simops `keep_pin`, deps `store_pincode`, only while
  the section still holds the old PIN), and a `pincode` edit no longer
  restarts the modem or re-dials (it left `modem_sig` and `SIM_EFFECT`). LuCI:
  Modem Tools → SIM → *SIM PIN*. Part of the ModemManager gap list (with
  USSD, Cell Broadcast and an SMS-arrival event).
- **MBIM commands are gated on DEVICE_SERVICES (2026-11-17):** `mbim_client`
  reads the service list after every OPEN and refuses a command for an
  unlisted service at once (`unsupported_service`); the MBIMEx version query,
  the QMI passthrough and the LTE attach profile also say so in the log. Found
  on the new MBIM test box, a ZyXEL LTE3301 with a **Huawei ME906s**
  (root@192.168.1.1): it lists neither MBIMEx nor the passthrough and ignored
  both, ~50 s of every bring-up; now 8 s from OPEN to CONNECTED, five boots,
  a daemon restart (session adopted) and an ifdown/ifup clean. The box selects
  the MBIM USB configuration itself (`/etc/hotplug.d/usb/05-huawei-mbim`, 0
  then 3 — see gotchas.md). No attach-profile programming without MBIMEx (the
  modem attaches with its own default).
- **What the ME906s showed next (2026-11-18), four fixes:** the module is a
  refit, not the LTE3301's stock one, so its board entry (`/dev/ttyUSB2`) now
  applies only while that port exists — otherwise discovery finds the ME906s'
  single tty, ttyUSB0, which answers AT (and carries NMEA once `AT^WPDGP`
  starts the GPS). PACKET_STATISTICS answers all zeros, so the MBIM context
  reads the netdev's counters instead (same latch as the QMI WDS/netdev pair)
  — without it the zero-rx watchdog would have reset a working modem after
  6 h. A fallback to GPRS/EDGE gave no data mode and status kept "LTE"; the
  MBIM class mask now names HSPA/UMTS/EDGE/GSM and an RSSI-only reading is
  filed under that generation. And `codec/mbim.uc decode_info` stops at the
  DataBuffer, so a v1 REGISTER_STATE no longer reads the provider id as the
  v2 `preferred_data_classes`. Vendor services: `3c83a6ed…` answers with a
  `HUAW` signature on CIDs 1–3, `fdc22af2…` (CID 0x02000100) with `cf000000`,
  `10e40d69…` empty, `ed19555d…` Failure — none documented, none used; no
  service offers DSS. With AT found, the MBIM cells ladder's AT rung sent
  the Quectel `AT+QENG` to the Huawei, got ERROR, and re-probed every 2-3 s;
  it now reads in the vendor's dialect (`^MONSC` on Huawei, QENG on
  Quectel/ASR or a blank manufacturer, nothing otherwise) and probes with the
  read itself. Left: LTE attach profile without MBIMEx.
- **Quectel temperature by sensor name (2026-11-18, ddimension/wwand#93):**
  `atcmd_parse.parse_qtemp` took the first in-range number of a named
  `+QTEMP` list, which on the RG500Q-EA is `qfe_wtr_pa0` (35 °C while the SoC
  read 42–45) and on the RG650E `sdr0`. It now reports the hottest non-RF
  sensor, the value from the second field; the unnamed `+QTEMP: a,b,c` form
  (EG06, BG96) keeps the first value. Read on .202 (RG502Q-EA), .245
  (RG650E), .200 (EG06), .201 (BG96).
- **Cell locks are a dialect table (2026-11-17, ddimension/wwand#91):**
  `cell_lock.uc` `DIALECTS` — `quectel` (AT+QNWLOCK) and `qmi` (NAS Set/Get
  Cell Config 0x00D8/0x015A, the older 0x00AF/0x00D7, NR 0x010E/0x010F).
  `sync` reads first and writes only what differs, sets a configured lock and
  releases an unconfigured one, on all three backends now (QMI in
  `config_check.validate`, MBIM/NCM after the AT init); before, MBIM and NCM
  only ever SET a lock, blindly, from the AT init list. A modem no dialect
  answers gets a warning. HW 2026-11-17: QMI lock set, read back over AT,
  released, on the NR7101 (RG502Q-EA, also NR, and across a modem reset with
  save_ctrl 1,1) and the Chateau (RG650E-EU, LTE only: it refuses the NR
  read); EG06-E, BG96, BM806U-E1 and E392 know none of the six messages. The
  Quectel 5G read of a lock has no enable field (`"common/5g",<pci>,…`), so
  the old `parse_qnwlock` reading of it dropped the PCI (and showed a PCI-0
  lock as off in the NCM telemetry); `parse_qnwlock` reads it now. The feed's `WWAND_BASE_UC` carries
  `cell_lock.uc`. Not done: a hwtest run of the
  whole bring-up on this tree; the status read-back (`locks`) still comes
  from the NCM telemetry only.
- **Release 1.9.0 (2026-11-16):** main merged into stable in wwand,
  luci-app-wwand and luci-proto-wwand (stable's own commits were all
  cherry-picks, so the merged tree is main's). Tags on stable: wwand
  `v1.9.0`, luci-app-wwand `v1.9.0`, luci-proto-wwand `v1.8.0` (its own
  count; it had skipped 1.8.0 with nothing new). Markers on main:
  `v1.10.0-dev`, `v1.10.0-dev`, `v1.9.0-dev`. wwand-ims has its first
  release: a `stable` branch, `v0.1.0` there and `v0.1.1` (the VRF local
  route follows an in-place address change), `v0.2.0-dev` on main. Feed
  stable took the package definitions from feed main (wwand-ims is new
  there) and pins the tags; **released as feed tag `2026.11.16`**
  (wwand 1.9.0, luci-app-wwand 1.9.0, luci-proto-wwand 1.8.0, wwand-ims
  0.1.1). Feed main pins wwand `1.10.0_pre10`,
  luci-app-wwand `1.10.0_pre2`, luci-proto-wwand `1.9.0_pre1`. For the release notes: the QMAP DL aggregation default of 31744
  bytes now applies to every modem and, through the modem's echo, to the
  host's uplink aggregation as well (`option dl_datagram_max_size`
  overrides it per modem). **Do not push to the feed while a build of the
  same branch runs** — a push cancels it.
- **Pre-release review of main since v1.8.0 (2026-11-16):** five readers
  over the diff, nothing release-blocking; fixed from it: a two-step card
  switch of an `option iccid` interface (slot, then eSIM profile) released
  the interface on the card read between the steps (`daemon.uc`
  modem_sim_refresh); a stuck-offline modem the board claimed to repower
  was left without a retry timer (`modem_init_qmi.uc`); a pushed reject
  that cost a registered modem its registration was cleared by the
  re-register step; `modes 'all'` hid the 5G blocker; a cancelled read no
  longer reads as "no QMI nr5g setting"; the Foxconn FCC unlock is tried
  once per init again and no longer walks a torn-down instance on; `RING 1`
  no longer ends a dial; `option iccid` is 18-20 digits everywhere.
  **Left open, by reading only, none measured:** the CLAT IPv4 call ending
  alone takes the IPv6 interface down with it (`context.uc`
  _connection_lost); a throttle of unknown duration is given up after
  `hold_max` and nothing re-arms it (MBIM/NCM); a bound interface on a modem
  whose active slot is empty answers "switching" without a bound; a bound
  interface between redials does not hold its card (`siminventory.uc`
  bind_holder); `datapath_rmnet_nss` child_of matches by link basename and
  could count a mainline WWAN netdev of the same name; native MBIM
  `option modes` is compared unmasked by the device's classes, so a list
  naming a RAT the modem lacks is rewritten on every init; `attach_info`
  is not marked stale across a re-init; the board's running light keeps one
  LED lit after exit.
- **Pushed diagnostics on QMI (2026-11-16):** the modem now reports
  instead of being asked. NAS Network Reject (0x0068) puts the cause of a
  refused registration into `registration_detail` at once, with domain,
  radio interface, PLMN and — where the firmware says it — the CIoT mode
  (`modem.uc _on_network_reject`). WDS LTE Attach Parameters (0x00C6) fills
  `attach_info` with the APN and IP type the attach really used, plus one
  libqmi read (0x0085) after registering. Carrier-aggregation indications
  (LTE 0x0082/0x00C3/0x0132, NR 0x015B/0x0153/0x013F) start a read of the
  carrier list a second later. WDS LTE attach failure (0x0103) is logged
  and kept as `attach_info.failure`; RAB reject (0x00CF) and IPv6 prefix
  update (0x0134) are logged only. Nothing acts on these three.
  What was measured and what was not is in `qmi-beyond-libqmi.md`. Seen on
  the wire (2026-11-16): 0x00C6 on the RG502Q-EA, and the three LTE
  carrier indications on the Chateau's RG650E-EU. `attach_info` is filled
  on the RG502Q-EA, BM806U-E1 and RG650E-EU. Not seen: a Network Reject —
  no modem here was refused while it listened, and the BG96 (5.201) goes
  straight to GSM without trying LTE-M — and anything NR; the NR
  registrations are accepted by the RG650E-EU only. Not done from the same
  list: WDS 0x00AD (remove a delegated prefix — never sent), 0x00E3 (no
  modem here has it), and 0x00CE as a read — its causes are EMM-level
  service-request rejects, not the ESM/SM cause of a refused dial. The MBIM
  passthrough delivers no NAS indications, so this is QMI only.
- **Raw QMI/MBIM from the CLI (2026-11-15):** `wwandctl qmi` and
  `wwandctl mbim` (ubus `modem_qmi_raw` / `modem_mbim_raw`) send one request
  and print the answer undecoded. CTL and the QMI passthrough UUID are
  refused (never-SYNC). HW-checked 2026-11-15 on the NR7101 (RG502Q, QMI)
  and the LTE3301-PLUS (EG06, MBIM: native commands and QMI over the
  passthrough); the data session stayed up on both.
- **`option ipa_mode 'ipad'` (2026-11-11, 4d283f3):** an SGP.32 card
  with its own IPA runs it until the device sends TERMINAL CAPABILITY tag 84
  (IDEMIA DAKOTA IoT v1.2 DEV_REQ_8); the modem never does. With the option,
  `sim.uc declare_ipad` sends `A9 03 84 01 01` on the basic channel before
  every ISD-R open. It is opt-in because it switches the card's IPAe off. The
  name is not `ipa` because wwand-ipa owns that one. HW-verified on 5.202
  (IDEMIA card, RG502Q) with a card reset each time: without the option
  IPAe, with it IPAd and an ES10 EID read. LuCI: modem option
  "SGP.32 IPA", and the IPAe status line points to it. Deployed there as
  source over 1.8.0; originals in `/root/wwand-1.8.0-orig/` and
  `/root/luci-1.8.0-orig/`. MBIM is host-tested only. **EG25-G (3.123,
  2026-11-11):** QMI SEND_APDU without a channel id is refused with
  ACCESS_DENIED (82), so pre13 left the card on IPAe. `declare_ipad` now
  falls back to AT+CSIM on any transport error. On the Pi that gave IPAd,
  EID and 4 profiles (ships in pre14; on the Pi deployed as source
  over pre13, the original in `/root/sim.uc.pre13`). The option was removed
  afterwards and the card is back on IPAe.
- **Signal thresholds, parked (2026-11-13):** host-set thresholds on
  `SIGNAL_INFO_IND` (libqmi "Config Signal Info" 0x0050 / v2 0x006C) are
  a possible feature, not planned work. They are worth it only for a user
  who acts on signal events, such as mwan3 failing over. The reasoning is
  in `design/qmi-surface-survey.md`, "Open" item 4.
- **Arcadyan AW1000 built-in profile (2026-11-12, #86):** `lte_power`
  (tlmm 30, 1 = on) plus the two RGB lamps from #77. Reporter-tested with
  `wwandctl repower` (WAN back after ~63 s, NSS offload intact); not tested
  here, no AW1000 on hand. `lte_reset` stays out until its polarity is
  measured.
- **LED running light (2026-11-08, from #48):** the `tech` style takes
  `sweep: true` — the technology LEDs run oldest-first every 300 ms while
  the modem searches, on a timer of the board instance (`board.uc`
  `self.leds`; the status tick that plans it comes every 10 s). One LED
  blinks instead; steady over blinking over the light when entries share an
  LED. Host-tested (`test_board` section 8) and run against the real LEDs of
  the LTE3301 (5.201) from a /tmp board file: `#.. .#. ..#` at 300 ms, `..#`
  once on 4G.
- **Foxconn FCC unlock over MBIM (2026-11-09, from #75):** a T99W175 with
  Foxconn ids (`^CUSTOMER: 6`, `105b:e0ab`) is FCC-locked in MBIM mode, and
  wwand unlocked a Foxconn only on the QMI path. Now `modem_mbim.uc
  radio_off` also fires when our Radio State set is refused or leaves the
  software radio off (ModemManager's trigger, 1.24.0), and for a Foxconn
  modem sends the DMS Foxconn FCC authentication over the passthrough: v2
  with ModemManager's 105b magic, then v1 with 0 (`qmi_backend.uc
  fcc_foxconn`). Host-tested (the v2 magic against the 105b shell pipeline);
  not HW-tested — our T99W175 is not locked; mrhaav's runs locked as
  `^CUSTOMER: 6` and has been asked to test it (#75).
- **`option modes` on MBIM, natively (2026-11-08, from #75):** the MBIM
  init writes the modes as the Register State `DataClass` from MBIMEx 2.0
  on (`modem_mbim.uc sync_modes`, ModemManager's mapping, CUSTOM for the
  class a modem names that way), over the passthrough NAS on MBIM 1.0, and
  reports them otherwise; before, MBIM ignored `option modes` without a word.
  The QMI and MBIM init writes of modes / PLMN / RAT order now carry a
  permanent change duration, as the settings editor's always did. HW-read on
  a T99W175 (HP notebook, Debian + ModemManager, 2026-11-08): CUSTOM is its
  5G SA, the 5G_SA bit is dropped, the mask survives a modem reset, and no
  RAT order with NR is accepted. HW-run through wwand on the same notebook
  under OpenWrt (2026-11-08): `lte,nr5g` written as 0x80000060 and held,
  skipped on restart and after a modem reset, `umts,lte,nr5g` restored as
  0x8000007c. Open: the LuCI mode editor on an MBIM modem without a
  passthrough (FM350) still has no native path. **QMI first, NSA/SA apart
  (2026-11-12):** what CUSTOM means on a T99W175 changes with firmware AND
  carrier profile (F0.1.0.0.9: `td-scdma, 5gnr` with GC, `lte, 5gnr` with
  SC), and SA was off on mrhaav's modem because of `^NR5G_MODE: 1`, not
  because of any data class bit (#75). So `sync_modes` now does what
  ModemManager 1.24.0 does: modes over the passthrough NAS when there is
  one, the DataClass (CUSTOM in place of its class) only without it, no
  fallback. NSA vs SA is `option nr5g_mode` (`atcmd.uc nr5g_mode_commands`:
  Foxconn `AT^NR5G_MODE`, Quectel `nr5g_disable_mode`), the Android split.
  HW-run on the NR7101 (RG502Q-EA, 5.202, 2026-11-12): `nsa` wrote 1 and
  read it back, `both` wrote 0, a matching value was only read ("already
  set"); option removed afterwards, modem back on 0. The T99W175 side and
  the NAS-first modes path are host-tested only (no T99W175 available,
  mrhaav to test). hwtest -F on all reachable devices: no import or
  runtime errors. LuCI:
  "5G NR mode" under the modem's radio settings (luci-app-wwand). Found on the way: the forced
  `option at_over_mbim` tunnel ran no init list at all, and its engine sent
  setting steps as JSON; it now runs `modem_common.init_commands` through the
  runner the tty engine uses (`atcmd.uc run_sequence`).
- **The NR leg in the carrier list (2026-11-13, #75):** the list had only
  LTE rows on QMI and MBIM-passthrough modems, because `GET_LTE_CPHY_CA_INFO`
  is LTE-only. Now `qmi_backend.uc ca_with_rf` adds the primary carrier of
  each leg the list lacks from NAS `GET_RF_BAND_INFO` (band, channel,
  bandwidth), the way Android's `PhysicalChannelConfig` is built. It runs
  after the CA ladder, not as a rung of it, so the RG650E keeps its
  `AT+QCAINFO` SCCs. `AT+QCAINFO` is sent to Quectel (or an unnamed
  manufacturer) only. Read by hand on 2026-11-13: the T99W175 answers the CA
  info with InformationUnavailable while idle, and that is why it fell
  through to the QCAINFO ERROR; the RG502Q-EA refuses the newer NAS NR-CA
  messages (InvalidQmiCommand). HW-run on the T99W175 (openwrt-elitebook,
  LTE only): no QCAINFO any more, `ca` = an LTE PCC with 10 MHz and PCI 409,
  `serving.lte` now with bandwidth. The NR row is host-tested only, since
  neither modem has 5G coverage here. **Its band reaches `serving.nr` too
  (2026-11-13, later):** the reporter's T99W175 on n78 in SA showed serving
  band 48 next to the row's n78, because `fill_serving_band` derived the band
  from NR-ARFCN 642048, which n48 shares with n77/n78. `serving_from_ca`
  now copies the band the modem named. Host-tested; still no 5G here.
  **Two more from the reporter's NSA/SA data (2026-11-14):** after an
  NSA -> SA switch `serving` still showed an LTE cell and band 48.
  `preserve_serving` judged the carried object by whichever channel matched
  first; the NR channel had not changed, so the LTE leg came along. It now
  checks each leg against the new read and drops one the read lacks, and the
  band the modem names replaces a carried-forward derived one. In NSA the
  T99W175 lists only LTE in RF band info, so the NR band there is still
  derived from the channel (48 for n78) and stays open. MBIM: one register
  report while registration was lost logged "registration lost" and started
  a registration each, until the state reached REGISTERING after the
  preferred-list reads; a band/RAT change gave ~120. Now once per loss.
  HW-run on the EG06 (MBIM, LTE3301-Plus): the tree before the fix logged
  399 of them on the hwtest band change, its re-attach timed out, and the
  MBIM error limit rebooted the box, twice; with the fix three changes and a
  re-attach gave 4 lines and all checks passed. Stable v1.8.0 has the same
  code. The serving fix is host-tested only (no 5G here).
  luci-app-wwand: Modem Tools says when `option modes` will undo a radio
  technology change at the next modem start (the reporter's "LTE gone after
  a power cycle" was `modes 'nr5g'` re-applied).
- **`nr5g_mode` over QMI first (2026-11-13, #75):** Qualcomm firmware
  keeps the NSA/SA switch in the NAS system selection preference (SET TLV
  0x2E, GET TLV 0x2B, not in libqmi), and the vendor AT commands front it.
  `modem_common.uc apply_nr5g_mode` reads it and writes it only when it
  differs, on QMI modems (`step_confnet_apply`) and over the MBIM passthrough
  (`sync_modes`). AT is the fallback, and NCM keeps the AT init step. The
  write goes WITHOUT change_duration: the RG502Q-EA refuses 0x2E next to one
  with MissingArgument. HW-run 2026-11-13 on the RG502Q-EA (5.202) and the
  T99W175 (openwrt-elitebook): `nsa` -> "set (QMI, was 0)", rerun -> "already
  set", `both` -> "set (QMI, was 1)". On the RG502Q a value written over QMI
  survived AT+CFUN=1,1. That T99W175 firmware (F0.0.0.3.0.GC.003) answers
  `AT^NR5G_MODE?` with ERROR, so QMI is its only way. Options removed
  afterwards, both modems back on 0. Side finding: the Chateau's RG650E
  stands at 1 (SA off), not changed.
- **Why 5G stays off (2026-11-13):** `status` → `nr5g`. It reports whether
  the LTE cell offers an NSA anchor and whether the network restricts DCNR
  (NAS System Info 0x4E/0x4F), whether EN-DC is on (NAS Get ENDC Config), and
  the SSP nr5g_disable_mode, all read on the slow tick by `modem_common.uc
  collect_nr5g`. The one blocker is logged once. HW-read: the RG502Q-EA and
  the T99W175 have no anchor here. The Chateau's RG650E on Telekom has an
  anchor, EN-DC on, but `DCNR restricted yes` (the tariff), and SA is off from
  the factory.
- **Throttled APN off the recovery ladder (2026-11-13):** a dial the modem
  ends with internal 209/211/258 ("PDN ... call throttled") no longer counts
  toward the ladder. The retry waits for the time the modem reports (WDS Get
  PDN Throttle Info, libqmi 1.38). Status `contexts.<n>.throttle`. QMI only.
  Seen in the field on the BG96 (5.201) with an NB-IoT card: 8 throttled
  dials walked the ladder toward a modem reset. Host-tested (test_daemon,
  test_qmi_backend). Not HW-triggered with the new code, because the BG96
  then lost LTE-M service and fell to GSM, where the card is refused with SM
  cause 33 (counted, correctly). Its iotopmode is now 2 (LTE-M + NB-IoT,
  was 0) and nwscanseq 030201.
- **A control device before its netdev (2026-11-08):** after a modem reset
  the T99W175 (mhi-pci-generic) announces `wwan0mbim0` before its netdev;
  the modem was started without one, the netdev kept its kernel name and
  the interface stayed down until a wwand restart. `start_modem` now waits
  for the netdev (`NETDEV_SETTLE`, 15 s; its hotplug add starts the modem,
  the waiting tick retries at that bound) and only then starts without one;
  a control device that leaves ends the wait. HW-verified: reset -> wait ->
  rename to `wwand0` -> connected, no restart.
- **SIM card per interface, `option iccid` (2026-11-07, from #39):** an
  ifup on a modem running another card takes one step towards it — slot
  switch or eSIM profile enable (`siminventory.uc bind_plan`) — and dials
  once the modem registered on it; refused while another interface bound to
  a different card uses the modem (first come wins, `bind_holder`); a card
  change under a bound interface takes it down (`daemon.uc sim_release`);
  manual slot switches / eSIM enable-disable answer `sim_in_use` unless
  `force`; the bring-up asserts the bound card's slot instead of `sim_slot`
  (`sim.uc boot_slot`). LuCI: "SIM card" on the interface form
  (luci-proto-wwand, choices from sim_inventory), error codes, status-page
  row, the slot buttons ask before forcing (luci-app-wwand), `sim_slot` help
  amended. HW-verified on the NR7101 (RG502Q-EA, two cards, 2026-11-07):
  refusal while the other card's interface is up; `ifup` switching slot 2 ->
  1 and back, the way back registering and dialling 14 s after the ifup;
  `wwandctl slot` refused under a bound interface, `--force` releasing it;
  the boot slot following the bound card. Three faults found there and fixed
  before this commit: the reconnect path dialled the new interface before
  its card was read, the attach profile took the APN of the interface bound
  to the other card, and an ifdown left the switch holding the modem. The
  slot-1 card itself gets no service there (EMM detached / not subscribed),
  so a dial on it could not be shown. LuCI form and status row checked on
  the same box (luci-app/-proto from the working trees; the box keeps them).
- **Stuck offline (2026-11-07):** the RPi4's EG25-G (192.168.3.123) was
  left offline by a recovery modem reset it acknowledged and never performed,
  and from offline refused every mode but reset (INVALID_TRANSITION) — the
  ladder then climbed towards a reboot that does not cut its USB power. The
  QMI bring-up now leaves a refused online through the mode's way out
  (offline: reset; else low power first) and says *stuck offline* instead of
  climbing; an acknowledged admin/ladder reset is watched for the modem
  staying offline on the bus (`modem_init_qmi.uc reset_out_of_offline`,
  `modem.uc watch_reset`, gotchas.md). HW-verified on the Pi (2026-11-07,
  main + this change via hwtest): online refused → "resetting it" → 30 s
  later "stuck offline … retrying the reset in 600 s", `control_note` set,
  state SET_OPMODE, the attempt counter stays (9) — no ladder. wwand keeps
  running there; the modem itself still needs a physical power cycle. Seen
  on the way: after ~10 h offline its QMI stopped answering altogether (CTL
  alloc and SYNC time out, AT still CFUN 7); a hub-port disable/enable
  (`1-1-port1/disable`) brought QMI back after ~130 s, still offline. The MBIM passthrough reset (`modem_mbim.uc reset`) has the same
  offline → reset shape and is not covered yet. The Pi's SIM (Vodafone IoT
  profile) is rejected on LTE (CEER 6,259) and was roaming-blocked on 2G
  (roaming_preference now 255) — separate thread.
- **LED styles `tech` and `signal_color` (#77, 2026-11-05):** a board
  file's `leds` may be a list of entries. `tech` lights one LED per
  generation (2G..5G, `cumulative` or one at a time for an RGB lamp,
  per-LED `weak` = on/blink/off at or below `weak_bars`, optional `signal`
  and `searching` LEDs); `signal_color` shows the bars as the colour of one
  RGB or red/green LED. The daemon tick hands the generation over as `gen`
  (`board.uc generation`: 5G NSA from rat_fine). LEDs are written only when
  they change. Host-tested with the Xunison D50 and AW1000 files from the
  issue; no test device has such a panel, so HW is the reporters' (4IceG,
  kuncy7). The sweep (#48) is built (`board.uc` `SWEEP`); not built: the LuCI
  LED page.
- **rmnet_nss after a restart (#78, 2026-11-05):** the probe needed a
  `<parent>_1`, which the first start had renamed to `wwandN`, so a restart
  fell back to a datapath that cannot serve `qmi_wwan_q` and looped on
  `mux_backend_unavailable`; the adoption's exact-MAC check refused the
  XT-Martinez driver's MAC + n children. Both now ask the sysfs parent link
  (`datapath_rmnet_nss.uc child_of`, see gotchas.md); a `qmi_wwan_q` parent
  with any child is claimed. HW-verified on the NR7101 (RG502Q-EA,
  2c7c:0800, which the driver gives `use_rmnet_usb`) with `qmi_wwan_q` 1.5.0
  from the XT feed, built for its 6.18.55 kernel in
  `/vol/release/nr7101/openwrt-ci` (upstream 116414a + the CI LTE-power
  patch), `qmap_mode=2`: the old code fell back to `rmnet` on the restart and
  looped, the fix adopted `wwand0`/`wwand1` (MAC + n, `device` -> `wwan0`) on
  two restarts, the second taking over the live session. To set it up again:
  stop wwand, unbind `2-1:1.4` from `qmi_wwan`, `insmod qmi_wwan_q.ko
  qmap_mode=2`. Back to `qmi_wwan` (bind `2-1:1.4`) the modem needed a
  `modem_reset` before usbnet sent again (tx_errors, rx 0; 2026-11-05).
- **QMAP DL aggregation default 31 KB (#79, 2026-11-05):** the per-model and
  per-board size tables are gone; every modem is asked for 31744 bytes and
  may clamp it (its echo sizes the receive side). 31 KB, not ModemManager's 32 KB, because the receive skb
  of 32768 + overhead needs a 64 KB allocation (netlink.uc
  `DEFAULT_DGRAM_SIZE`). New optional datapath entry `dgram_max`: the vendor
  datapaths (rmnet_nss, rmnet_nss_mhi) cap the request at the driver's fixed
  buffer. Measured by kuncy7 on an RG500Q-EA: CPU0 per 100 Mbit/s 10.9 % ->
  7.6 %.
- **Watchdog reset order (#76, 2026-11-02):** the zero-rx / TX-stall
  watchdog (`modem_common.trip_zero_rx`) went straight to the board repower
  where the board had one — a GPIO reset or power cut, skipping the modem's
  own reset. It now resets the modem first, as `modem_reset` does, and the
  board repowers only when that reset is refused or the modem is still on the
  bus after `reset_fallback` (default 30 s). Reported by marcinnet-25 on a
  Zyxel LTE7480-M804 (reset GPIO).
- **RAT priority (#75, built and HW-tested 2026-10-30):** `option rat_order`
  + `modem_get/set_settings` `rat_order` (+ `rat_order_writable`,
  `not_applied`) + LuCI Modem Tools *RAT priority* editor and the modem-page
  option; the `rat_order` config warning flags a supported RAT missing from
  the acquisition order (QMI validate pass and MBIM init alike). MBIM has no
  native order, so MBIM goes through the passthrough (reference.md "RAT
  priority"). hwtest `ratorder` checks + func and a CDP GUI test passed on
  every listed device but the blocked X3000 (Chateau read-only); every
  order was put back and compared. Firmware findings, all handled: the BG96
  lists eMTC/NB-IoT as NONE slots and refuses them (order then read-only);
  the EG06 over MBIM accepts an order and drops it at the next radio cycle
  (`not_applied`). Same run: hwtest `stage.sh` had been making `/usr`,
  `/etc`, `/lib` on every device non-root and 0775 — fixed, devices
  repaired (gotchas.md, tar entry).
- **TX-stall watch (built 2026-10-29, after pre30):** the daemon tick reads the
  kernel's `tx_timeout` count of each modem's data netdev, reports `tx_stall`
  in status (LuCI "TX stalls"), and a stall lasting `tx_stall_timeout`
  (default 120 s, 0 = watch only) takes the zero-rx recovery, only while a session of that modem is up. First seen on
  hardware by marcinnet-25 (#72, Quectel EG12, pre31, 2026-10-29): the stall
  was detected and tripped at his 60 s, but the counter re-fired every ~30-35 s,
  not every ~5 s, and the reset went over AT (QMI no longer answered), where
  `modem_common.at_reset` threw `access to undeclared variable guard` (in every
  release since 3a1fcc4, 2026-10-01, stable included). Fixed on main and
  HW-checked on the NR7101 (real engine, real CFUN=1,1, one callback);
  on stable as f25bcdc (cherry-pick, in v1.8.0 and v1.9.0). The trip line no longer claims "the control
  channel kept answering" — `proto_errors` is a streak reset by any answer.
- **Fork branches for the device images** (ddimension/openwrt): `chateau-ci`,
  `lte3301`, `nbg7815-update` rebased onto openwrt main and **pushed 2026-10-24**
  (backups `*-pre-rebase-2026-10-24`); openwrt/openwrt#24881 is now its two
  remaining commits. Cause of the image failures: libffi moved into the OpenWrt
  core on 2026-10-19 (openwrt/openwrt@9b835ec626) and the old forks lacked it.
  The images rebuild with the next stable release tag — check that run.
- **Board files (#48, built 2026-10-29):** `board.uc` profiles are data now
  (`leds: { style, … }` over `LED_STYLES`), and a `<model id>.json` in
  `/usr/share/wwand/boards.d` or `/etc/wwand/boards.d` (that one wins) replaces
  the built-in entry; an invalid file is ignored whole and logged, status
  `board.profile_source` names the winner. hwtest `boardfile` (func.sh) passed on
  the Cudy, NR7101, LTE3301, LTE3301-PLUS and -M209. micw's 2G/3G/4G sweep panel
  is the third LED style (`board.uc` `SWEEP`). MayorBug told on #50.
- **Issues waiting on reporters:** luci-app-wwand#16 (mrhaav — `BB3` band fixed
  in pre30; the eNodeB/sector row built 2026-10-29, luci-app-wwand 6d1abbc,
  checked on the Chateau), #73 (i18n
  packages; `pl` goes into `LUCI_WWAND_LANGS` once its po lands), #39 (MassiPi — slot-switch note fix),
  #66 (4IceG — `option mux_id '1'` + reboot suggested; the config error no
  longer walks the recovery ladder, fixed 2026-10-25; asked for `qmap_mode` to
  explain why the first boot ran unmuxed), #68/#71 (fixed,
  confirmation), #69 (`option gnss_nmea 'fix'` built 2026-10-25, measured on the
  NR7101's RG502Q: 28 → 3 sentences/s; EG12 untested — reporter to confirm), #70 (mrhaav — T99W175 `AT^TEMP?` → TSENS built 2026-10-28, keyed on the
  `QUALCOMM` manufacturer name; reporter to confirm), #48. #67 and #72 closed
  (#72: the freezes were the EG12 hanging on a weak signal). Two-week rule: a delivered issue with no answer for 14 days is
  closed.
- **PRs:** #50 (MayorBug, draft, conflicts) waiting on a rework. #60 and #65
  (xhudan) merged with follow-ups.
- **Upstream:** openwrt/packages#30185 (pins 1.9.0; maintainer review
  CHANGES_REQUESTED since 08-07; the bot's oldest open point — unversioned
  `+ucode` — is answered by the #67 floor once the PR is updated, which is done
  only on request), openwrt/luci#8917 (no maintainer review yet).
- **Not built, documented:** a modem with ONE dead QMI service is never reset —
  `docs/design/dead-service-recovery.md` (decision pending: auto-recover vs.
  report only). Bands > 64 on a legacy-only LTE modem still go out as the
  extended TLV alone.
- **Test devices:** only those in `../test-devices.txt` (workspace); HW tests run
  through `../hwtest/run.sh` (procedure and pitfalls in `../hwtest/README.md`).
  The LTE3301-PLUS (EG06-E, now in MBIM mode) does not register with its current
  SIM, so its `connect` check fails for that reason alone.
- **The plugin card-identity interface, and `retry_sim` (2026-11-21):** two deps
  a card-serving plugin (wwand-rsim) needs around a reader card, shaped with the
  maintainer's #80 review in mind — PIN entry belongs in the plugin, not the
  core. `deps.reader_card(ref, card)` publishes the identity of the card a
  plugin serves a modem (the card never appears in the modem's UIM slots,
  HW-proven RG502Q-EA 2026-11-14; the core's reads adopt it, `sim.uc`
  read_identity/unlock_uim), and `deps.retry_sim(ref)` resumes a modem that had
  stopped for want of that card — the backends' own `retry_sim`, until now
  reachable only through the full card-change process (`sim_changed`). The core
  sends no PIN on any of these paths.

## What it is

An event-driven **ucode** connection manager for OpenWrt cellular modems.
**Three control backends — QMI, MBIM, NCM** — behind one daemon-neutral
contract. The daemon owns the modem and context lifecycle and drives netifd over
ubus with `no_proto_task=1`; netifd keeps all addressing and routing.

Config lives in `/etc/config/network` (`wwand_modem` / `wwand_sim` / an
`interface` with `proto wwand` / `wwand_globals`). wwand manages **only**
`proto wwand` and coexists with uqmi/umbim/comgt-ncm; handing an interface over
is always user-triggered.

## Shape

| | |
|---|---|
| Packages | `wwand` (base, no backend) + `wwand-qmi` / `-mbim` / `-ncm` / `-mhi` / `-esim` / `-gps` / `-apntest`, plus two optional datapath add-ons in the feed. Plugins in their own repositories: `wwand-ipa` (SGP.32 eIM), `wwand-qlog` (Quectel QLog diag capture), `wwand-rsim` (remote SIM: readers, phones over Bluetooth SAP, other modems' cards), `wwand-ims` (VoLTE / IMS for a LAN SIP phone) |
| Datapath | one plug-in interface (`docs/datapath-interface.md`): built-ins `rmnet`, `qmimux`, `vlan` (MBIM), pseudo-modes `raw_ip` and `ethernet` (802.3, WDA-less QMI stacks); add-ons `rmnet_nss`, `rmnet_nss_mhi` |
| QMAP | negotiated down a ladder v5 → v4 → v1, capped by `option qmap_version` |
| Feed | ddimension/openwrt-repo, two independent lines — stable (releases, published only by a date tag; last: 2026.11.16 with wwand 1.9.0) and main (development, `X.Y.Z_preN` from the `vX.Y.0-dev` marker, now `v1.10.0-dev`). The source repos have the same two lines (`stable` at v1.9.0). `wwand` requires `ucode (>=` the SDK's ucode `)` since #67 |
| Upstream | openwrt/packages#30185 (pins v1.9.0), openwrt/luci#8917 (luci-app-wwand v1.9.0, luci-proto-wwand v1.8.0, plus two later main commits) |

## Hardware verified (2026-10-24, main 3a12e9e, `hwtest/run.sh`)

The test devices are those in the workspace's `test-devices.txt`, nothing else.

| Box | Modem / backend | Result |
|---|---|---|
| MikroTik Chateau 5G R17 AX (203.245) | RG650E-EU, QMI + Huawei E392, QMI | connected, traffic; eUICC in slot 2 (4 profiles) read via slot switch and back; internet fallback — keeps the new version when it works |
| ZyXEL NR7101 (5.202) | RG502Q-EA, QMI | connected; reattach; band change re-attaches with the session handed back (#62); UIM Remote switched on 2026-10-24 |
| ZyXEL LTE3301 (5.201) | BG96, QMI | connected; reattach; legacy-only LTE mask (the band fix 674908a); accepts a band change without applying it |
| ZyXEL LTE3301-PLUS (5.200) | EG06-E, **MBIM** (switched from QMI 2026-10-24) | daemon clean, but no registration with its SIM (`+EMM ERROR 1,15`); UIM Remote switched on |
| Cudy LT300 v3 (3.113) | SLM770A-R, NCM | connected; reattach |
| GL.iNet GL-X3000 (3.93) | RM520N-GL, QMI + E392 | blocked by other tests; UIM Remote already on |
| HP EliteBook 850 G7 (openwrt-elitebook, x86_64) | Dell DW5932e / Foxconn T99W373, **PCIe/MHI** (`mhi-pci-generic`, `wwand-mhi`), MBIM + QMI passthrough | connected 5G NSA (ENDC); RAT priority read and in LuCI (2026-10-30, main f3f3a6a); eUICC in slot 2 listed; UIM Remote on via `AT^EFS`; borrows the NR7101's card over SSH (`donor_cond none`, the RG502Q refuses the condition TLV); the slot needs `kmod-hp-elitebook-850-g7-wwan-unlock` |
| HP EliteBook 850 G7 (openwrt-elitebook, x86_64) | Dell DW5931e / Fibocom FM350-GL (MediaTek T7xx, PCI `14c3:4d75`, `kmod-mtk-t7xx`), firmware 81600.0000.00.29.23.06_GC, **native MBIM** (MBIMEx 3.0, no QMI passthrough: `NoDeviceSupport`) | 2026-10-31, main f2c804f: FCC lock released by GTFCCLOCK (06f51e0); connected, ping 3/3, 5G SA on o2-de; IP config needs the full 60-byte query (7e4e5d8); CA over `AT+GTCAINFO?` (4e1d62d); eUICC (SGP.22 2.2.2) and APDU over MBIM; no RAT priority or NAS settings, which need the passthrough (`unsupported_on_backend`) |

Snapshot images here carry ucode 2026.10.x; the #67 floor ties the feed's
snapshot packages to the SDK's ucode, so on an image older than that they do
not install, and hwtest deploys the ucode tree as source over each device's own
`wwand_io.so`.

## Multi-SIM: what the hardware here actually is

Measured on 2026-08-30 with the read-only `multisim` summary on `modem_sim_slots`:

| Box | Modem | slots | executors | concurrency | mode | source |
|---|---|---|---|---|---|---|
| Chateau (245) | RG650E, QMI | 2 | ≥1 | — | — | inferred |
| NR7101 (242) | RG502Q, QMI | 2 | ≥1 | — | — | inferred |
| GL-X3000 (93) | RM520N-GL, MBIM | 2 | **1** | **1** | DSSA | **SYS_CAPS, exact** |
| Cudy LT300 (97) | SLM770A, NCM | — | — | — | — | no slot query on AT |

Note the two QMI rows report **no mode at all**, which is the point of the
column. Over QMI the executor count is a count of distinct logical slots in use
— a lower bound — and a lower bound of one rules nothing out: a modem with a
second executor whose other slot is empty looks exactly like this. Only the
MBIM row states a mode, because only there did the modem state the numbers.
(`mode_min` carries what a lower bound *can* support: two logical slots in use
would floor at DSDS. Neither box reaches it.)

**Everything reachable is single-executor** as far as anything here can show.
That is not a gap in the reporting:
the RG650E's own firmware settles it, since Qualcomm's MBIM implementation
(`mbimd`) writes `NumberOfExecutors` and `Concurrency` as literal `1` instead of
asking the modem — decompiled, not inferred.

So **DSSA is the shape wwand supports, and the only shape we can test.** DSDS and
DSDA are understood down to message ids and TLVs (two independent sources: a
vendor IDL tree and the RG650E's own `libqmiservices.so`), but nothing here can
exercise them, and for the NAS half there is no openly licensed carrier of those
ids — so an upstream submission would have to rest on observed behaviour we
cannot produce. Reported rather than implemented, which is why the summary exists
at all: someone holding a dual-executor modem can answer in one command what we
cannot answer for ourselves.

**The inactive slot is not reachable** on either QMI box (HW-read on 242 and
245, 2026-09-26): both physical slots map to logical slot 1, and the one not in
use is switched off. SEND_APDU on logical slot 2 is refused NOT_SUPPORTED (94),
and a logical channel opened "on slot 2" lands on the active card (both read
the same EF_ICCID). `AT+QUIMSLOT` only switches between the slots, and
`AT+QCFG` offers no dual-standby option. So a modem cannot use one card and
lend the other (wwand-rsim refuses that with this reason).

Two things worth knowing if that ever changes. The subscription encoding is **not
uniform**: NAS and WMS use one byte, 0-based; WDS, DMS, QOS and DSD four bytes,
1-based with 0 meaning "default" — a shared codec silently binds the wrong stack.
And DSDA cannot be commanded at all: there is no `SET_MSIM_SUB_MODE`, and
`nas_standby_pref_enum_v01` has no "dual active" member. It is a device property,
reported only.

## Index of the dated notes (moved to `status-archive.md` on 2026-10-24)

The topic notes that used to follow here are in `status-archive.md`, verbatim,
newest first. They are history — what was true when each was written; where one
still describes current behaviour, `reference.md` / `architecture.md` are the
place to check. One line each, with its opening sentence:

- **The zero-rx watchdog resets a modem the board cannot repower (2026-10-24)** — The zero-rx watchdog (inbound bytes frozen while QMI still reports the bearer CONNECTED) used to call `usb_repower()` and stop there.
- **Issue round 2026-10-13: AT port walk past an unopenable tty; MBIM settings refresh** — - #52 (T99W175, USB mode): the AT search ended at a tty that would not open (`ttyUSB1`, "No such file or directory") and went straight to the MBIM pipe, never trying `ttyUSB2`, where the modem answers.
- **A reattach stops the PDNs before it detaches; operator detach/attach (2026-10-10)** — `modem_reattach` (ubus) and the recovery ladder's opmode-cycle rung took the radio off — QMI DMS low_power, MBIM radio off, NCM CFUN=0, or `AT+COPS=2` — with the data sessions still up.
- **Profile flags: IPv6 prefix delegation, CLAT, address allocation (2026-10-09)** — Three interface options, all tri-state (unset = the modem profile is left as it is):
- **QMI over QRTR, and what it showed about PCIe (2026-10-04)** — ddimension/wwand#46 (xhudan) is merged: `option device 'qrtr'` runs the QMI stack over AF_QIPCRTR for an SDX modem whose QMI lives only on the QRTR bus (`qmi_over_qrtr.uc`, `wwand_io` qrtr_open/qsend/qread/qdiscover;
- **The attach profile carries the config, always (2026-10-04)** — Field case deborah-3 (LTE3301-Q222 with a Sierra MC7710 out of another box, a fresh Telekom card):
- **A dial the modem never answers frees itself; our reset keeps a live session (2026-10-04)** — deborah-3 again (Sierra MC7710, SWI9200X_03.05.29):
- **The network sets the clock (2026-10-03)** — `option nitz_time` on the `wwand_modem`, default on, LuCI flag *Set the clock from the network* in the modem settings.
- **A profile switched by somebody else is applied (2026-10-01)** — An SGP.32 IPAe profile enable on the EG25-G at 3.123 (QMI) dropped the session and left wwand on the old identity:
- **The FM350 is asked whether it is ready before it is asked what it is (#45, 2026-09-30)** — NCM bring-up now polls ATI (1 s, at most 30 s:
- **Band lists on the FM350 (ddimension/wwand#43, 2026-09-29)** — `band_lte` / `band_nr` / `band_umts` on a `wwand_modem`, contributed for the Fibocom FM350-GL, whose only band command `+GTACT` is not NV.
- **A modem waiting for its remote SIM stays off its own card (2026-09-28)** — A modem with a remote SIM assigned (wwand-rsim) runs on that card or not at all:
- **Remote SIM (wwand-rsim, 2026-09-27)** — What the plugin does now, and what the core offers it — the details, the tested hardware and the workarounds are in the wwand-rsim README:
- **A block after a card change comes back by itself (2026-09-27)** — An interface stayed down after an eSIM profile switch:
- **A new `wwand_sim` does not restart the modem (2026-09-27)** — SIM overrides are left out of the modem's reload signature:
- **A direct download's PIR reaches the SM-DP+ (2026-09-27)** — `esim_bridge.session_notify(ref, seq, cb)`:
- **Optional plugins, and the eSIM bridge's exit status (2026-09-26)** — SGP.32 eIM fleet management was first built into the core.
- **The diag port on main; QLog capture as a plugin (2026-09-26)** — The `wwand-qlog` branch (b3272e5, 528db7d, based on 55d1cf6) was split the same way as the eIM work.
- **SIM inventory, a card lent to another modem, the radio hold (2026-09-26)** — SIM inventory (`siminventory.uc`, ubus `sim_inventory`, `wwandctl sims`, LuCI Status → SIM cards):
- **What MBIMEx v3 actually buys (2026-09-20)** — Speaking v3 was the price of keeping an RM520N-GL connected (above).
- **A renew netifd cannot receive (2026-09-20)** — The daemon pushes new settings to netifd with `renew`.
- **`mux auto` on MBIM costs nothing now (2026-09-20)** — An `auto` channel used to take session 1 on MBIM, which means an 802.1q tag on every frame in both directions and a VLAN sub-device to route through.
- **The MBIMEx handshake had no second chance (2026-09-20)** — Found while switching a live MBIM modem's mux configuration, and unrelated to that:
- **The modem was never told what to tell us (2026-09-20)** — wwand registered indication handlers and never sent `MBIM_CID_DEVICE_SERVICE_SUBSCRIBE_LIST` (basic_connect cid 19), so what arrived was whatever each firmware volunteers.
- **Three things MBIM could always do and wwand never asked (2026-09-20)** — Each is the LOWEST rung of a ladder that already had two.
- **GPS: the three pieces were all there (2026-09-20)** — wwand FINDS the modem's NMEA port during enumeration (`gps_port`).
- **MBIMEx v3 (2026-09-19)** — wwand asks for MBIMEx 3.0 at `open()` and reads the layouts of whatever the modem agrees to.
- **MBIM failures say what failed (2026-09-19)** — The QMI client reports the failing message to the recovery hook and `modem.uc` logs it (`qmi error (qmi) svc N NAME, counter M`).
- **IPv6 interface identifier (2026-09-10)** — `option ip6ifaceid` (alias `ifaceid`) pins the low 64 bits of an interface's IPv6 address while the network keeps assigning the prefix.
- **Modem status page: live signal graphs (2026-09-10)** — The LuCI status page is now warnings → graphs → panels.
- **Startup banner (2026-08-31)** — Three lines at every start, so a posted log answers the questions that used to need a reply from the operator:

## Known open

- **DONE (2026-09-21) — `pdp_type` is configurable per SIM.** `wwand_sim` now
  carries it beside `pincode`/`apn`/`auth`/credentials, case-folded and
  validated exactly like the interface's (an unrecognised value is reported and
  dropped rather than silently becoming dual stack). Asked for in
  ddimension/wwand#35: an FM350-GL holding eSIM profiles from three Indonesian
  carriers, where by the reporter's tcpdumps XL answers IPv6 and Smartfren and
  IM3 do not — so the question is not "does this box want IPv6" but "does this
  SIM's carrier have it", which a global knob cannot say. The same parser
  warning turned up independently on an RM520N-GL the next day, and again here
  on the NR7101 (2026-09-21), so the expectation is not one person's.

  Accepting the key was the small half. Every consumer read the family off the
  INTERFACE, so the inventory below all had to move to
  `context_common.effective_pdp()`, which resolves through `conn_cfg` and
  carries the `ipv4v6` default in one place instead of eight:

  | Where | What read it |
  |---|---|
  | `context.uc` | four sites (profile setup, the AT `CGDCONT` string, the type check, the re-apply comparison) |
  | `context_mbim.uc` | the MBIM `IpType` at activation |
  | `context_ncm.uc` | `eff_config()`, whose override list was exactly `apn, auth, username, password` |
  | `modem_mbim.uc` | the ATTACH profile |
  | `modem_ncm.uc` | `attach_cfg()`, which returned `ctx.config` unfiltered |
  | `daemon.uc` | the dynamic DHCPv6 subinterface gate |

  The two NCM rows were the ones that would have shipped broken: the unit tests
  for the parser and the resolver both passed while NCM went on dialling
  IPV4V6 for a card that had said IP. What caught them was a BACKEND test —
  interface `ipv4v6`, card `ipv4`, assert the AT line on the wire — and the
  override list is now one shared constant (`context_common.SIM_OVERRIDABLE`)
  so a seventh consumer cannot quietly carry a copy of it.

- **DONE (2026-08-30) — the recovery ladder no longer touches hardware on a
  protocol it has never spoken.** Every rung, the reboot included, is gated on
  one answer having arrived in the selected protocol; the permission is sticky,
  persisted, withdrawn on a protocol change, and withdrawn again when
  `option protocol` contradicts the driver (an AT port answers on QMI and MBIM
  modems too, so it cannot prove an NCM pin). `option protocol` itself is parsed
  now — it was documented, advised by the daemon's own error message, and
  silently dropped by `config.uc`.
  **One exception was cut into it on 2026-09-23** (`ddimension/wwand#40`): on a
  board that exports the modem's own named RESET line, the ladder may pulse that
  line once per outage at the repower threshold even unarmed — nothing else, no
  power cycle, no reboot, and never when the pin is known to contradict the
  driver. The gate's own origin commit had already named the case it could not
  serve ("an NR7101 can wedge so that only a power cycle clears it"), and that is
  the board the reporter runs: the arming evidence lives in tmpfs, so every
  reboot turns a modem that has worked for months into one that has never
  answered, and the rung written for that hardware could never fire. It is the
  same pulse `modem_repower` already performs unguarded when a human asks for it.
  The bound is persisted like `rung`, or a procd respawn loop would have pulsed
  once per restart.
- **TODO — the QMI surface survey is a map, not a plan.**
  `docs/design/qmi-surface-survey.md` records what the vendor QMI/RIL surface
  has that wwand does not model, ranked by value per line, with each item's
  provenance marked (citable / device-observed / proprietary) because that
  decides whether it can ever be upstreamed. Its top items are DELIVERED — the
  UIM card diagnostics, `UIM_REFRESH_OK`, long APDU, TMD thermal and CAT toolkit
  routing all landed on 2026-08-30/31, and the file marks them as such. What
  remains is unscheduled, and three entries there dissolved on inspection rather
  than being deferred (RF-band changes already arrive by another route, the
  error-rate indication carries no LTE or NR, and the sys-info rate limiter
  throttles an indication wwand never arms).
- **The cancellation family is closed AT THE PRIMITIVE (2026-08-31); a residue
  remains at the callers.** `client.destroy()` used to report `cancelled` to
  every pending callback while the client was still registered and its pending
  map still live, so a callback that reads "error" as "carry on" issued its next
  request from inside that loop: the frame went out, a timeout timer was armed,
  and the pending entry it created was wiped a moment later by the very loop
  that had called it. The response could then never be dispatched while the
  timer still fired and reported a protocol TIMEOUT on a client that no longer
  exists — straight into the recovery error counter that drives the reboot
  ladder. `destroy()` now refuses further requests and detaches from the hub
  BEFORE running a single callback, and `request()` on a destroyed client
  answers `cancelled` synchronously, so no QMI request can reach the wire from a
  cancellation callback any more.

  **What that does NOT close, and what the list below is now about:** a
  cancellation callback can still (a) fall through to a NON-QMI transport —
  verified, `sim.set_pin_lock()` reads `cancelled` as a transport rejection and
  walks on to an AT write, which does reach the modem; (b) arm a uloop timer —
  the init chain's SYNC retry re-arms up to SYNC_TRIES times after teardown,
  bounded and now wire-less, but still running; (c) mutate cached state that
  survives into the next attempt. Read the sites below with that in mind: the
  mechanical half is gone, the state half is not.

  The historical description of the family, for the sites below: Everything inside the 2026-08-30/31 range is fixed,
  with tests that use the PRODUCTION error shape — the first attempt did not, and
  a guard checking a bare `err.error` never matched a caller that wraps it as
  `{ stage, err }`, with a green load-bearing test agreeing with the guard
  instead of the caller. A whole-tree sweep in review found the rest, all older:
  - `qmi_backend.set_opmode()` hands `cancelled` to its continuation, so the
    recovery cycle, the admin reset and the SIM-reapply radio cycle all carry on.
  - a cancelled `STOP_NETWORK` immediately sends a second `STOP_NETWORK` on the
    dying client (the preserved retry treats every error alike).
  - `netsel_ops`: a cancelled GET falls through to a **permanent modem write**,
    and a cancelled SET is read as "the firmware rejected one LTE TLV" and
    retries the alternate write.
  - `sim.set_pin_lock()` reads a cancellation as "try the next transport" and
    walks UIM → DMS → AT; the APDU probe can cache `_apdu_be = 'none'`.
  - the init chain does not capture `_gen` at all: SYNC, VERSION, ALLOCATE,
    `read_info`, opmode, SIM-slot, unlock, identity, system-preference and
    `config_check` all continue or re-arm timers.
  - telemetry continues across a cancellation and can cache degraded backend
    choices (`_ca_be`, `_dsd_be`) that survive into the retry.

  **It wanted one convention, and got one — in the primitive rather than at the
  callers.** Twenty patches was the wrong shape and the entry said so; what it
  did not see was that the trap belonged to `client.uc`, which could close it
  once for everybody. The per-caller convention (a captured generation plus a
  `torn_down(err, client)` helper next to the forward declarations, since a
  `let` further down is not hoisted in ucode and fails at CALL time) is still
  what the remaining state-half sites want, and modem_mbim's reattach got one on
  2026-08-31 for exactly that reason. Severity was always narrow — a teardown
  with a request in flight. The worst of the family are writes that outlive their
  modem: a slot switch, an NV profile write, a network-selection write. Raised in
  review 2026-08-30, primitive closed 2026-08-31.
- **DONE (2026-12-04) — a different modem behind the same id starts with
  its own outage.** The counters are keyed on the modem id and persist across
  daemon restarts within a boot, so a swapped-in modem inherited the attempts,
  fired rungs and protocol errors of the one it replaced. `recovery.uc
  note_identity` now records the IMEI with the counters (from `modem_common.uc
  check_identity`, all three backends) and clears the outage when a different
  one answers; the arming stays, since that answer came over the selected
  protocol. What stays open by nature: before the replacement answers it is
  indistinguishable from the old modem gone silent, which is the case the
  hardware rungs exist for, so nothing can be cleared earlier. A modem refused
  by a pinned `option imei` clears nothing.
- **DONE (2026-12-04) — a mismatched split-package install is said at start-up.**
  `version.uc mismatched` compares every installed package built from this
  source (`SOURCE_PACKAGES`; `tools/check-packaging.py` fails when the feed
  Makefile builds one the list lacks) against the base package's version, and
  `main.uc` logs a difference at error level; status `globals.install_mismatch`
  and `wwandctl status` (`INSTALL` line) keep it visible. Files deployed by
  hand have no package version and are not compared. The feed's DEPENDS still
  carry no version.
- **DONE (2026-08-31) — the NCM/AT backend accepts a `cdc-wdm` as its AT port.**
  On a `huawei_cdc_ncm` modem the AT channel IS `/dev/cdc-wdm0` (the driver
  registers a cdc-wdm carrying AT alongside its NCM datapath), and wwand only
  resolved ttys, using the wdm as an anchor to find one. Delivered by the
  device-support branch: a cdc-wdm is a char device, not a tty, so it skips
  termios setup and uses the message-oriented path the io module already has.
- **openwrt/packages#30185** is `CHANGES_REQUESTED` on scope, which is a
  maintainer decision, not a defect list — all 34 review threads are resolved.
  The full build/runtime CI has not run on that PR since `8ffb9e3`; only the
  three FormalityCheck jobs report.
- **PCIe/MHI** (`wwand-mhi`) is validated with community testers rather than on
  hardware here.
- **eSIM over MBIM UICC** is wire-verified against libmbim 1.32 + lpac but not
  end-to-end: no eUICC-capable MBIM modem is on hand (the RG650E rejects
  MBIM_OPEN, the EG06 card has no eUICC).
- **The E182E-class QMI support is now E2E-verified** (2026-08-31, sponsor box
  with a Globe SIM): CONNECTED on 2G and traffic through the 802.3 function.
  Two HW-forced corrections landed on the way: the `ethernet` datapath must
  keep **ARP on** (the function is an L2 bridge into the GGSN segment; NOARP
  left the host with a zero dest MAC and no traffic — the mwan3 track ping
  through the modem was the proof), and the client table is tiny — failed
  attempts leaked slots (teardown destroyed clients without CTL RELEASE_CID),
  so teardown now releases while the transport is up and ClientIdsExhausted
  triggers an AT+CFUN stack reset instead of a retry spiral. The DMS fallback
  caveat stays — without UIM an empty slot surfaces as registration timeout,
  not SIM_BLOCKED (documented in `modem_quirks.uc`).
- **v1 (plain QMAP) end-to-end on the RG650E** did not carry traffic in a
  deliberate downgrade test even through the create path, while v5 does. Not
  chased: no configuration here runs v1.

## Before a release

1. `cd tests && sh run_tests.sh` — all green.
2. `tools/check-export-terminators.py` — the suite CANNOT catch this one. The
   host ucode accepts an `export function` closed with a bare `}`; OpenWrt's
   refuses the module and blames the next export several lines down. It shipped
   that way in v1.6.4 (`wwandctl_fmt.uc`, ddimension/wwand#17) with every test
   green.
3. `tools/check-packaging.py --makefile ../repository/wwand/Makefile` — and again
   with `--makefile <pkgs>/net/wwand/Makefile --tarball <release>.tar.gz`.
4. The LuCI repos, which have no runner of their own — in `luci-app-wwand`:
   `node tools/test-format.js`, `node tools/test-modemsid.js`,
   `node tools/check-detached-methods.js`
   (and `--self-test`, which proves that checker still recognises the shapes it
   claims), `tools/check-xss.py`, and `node --check` over every shipped `.js`; in
   `luci-proto-wwand` the `node --check`. Step 4 exists because the frontend
   checks were written, then run by hand, then not run: `fmtRegistration`
   aliased without its receiver threw on every draw of the Registration column
   and shipped with a green suite, because the suite called it WITH a receiver
   and the view did not (openwrt/packages#37, 2026-09-21).
4a. Nothing to run by hand for the doc checkers: step 1 already runs
   `check-map.py`, `check-anchors.py --since HEAD` and
   `check-export-terminators.py` after the suites and fails on any of them.
   Step 2 stays listed because of the defect it names, and running it again
   costs nothing. What `--since HEAD` cannot see is a shift that is already
   COMMITTED: after a pass that removes or adds comment lines, run
   `tools/check-anchors.py --since <the commit before it> --fix` once.
5. **Two lines (since 2026-10-04):** releases are tagged on the `stable` branch,
   never on main; main carries the `vX.Y.0-dev` marker of the minor it develops
   (currently `v1.9.0-dev`) and ships as `X.Y.Z_preN` on feed main. A patch
   release: get the fix onto `stable` (cherry-pick `-x` from main, or fix on
   stable and merge stable into main), run 1-4 there, tag `vX.Y.Z` on stable —
   in luci-app-wwand / luci-proto-wwand only where they changed. Opening a new
   minor: merge main into stable, tag `vX.Y.0` there, tag `vX.(Y+1).0-dev` on main.
   Pin the **commit** (`git rev-parse vX.Y.Z^{commit}`), never the tag object.
6. Feed, on its **stable** branch for a release (its **main** for a development
   pin): `scripts/bump-source.sh wwand vX.Y.Z` (and the LuCI packages that were
   tagged) — the channel comes from the feed branch, the commit must be on the
   source branch of the same name; version, release and SDK hash in one go;
   verify the Makefile actually changed. Rules: the feed's CLAUDE.md.
7. One feed push, then wait: a push to feed stable only BUILDS. Devices get it
   with the release tag (`scripts/release-stable.sh`, only when asked), which
   is what publishes stable and starts the images.

The traps in steps 2 and 5-7 have each fired at least once; `gotchas.md` says how.
