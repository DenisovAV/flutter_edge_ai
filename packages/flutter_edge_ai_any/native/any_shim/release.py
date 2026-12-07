#!/usr/bin/env python3
"""Release layout for libany_shim (tag native-any-v<version>).

  release.py pack <out_dir> <release_dir> <target>...
      out_dir/<target>/<lib> (build.sh output) -> release_dir/
      any-shim-<target>.tar.gz, the library alone at the archive root.
      Deterministic: entries sorted, mtime 0, uid/gid 0, mode 0644, gzip
      header mtime 0, so one build gives one sha256 on every host.

  release.py manifest <release_dir> <version> [--partial]
      Writes checksums_any_shim.txt (`<sha256>  <archive>`, the format
      `shasum -a 256 -c` reads) and manifest.json (per target: archive,
      archive size and sha256, library name, size and sha256).

  release.py verify <release_dir> <version> [--hook <hook/build.dart> [--require-pins]] [--partial | --dev]
      Every archive matches checksums_any_shim.txt and manifest.json, holds
      exactly its library under the expected name, and that library passes
      check_exports.py for its target. With --hook, the hook's _bundleVersion
      is <version> and its _checksums map equals the checksums file (an empty
      map, as before the release, is reported, not failed; --require-pins
      fails it, for the steps before and after the upload). --hook goes
      with neither --partial nor --dev.
      All seven targets are required, in manifest and verify alike, unless
      --partial (a local check of the targets one machine can build).
      shim.go must say shimVersion = <version> (a -dev build is never a
      release), of the form <sdk>[-<letter>][-dev] where <sdk> is the one
      plain any-sync-sdk version go.mod requires, go.mod has no replace,
      and abiVersion = the header's ANY_SHIM_ABI_VERSION; the manifest
      records the ABI. Every library's Go build info (`go version -m`, any
      host) must name the three modules at go.mod's versions and no
      replaced module; a release verify (not --dev or --partial) without go
      on PATH fails. The library of the host's target (macOS arm64, Linux
      x86_64/arm64, Windows x86_64, with a native Python) is also loaded and
      must report that ABI, <version> and its three modules (any-sync-sdk,
      any-sync, any-store/v2) at go.mod's versions, unreplaced: the other
      targets' own ABI is not checked here, and each is
      named; a release verify (not --dev or --partial) that loads no library
      fails. With --hook pins that differ, nothing is loaded. --dev (CI
      between releases) checks a -dev tree's layout under its own -dev
      version and never compares hook pins.

A tag a published package pins never changes: a rebuild goes out under
the next letter (0.8.3-a), never by re-uploading assets. A tag no published
package pins yet may have its assets replaced, all of them together
(archives, checksums and manifest), with the maintainer's approval, as
native-any-v0.8.3's ABI 4 assets are replaced by ABI 5 (README, Releasing).
"""
import argparse
import gzip
import hashlib
import io
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
TARGETS = {
    "android_arm64": "libany_shim.so",
    "ios_arm64": "libany_shim.dylib",
    "ios_sim_arm64": "libany_shim.dylib",
    "macos_arm64": "libany_shim.dylib",
    "linux_x86_64": "libany_shim.so",
    "linux_arm64": "libany_shim.so",
    "windows_x86_64": "any_shim.dll",
}
CHECKSUMS = "checksums_any_shim.txt"
MANIFEST = "manifest.json"


def archive_name(target):
    return f"any-shim-{target}.tar.gz"


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def pack(out_dir, release_dir, targets):
    os.makedirs(release_dir, exist_ok=True)
    for target in targets:
        lib = TARGETS[target]
        data = open(os.path.join(out_dir, target, lib), "rb").read()
        raw = io.BytesIO()
        with tarfile.open(fileobj=raw, mode="w", format=tarfile.USTAR_FORMAT) as tar:
            info = tarfile.TarInfo(lib)
            info.size, info.mtime, info.mode = len(data), 0, 0o644
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            tar.addfile(info, io.BytesIO(data))
        gz = io.BytesIO()
        with gzip.GzipFile(filename="", mode="wb", fileobj=gz, mtime=0, compresslevel=9) as f:
            f.write(raw.getvalue())
        path = os.path.join(release_dir, archive_name(target))
        open(path, "wb").write(gz.getvalue())
        print(f"{archive_name(target)}  {len(gz.getvalue())} bytes  {sha256(gz.getvalue())}")


def read_archive(path, target):
    with tarfile.open(path, "r:gz") as tar:
        members = tar.getmembers()
        names = [m.name for m in members]
        if names != [TARGETS[target]] or not members[0].isfile():
            raise ValueError(f"{path} holds {names}, expected [{TARGETS[target]}]")
        return tar.extractfile(members[0]).read()


