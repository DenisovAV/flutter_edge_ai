#!/usr/bin/env python3
"""Regenerate packages/litertlm_dart/NOTICES.

Flutter's LicenseCollector reads a package's NOTICES in place of its LICENSE
and folds every entry into each consuming app's licence page, so this file is
how an app that ships our native bundles carries the notices of the code in
them. Rerun it whenever a pin below moves (the build-native skill's bump list
says when):

    python3 -I native/litert_lm/build_notices.py

Every source is read straight out of the published archive it ships in, by
HTTP range requests, so only the licence entries are transferred — not the
200 MB OpenVINO zip or the 20 MB LiteRT-LM AAR around them.

Format (flutter_tools/lib/src/license_collector.dart): entries separated by a
line of exactly 80 hyphens; each entry is the component names one per line, a
blank line, then the text. A line of 80 hyphens INSIDE a text would split it
into fragments whose first paragraph is read as package names, so those lines
are shortened by one hyphen. That is the only change made to any text.
"""

import hashlib
import html
import io
import re
import os
import sys
import urllib.request
import zipfile

# LiteRT-LM tag the native bundles are built from (build_*.sh DEFAULT_REF).
LITERTLM_REF = "d5077e4e9809a4a993440f73af7285f0b3678a68"  # main (0.21.0-nightly.20261214)
# Google's Android library for the latest published LiteRT-LM release: its
# THIRD_PARTY_NOTICE.txt is Google's own list for the code the runtime links.
# LITERTLM_REF is a pre-release from main (no 0.21 AAR is published yet), so
# the list is 0.20.1's; the NOTICES entry says so. Move it with LITERTLM_REF
# when Google publishes the matching AAR.
LITERTLM_AAR_VERSION = "0.20.1"
LITERTLM_AAR = (
    "https://dl.google.com/android/maven2/com/google/ai/edge/litertlm/"
    f"litertlm-android/{LITERTLM_AAR_VERSION}/"
    f"litertlm-android-{LITERTLM_AAR_VERSION}.aar"
)
# Linux and Windows bundles: Dawn. libwebgpu_dawn.so / webgpu_dawn.dll are
# Google's prebuilt from LiteRT-LM's prebuilt/ at LITERTLM_REF; our WebGPU
# accelerator is compiled against Dawn's headers at the release LiteRT's
# third_party/dawn/workspace.bzl pins (LiteRT 5d111371, the LITERT_REF of
# LITERTLM_REF's WORKSPACE). Google's 0.20.1 AAR does not list Dawn (Android
# ships none), so its licence is read from Dawn itself.
DAWN_TAG = "v20260720.160313"
# Windows bundle: DXC runtime (build-litertlm-native*.yml $dxcVer).
DXC_ZIP = (
    "https://github.com/microsoft/DirectXShaderCompiler/releases/download/"
    "v1.9.2602/dxc_2026_02_20.zip"
)
# Windows bundle: OpenVINO + oneTBB, the build LiteRT's
# third_party/intel_openvino/openvino_version.bzl names at the LiteRT ref (the
# workflows' $ovRelease): the 2026.5.0 release at LiteRT a5d835ce and 5d111371 (the
# 2026.5.0 rc1 pre-release up to native-v0.20.1-a).
OPENVINO_VERSION = "2026.5.0.23836.73088206582"
OPENVINO_ROOT = "openvino_toolkit_windows_2026.5.0.23836.73088206582_x86_64/"
OPENVINO_ZIP = (
    "https://storage.openvinotoolkit.org/repositories/openvino/packages/"
    f"2026.5/windows/{OPENVINO_ROOT[:-1]}.zip"
)
# Android opt-in: what the hook fetches (lib/src/hook/qnn_runtime.dart).
QNN_AAR = (
    "https://repo1.maven.org/maven2/com/qualcomm/qti/qnn-runtime/2.52.0/"
    "qnn-runtime-2.52.0.aar"
)
# Linux arm64 opt-in: the QAIRT SDK zip the hook reads the QNN libraries out of
# (lib/src/hook/qairt_linux.dart qairtBuild / qairtZipUrl).
QAIRT_LINUX_BUILD = "2.52.1.261105"
QAIRT_LINUX_ZIP = (
    "https://softwarecenter.qualcomm.com/api/download/software/sdks/"
    f"Qualcomm_AI_Runtime_Community/All/{QAIRT_LINUX_BUILD}/"
    f"v{QAIRT_LINUX_BUILD}.zip"
)

