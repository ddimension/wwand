#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (C) 2026 André Valentin <avalentin@marcant.net>
"""Check that the packaging of this tree is complete and unambiguous.

Three invariants are stated in prose in several places — CLAUDE.md, the feed
Makefile's own comments, and the openwrt/packages review threads. Prose cannot
fail a build, and all three have been violated at least once in ways nothing
noticed until a reviewer read the release tree by hand:

  1. Every `.uc` file is installed by EXACTLY ONE package. A file owned by none
     ships nowhere — `atcmd_mbim.uc`/`atcmd_mbim_lazy.uc` did exactly that in
     wwand 1.5.1, and because `modem_common.uc` require()s the shim unguarded
     that was a runtime throw, not a missing feature. A file owned by two
     packages makes them non-co-installable.
  2. Every file the Makefile NAMES exists in the source tree. The explicit
     install lists fail closed (a new file ships nowhere) rather than open, but
     only if a rename is noticed — `datapath_qmi.uc` became
     `modem_datapath_qmi.uc` in 1.6.0 and both Makefiles had to follow.
  3. Every `$(PKG_BUILD_DIR)/files/...` path resolves, or the install step dies.

Plus the build-side list the repo's own CMakeLists.txt guards at configure time,
checked here too so a drift is caught before a build is even started.

Usage:
    tools/check-packaging.py                        # CMakeLists vs src-ucode
    tools/check-packaging.py --makefile ../repository/wwand/Makefile
    tools/check-packaging.py --makefile <path> --tarball wwand-1.6.0.tar.gz

`--tarball` checks a RELEASE rather than the working tree, which is what the
packaging actually consumes and the only form that catches "committed but not
tagged". Exit status is non-zero on any violation, so this belongs in CI and in
the release checklist.
"""

import argparse
import os
import re
import sys
import tarfile


def read_sources(root=None, tarball=None):
    """Return (uc_files, files_entries) relative to the package root."""
    if tarball:
        with tarfile.open(tarball) as tf:
            names = [n.split('/', 1)[1] for n in tf.getnames() if '/' in n]
    else:
        names = []
        for base, _dirs, fs in os.walk(root):
            for f in fs:
                names.append(os.path.relpath(os.path.join(base, f), root))

    uc = sorted(n[len('src-ucode/'):] for n in names
                if n.startswith('src-ucode/') and n.endswith('.uc'))
    files = sorted(n for n in names if n.startswith('files/'))

    return uc, files


def makefile_value(mk, var):
    """The value of `var:=...`, following backslash continuations and no further.

    Reading the assignment as a LOGICAL line matters: a pattern that merely runs
    to the next top-level word swallows the comment block that follows, and the
    prose there says things like "ship readable .uc source" — which parsed as a
    module named `.uc` and reported a package as installing a file that does not
    exist. The bug was in the checker both times it fired.
    """
    lines = mk.splitlines()
    for i, line in enumerate(lines):
        if not line.startswith(var + ':='):
            continue
        out = [line.split(':=', 1)[1]]
        while out[-1].rstrip().endswith('\\'):
            i += 1
            if i >= len(lines):
                break
            out.append(lines[i])
        return ' '.join(p.rstrip().rstrip('\\') for p in out)

    return None


