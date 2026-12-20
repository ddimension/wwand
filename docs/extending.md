# Extending wwand

wwand is built to be **extended by data, not by branching code**. Adding a modem
usually means adding a row to a table; adding a feature means adding one
declarative schema entry or one small module behind an existing contract. This
guide is the map: what to touch, where, and how to test it.

Every change is host-testable — see [§9 Testing](#9-testing). Run the suites
before every commit; reproduce a field problem as a mock scenario first.

**Contents**

1. [Adding a modem / firmware quirk](#1-adding-a-modem--firmware-quirk)
2. [Adding a config option](#2-adding-a-config-option)
3. [Adding a control backend](#3-adding-a-control-backend)
4. [Adding a datapath backend](#4-adding-a-datapath-backend)
5. [Adding telemetry](#5-adding-telemetry)
6. [Adding a ubus method](#6-adding-a-ubus-method)
7. [Extending the LuCI UI](#7-extending-the-luci-ui)
8. [Adding a board profile](#8-adding-a-board-profile)
9. [Testing](#9-testing)

---

**Where a change belongs**, before the recipes below — most of the time the
answer is "a table, not a branch":

```mermaid
flowchart TD
  Q{"what are you adding?"}
  Q -->|"one modem misbehaves"| A["modem_quirks.uc<br/><small>a table entry, keyed by model</small>"]
  Q -->|"a vendor's AT dialect"| B["ncm_vendors.uc<br/><small>dial / auth / telemetry recipe</small>"]
  Q -->|"a config option"| C["config.uc<br/><small>MODEM_KNOWN_OPTS / SIM_KNOWN_OPTS + the section parser</small>"]
  Q -->|"a whole control protocol"| D["a new backend package<br/><small>the daemon-neutral contract</small>"]
  Q -->|"a way to build the kernel link"| E["datapath_&lt;name&gt;.uc<br/><small>an add-on package</small>"]
  Q -->|"a value to show"| F["telemetry_*.uc → status → LuCI"]
  Q -->|"a new ubus call"| G["ubus.uc + the ACL file"]
  Q -->|"a board's GPIOs or LEDs"| H["board.uc<br/><small>a profile keyed by board.json</small>"]
```

## 1. Adding a modem / firmware quirk

Quirks are **pattern-gated data tables**. You match the modem model (a regex)
and declare what it needs — no `if (model == …)` in the flow logic. Pick the
table that matches the kind of quirk:

| Quirk kind | Where | Shape |
|---|---|---|
| **AT command at init** (carrier-config, mode, vendor tweak) | `src-ucode/atcmd.uc` → `MODEL_QUIRKS` | `{ pattern: '<regex string>', commands: [ 'AT+…' ] }` |
| **Expectation / validation + operator warning** | `src-ucode/modem_quirks.uc` → `QUIRKS` | `{ match, expect:{…}, warn:[…], init_commands:[…] }` |
| **QMAP aggregation datagram size** | nothing to add: one default (`netlink.uc` `DEFAULT_DGRAM_SIZE`, 31 KB), negotiated with the modem | `option dl_datagram_max_size` overrides; a vendor datapath caps it via `dgram_max` |
| **Protocol-switch recipe** (QMI⇄MBIM `AT+QCFG="usbnet"`) | `src-ucode/protocol_switch.uc` | per-vendor set/reset/query commands |
| **usbnet mode-switch** (PPP-only → rich mode) | `src-ucode/modeswitch.uc` | per-vendor `{ set, reset, query }` |
| **AT port mapping** (which ttyUSB is AT/at2/gps) | `src-ucode/atport.uc` (generated) + `atcmd.uc` `LOCAL_PORTS` | `usbid → { ifnum: role }` |
| **NCM dial + telemetry recipe** | `src-ucode/ncm_vendors.uc` → `VENDORS` | per-vendor `dials` + `telemetry` blocks |
| **Cell lock** (`lock_4g` / `lock_5g`) | `src-ucode/cell_lock.uc` → `DIALECTS` | `{ name, persist, available, read, write }` — see [Cell-lock dialects](#cell-lock-dialects) |

### Worked example — "my modem needs an AT command at startup"

Say a new modem needs `AT+MYCMD=1` before registration. Add one row to
`MODEL_QUIRKS` in `src-ucode/atcmd.uc`:

```
const MODEL_QUIRKS = [
    // your modem:
    { pattern: '^RG255', commands: [ 'AT+MYCMD=1' ] },
];
```

Only for what the modem needs to work with wwand — never to change a setting
that is the user's or the modem's own: the `AT+QMBNCFG="AutoSel",1` that
stood here replaced a user's carrier config at every boot (#96).

`model_init_commands(model)` returns the commands of the FIRST matching row (so a
more specific pattern goes above a broader one); the AT engine runs them
once after the modem is detected, before registration. That's it — no other code
changes. Add a `test_atcmd` assertion (`model_init_commands('RG255…')` returns
your command) and you're done.

### Worked example — "validate the live modem against a spec + warn"

`src-ucode/modem_quirks.uc` `for_model(model)` merges every matching `QUIRKS`
entry into `{ expect, warn, init_commands }`. `modem.validate_config` compares
the live modem to `expect` and surfaces mismatches as `config_warnings` (shown in
`status()` and LuCI); `warn` entries are static heads-ups. Example:

```
{ match: /^RG502Q/,
  expect: { attach_pdp_type: 'ipv4v6' },
  warn:   [ 'firmware self-activates PDP profile 2 on boot; wwand reclaims it' ] },
```

### Capability probing instead of a model gate

When a feature exists on *some* firmwares of a model (e.g. a QMI service that one
build answers with `INFO_UNAVAILABLE`), don't gate on the model — **probe** it
once and cache the winning transport with `backend.choose` (`src-ucode/backend.uc`):

```
backend.choose(self, '_ca_be', [
    { name: 'qmi', probe: (ok) => self.nas ? qmi_backend.get_ca(self.nas, ca => ok(ca != null)) : ok(false) },
    { name: 'at',  probe: (ok) => ok(!!self.at) },
], (be) => { /* use the chosen backend */ });
```

The choice is cached per modem and reset on SIM/protocol change (`backend.reset`).
This is how CA info falls back QMI → AT+QCAINFO transparently.

### Cell-lock dialects

A cell lock is spelled differently by every modem family, so
`src-ucode/cell_lock.uc` keeps one entry per dialect in `DIALECTS` and the
callers (QMI `config_check.validate`, MBIM/NCM `modem_common.run_at_init`)
only ever call `cell_lock.sync`. The first entry whose `read` answers is the
modem's dialect; a modem none answers gets a warning, never a guessed write.
Today there are three: `quectel` (`AT+QNWLOCK`), `qmi` (NAS cell config) and
`foxconn` (`AT^LTE_LOCK` / `AT^NR5G_LOCK`). A dialect whose write takes effect
only after a modem restart sets the optional sixth member `reset` to a note;
once any part of a write went in, `sync` asks the daemon for one reset
(`at_init_changed`) instead of reading the lock back, and the init after that
reset checks it.

A new family is one entry with five members (plus the optional `reset`):

```
const MYVENDOR = {
	name: 'myvendor',
	persist: null,                 // or a tag when the dialect can make a lock survive a power cycle on request
	available: (self) => type(self.at?.send) == 'function',
	read: (self, cb) => {          // cb(err) when the modem does not know the command
		self.at.send('AT+MYLOCK?', (e, r) => e ? cb(e) : cb(null, {
			lte: [ /* 'earfcn:pci', … */ ],
			nr5g: null,            // 'pci:arfcn:scs:band' or null
			nr5g_supported: false,
		}), { probe: true });
	},
	write: (self, log, want, plan, cb) => {
		// plan.lte / plan.nr5g say what differs; want.lte empty / want.nr5g
		// null means RELEASE. cb(errors), [] when everything went in.
	},
};
export const DIALECTS = [ QUECTEL, MYVENDOR, QMI ];
```

Put it before `qmi` when its read is cheaper or more specific. The read must
fail with an error on a modem that does not have the command (send it as a
probe, so that error is not logged as a warning); a read that "answers" on
the wrong vendor would make that modem take your writes. `sync` does the
compare, the release of an unconfigured lock, the read-back and the
warnings, so `write` only sends. Add a case to `tests/test_cell_lock.uc`
with a fake AT that answers like the modem, including a release.

### AT port mapping for a new USB id

The table in `src-ucode/atport.uc` is **generated** from ModemManager's udev
rules — regenerate it rather than editing by hand:

```
tools/gen-atport-table.py <modemmanager-checkout> > src-ucode/atport.uc
```

For a modem MM doesn't cover, add it to `LOCAL_PORTS` in `atcmd.uc`
(`'2c7c:0122': { '2': 'at', '3': 'at2' }`). `find_at_channels` resolves the
primary AT + optional dedicated telemetry (`at2`) channel from it.

---

## 2. Adding a config option

Config is parsed by `src-ucode/config.uc` into a normalized model. To add an
option (say a modem option `foo`):

1. **Default** — add `foo` to `modem_defaults()` (or `context_defaults()`).
2. **Parse** — read it in `modem_from_section(s)` (the `config wwand_modem`
   parser) with the right coercion (`+(s.foo ?? 0)`, `bool_opt(s.foo, false)`,
   list handling), and add `foo` to `MODEM_KNOWN_OPTS` in `config.uc` — an
   option missing there is reported as unknown in the modem's `config_notes`
   (`SIM_KNOWN_OPTS` is the same list for `wwand_sim`). The parser's section
   cases are `wwand_globals`, `wwand_modem`, `wwand_sim` and `wwand_plmnlist`;
   interface (connection) options are read in the `option modem` interface
   branch of `compat_translate`.
3. **netifd** — if it's an *interface* (connection) option, declare it in
   `files/wwand-proto.sh` with `proto_config_add_string foo` so netifd tracks it
   (the daemon reads uci directly, but this keeps change-detection clean).
4. **Consume** — read `self.config.foo` in `modem.uc`/`context.uc`.
5. **Migrate** — if old configs carried it inline, add it to `MIGRATE_MODEM_OPTS`
   in `config.uc migrate_plan` so it moves to the right section on conversion.
6. **LuCI + docs** — a form field (see §6) and a row in `docs/reference.md`.
7. **Test** — a `test_config` case asserting it parses.

> **Trap:** the parser copies fields **explicitly** — an option that exists in
> `modem_defaults()` but is not read in step 2 parses to its default and
> silently never reaches the runtime. The `test_config` pass-through assertion
> in step 7 is what catches this.

The config model itself (`wwand_modem` / `wwand_sim` / `interface option modem` /
`wwand_globals`, all in `/etc/config/network`) is described in
[reference.md → Configuration](reference.md#configuration).

---

## 3. Adding a control backend

wwand has three control backends — **QMI**, **MBIM**, **NCM** — behind one
**daemon-neutral contract** (`docs/backend-interface.md`). A modem object exposes
the same duck-typed surface — written down in `src-ucode/backend.uc:20-38`: `id`,
`state`, `config`, `info`, `reg`, `active_sim`, `at`, `timing`, `contexts[]`, the
`modem_common.scaffolding` methods, `reset`, `reapply_sim`, plus the events — and
its contexts produce an
**identical `settings` shape** (`{ipv4{addr,prefix,gateway,dns[]}, ipv6{…}, mtu}`),
so `daemon.uc`, the netifd shim and the ubus API stay protocol-neutral.

To add a backend `xyz`:

1. **State machines** — `src-ucode/modem_xyz.uc` + `context_xyz.uc`. Reuse the
   shared core in `src-ucode/modem_common.uc` (`scaffolding`, `make_fail`,
   `note_connect_failure_light`, `watch_driver`, `open_at`/`close_at`/
   `telemetry_at`) and `context_common.uc` (`rx_stall_watch`, `zero_rx_limit_ms`)
   — do NOT re-implement them. **Import other modules by namespace**
   (`import * as foo from 'wwand.foo'`), never relative (`'./foo.uc'`), and use
   `_` not `-` in file/dir names — the bytecode precompile resolves modules only
   via the search path and cannot map hyphens (see `docs/architecture.md`).
2. **Lazy shim** — `src-ucode/xyz_lazy.uc` (an exportless plain script that
   `import`s the modules and returns `{ modem, context }`), because ucode's
   `require()` cannot load ES modules directly.
3. **Loader** — a one-line `let load_xyz = lazy_backend('wwand.xyz_lazy', …)` in
   `daemon.uc` (returns null when the package is absent) and a branch in
   `backend_for(proto)`, which returns `{ be, pkg }` (`pkg` names the package
   in the "not installed" note).
4. **Discovery** — teach `src-ucode/discovery.uc` `resolve_control(cfg)` to map
   the modem's driver/device to `xyz`.
5. **Package** — a `wwand-xyz` package in the feed Makefile (`DEPENDS +wwand`)
   with an **explicit per-file install list** (no glob-then-`rm` — every module
   is owned by exactly one package). Add each new `.uc` to the source lists in
   the repo-root **`CMakeLists.txt`** (`WWAND_UCODE_MODULES` for `export`
   modules, `_PLAIN` for `require()`d CommonJS shims) or the bytecode build's
   configure-time completeness check fails. Do **not** `CONFLICTS` the stock
   handler — wwand coexists with it and only manages `proto wwand` interfaces.
6. **Migration** — if the modem is normally driven by a stock netifd proto, add
   that proto to `migrate_plan` so a `proto xyz` interface converts to `proto
   wwand` + `wwand_modem` (user-triggered from the LuCI modem list / migrate CLI).

MBIM is the reference example of reuse: it has no native NAS, so it brings up a
**QMI-over-MBIM passthrough** (`qmi_over_mbim.uc`) and runs the whole QMI stack
(`qmi_backend`, schemas) over the open MBIM channel — which is why `wwand-mbim`
depends on `wwand-qmi`.

A new TRANSPORT for an existing backend needs no backend at all, only a hub:
`qmi_over_qrtr.uc` is the example — the QMI stack talks to `register` /
`unregister` / `send` / `close` and to `client.dispatch`, and nothing above it
knows the wire is QRTR. What such a hub has to answer for itself is what the
wire does not carry: who the client is (QRTR: one socket each), whether the
modem is there (QRTR: the name server; presence in `discovery.uc`, gated in
`daemon.uc start_modem`), and when it is gone (`on_gone`).

---

## 4. Adding a datapath backend

The control backend talks to the modem; the **datapath** builds the kernel side
of the data link. wwand ships `rmnet` and `qmimux` for QMI, `vlan` and
`untagged` for MBIM sessions, `ethernet` for an ethernet-framed netdev (NCM/ECM,
802.3 QMI), and `raw_ip` for no multiplexing at all. A vendor driver with its own
mux mechanism is added as an **add-on package, without patching wwand**.

> The contract itself — every field, the selection rules, what `setup()` returns
> and what `status` exposes — is **[datapath-interface.md](datapath-interface.md)**.
> Read that first; this section is the implementation checklist.

**1. Write it.** Ship `wwand/datapath_<name>.uc`: a `require()`-able **plain
script** (top-level `return`, like the `*_lazy.uc` shims) that RETURNS its
implementation object. `links(fx, ctx)` is the only required member — everything
around it (pruning, the parent rename, urb/MTU handling, link up, child MTUs,
the vendor `link_state` gate, uplink aggregation) stays shared.

> **Do not import wwand modules for shared state.** ucode hands a `require()`d
> plain script its **own copies** of the modules it imports, so a plugin that
> called a `register_backend()` in `netlink.uc` would populate a *different*
> instance than the daemon's and vanish without a trace. That is why the
> implementation is returned and threaded through instead. Pure helpers are
> fine; anything stateful is not.

**2. Name it so it can be found.** The name must match `^[a-z][a-z0-9_]*$` — it
becomes a module path, and `config.uc` rejects anything else (after
canonicalising, so a typed `raw-ip` is not rejected as path-shaped). It is also
the value of `option mux` and the package name, so all three read alike.

**3. Make the probe narrow.** `option mux '<name>'` names it outright and always
wins; under the default `auto` it is your `probe()` that decides, and it runs on
every box whether or not the config has channels. On hardware it does not fit,
your plugin must change **nothing**. A plugin without a probe is explicit-only.

**4. Package it** like the backend packages: `wwand-datapath-<name>`,
`DEPENDS +wwand` plus the backend package of whatever `proto` you declare, with
an explicit per-file install list. In tree, add the file to `WWAND_UCODE_PLAIN`
in the root `CMakeLists.txt` — the configure step fails on a `.uc` that is not
listed.

**5. Test it** without hardware: `tests/test_datapath.uc` drives a plugin object
through `netlink.select_backend()` / `netlink.setup()` against the fake `fx` and
asserts the action trace; `tests/test_wan6.uc` covers the daemon side, including
the missing-package `control_note`.

```
# nothing configured -> a plugin whose probe recognises this box takes over
config wwand_modem 'm0'
	option device '/dev/cdc-wdm0'

# ... or pin it, either way
	option mux 'rmnet_nss'      # this one or nothing
	option mux 'rmnet'          # a built-in: plugins are not consulted at all
```

**Two worked examples ship in tree**, and the pair is the point: same idea, two
vendor drivers, almost no shared detail.

`src-ucode/datapath_rmnet_nss.uc` (USB, `qmi_wwan_q`) and
`datapath_rmnet_nss_mhi.uc` (PCIe/MHI, `pcie_mhi`) both keep Qualcomm NSS
offload by ADOPTING children the driver already registered — the driver calls
`nss_create()` on each, and mainline rmnet would build a second set on a parent
that already demuxes. So neither creates anything, both rename onto the
context's stable name, and both make `prune()` a no-op.

What differs is everything else, and it is why they are two datapaths rather
than one with a flag:

| | `rmnet_nss` (USB) | `rmnet_nss_mhi` (PCIe/MHI) |
|---|---|---|
| child name | `<parent>_<n>` | `<parent>.<n>` — a dot |
| child MAC | the parent's | the parent's, last octet = channel |
| wire id | `0x80 + n` | QMAP `0x80 + n`; MBIM the session id, `112 + n` on an SDX7x and `n` elsewhere |
| serves | QMI | QMI and MBIM |

Their head comments cite the driver lines each decision comes from, and
`tests/test_datapath_nss.uc` / `test_datapath_nss_mhi.uc` pin them. Neither has
run on hardware — read the caveat in each file before trusting a number.

### A feature in its own package: plugins

A capability that is not meant for upstream, or that a typical install does not
need, lives in its OWN repository and hooks in through neutral interfaces. The
core never names it. Two shapes, both in docs/reference.md, "Plugins":

- **Daemon plugin** (`plugins.uc`): a plain script in
  `/usr/share/ucode/wwand/plugins/` with a tick, an eSIM guard and ubus ops
  (`modem_plugin`). Its `wwand_modem` options arrive raw as `ext`, outside the
  modem's reload signature. Example: ddimension/wwand-ipa (SGP.32 eIM).
  The one that uses most of the interface is ddimension/wwand-rsim (remote
  SIM): its own QMI client (`qmi_client`, on MBIM over the passthrough), the
  modem's AT channel, the radio park and hold (`modem_radio`, `radio_hold`),
  the card-change process (`sim_changed`), status rows, `card_source` for the
  SIM inventory, `sim_upsert`, and `stop`/`busy` so a lent card goes home when
  the daemon exits — a worked example for each.
- **wwandctl command**: `/usr/share/ucode/wwand/ctl/<cmd>.uc`, returning
  `{ run(ctx, args), help }`. The right shape when the work is really "run an
  external tool against the modem, on demand". Example: ddimension/wwand-qlog
  (Quectel QLog).

What the core contributes for such a tool is to RESOLVE and REPORT what it
needs (`status.diag_port`, exactly like `gps_port`), never to open or drive it.
The plugin keeps every effect behind an injectable `fx`, so it is host-tested
against a wwand checkout. It passes the external tool's own options through
verbatim, so it does not need a release each time the tool grows a flag.

## 5. Adding telemetry

Telemetry decoders live in the per-transport backends and are chosen per
capability:

- **QMI** — add a decoder to `src-ucode/qmi_backend.uc` returning a **normalized
  shape** (the same shape the daemon renders, regardless of transport). Verify
  the QMI message id + every TLV id against libqmi's `data/qmi-service-*.json`
  (a wrong tag silently decodes garbage) and add a hand-built-wire-buffer test to
  `test_qmi_backend` (or `test_mbim_backend` for MBIM).
- **MBIM** — `src-ucode/mbim_backend.uc` (native MS Basic Connect Extensions) or
  the passthrough (reusing the QMI decoder).
- **Selection** — wire it into the modem's per-capability resolver via
  `backend.choose` (native → passthrough → AT), and into the adaptive
  `watch_driver` refresh loop so it only polls while a consumer watches
  (`modem_signal`/`modem_cells`).
- **Surface** — the daemon exposes it via `status()` / `modem_signal` /
  `modem_cells`; keep the shape identical across backends so the UI stays neutral.
- **Radio type / IoT variant** — the canonical vocabulary lives in one place,
  `src-ucode/codec/schema/rat.uc` (GSM…5G plus NB-IoT / LTE-M / EC-GSM-IoT /
  RedCap / NTN). Add a source mapper there (`from_*`), give it a `test_rat.uc`
  case, and — since the IoT variants are only visible over AT — feed it through
  `modem_common.probe_iot_rat` (AT+QNWINFO) / `collect_caps`. It surfaces as
  `status.rat` (current fine access tech) + `status.caps` `{rats,iot_modes,ntn}`.
- **A SIM EF wwand should re-apply** (like the forbidden-PLMN list `EF_FPLMN`):
  read/write via QMI UIM READ/WRITE_TRANSPARENT with an `AT+CRSM` fallback for
  modems whose UIM rejects EF access (see `sim_plmn.uc` `read_fplmn`/`write_fplmn`),
  and register it as a `wwand_plmnlist` type so the daemon restores it before
  every radio-on.

---

## 6. Adding a ubus method

1. **Daemon method** — implement `self.my_method(args…, cb)` in `src-ucode/daemon.uc`.
2. **ubus binding** — in `src-ucode/ubus.uc`, add the method. For a deferred
   (async) reply, route through the shared `defer(req, run, watchdog_ms?)` helper
   so the request completes exactly once and a dropped callback can't leak it:

   ```
   my_method: {
       args: { modem: '', ubus_rpc_session: '' },
       call: (req) => defer(req, (reply) =>
           daemon.my_method(req.args.modem, (err, res) =>
               reply(err ? { ok: false, ...err } : { ok: true, ...res }))),
   },
   ```

   Every method callable from LuCI must accept `ubus_rpc_session: ''`
   (uhttpd-mod-ubus adds it to every LuCI call, and ucode's ubus module refuses
   an argument the policy does not declare — see reference.md, ubus API).
3. **ACL** — grant read/write in the LuCI ACL JSON (`luci-app-wwand` /
   `luci-proto-wwand` `root/usr/share/rpcd/acl.d/*.json`). The base package
   also ships `files/wwand-acl.json` (installed as `/usr/share/acl.d/wwand.json`):
   it gives the unauthenticated `nobody` user the read-only telemetry methods
   (`modem_telemetry`, `modem_signal`, `modem_cells`) — extend it only for a
   method that is equally harmless.
4. **Test** — assert it end-to-end in `test_daemon` (real ubusd) or against the
   daemon directly in `test_netsel`.

---

## 7. Extending the LuCI UI

Two packages, both editing `/etc/config/network` and calling the `wwand` ubus
object:

- **`luci-proto-wwand`** (`htdocs/luci-static/resources/protocol/wwand.js`) — the interface/connection form
  under *Network → Interfaces*. Radio/SIM options are stored on the interface's
  `wwand_modem` section via the `bindModem()` redirect (so saving converts to the
  network-native model); connection options stay on the interface.
- **`luci-app-wwand`** (`…/view/wwand/*.js`) — the *Mobile Data* status/settings
  page: live signal/cells, band/mode/roaming (pushed to the daemon at runtime,
  not UCI), network selection, SIM slots, **per-SIM overrides** (`wwand_sim`
  sections), PIN enable/disable, and eSIM.

`node --check` every JS file. LuCI cannot be host-tested — validate in a browser
on the router. For a visual tour of the existing panels (what each view looks
like and where a new field lands), see [luci.md](luci.md).

---

## 8. Adding a board profile

Board-specific modem power/reset GPIOs and status LEDs are data, keyed by the
`/etc/board.json` model id. A new router needs **no change to wwand**: its
device package (or the target's base-files) installs a board file
`/usr/share/wwand/boards.d/<model id>.json`; for a local test, or to correct a
profile, put it in `/etc/wwand/boards.d/` instead (that one wins):

```json
{
	"power_gpio": "modem-power",
	"power_gpio_active_low": false,
	"reset_gpio": "modem-reset",
	"reset_run": 0,
	"option_ids": [ "2c7c 0800" ],
	"leds": { "style": "signal_bars",
	          "names": [ "green:sig-1", "green:sig-2", "green:sig-3" ] },
	"note": "reset_run measured on the device, 2026-10-29"
}
```

Every key is optional. `power_gpio` gates the modem's USB power,
`power_gpio_active_low` says it is inverted (0 = powered), `reset_gpio` is the
modem RESET line and `reset_run` the level at which the modem RUNS on it —
state it when you have measured it (see `reset_pulse` in `board.uc` for what
guessing it from the live pin costs). `option_ids` are `vendor product` pairs
bound to the usb-serial `option` driver. The GPIO / LED names are the kernel's
(`ls /sys/class/gpio`, `ls /sys/class/leds`). `note` is free text — JSON has no
comments, so put the evidence there or in the device's commit.

`power_switch` is the other way to power a modem, for a board whose slot no
GPIO switches: a kernel module's parameter (`/sys/module/<module>/parameters/
<name>`, nothing else is accepted) that takes `off`, `on` and `cycle` and does
the whole cycle itself. The daemon writes `cycle` (after `off_ms` beside it,
when `repower_time` asks for an off time) and counts it as power control only
while the parameter is readable, i.e. the module is loaded. The HP EliteBook
850 G7's builtin profile uses `hp_wwan_unlock`'s `slot`.

`leds` is one style entry or a **list** of them, for a panel with more than
one kind of LED. Each entry names one of the styles in `board.uc`
`LED_STYLES`:

- `signal_bars` — one LED per signal bar, `names` from the weakest up, dark
  while unregistered.
- `mobile` — `red`/`green`/`orange` mobile LED and a `tech` LED that lights on
  LTE; `red` and `green` are required.
- `tech` — one LED per technology. `leds` maps any of `2g`, `3g`, `4g`, `5g`
  (NSA or SA) to an LED; `signal` is an optional LED lit while registered;
  `searching` an optional LED that blinks while the modem searches and is
  steady without a modem. `cumulative: true` lights every configured
  generation up to the current one (5G lights 4G as well); off, only the
  current one — the setting for an RGB lamp whose channels stand for the
  technologies, where two lit at once would mix. `weak_bars` (0–5, default 0)
  marks a signal at or below that many bars as weak, and each LED says what it
  does then: an entry is an LED name, or `{ "led": …, "weak": "on" | "blink" |
  "off" }` (`on` is the default). `sweep: true` runs the technology LEDs as a
  light while the modem searches, oldest generation first, one step every
  300 ms; registered, they show the technology again, and with no modem they
  are dark. It goes with or without a `searching` LED; a single technology
  LED blinks instead, and an LED another entry lights or blinks is not part
  of the light.
- `signal_color` — one LED that shows the bars as a colour. `red`, `green`,
  `blue` name its channels (at least one; a red/green LED leaves `blue` out);
  `colors` lists the colour at 1…5 bars (default `red, red, yellow, green,
  green`), from `off`, `red`, `green`, `blue`, `yellow`, `cyan`, `magenta`,
  `white`; `searching` is the colour while not registered, or `{ "color": …,
  "blink": true }`. A colour that needs a channel the entry does not name is
  refused.

Where two entries name the same LED it is lit if either lights it, and an LED
that has not changed is not written again (a re-written `timer` trigger
restarts the blink). Two panels from ddimension/wwand#77 as examples — a
Xunison Exigo Hub D50 (4G and 5G LEDs, red 5G for searching) and an Arcadyan
AW1000 (two RGB lamps):

A panel with 2G/3G/4G LEDs and a running light while it connects:

```json
{ "leds": { "style": "tech", "sweep": true,
            "leds": { "2g": "green:2g", "3g": "green:3g", "4g": "green:4g" } } }
```

```json
{ "leds": { "style": "tech", "cumulative": true, "weak_bars": 1,
            "searching": "red:5g",
            "leds": { "4g": { "led": "green:4g", "weak": "blink" },
                      "5g": { "led": "green:5g", "weak": "off" } } } }
```

```json
{ "leds": [
	{ "style": "tech", "cumulative": false, "weak_bars": 1, "searching": "red:5g",
	  "leds": { "4g": "green:5g", "5g": { "led": "blue:5g", "weak": "blink" } } },
	{ "style": "signal_color", "red": "red:signal", "green": "green:signal",
	  "blue": "blue:signal", "colors": [ "red", "red", "yellow", "green", "green" ],
	  "searching": { "color": "red", "blink": true } } ] }
```

A panel that behaves differently needs a new style there — that part is code
and goes into wwand.

The file is validated whole: an unknown key or a bad value gets it ignored
with a log line naming the problem, and `board.profile_source` in
`ubus call wwand status` shows which profile is in use. The built-in table in
`board.uc` has the same shape and passes the same validator (`test_board.uc`
checks it); entries stay there for boards wwand already supported. A new style
or loader change gets a case in `test_board.uc` with a recording fx that
asserts the GPIO/LED writes — **no hardware needed**. An unknown board keeps the
null profile (all ops no-op), so nothing else changes. The recovery ladder and
the `modem_repower` ubus method pick this up automatically; the config
`reset_gpio` option overrides the board default per modem.

---

## 8a. When `status` cannot answer it, that IS the bug

A rule that has paid for itself twice, so it is written down rather than
rediscovered: **if you cannot answer a reporter's question from `ubus call wwand
status`, the missing field is the defect** — not the thing they reported.

Two cases, both 2026-09:

- `ddimension/wwand#30` stalled for three weeks on "is wwand decoding this
  message the same way mbimcli does?" The two disagreed because mbimcli
  negotiates MS extensions v1 unless told otherwise and the v1 layout puts every
  pointer four bytes earlier. Nobody could see which layout was in force, because
  it lived in one line logged at open. One field — `mbimex` — ended it.
- `ddimension/wwand#41` had two reporters asking the same thing: the interface
  shows no gateway, so did the modem not give one, or did wwand decide not to
  install it? Both are real behaviour and they render identically. The answer
  existed only in an `ipv4 config:` line that rotates away. Two fields ended it.

The tell in both: **the maintainer could not answer it from the box either.** If
you find yourself reading source to work out what a running daemon was told,
that is the signal — a reporter has no source, no test router and no context, so
what is merely slow for you is impossible for them.

What to add, and what not to:

- Report the **input** — what the modem said, what the config resolved to, which
  backend won the ladder. Those are decisions wwand made and only wwand knows.
- Do **not** mirror what another daemon already reports. netifd owns the
  resulting routes and addresses (`ifstatus`); a second copy here is a second
  answer that drifts from the first.
- Guard the copy with `type(x) == 'object'`, not truthiness. `status` is a ubus
  method LuCI polls, and a member access on a scalar throws in ucode — which
  blanks the whole page rather than one field.

## 9. Testing

```
cd wwand/tests && sh run_tests.sh      # host-side, no hardware
```

The suites drive the **real codec** through a mock hub (`tests/lib/mockhub.uc`
for QMI, `mbim_mockhub.uc` for MBIM) and a private `ubusd` for the daemon
integration test. Everything is wired through **effect injection** (`fx`,
`transport_open`, `deps`), so a field bug becomes a scenario:

- **Codec / decoder** — hand-build the wire buffer with the libqmi-correct tags
  (mockhub `__raw` path) so a wrong schema tag fails the test, not passes silently.
- **Modem/context flow** — a `scenario()` in `test_modem` / `test_context` with
  scripted handler responses + injected indications.
- **Config** — feed `config.parse` / `config.migrate_plan` raw section objects and
  assert the model.
- **Pure logic** — unit-test the extracted helper (`modem_common`, `recovery`,
  `context_common`) directly.

Needs a host `ucode` with `fs`/`struct`/`uloop` (+ `ubus`/`uci` and a `ubusd`
binary for `test_daemon`, skipped otherwise). See
[reference.md → Development](reference.md#development).