# Opt-in `gpu_artisan: true`: Google's prebuilt LiteRT-LM C API library and
# iOS framework, the two zips the hook fetches (lib/src/hook/
# gpu_artisan_runtime.dart gpuArtisanCApiZip / gpuArtisanIosZip). Set
# GPU_ARTISAN_ZIP / GPU_ARTISAN_IOS_ZIP to local copies to skip the download;
# a local copy must have the pinned sha256.
GPU_ARTISAN_RELEASE = (
    "https://github.com/google-ai-edge/LiteRT-LM/releases/download/v0.20.1/")
GPU_ARTISAN_CAPI_ZIP = ("litert_lm_c_api-1.1.0.zip",
    "0868ebc7862bd75dba0199458b03f6cf8daeffb64024ecaef29c763ab1a5157d")
GPU_ARTISAN_IOS_ZIP = ("CLiteRTLM.xcframework.zip",
    "f7f688d9e76d3648a947f1fa750b4435798fedb6aa15d02df617ead4ef5c9d28")
GPU_ARTISAN_IOS_LICENSES = (
    "CLiteRTLM.xcframework/ios-arm64/CLiteRTLM.framework/"
    "third_party_licenses.bundle/oss_licenses.zip")

SEPARATOR = "-" * 80
HERE = os.path.dirname(os.path.abspath(__file__))
PACKAGE = os.path.normpath(os.path.join(HERE, "..", ".."))


class _HttpRange(io.RawIOBase):
    """A seekable read-only view of a URL, one range request per read."""

    def __init__(self, url):
        self.url = url
        self.pos = 0
        # A one-byte range request, not HEAD: Qualcomm's download refuses
        # HEAD. It also follows the redirect once, so every later read goes
        # to the server that answers ranges.
        req = urllib.request.Request(url, headers={"Range": "bytes=0-0"})
        with urllib.request.urlopen(req, timeout=60) as r:
            if r.status != 206:
                raise IOError(f"{url}: server ignored Range (HTTP {r.status})")
            self.url = r.url
            self.size = int(r.headers["Content-Range"].rsplit("/", 1)[1])

    def readable(self):
        return True

    def seekable(self):
        return True

    def tell(self):
        return self.pos

    def seek(self, offset, whence=0):
        base = {0: 0, 1: self.pos, 2: self.size}[whence]
        self.pos = base + offset
        return self.pos

    def readinto(self, buf):
        if self.pos >= self.size:
            return 0
        end = min(self.pos + len(buf), self.size) - 1
        req = urllib.request.Request(
            self.url, headers={"Range": f"bytes={self.pos}-{end}"})
        with urllib.request.urlopen(req, timeout=60) as r:
            if r.status != 206:
                raise IOError(f"{self.url}: server ignored Range (HTTP {r.status})")
            data = r.read()
        buf[: len(data)] = data
        self.pos += len(data)
        return len(data)


def _zip_members(url, names):
    z = zipfile.ZipFile(io.BufferedReader(_HttpRange(url), buffer_size=1 << 20))
    out = {}
    for name in names:
        data = z.read(name)  # KeyError names the missing member
        print(f"  {hashlib.sha256(data).hexdigest()[:16]}  {len(data):>8}  {name}",
              file=sys.stderr)
        out[name] = data
    return out