def makefile_owners(mk, uc):
    """Map each installed .uc to the packages that install it.

    Understands both shapes this project uses: the `WWAND_*_UC/_CODEC/_SCHEMA`
    variables the base package expands, and per-package `$(INSTALL_DATA)` lines
    (including the one directory glob, which is legitimate because that whole
    directory belongs to a single package).
    """
    owners = {}

    def claim(f, pkg):
        owners.setdefault(f, []).append(pkg)

    # variable-driven lists; the prefix is where that variable installs to
    for var, prefix in (('WWAND_BASE_UC', ''),
                        ('WWAND_BASE_CODEC', 'codec/'),
                        ('WWAND_BASE_SCHEMA', 'codec/schema/')):
        value = makefile_value(mk, var)
        if value is None:
            continue
        for tok in value.split():
            if tok.endswith('.uc'):
                claim(prefix + tok, 'wwand (%s)' % var)

    pkg = None
    for line in mk.splitlines():
        d = re.match(r'define Package/([a-z0-9_-]+)/install', line)
        if d:
            pkg = d.group(1)
            continue
        if line.startswith('endef'):
            pkg = None
            continue
        if not pkg:
            continue

        g = re.search(r'\$\(WWAND_UCODE\)/(\S+)/\*\.uc', line)
        if g:
            # DIRECT children only: a shell glob does not descend, so claiming
            # every descendant would report a nested file as installed when the
            # real install step would silently omit it — a false negative
            # against the one invariant this tool exists for.
            prefix = g.group(1) + '/'
            for f in uc:
                if f.startswith(prefix) and '/' not in f[len(prefix):]:
                    claim(f, pkg)
            continue

        # only real install commands count — INSTALL_DATA for the modules and
        # INSTALL_BIN for main.uc/wwandctl.uc, which install as executables.
        # Matching any mention would let a COMMENT naming a module make an
        # uninstalled file look owned, which is exactly the kind of false clean
        # bill this tool must not give.
        m = re.search(r'\$\(WWAND_UCODE\)/(\S+\.uc)', line)
        if m and ('INSTALL_DATA' in line or 'INSTALL_BIN' in line):
            claim(m.group(1), pkg)

    return owners


def cmake_listed(root, tarball=None):
    """The explicit source lists the repo-root CMakeLists.txt builds from.

    Read from the TARBALL when one is given. Reading the working tree's copy
    while checking a release compares two different trees: a stale release
    passes because the tree has since been fixed, and an older good release
    fails against newer lists. Either way the answer would be about the wrong
    thing.
    """
    if tarball:
        with tarfile.open(tarball) as tf:
            member = next((n for n in tf.getnames()
                           if n.split('/', 1)[-1] == 'CMakeLists.txt'), None)
            if not member:
                return None
            raw = tf.extractfile(member).read().decode('utf-8', 'replace')
            return _cmake_lists(raw)

    path = os.path.join(root, 'CMakeLists.txt')
    if not os.path.exists(path):
        return None

    return _cmake_lists(open(path).read())


def read_source_file(rel, root=None, tarball=None):
    """The text of one package-relative file, from the tree or the tarball."""
    if tarball:
        with tarfile.open(tarball) as tf:
            member = next((n for n in tf.getnames()
                           if n.split('/', 1)[-1] == rel), None)
            if not member:
                return None
            return tf.extractfile(member).read().decode('utf-8', 'replace')

    path = os.path.join(root, rel)

    return open(path).read() if os.path.exists(path) else None


def _cmake_lists(raw):
    # Strip comments FIRST. These lists carry explanatory comments between the
    # entries, and a `)` inside one (`require()d`, say) ends a non-greedy match
    # early — which reported two perfectly well-listed files as missing the
    # first time this ran. A checker that cries wolf gets switched off.
    txt = re.sub(r'#[^\n]*', '', raw)
    listed = set()
    for var in ('WWAND_UCODE_MODULES', 'WWAND_UCODE_PROGRAMS', 'WWAND_UCODE_PLAIN'):
        m = re.search(r'set\(%s\b(.*?)^\)' % var, txt, re.S | re.M)
        if not m:
            raise SystemExit('CMakeLists.txt: no set(%s ...) block found — '
                             'the checker cannot verify the build lists' % var)
        listed.update(t for t in m.group(1).split() if t.endswith('.uc'))

    return listed