def manifest(release_dir, version, partial=False):
    entries, lines = {}, []
    missing = [t for t in sorted(TARGETS) if not os.path.exists(os.path.join(release_dir, archive_name(t)))]
    if missing and not partial:
        raise SystemExit(f"FAIL archives missing for {missing} (--partial for a local check)")
    for target in sorted(TARGETS):
        path = os.path.join(release_dir, archive_name(target))
        if not os.path.exists(path):
            continue
        blob = open(path, "rb").read()
        lib = read_archive(path, target)
        entries[target] = {
            "archive": archive_name(target),
            "archiveBytes": len(blob),
            "archiveSha256": sha256(blob),
            "library": TARGETS[target],
            "libraryBytes": len(lib),
            "librarySha256": sha256(lib),
        }
        lines.append(f"{sha256(blob)}  {archive_name(target)}\n")
    if not entries:
        raise SystemExit(f"no archives in {release_dir}")
    open(os.path.join(release_dir, CHECKSUMS), "w").writelines(lines)
    json.dump(
        {"tag": f"native-any-v{version}", "version": version, "abi": shim_versions()[1], "targets": entries},
        open(os.path.join(release_dir, MANIFEST), "w"),
        indent=2,
        sort_keys=True,
    )
    print(open(os.path.join(release_dir, CHECKSUMS)).read(), end="")


def hook_pins(hook_path):
    src = open(hook_path).read()
    version = re.search(r"const _bundleVersion = '([^']+)';", src)
    block = re.search(r"const Map<String, String> _checksums = \{(.*?)\};", src, re.S)
    if not version or not block:
        raise SystemExit(f"FAIL {hook_path}: no _bundleVersion or _checksums (an empty or wrong file?)")
    version, block = version.group(1), block.group(1)
    pins = dict((a, s) for a, s in re.findall(r"'(any-shim-[a-z0-9_]+\.tar\.gz)':\s*'([0-9a-f]{64})'", block))
    return version, pins


def shim_versions():
    """(shimVersion, abiVersion) from shim.go, and the header's ABI."""
    src = open(os.path.join(HERE, "shim.go")).read()
    shim = re.search(r'^const shimVersion = "([^"]+)"$', src, re.M)
    abi = re.search(r"^const abiVersion = (\d+)$", src, re.M)
    hdr = re.search(r"^#define ANY_SHIM_ABI_VERSION (\d+)$",
                    open(os.path.join(HERE, "include", "any_shim.h")).read(), re.M)
    if not (shim and abi and hdr):
        raise SystemExit("FAIL shim.go or include/any_shim.h: version constants not found")
    return shim.group(1), int(abi.group(1)), int(hdr.group(1))


def check_shim_versions(version, dev=False):
    """The tag native-any-v<version> must be built from a shim.go that says
    shimVersion = <version> (so a -dev build is never released), with
    abiVersion equal to the header's ANY_SHIM_ABI_VERSION."""
    problems = []
    shim, abi, hdr = shim_versions()
    if dev:
        # CI between releases: the layout of a -dev tree, never a release.
        if not shim.endswith("-dev") or shim != version:
            problems.append(f"--dev needs the tree's -dev version {shim!r}, got {version!r}")
    elif shim != version:
        problems.append(f"shim.go says shimVersion {shim!r}, the release is {version!r}")
    elif version.endswith("-dev"):
        problems.append(f"{version!r} is a -dev version: a release never is (--dev checks a -dev tree)")
    if abi != hdr:
        problems.append(f"shim.go abiVersion {abi} differs from the header's ANY_SHIM_ABI_VERSION {hdr}")
    if not re.fullmatch(r"\d+\.\d+\.\d+(-[a-z])?(-dev)?", shim):
        problems.append(f"shimVersion {shim!r} is not <sdk version>[-<letter>][-dev]")
    sdk, problem = go_mod_sdk()
    if problem:
        problems.append(problem)
    elif shim != sdk and not shim.startswith(sdk + "-"):
        problems.append(f"shimVersion {shim!r} is not built on any-sync-sdk v{sdk} (go.mod)")
    problem = go_mod_requires()[1]
    if problem:
        problems.append(problem)
    return problems


SDK = "github.com/anyproto/any-sync-sdk"
# The modules any_shim_version() reports (shim.go versionInfo).
REPORTED_MODULES = (SDK, "github.com/anyproto/any-sync", "github.com/anyproto/any-store/v2")