def _fetch(url):
    with urllib.request.urlopen(url, timeout=60) as r:
        data = r.read()
    print(f"  {hashlib.sha256(data).hexdigest()[:16]}  {len(data):>8}  {url}",
          file=sys.stderr)
    return data


def _artisan_zip(zip_pin, env):
    name, sha = zip_pin
    local = os.environ.get(env)
    if not local:
        return zipfile.ZipFile(io.BufferedReader(
            _HttpRange(GPU_ARTISAN_RELEASE + name), buffer_size=1 << 20))
    data = open(local, "rb").read()
    got = hashlib.sha256(data).hexdigest()
    if got != sha:
        raise SystemExit(f"{local}: sha256 {got}, the pin is {sha}")
    return zipfile.ZipFile(io.BytesIO(data))


def _html_licence(data):
    """The text of one licences/*.html page: its <pre> blocks, unescaped."""
    pres = re.findall(r"<pre>(.*?)</pre>", data.decode("utf-8"), re.S)
    assert pres, "no <pre> in a licence page"
    return "\n\n".join(html.unescape(p).strip("\n") for p in pres)


def _gpu_artisan_licences():
    """Google's LICENSE and its per-component licences, both zips merged.

    The C API zip carries licenses/<component>.html, the iOS framework a
    nested oss_licenses.zip of <component>.html pages; a component in both
    must have the same text."""
    capi = _artisan_zip(GPU_ARTISAN_CAPI_ZIP, "GPU_ARTISAN_ZIP")
    ios = _artisan_zip(GPU_ARTISAN_IOS_ZIP, "GPU_ARTISAN_IOS_ZIP")
    licence = capi.read("LICENSE")
    ios_licence = ios.read(GPU_ARTISAN_IOS_LICENSES.replace(
        "third_party_licenses.bundle/oss_licenses.zip", "LICENSE"))
    assert licence == ios_licence, "the two zips' LICENSE files differ"
    components = {}
    for name in capi.namelist():
        if name.startswith("licenses/") and name.endswith(".html"):
            components[name[len("licenses/"):-5]] = _html_licence(capi.read(name))
    nested = zipfile.ZipFile(io.BytesIO(ios.read(GPU_ARTISAN_IOS_LICENSES)))
    for name in nested.namelist():
        if not name.endswith(".html"):
            continue
        key = os.path.basename(name)[:-5]
        text = _html_licence(nested.read(name))
        assert components.setdefault(key, text) == text, key
    print(f"  GPU_ARTISAN: {len(components)} component licences", file=sys.stderr)
    return licence, components


def _text(data):
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        # onetbb_third-party-programs.txt carries one Latin-1 byte
        # ("Universit\xe9 Bordeaux").
        text = data.decode("cp1252")
    text = text.lstrip("﻿").replace("\r\n", "\n").replace("\r", "\n")
    lines = [("-" * 79 if line == SEPARATOR else line) for line in text.split("\n")]
    return "\n".join(lines).strip("\n")


def _entry(names, *parts):
    for name in names:
        assert name and "\n" not in name, name
    body = "\n\n".join(p.strip("\n") for p in parts)
    assert body and not body.startswith("\n"), names
    return "\n".join(names) + "\n\n" + body


def _section(title, data):
    return f"==== {title} ====\n\n{_text(data)}"


