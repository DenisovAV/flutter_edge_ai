#!/usr/bin/env python3
"""Fail when the fine-tuning codelabs name a LiteTune version that is not the latest.

Run from the repository root by the release skill's step 12e:

    python3 -I tool/check_litetune_docs.py

Exit 0: every LiteTune version the codelabs name is PyPI's latest, or is on a
line this file records as history. Exit 1: a stale version, printed with its
file and line. Exit 2: no verdict (PyPI could not be read, a file is missing).

What counts as a LiteTune version, in the three files in `DOCS` only:

- an install or version line in any spelling: `litetune==X`, `litetune>=X`,
  `litetune~=X`, `litetune X`, `LiteTune vX`, `litetune@vX`;
- a bare `X` (`0.13.2's verifier`, `with 0.13.2`) when X is a LiteTune release
  on PyPI. That is how the codelabs write most of their current claims, and a
  grep for `litetune==` alone misses them.

A version other than the latest passes only on a line that contains one of the
`HISTORY` phrases, and only when that phrase itself names the version: the
phrase is the claim that stays true after the next release. A new current
claim that names the version needs no entry; it fails at the next release,
which is the point. Other packages' versions that collide with a LiteTune
release number (litert-torch 0.11.1) are recorded the same way.

A pinned GitHub commit (`DenisovAV/litetune@<sha>`) waives the version rule:
step 12e's pin comparison decides then, and this check says so and exits 0.
"""

from __future__ import annotations

import json
import re
import sys
import urllib.request
from pathlib import Path

DOCS = (
    "codelabs/function-calling-flutter-gemma/step_04_finetune/README.md",
    "website/codelabs/function-calling-flutter-gemma/index.md",
    "website/codelabs/fine-tuning-for-the-edge/index.md",
)

# Phrases that stay true after the next LiteTune release. Each must name the
# version it covers, and covers only that version where it appears. They are
# matched with every run of whitespace read as one space, so a phrase still
# matches where the text wraps it across lines.
HISTORY = (
    "Do not use 0.11.2",
    "0.12.0 is the first release with",
    "Converted with litetune 0.3.0",
    "litert-torch 0.11.1",
    "0.13.1 or a GitHub commit",
    "with 0.13.1 on",
    "with LiteTune 0.12.0 on",
    "files of the 0.12.0 run",
)

PYPI_URL = "https://pypi.org/pypi/litetune/json"

_NAMED = re.compile(r"litetune ?(?:==|>=|~=|@v?| v?) ?(\d+\.\d+\.\d+)\b", re.IGNORECASE)
_BARE = re.compile(r"(?<![\w.])(\d+\.\d+\.\d+)(?!\.?\d)")
_PIN = re.compile(r"DenisovAV/litetune@[0-9a-f]{40}")


def fetch_pypi(url: str = PYPI_URL) -> tuple[str, set[str]]:
    """PyPI's latest LiteTune version and every released version."""
    with urllib.request.urlopen(url, timeout=30) as response:
        data = json.load(response)
    return data["info"]["version"], set(data["releases"])


def flatten(text: str) -> tuple[str, list[int]]:
    """The text with each run of whitespace as one space, and each character's original offset."""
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


def mentions(flat: str, releases: set[str]) -> set[tuple[int, str]]:
    """(start, version) of every LiteTune version the text names, in any spelling."""
    found = {(m.start(1), m.group(1)) for m in _NAMED.finditer(flat)}
    found |= {(m.start(1), m.group(1)) for m in _BARE.finditer(flat) if m.group(1) in releases}
    return found


def history_spans(flat: str) -> list[tuple[int, int]]:
    """Where the HISTORY phrases occur; a mention inside one is history."""
    return [
        (m.start(), m.end())
        for phrase in HISTORY
        for m in re.finditer(re.escape(phrase), flat)
    ]


def check(root: Path, latest: str, releases: set[str]) -> tuple[list[str], bool]:
    """(stale findings, pinned) for the DOCS under root."""
    stale: list[str] = []
    pinned = False
    for rel in DOCS:
        text = (root / rel).read_text(encoding="utf-8")
        flat, offsets = flatten(text)
        lines = text.splitlines()
        if _PIN.search(flat):
            pinned = True
        spans = history_spans(flat)
        for start, version in sorted(mentions(flat, releases)):
            if version == latest:
                continue
            end = start + len(version)
            if any(a <= start and end <= b for a, b in spans):
                continue
            number = text.count("\n", 0, offsets[start]) + 1
            stale.append(
                f"{rel}:{number}: LiteTune {version}, latest {latest}: {lines[number - 1].strip()}"
            )
    return stale, pinned


def main(argv: list[str]) -> int:
    root = Path(argv[1]) if len(argv) > 1 else Path.cwd()
    missing = [rel for rel in DOCS if not (root / rel).is_file()]
    if missing:
        print("NO VERDICT: missing " + ", ".join(missing))
        return 2
    try:
        latest, releases = fetch_pypi()
    except Exception as error:  # noqa: BLE001 - any failure is "no verdict"
        print(f"NO VERDICT: PyPI unreadable ({error})")
        return 2
    print(f"PyPI LiteTune: {latest}")
    stale, pinned = check(root, latest, releases)
    if pinned:
        print("a commit is pinned: the version rule is waived; read the pin lines of step 12e")
        return 0
    for finding in stale:
        print("STALE " + finding)
    if stale:
        print(f"{len(stale)} stale LiteTune version(s): update the claim, or add a phrase to HISTORY when it is history")
        return 1
    print("every LiteTune version in the codelabs is the latest or recorded history")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