def go_mod_directives():
    """go.mod read once: its lines with comments stripped, and every module
    its require directives (single-line or block; `require` and the path
    separated by any space) name, with each version given. Other directives
    (exclude, retract, ...) are not read."""
    code = [l.split("//", 1)[0] for l in open(os.path.join(HERE, "go.mod")).read().splitlines()]
    required, block = {}, False
    for l in (c.strip() for c in code):
        if block:
            if l == ")":
                block = False
                continue
            req = l
        elif re.fullmatch(r"require\s*\(", l):
            block = True
            continue
        elif re.match(r"require\s", l):
            req = l[len("require"):].strip()
        else:
            continue
        r = re.fullmatch(r"(\S+)\s+(v\S+)", req)
        if r:
            required.setdefault(r.group(1), []).append(r.group(2))
    return code, required


def go_mod_sdk():
    """The any-sync-sdk release go.mod requires, as (version, None), or
    (None, problem): the version names it, so go.mod has no replace at all
    (any module's would build another source under these names) and its
    require directives give the SDK once, as a plain vX.Y.Z. abi_test.go
    applies the same rules."""
    code, required = go_mod_directives()
    replaces = [l.strip() for l in code if re.match(r"\s*replace\b", l) or "=>" in l]
    if replaces:
        return None, f"go.mod has a replace: {replaces}"
    given = required.get(SDK, [])
    plain = len(given) == 1 and re.fullmatch(r"v(\d+\.\d+\.\d+)", given[0])
    if not plain:
        return None, f"go.mod's any-sync-sdk requirement is not one plain vX.Y.Z release: {given}"
    return plain.group(1), None


def go_mod_requires():
    """The version go.mod's require directives give each reported module, as
    (versions, None); ({}, problem) when one is missing or required twice;
    ({}, None) when go_mod_sdk reports a problem (it is reported there, and
    a caller that checks nothing else must call check_shim_versions)."""
    if go_mod_sdk()[1]:
        return {}, None
    required = go_mod_directives()[1]
    bad = [m for m in REPORTED_MODULES if len(required.get(m, [])) != 1]
    if bad:
        return {}, f"go.mod does not require each of {bad} exactly once: { {m: required.get(m) for m in REPORTED_MODULES} }"
    return {m: required[m][0] for m in REPORTED_MODULES}, None


def build_info_problems(lib_bytes, target, want):
    """Problems in the Go build info the library carries (`go version -m`,
    readable for every target on any host): a replaced module anywhere, or a
    reported module (any-sync-sdk, any-sync, any-store/v2) at another version
    than go.mod requires ([want]; a go.work `use` shows as (devel)). None
    when no go is on PATH."""
    go = shutil.which("go")
    if not go:
        return None
    tmp_dir = tempfile.mkdtemp(prefix="any-shim-buildinfo-")
    try:
        path = os.path.join(tmp_dir, f"buildinfo-{target}-{TARGETS[target]}")
        open(path, "wb").write(lib_bytes)
        # Outside the module, with the local toolchain: go.mod's toolchain
        # line must not make go fetch another one to read build info.
        try:
            r = subprocess.run([go, "version", "-m", path], capture_output=True, text=True, errors="replace",
                               timeout=60, cwd=tmp_dir, env={**os.environ, "GOTOOLCHAIN": "local", "GOWORK": "off"})
        except subprocess.TimeoutExpired:
            return [f"{target}: go version -m took over 60 s"]
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)
    if r.returncode != 0:
        return [f"{target}: go version -m read no build info (exit {r.returncode}): {(r.stdout + r.stderr).strip()}"]
    problems = []
    if "=>" in r.stdout:
        problems.append(f"{target}: the library's build info has a replaced module")
    for m, v in want.items():
        dep = re.search(r"^\s*dep\s+" + re.escape(m) + r"\s+(\S+)", r.stdout, re.M)
        if not dep or dep.group(1) != v:
            problems.append(f"{target}: the library's build info names {m} {dep.group(1) if dep else None!r}, go.mod requires {v}")
    return problems


# The target whose library this machine can load, if any.
HOST_TARGETS = {
    ("darwin", "arm64"): "macos_arm64",
    ("linux", "x86_64"): "linux_x86_64",
    ("linux", "aarch64"): "linux_arm64",
    ("win32", "AMD64"): "windows_x86_64",
}

