#!/usr/bin/env python3
"""Fail when the fine-tuning codelabs name a LiteTune release other than PyPI's latest.

Release skill, step 12e: python3 -I tool/check_litetune_docs.py <repo root>
Each file must contain `litetune==<latest>`, and no other LiteTune release
number may appear in it, outside the HISTORY sentences (true after any release).
"""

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
HISTORY = (
    "Do not use 0.11.2:",
    "0.12.0 is the first release",
    "Converted with litetune 0.3.0",
    "litert-torch 0.11.1",  # another package, same number as a LiteTune release
    "environment, 0.13.1 or a GitHub commit",
    "with 0.13.1 on 2026-12-25",
    "earlier run with LiteTune 0.12.0",
    "the files of the 0.12.0 run",
)
NUMBER = re.compile(r"(?<![\w.-])v?(\d+\.\d+\.\d+)(?![\d+]|\.\d)")


def problems(root: Path, latest: str, releases: set[str]) -> list[str]:
    found = []
    for rel in DOCS:
        text = " ".join((root / rel).read_text(encoding="utf-8").split())
        if f"litetune=={latest}" not in text:
            found.append(f"{rel}: no `litetune=={latest}` install line")
        for phrase in HISTORY:
            text = text.replace(phrase, " ")
        for m in NUMBER.finditer(text):
            if m.group(1) != latest and m.group(1) in releases:
                found.append(f"{rel}: LiteTune {m.group(1)}: ...{text[max(0, m.start() - 40):m.end() + 20]}...")
    return found


def main() -> int:
    with urllib.request.urlopen("https://pypi.org/pypi/litetune/json", timeout=30) as response:
        data = json.load(response)
    latest, releases = data["info"]["version"], set(data["releases"])
    found = problems(Path(sys.argv[1] if len(sys.argv) > 1 else "."), latest, releases)
    print(f"PyPI LiteTune {latest}: " + ("\n".join(found) if found else "codelabs current"))
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
