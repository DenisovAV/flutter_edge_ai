#!/usr/bin/env python3
"""Checks an extracted litertlm-nvidia-<platform>.tar.gz against the
libLiteRtLm of the same release's base archive for that platform.

LiteRT's NVIDIA dispatch and compiler plugin ship in their own release asset
(the hook fetches it only with `nvidia_npu`). libLiteRtLm looks the dispatch's
`LiteRtDispatchNvidia*` extensions up by name (`LookupSymbol`, LiteRT-LM's
nvidia_mtp_drafter_support.cc) and the dispatch carries no version symbol, so
a dispatch from another LiteRT revision that lacks one degrades quietly to
host sampling. This holds the pair together:

1. the dispatch exports `LiteRtDispatchQueryInterface` and every
   `LiteRtDispatchNvidia*` name libLiteRtLm carries as a string;
2. the compiler plugin exports `LiteRtCompilerPluginQueryInterface`;
3. on Linux neither library has a DT_RPATH or DT_RUNPATH: the runtime loads
   their dependencies by full path first, and a build-tree RPATH (Bazel's
   `_solib` directories) would make ld.so search the build machine's paths.

Usage: check_nvidia_archive.py <nvidia_dir> <base_dir> <platform>
  platform: linux_x86_64 or windows_x86_64
Exit 1 on a failed check, 2 on a usage error.
"""
import os
import re
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from check_embedding_exports import FormatError, exports  # noqa: E402

FILES = {
    "linux_x86_64": ("libLiteRtNvidiaDispatch.so", "libLiteRtNvidiaCompiler.so",
                     "libLiteRtLm.so"),
    "windows_x86_64": ("LiteRtNvidiaDispatch.dll", "LiteRtNvidiaCompiler.dll",
                       "LiteRtLm.dll"),
}

# A whole NUL-terminated string, not a fragment of a mangled C++ name.
LOOKUP = re.compile(rb"(?<=\x00)(LiteRtDispatchNvidia[A-Za-z0-9]+)(?=\x00)")


def nvidia_lookups(data):
    """The `LiteRtDispatchNvidia*` names [data] (a libLiteRtLm) carries."""
    return sorted({m.group(1).decode() for m in LOOKUP.finditer(data)})


def elf_search_paths(data):
    """DT_RPATH and DT_RUNPATH values of an ELF64 little-endian file."""
    shoff = struct.unpack_from("<Q", data, 0x28)[0]
    shentsize, shnum = struct.unpack_from("<HH", data, 0x3A)
    sections = []
    for i in range(shnum):
        base = shoff + i * shentsize
        sh_type = struct.unpack_from("<I", data, base + 4)[0]
        sh_offset, sh_size = struct.unpack_from("<QQ", data, base + 0x18)
        sh_link = struct.unpack_from("<I", data, base + 0x28)[0]
        sections.append((sh_type, sh_offset, sh_size, sh_link))
    found = []
    for sh_type, offset, size, link in sections:
        if sh_type != 6:  # SHT_DYNAMIC
            continue
        strtab = sections[link][1]
        for i in range(size // 16):
            tag, val = struct.unpack_from("<qQ", data, offset + i * 16)
            if tag == 0:
                break
            if tag in (15, 29):  # DT_RPATH, DT_RUNPATH
                end = data.index(b"\0", strtab + val)
                name = "RPATH" if tag == 15 else "RUNPATH"
                found.append(f"{name} {data[strtab + val:end].decode()}")
    return found


def check(nvidia_dir, base_dir, platform):
    """(failures as lines, empty when every check passes; the lookups)."""
    dispatch, plugin, main = FILES[platform]
    fails = []
    paths = {
        "dispatch": os.path.join(nvidia_dir, dispatch),
        "plugin": os.path.join(nvidia_dir, plugin),
        "main": os.path.join(base_dir, main),
    }
    for path in paths.values():
        if not os.path.isfile(path):
            fails.append(f"{path} is missing")
    if fails:
        return fails, []
    lookups = nvidia_lookups(open(paths["main"], "rb").read())
    if not lookups:
        fails.append(f"{main} names no LiteRtDispatchNvidia* function: is it "
                     "a build with NVIDIA support?")
    try:
        dispatch_exports = exports(paths["dispatch"])
        plugin_exports = exports(paths["plugin"])
    except (FormatError, OSError, struct.error, ValueError) as e:
        return fails + [f"export table unreadable: {e}"], lookups
    for name in ["LiteRtDispatchQueryInterface", *lookups]:
        if name not in dispatch_exports:
            fails.append(f"{dispatch} does not export {name}, which {main} "
                         "looks up")
    if "LiteRtCompilerPluginQueryInterface" not in plugin_exports:
        fails.append(f"{plugin} does not export "
                     "LiteRtCompilerPluginQueryInterface")
    if platform.startswith("linux_"):
        for key in ("dispatch", "plugin"):
            data = open(paths[key], "rb").read()
            for entry in elf_search_paths(data):
                fails.append(f"{os.path.basename(paths[key])} has {entry} "
                             "(remove it: patchelf --remove-rpath)")
    return fails, lookups


def main(argv):
    if len(argv) != 4 or argv[3] not in FILES:
        print(__doc__, file=sys.stderr)
        return 2
    fails, lookups = check(argv[1], argv[2], argv[3])
    for line in fails:
        print(f"  [FAIL] nvidia-{argv[3]} — {line}")
    if fails:
        return 1
    print(f"  [ok]   nvidia-{argv[3]} — exports {len(lookups)} "
          "LiteRtDispatchNvidia* lookups of libLiteRtLm"
          f"{', no RPATH/RUNPATH' if argv[3].startswith('linux_') else ''}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