# Run in a separate interpreter: loads a library and prints, as its last
# line, what it says of itself (its ABI, and any_shim_version()'s status,
# JSON and error), so the manifest's "abi" is checked against the bytes, not
# only against shim.go.
_SELF_REPORT = r"""
import ctypes, json, sys
lib = ctypes.CDLL(sys.argv[1])
lib.any_shim_abi_version.restype = ctypes.c_uint32
out, err = ctypes.c_void_p(), ctypes.c_void_p()
lib.any_shim_version.argtypes = [ctypes.POINTER(ctypes.c_void_p)] * 2
status = lib.any_shim_version(ctypes.byref(out), ctypes.byref(err))
info = json.loads(ctypes.string_at(out.value).decode()) if status == 0 and out.value else {}
error = ctypes.string_at(err.value).decode(errors="replace") if err.value else ""
print(json.dumps({"abi": lib.any_shim_abi_version(), "status": status, "version": info, "error": error}))
"""


def host_target():
    """The target whose library this machine's Python can load, if any (an
    x86_64 Python under Rosetta loads none)."""
    return HOST_TARGETS.get((sys.platform, platform.machine()))


def library_self_report(lib_bytes, target):
    """What the library says of itself, loaded on this host: (report, None),
    or (None, problem) when it does not load or its calls fail."""
    tmp_dir = tempfile.mkdtemp(prefix="any-shim-selfreport-")
    # A name no local build has: dyld looks a library's leaf name up in
    # DYLD_LIBRARY_PATH first, and those variables are not passed on either.
    tmp = os.path.abspath(os.path.join(tmp_dir, f"selfreport-{target}-{TARGETS[target]}"))
    # LD_LIBRARY_PATH stays: a path with a slash does not search it, and some
    # Pythons need it to start.
    env = {k: v for k, v in os.environ.items() if not k.startswith("DYLD_") and k not in ("LD_PRELOAD", "LD_AUDIT")}
    try:
        open(tmp, "wb").write(lib_bytes)
        try:
            r = subprocess.run([sys.executable, "-I", "-c", _SELF_REPORT, tmp], env=env, capture_output=True,
                               text=True, errors="replace", timeout=60)
        except subprocess.TimeoutExpired:
            return None, f"{target}: loading the library and asking its version took over 60 s"
        lines = r.stdout.strip().splitlines()
        if r.returncode != 0 or not lines:
            return None, f"{target}: loading the library or calling it failed (exit {r.returncode}): {r.stderr.strip()}"
        try:
            report = json.loads(lines[-1])
            ok = (isinstance(report, dict) and isinstance(report.get("version"), dict)
                  and type(report.get("status")) is int and type(report.get("abi")) is int)
        except ValueError:
            ok = False
        if not ok:
            return None, f"{target}: unreadable self-report: {lines[-1]!r}"
        if report["status"] != 0:
            return None, f"{target}: any_shim_version failed: status {report['status']}: {report.get('error')}"
        return report, None
    finally:
        try:
            shutil.rmtree(tmp_dir)
        except OSError as e:
            print(f"note: could not remove {tmp_dir}: {e}")