def main():
    print("Fetching licence sources:", file=sys.stderr)
    own = open(os.path.join(PACKAGE, "LICENSE"), "rb").read()
    litert = _fetch(
        "https://raw.githubusercontent.com/google-ai-edge/LiteRT-LM/"
        f"{LITERTLM_REF}/LICENSE")
    dawn = _fetch(
        f"https://raw.githubusercontent.com/google/dawn/{DAWN_TAG}/LICENSE")
    google = _zip_members(LITERTLM_AAR, ["THIRD_PARTY_NOTICE.txt"])
    dxc = _zip_members(DXC_ZIP, ["LICENSE-MS.txt", "LICENSE-LLVM.txt", "LICENSE-MIT.txt"])
    ov = _zip_members(OPENVINO_ZIP, [
        OPENVINO_ROOT + "docs/licensing/LICENSE",
        OPENVINO_ROOT + "docs/licensing/runtime-third-party-programs.txt",
        OPENVINO_ROOT + "runtime/3rdparty/tbb/TBB-LICENSE",
    ])
    qnn = _zip_members(QNN_AAR, ["NOTICE.txt"])
    # The file the hook copies beside the Linux libraries (qairtNoticeFiles).
    qairt_notice = f"qairt/{QAIRT_LINUX_BUILD}/QNN_NOTICE.txt"
    qairt = _zip_members(QAIRT_LINUX_ZIP, [qairt_notice])
    lic = OPENVINO_ROOT + "docs/licensing/"
    artisan_licence, artisan_components = _gpu_artisan_licences()

    entries = [
        _entry(["litertlm_dart"], _text(own)),
        _entry(["LiteRT", "LiteRT-LM"], _text(litert)),
        _entry(
            ["LiteRT-LM third-party components"],
            "The native LiteRT-LM runtime this package bundles statically "
            "links third-party code. The notices below are the ones Google "
            "publishes for the same release (THIRD_PARTY_NOTICE.txt in "
            "com.google.ai.edge.litertlm:litertlm-android:"
            f"{LITERTLM_AAR_VERSION}, built from LiteRT-LM v0.20.1; this "
            "pre-release is built from LiteRT-LM main d5077e4e, for which "
            "Google has published no list yet). They may name components that "
            "a given platform's build does not contain.",
            _text(google["THIRD_PARTY_NOTICE.txt"]),
        ),
        _entry(
            ["Dawn"],
            "libwebgpu_dawn.so in the Linux bundles and webgpu_dawn.dll in the "
            "Windows bundle are Google's prebuilt Dawn from LiteRT-LM d5077e4e, "
            "unmodified, and the WebGPU accelerator in those bundles is "
            f"compiled against Dawn's headers at {DAWN_TAG}. Dawn's licence "
            "at that release follows.",
            _text(dawn),
        ),
        _entry(
            ["DirectX Shader Compiler"],
            "dxcompiler.dll and dxil.dll in the Windows bundle come unmodified "
            "from microsoft/DirectXShaderCompiler release v1.9.2602 "
            "(dxc_2026_02_20.zip), which carries the three licence files "
            "below.",
            _section("LICENSE-MS.txt", dxc["LICENSE-MS.txt"]),
            _section("LICENSE-LLVM.txt", dxc["LICENSE-LLVM.txt"]),
            _section("LICENSE-MIT.txt", dxc["LICENSE-MIT.txt"]),
        ),
        _entry(
            ["OpenVINO"],
            "The openvino*.dll libraries in the Windows bundle (the Intel NPU "
            "path) come unmodified from the Intel Distribution of OpenVINO "
            f"toolkit {OPENVINO_VERSION} for Windows. The licence and the "
            "third-party programs file that distribution carries follow.",
            _section("LICENSE", ov[lic + "LICENSE"]),
            _section("runtime-third-party-programs.txt",
                     ov[lic + "runtime-third-party-programs.txt"]),
        ),
        _entry(
            ["oneTBB"],
            "The tbb*.dll libraries in the Windows bundle come unmodified from "
            f"the same OpenVINO {OPENVINO_VERSION} distribution.",
            _section("TBB-LICENSE", ov[OPENVINO_ROOT + "runtime/3rdparty/tbb/TBB-LICENSE"]),
        ),
        _entry(
            ["Qualcomm AI Engine Direct (QNN) runtime"],
            "Applies only to Android and Linux arm64 apps built with "
            "`qualcomm_npu: true` in their pubspec's hooks: user_defines. The "
            "build hook of such an app fetches the QNN libraries and bundles "
            "them into the app: on Android from "
            "com.qualcomm.qti:qnn-runtime:2.52.0 on Maven Central, on Linux "
            f"arm64 from Qualcomm's public QAIRT SDK {QAIRT_LINUX_BUILD} zip. "
            "Those libraries are licensed by Qualcomm Technologies, Inc. under "
            "the AI Stack License, LICENSE.pdf in each artifact, which the "
            "hook copies next to the libraries in its cache and which is not "
            "reproduced here. The notices Qualcomm ships with them follow "
            "(NOTICE.txt in the AAR, QNN_NOTICE.txt in the QAIRT zip"
            + (", byte for byte the same file)."
               if qnn["NOTICE.txt"] == qairt[qairt_notice] else ")."),
            *([_text(qnn["NOTICE.txt"])]
              if qnn["NOTICE.txt"] == qairt[qairt_notice] else [
                  _section("qnn-runtime-2.52.0.aar NOTICE.txt",
                           qnn["NOTICE.txt"]),
                  _section(f"QAIRT {QAIRT_LINUX_BUILD} QNN_NOTICE.txt",
                           qairt[qairt_notice]),
              ]),
        ),
    ]

    # GPU_ARTISAN: only the component texts the entries above do not already
    # carry word for word (most are the same code as our own build), so an
    # app without the define does not carry the rest twice.
    def norm(t):
        return re.sub(r"\s+", " ", t).strip()
    present = norm("\n".join(entries))
    added = sorted(
        (k for k, v in artisan_components.items() if norm(_text(v.encode())) not in present),
        key=str.lower)
    artisan_parts = [
        "Applies only to apps built with `gpu_artisan: true` in their "
        "pubspec's hooks: user_defines. The build hook of such an app fetches "
        "Google's prebuilt LiteRT-LM v0.20.1 library (litert_lm_c_api-1.1.0.zip "
        "and, on iOS, CLiteRTLM.xcframework.zip from the LiteRT-LM v0.20.1 "
        "GitHub release) and bundles it into the app as LiteRtLmArtisan. Its "
        "licence and the notices Google ships for its "
        f"{len(artisan_components)} third-party components are in those zips; "
        f"{len(artisan_components) - len(added)} of the component texts are "
        "already above word for word, the other "
        f"{len(added)} follow the licence.",
    ]
    if norm(_text(artisan_licence)) in present:
        artisan_parts.append(
            "The library's own LICENSE is the LiteRT-LM licence above.")
    else:
        artisan_parts.append(_section("LICENSE", artisan_licence))
    artisan_parts += [
        _section(k, artisan_components[k].encode()) for k in added]
    # LiteRT's NVIDIA dispatch and compiler plugin (the litertlm-nvidia-*
    # assets, bundled only with nvidia_npu) carry an MIT notice of their own
    # (int2_gemv.cu, LiteRT a5d835ce); the entry is kept verbatim in a file so
    # that regenerating NOTICES never drops it.
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                           "notices", "nvidia_litert_entry.txt"),
              encoding="utf-8") as f:
        nvidia_entry = f.read().strip("\n")
    assert nvidia_entry.startswith(
        "LiteRtNvidiaDispatch, LiteRtNvidiaCompiler (nvidia_npu only)\n\n")
    entries.append(nvidia_entry)
    entries.append(_entry(["LiteRtLmArtisan (gpu_artisan only)"], *artisan_parts))

    joined = ("\n" + SEPARATOR + "\n").join(entries) + "\n"
    # The property the whole file exists for: splitting it the way
    # flutter_tools does yields exactly these entries.
    assert len(joined.split("\n" + SEPARATOR + "\n")) == len(entries)
    path = os.path.join(PACKAGE, "NOTICES")
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(joined)
    print(f"Wrote {path}: {len(entries)} entries, {len(joined.encode())} bytes",
          file=sys.stderr)


if __name__ == "__main__":
    main()