def check_init(root=None, tarball=None):
    """Invariants of files/wwand.init that fail SILENTLY when they are undone.

    STOP < 85: odhcpd carries STOP=85 (measured on three boards, 2026-09-20),
    and procd runs the rc.d K-links in plain lexical order — so at 85
    `K85odhcpd` goes first and wwand withdraws its prefix into a LAN that has
    nobody left to tell. odhcpd deprecates a vanished prefix only while it runs
    (RFC 9096 §3.5, odhcpd router.c:840-855); it emits nothing on SIGTERM. The
    consequence is a stale /64 living on every LAN client until its lifetime
    expires (ddimension/wwand#36).

    `shutdown()` and not `stop_service()`: rc.common calls `shutdown` from the
    K-link only, so a plain restart keeps the daemon's non-destructive path
    where the WAN survives. Hanging the teardown on stop_service would drop the
    connection on every restart and failed reload instead.

    NOT GATED ON --makefile. These say nothing about packaging; running the
    checker over a working tree is the documented default, and an assertion
    that only fires in the fuller invocation is one that will not fire.
    """
    msgs = []
    src = read_source_file('files/wwand.init', root, tarball)

    if src is None:
        return [ 'files/wwand.init is missing' ]

    m = re.search(r'^STOP=(\d+)\s*$', src, re.M)

    if not m:
        msgs.append('files/wwand.init has no STOP= line')
    elif int(m.group(1)) >= 85:
        msgs.append("files/wwand.init STOP=%s — must be below odhcpd's 85, or "
                    'the shutdown teardown happens after odhcpd is gone and the '
                    'LAN is never told the prefix died (ddimension/wwand#36)'
                    % m.group(1))

    # tolerate the shell's optional space: `shutdown ()` is the same function
    if not re.search(r'^\s*shutdown\s*\(\s*\)\s*\{', src, re.M):
        msgs.append('files/wwand.init has no shutdown() hook — the IPv6 prefix '
                    'is then never withdrawn while odhcpd can still deprecate it')

    if re.search(r'^\s*stop_service\s*\(\s*\)\s*\{', src, re.M):
        msgs.append('files/wwand.init defines stop_service() — that runs on a '
                    'plain restart too and would end the connection the '
                    'non-destructive restart exists to preserve; use shutdown()')

    return msgs


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--root', default=os.path.dirname(os.path.dirname(
        os.path.abspath(__file__))), help='package root (default: this repo)')
    ap.add_argument('--makefile', help='a packaging Makefile to audit')
    ap.add_argument('--tarball', help='check a release tarball instead of the tree')
    args = ap.parse_args()

    bad = 0

    def fail(msg):
        nonlocal bad
        bad += 1
        print('FAIL: %s' % msg)

    uc, files = read_sources(None if args.tarball else args.root, args.tarball)
    where = args.tarball or args.root
    print('source: %s — %d .uc files, %d files/ entries' % (where, len(uc), len(files)))

    # --- build-side list (working tree only; a tarball has the same file) ---
    listed = cmake_listed(args.root, args.tarball)
    if listed is not None:
        for f in uc:
            if f not in listed:
                fail('%s is not in any CMakeLists.txt source list '
                     '(add it to WWAND_UCODE_MODULES/_PROGRAMS/_PLAIN)' % f)
        for f in sorted(listed - set(uc)):
            fail('CMakeLists.txt lists %s, which does not exist' % f)
        if not bad:
            print('ok: CMakeLists.txt covers all %d .uc files exactly' % len(uc))

    for msg in check_init(args.root, args.tarball):
        fail(msg)

    if not args.makefile:
        return 1 if bad else 0

    mk = open(args.makefile).read()
    owners = makefile_owners(mk, uc)

    # `# check-packaging: not-installed <path> (reason)` — read once, for both
    # the .uc modules and the files/ entries below. A packaging may legitimately
    # carry a source tree it does not ship every part of: the upstream
    # openwrt/packages Makefile has no wwand-apntest, so src-ucode/apntest/ is in
    # its tarball and installed by nothing, on purpose. Declaring it in the
    # Makefile that made the decision leaves the OTHER Makefile failing if the
    # same install is ever dropped there by accident.
    declared = set(re.findall(r'^#\s*check-packaging:\s*not-installed\s+(\S+)',
                              mk, re.M))

    for f in uc:
        if f not in owners and ('src-ucode/' + f) not in declared and f not in declared:
            fail('%s is installed by NO package (it would ship nowhere)' % f)
    for f, pkgs in sorted(owners.items()):
        if f not in uc:
            fail('%s is installed but does not exist in the source' % f)
        elif len(pkgs) > 1:
            fail('%s is installed by %s — packages must stay co-installable'
                 % (f, ' and '.join(pkgs)))

    # --- DEPENDS against what the modules actually import --------------------
    #
    # Two failure shapes, and only one of them is loud on a user's box.
    #
    # A module importing something its package does not pull in is an immediate
    # crash — caught here rather than at first run.
    #
    # The quiet one is the reverse: a DEPENDS nothing needs any more. It costs
    # nobody anything until the dependency is UNSATISFIABLE, and then it refuses
    # an install for a reason that is no longer true. wwand-esim carried
    # `+wwand-qmi` from the days when QMI-UIM was the only APDU transport; the
    # AT (CCHO/CGLA) and MBIM-UICC transports arrived later, both in the base
    # package, and the dependency was never revisited. It surfaced when an
    # FM350-GL owner on an NCM-only box could not install eSIM at all, because
    # his QMI drivers are built in and the kmod packages wwand-qmi requires do
    # not exist on his build (ddimension/wwand#26, 2026-09-13).
    deps = {}
    pkg = None
    for line in mk.splitlines():
        d = re.match(r'define Package/([a-z0-9_-]+)\s*$', line)
        if d:
            pkg = d.group(1)
            continue
        if line.startswith('endef'):
            pkg = None
            continue
        m = pkg and re.match(r'\s*DEPENDS:=(.*)', line)
        if m:
            deps[pkg] = re.findall(r'\+(wwand[a-z0-9_-]*)', m.group(1))

    def base_pkg(owner):
        # the base package's files are claimed as "wwand (WWAND_BASE_UC)"
        return owner.split(' ')[0]

    owner_of = {f: base_pkg(pkgs[0]) for f, pkgs in owners.items() if pkgs}

    def reachable(p, seen=None):
        seen = seen if seen is not None else set()
        for d in deps.get(p, []):
            if d not in seen:
                seen.add(d)
                reachable(d, seen)
        return seen

    # Who imports whom, so a base module that is backend-coupled BY DESIGN can
    # be recognised instead of listed by hand. Several QMI helpers ship in the
    # base package but are imported only by modem.uc / context.uc, which ship in
    # wwand-qmi — they can never load without it, so their backend imports are
    # not a packaging error. The rule below says exactly that, and a NEW base
    # module reaching into a backend from somewhere reachable without it still
    # fails.
    importers = {}
    srcs = {}
    for f in uc:
        try:
            srcs[f] = open(os.path.join(args.root, 'src-ucode', f)).read()
        except OSError:
            continue
    for f, src in srcs.items():
        for mod in set(re.findall(r"from\s+'wwand[./]([a-zA-Z0-9_.]+)'", src)):
            importers.setdefault(mod.replace('.', '/') + '.uc', set()).add(f)

    def coupled_to(f, pkg):
        """True when everything that imports f already needs pkg."""
        who = importers.get(f, set())
        if not who:
            return False
        for w in who:
            wp = owner_of.get(w)
            if wp is None or (wp != pkg and pkg not in reachable(wp)):
                return False
        return True

    imported_from = {}
    for f in uc:
        src = srcs.get(f)
        if src is None:
            continue
        # STATIC imports only. A require() is this tree's idiom for a module
        # that may legitimately be absent — it sits inside a function behind a
        # try/catch that reports "wwand-X package not installed" — so counting
        # it here would flag the very mechanism that makes the split safe
        # (the *_lazy backend shims, esim_bridge).
        mods = set(re.findall(r"from\s+'wwand[./]([a-zA-Z0-9_.]+)'", src))
        for mod in mods:
            target = mod.replace('.', '/') + '.uc'
            if target not in owner_of:
                continue
            op, ip = owner_of[target], owner_of.get(f)
            if ip is None or op == ip:
                continue
            if coupled_to(f, op):
                continue
            if op not in reachable(ip) and op != 'wwand':
                fail('%s (in %s) imports %s, which ships in %s — not reachable '
                     'from %s DEPENDS' % (f, ip, mod, op, ip))
            imported_from.setdefault(ip, set()).add(op)

    # Runtime-only couplings: a DEPENDS that no import justifies, and should not.
    # Each needs its reason, because this is where a stale dependency hides.
    RUNTIME_DEPS = {
        # the datapath add-ons adopt the QMAP children of the QMI backend's
        # driver; they are plugins returned to netlink.uc, never imported
        ('wwand-datapath-rmnet_nss', 'wwand-qmi'),
        # MBIM tunnels the whole QMI stack over the passthrough, reaching
        # qmi_backend through the lazy require() shim rather than an import
        ('wwand-mbim', 'wwand-qmi'),
        # wwand-qrtr is a meta package and installs nothing: it exists so that
        # `option device 'qrtr'` has one name that pulls the QMI backend, the
        # MHI transport and kmod-qrtr-mhi, which wwand-mhi no longer does
        # (binding the IPCR channel stops direct QMI on the RM551E-GL,
        # ddimension/openwrt-repo#7)
        ('wwand-qrtr', 'wwand-qmi'),
        ('wwand-qrtr', 'wwand-mhi'),
    }
    for p, ds in sorted(deps.items()):
        for d in ds:
            if d in ('wwand',) or d == p:
                continue
            if d in imported_from.get(p, set()):
                continue
            if (p, d) in RUNTIME_DEPS:
                continue
            fail('%s DEPENDS %s, but installs nothing that imports it and it is '
                 'not a declared runtime coupling — a dependency nobody needs '
                 'only ever refuses an install' % (p, d))

    refs = set(re.findall(r'\$\(PKG_BUILD_DIR\)/(files/[^\s\\)]+)', mk))
    for r in sorted(refs):
        if r not in files:
            fail('%s is installed but does not exist in the source' % r)

    # ...and the other direction, which is the one that actually bit. A file
    # under files/ that no package installs ships in the tarball and lands
    # nowhere: the feature it carries is simply absent at runtime, with nothing
    # failing to say so. wwand.hotplug.e182e reached an upstream PR that way
    # (2026-09-02) — the .uc lists had been updated for the release and the
    # hotplug scripts had not, and this tool reported "ok" because it only ever
    # asked whether the named paths exist.
    # Deliberately shipped-but-not-installed. Keep this list short and give each
    # entry its reason: it is the escape hatch that would hide the next miss.
    NOT_INSTALLED = {
        # the Makefile says so itself: kept in the source tree as a documented
        # example of the legacy /etc/config/wwand, never installed anywhere
        'files/wwand.config',
    }

    # A file one packaging deliberately omits is not the same as one nobody
    # installs, and the difference is per-Makefile: the feed ships the E182E
    # binder, the upstream package does not (its only known hardware calls it
    # unvalidated). Declaring that in the Makefile keeps the exemption where the
    # decision was made, so the OTHER Makefile still fails if the install is
    # ever dropped there by accident — which a global allowlist would hide.
    #
    #   # check-packaging: not-installed files/wwand.hotplug.e182e (reason)
    for f in files:
        if f.endswith('/') or f in refs or f in NOT_INSTALLED or f in declared:
            continue

        # a directory entry (tarball listings carry them without the slash too)
        if any(o.startswith(f + '/') for o in files):
            continue

        fail('%s exists in the source but NO package installs it '
             '(it would ship in the tarball and land nowhere)' % f)

    # --- version.uc SOURCE_PACKAGES: the packages a partial upgrade is checked
    # across. A package the Makefile builds and the list lacks would never be
    # compared; one the list names and no Makefile builds is harmless (the
    # upstream Makefile builds fewer: no wwand-apntest), so only the first fails.
    vsrc = read_source_file('src-ucode/version.uc', args.root, args.tarball) or ''
    m = re.search(r'SOURCE_PACKAGES\s*=\s*\[(.*?)\]', vsrc, re.S)
    listed_pkgs = set(re.findall(r"'([a-z0-9_-]+)'", m.group(1))) if m else set()
    built = set(re.findall(r'BuildPackage,([a-z0-9_-]+)\)', mk))
    for p in sorted(built - listed_pkgs):
        fail('the Makefile builds %s, which version.uc SOURCE_PACKAGES does not '
             'list (a partial upgrade of it would go unnoticed)' % p)

    if not bad:
        print('ok: %s owns every .uc exactly once and all %d files/ paths resolve'
              % (os.path.basename(os.path.dirname(args.makefile)), len(refs)))

    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
