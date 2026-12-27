#!/usr/bin/env python3
"""Fail when the fine-tuning codelabs name a LiteTune version that is not the latest.

Run from the repository root by the release skill's step 12e:

    python3 -I tool/check_litetune_docs.py "$(git rev-parse --show-toplevel)"

Exit codes:

- 0: every LiteTune version the three files in `DOCS` name is PyPI's latest,
  or sits inside a recorded `HISTORY` phrase.
- 1: a stale version (each printed with its file and line), or a `HISTORY`
  phrase found a different number of times than recorded.
- 2: no verdict: PyPI could not be read or gave data this check cannot use,
  a file is missing, unreadable, or names neither a LiteTune version nor a pin.
- 3: a file installs LiteTune from a pinned GitHub commit. Its own version
  claims are waived (printed as WAIVED) and step 12e's pin lines decide; the
  other files are still checked, and any of their stale lines exit 1 first.

What counts as a LiteTune version in these files:

- after the name, in any spelling: `litetune==X`, `litetune>=X`, `litetune<X`,
  `litetune[extra]==X`, `litetune X`, `LiteTune vX`, `litetune@vX`,
  `litetune.git@vX`, `.../litetune/releases/tag/vX`; X may be two parts
  (`0.13`, `0.13.*`: current when the latest starts with it, except after
  `==`, where `0.13` means 0.13.0) or carry a pre-release suffix
  (`0.14.0rc1`); after `<`, `<=` or `!=` a version is never current;
- a bare `X` or `vX` (`0.13.2's verifier`, `with 0.13.2`, `release v0.13.2`)
  when X is a LiteTune release on PyPI. Most current claims are written this
  way, and a grep for `litetune==` alone misses them.

`HISTORY` holds the sentences that stay true after the next release (a version
to avoid, an earlier run) and other packages' versions that share a LiteTune
release number. Each entry names its file and how many times the phrase occurs
there; a mention inside such a phrase passes, and any other count fails, so a
waiver can neither go dead unnoticed nor excuse a new copy of its words.
"""

from __future__ import annotations

import http.client
import json
import re
import sys
import urllib.request
from pathlib import Path

STEP4 = "codelabs/function-calling-flutter-gemma/step_04_finetune/README.md"
SITE_FC = "website/codelabs/function-calling-flutter-gemma/index.md"
SITE_EDGE = "website/codelabs/fine-tuning-for-the-edge/index.md"
DOCS = (STEP4, SITE_FC, SITE_EDGE)

# (file, phrase, occurrences). Phrases are matched with every run of
# whitespace read as one space, so one wrapped across lines still matches.
HISTORY = (
    (STEP4, "Do not use 0.11.2: on this codelab", 1),
    (SITE_FC, "Do not use 0.11.2: on this codelab", 1),
    (STEP4, "0.12.0 is the first release with", 1),
    (SITE_FC, "0.12.0 is the first release with", 1),
    (STEP4, "Converted with litetune 0.3.0 on Python 3.10 or 3.11?", 1),
    (SITE_FC, "Converted with litetune 0.3.0 on Python 3.10 or 3.11?", 1),
    (STEP4, "its converter litert-torch 0.11.1", 1),
    (SITE_FC, "its converter litert-torch 0.11.1", 1),
    (STEP4, "An earlier litetune in the same environment, 0.13.1 or a GitHub commit", 1),
    (SITE_FC, "An earlier litetune in the same environment, 0.13.1 or a GitHub commit", 1),
    (STEP4, "(with 0.13.1 on 2026-12-25, on a less busy CPU", 1),
    (SITE_EDGE, "the run with 0.13.1 on 2026-12-25 scored the same", 1),
    (SITE_EDGE, "from an earlier run with LiteTune 0.12.0 on", 1),
    (SITE_EDGE, "with the files of the 0.12.0 run", 1),
)

PYPI_URL = "https://pypi.org/pypi/litetune/json"

_VERSION = r"(\d+\.\d+(?:\.\d+)?(?:\.\*|(?:a|b|rc)\d+|\.post\d+|\.dev\d+)?)"
_NAMED = re.compile(
    r"(?:litetune(?: ?\[[^\]]*\])? ?(?P<op>===?|[<>!~]=|[<>]|\.git@|@| )? ?v?"
    r"|/litetune/(?:releases/tag|tree|blob|compare)/v?)" + _VERSION + r"(?![\w.]*\d)",
    re.IGNORECASE,
)
_BARE = re.compile(r"(?<![\w.])(?<!native-)v?(\d+\.\d+\.\d+)(?!\.?\d)")
_PIN = re.compile(r"git\+https://github\.com/DenisovAV/litetune(?:\.git)?@[0-9a-f]{40}")


class NoVerdict(Exception):
    pass