def verify(release_dir, version, hook=None, partial=False, dev=False, require_pins=False):
    if dev and hook:
        raise SystemExit("FAIL --dev checks a development tree; it never compares hook pins")
    if dev and partial:
        raise SystemExit("FAIL --dev and --partial do not go together")
    if partial and hook:
        raise SystemExit("FAIL --partial checks some targets; the hook pins all of them")
    problems = check_shim_versions(version, dev)
    sums = {}
    for line in open(os.path.join(release_dir, CHECKSUMS)):
        digest, name = line.split()
        sums[name] = digest
    man = json.load(open(os.path.join(release_dir, MANIFEST)))
    if man["version"] != version or man["tag"] != f"native-any-v{version}":
        problems.append(f"manifest says {man['tag']}, expected native-any-v{version}")
    if man.get("abi") != shim_versions()[1]:
        problems.append(f"manifest says ABI {man.get('abi')}, shim.go {shim_versions()[1]}")
    if set(sums) != {e["archive"] for e in man["targets"].values()}:
        problems.append("checksums and manifest list different archives")
    if set(man["targets"]) != set(TARGETS) and not partial:
        problems.append(f"manifest lacks {sorted(set(TARGETS) - set(man['targets']))}")
    # The pins first: with --hook pins that differ, nothing is loaded.
    load = True
    if hook:
        hv, pins = hook_pins(hook)
        if hv != version:
            problems.append(f"hook pins version {hv}, release is {version}")
        if not pins and "_checksums = {}" not in open(hook).read():
            problems.append(f"{hook} has checksum entries this script cannot read")
        elif not pins and require_pins:
            problems.append(f"{hook} pins no checksums (--require-pins: give the pin commit's hook)")
        elif not pins:
            print(f"note: {hook} pins no checksums yet (expected before the upload)")
        elif pins != sums:
            problems.append(f"hook checksums differ from {CHECKSUMS}: hook {pins}, release {sums}")
            load = False
            print("note: the hook pins other bytes: no library is loaded")
    self_checked, loaded = [], []
    want = go_mod_requires()[0]
    for target, entry in sorted(man["targets"].items()):
        path = os.path.join(release_dir, entry["archive"])
        blob = open(path, "rb").read()
        if sha256(blob) != sums.get(entry["archive"]) or sha256(blob) != entry["archiveSha256"]:
            problems.append(f"{entry['archive']}: sha256 differs from the checksums/manifest")
            if target == host_target():
                loaded.append(target)  # not loaded: its own problem says why
            continue
        lib = read_archive(path, target)
        if sha256(lib) != entry["librarySha256"]:
            problems.append(f"{target}: library sha256 differs from the manifest")
            if target == host_target():
                loaded.append(target)
        elif load and target == host_target():
            loaded.append(target)
            report, problem = library_self_report(lib, target)
            if problem:
                problems.append(problem)
            else:
                said = (report["abi"], report["version"].get("shim"))
                modules = report["version"].get("modules") or {}
                sdk_said = modules.get(SDK)
                if said != (man.get("abi"), version):
                    problems.append(f"{target}: the library says ABI {said[0]}, shim {said[1]!r}; "
                                    f"the manifest says ABI {man.get('abi')}, shim {version!r}")
                elif want and any(modules.get(m) != v for m, v in want.items()):
                    problems.append(f"{target}: the library reports modules {modules}; go.mod requires {want}")
                elif not want:
                    print(f"note {target}: its modules were not compared: go.mod has a problem (above)")
                else:
                    self_checked.append(target)
                    print(f"ok   {target}: the library itself says ABI {said[0]}, shim {said[1]}, any-sync-sdk {sdk_said}")
        if load and target not in self_checked:
            print(f"note {target}: its own ABI and version were not checked on this host")
        info = build_info_problems(lib, target, want)
        if info is None and not dev and not partial:
            problems.append(f"{target}: no go on PATH: a release verify reads every library's build info")
        elif info is None:
            print(f"note {target}: no go on PATH: its build info (modules, replaces) was not read")
        else:
            problems.extend(info)
        tmp = os.path.join(release_dir, f".verify-{target}-{TARGETS[target]}")
        open(tmp, "wb").write(lib)
        try:
            r = subprocess.run([sys.executable, os.path.join(HERE, "check_exports.py"), tmp, target],
                               capture_output=True, text=True)
            print(r.stdout, end="")
            if r.returncode != 0:
                problems.append(f"{target}: check_exports.py failed")
        finally:
            os.remove(tmp)
    # (A manifest that lacks the host's target is already a problem above.)
    if not loaded and load and not dev and not partial and host_target() not in set(TARGETS) - set(man["targets"]):
        problems.append(f"no library here was loaded and asked its ABI (this Python: {sys.platform} "
                        f"{platform.machine()}): verify a release on one of {', '.join(sorted(set(HOST_TARGETS.values())))} with a native Python")
    for p in problems:
        print(f"FAIL {p}")
    if not problems:
        print(f"ok   release {version}: {len(man['targets'])} targets verified; "
              f"own ABI and version checked on: {', '.join(self_checked) or 'none'}")
    return 1 if problems else 0


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("pack")
    p.add_argument("out_dir")
    p.add_argument("release_dir")
    p.add_argument("targets", nargs="+", choices=sorted(TARGETS))
    m = sub.add_parser("manifest")
    m.add_argument("release_dir")
    m.add_argument("version")
    m.add_argument("--partial", action="store_true")
    v = sub.add_parser("verify")
    v.add_argument("release_dir")
    v.add_argument("version")
    v.add_argument("--hook")
    v.add_argument("--partial", action="store_true")
    v.add_argument("--require-pins", action="store_true",
                   help="with --hook: a hook that pins nothing fails (the steps before and after the upload)")
    v.add_argument("--dev", action="store_true",
                   help="CI between releases: a -dev tree, no hook comparison")
    a = ap.parse_args(argv[1:])
    if a.cmd == "pack":
        pack(a.out_dir, a.release_dir, a.targets)
        return 0
    if a.cmd == "manifest":
        manifest(a.release_dir, a.version, a.partial)
        return 0
    if a.require_pins and not a.hook:
        raise SystemExit("FAIL --require-pins needs --hook")
    return verify(a.release_dir, a.version, a.hook, a.partial, a.dev, a.require_pins)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