def parse_pypi(data: object) -> tuple[str, set[str]]:
    """PyPI's latest version and every release, refusing data this check cannot use."""
    try:
        latest = data["info"]["version"]
        releases = set(data["releases"])
    except (KeyError, TypeError) as error:
        raise NoVerdict(f"PyPI JSON without info.version or releases ({error!r})") from error
    if not isinstance(latest, str) or latest not in releases:
        raise NoVerdict(f"PyPI's latest version {latest!r} is not among its releases")
    return latest, releases


def fetch_pypi(url: str = PYPI_URL) -> tuple[str, set[str]]:
    try:
        with urllib.request.urlopen(url, timeout=30) as response:
            data = json.load(response)
    except (OSError, ValueError, http.client.HTTPException) as error:
        raise NoVerdict(f"PyPI unreadable ({error})") from error
    return parse_pypi(data)


def flatten(text: str) -> tuple[str, list[int]]:
    """The text with each run of whitespace as one space, and each character's offset in text."""
    chars: list[str] = []
    offsets: list[int] = []
    for offset, char in enumerate(text):
        if char.isspace():
            if chars and chars[-1] == " ":
                continue
            char = " "
        chars.append(char)
        offsets.append(offset)
    return "".join(chars), offsets


def is_current(version: str, latest: str, op: str | None = None) -> bool:
    """Whether a version named after op (`==`, `<`, ...; None in prose) is the latest."""
    if op in ("<", "<=", "!="):
        return False
    if version == latest:
        return True
    wildcard = version.endswith(".*")
    prefix = version[:-2] if wildcard else version
    if prefix == latest:
        return True
    # A two-part version (0.13, 0.13.*) is current when the latest release is in
    # it; after `==` a bare 0.13 is 0.13.0 (PEP 440), so only 0.13.* is.
    if op in ("==", "===") and not wildcard:
        return False
    return prefix.count(".") == 1 and latest.startswith(prefix + ".")


def mentions(flat: str, releases: set[str]) -> set[tuple[int, str, str | None]]:
    """(start, version, operator) of every LiteTune version named; the operator is None for a bare one."""
    named = {(m.start(2), m.group(2), (m.group("op") or "").strip() or None) for m in _NAMED.finditer(flat)}
    starts = {start for start, _, _ in named}
    bare = {
        (m.start(1), m.group(1), None)
        for m in _BARE.finditer(flat)
        if m.group(1) in releases and m.start(1) not in starts
    }
    return named | bare


def check(root: Path, latest: str, releases: set[str]) -> tuple[list[str], list[str], list[str]]:
    """(stale, waived, pinned files) for the DOCS under root. Raises NoVerdict."""
    stale: list[str] = []
    waived: list[str] = []
    pinned: list[str] = []
    for rel in DOCS:
        try:
            text = (root / rel).read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError) as error:
            raise NoVerdict(f"{rel}: {error}") from error
        flat, offsets = flatten(text)
        lines = text.split("\n")
        found = mentions(flat, releases)
        is_pinned = bool(_PIN.search(flat))
        if not found and not is_pinned:
            raise NoVerdict(f"{rel} names no LiteTune version or pin (`litetune==X`, `litetune X`): moved or emptied?")
        spans = []
        for file, phrase, expected in HISTORY:
            if file != rel:
                continue
            hits = [(m.start(), m.end()) for m in re.finditer(re.escape(phrase), flat)]
            if len(hits) != expected:
                stale.append(f"{rel}: HISTORY phrase found {len(hits)} time(s), recorded {expected}: {phrase!r}")
            spans.extend(hits)
        if is_pinned:
            pinned.append(rel)
        for start, version, op in sorted(found, key=lambda item: item[:2]):
            if is_current(version, latest, op):
                continue
            end = start + len(version)
            if any(a <= start and end <= b for a, b in spans):
                continue
            number = text.count("\n", 0, offsets[start]) + 1
            finding = f"{rel}:{number}: LiteTune {version}, latest {latest}: {lines[number - 1].strip()}"
            (waived if is_pinned else stale).append(finding)
    return stale, waived, pinned


def main(argv: list[str]) -> int:
    root = Path(argv[1]) if len(argv) > 1 else Path.cwd()
    try:
        latest, releases = fetch_pypi()
        print(f"PyPI LiteTune: {latest}")
        stale, waived, pinned = check(root, latest, releases)
    except NoVerdict as error:
        print(f"NO VERDICT: {error}")
        return 2
    for finding in waived:
        print("WAIVED by pin " + finding)
    for finding in stale:
        print("STALE " + finding)
    if stale:
        print(f"{len(stale)} problem(s): update the claim, or record a history phrase in HISTORY")
        return 1
    if pinned:
        print("pinned commit in " + ", ".join(pinned) + ": read step 12e's pin lines")
        return 3
    print("every LiteTune version in the codelabs is the latest or recorded history")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
