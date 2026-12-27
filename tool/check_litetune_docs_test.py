#!/usr/bin/env python3
"""Tests for check_litetune_docs.py. No network: PyPI is replaced by fixed data.

Each case writes the three codelab files into a temporary root and asserts what
the check reports. Run: python3 -I tool/check_litetune_docs_test.py
"""

from __future__ import annotations

import importlib.util
import io
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("check_litetune_docs", HERE / "check_litetune_docs.py")
checker = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(checker)

LATEST = "0.13.2"
RELEASES = {"0.3.0", "0.11.1", "0.11.2", "0.12.0", "0.12.4", "0.13.1", "0.13.2"}
CURRENT = "pip install litetune==0.13.2\nThe last line must print `litetune 0.13.2`.\n"


class CheckTest(unittest.TestCase):
    def run_check(self, first: str, others: str = CURRENT):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for index, rel in enumerate(checker.DOCS):
                path = root / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(first if index == 0 else others, encoding="utf-8")
            return checker.check(root, LATEST, RELEASES)

    def assertStale(self, text: str, version: str):
        stale, _ = self.run_check(text)
        self.assertTrue(any(f"LiteTune {version}," in s for s in stale), stale)

    def assertClean(self, text: str):
        stale, _ = self.run_check(text)
        self.assertEqual(stale, [])

    def test_current_docs_pass(self):
        self.assertClean(CURRENT + "0.13.2's verifier runs the 0.21.0 wheel.\n")

    def test_install_line(self):
        self.assertStale("pip install litetune==0.13.1\n", "0.13.1")

    def test_other_install_spellings(self):
        for line in ("pip install 'litetune>=0.13.1'", "litetune~=0.13.1", "litetune@v0.13.1"):
            with self.subTest(line=line):
                self.assertStale(line + "\n", "0.13.1")

    def test_named_spellings(self):
        for line in ("run with litetune 0.13.1 from PyPI", "LiteTune v0.13.1", "print `litetune 0.13.1`"):
            with self.subTest(line=line):
                self.assertStale(line + "\n", "0.13.1")

    def test_named_across_a_line_break(self):
        self.assertStale("were run with litetune\n0.13.1 from PyPI\n", "0.13.1")

    def test_named_version_that_is_no_release(self):
        # A typo or an unreleased number after "litetune" is still a claim.
        self.assertStale("pip install litetune==0.99.0\n", "0.99.0")
        self.assertStale("were run with litetune\n0.99.0 from PyPI\n", "0.99.0")

    def test_bare_release_numbers(self):
        for line in ("0.13.1's verifier runs", "all three on 2026-12-25 with 0.13.1.", "The 0.13.1 files"):
            with self.subTest(line=line):
                self.assertStale(line + "\n", "0.13.1")

    def test_bare_number_that_is_no_release_is_ignored(self):
        self.assertClean("LiteRT-LM 0.21.0 and litertlm_dart 0.21.0+2 and native-v0.20.2\n")

    def test_release_number_inside_a_longer_number_is_ignored(self):
        # 0.13.1 and 0.12.0 are releases; 0.13.10 and 0.12.0.1 are not.
        self.assertClean("flutter_x 0.13.10 and tool 0.12.0.1\n")
        self.assertClean("tag native-v0.13.1, package 10.13.1, build 1.0.13.1\n")

    def test_history_phrase(self):
        self.assertClean("Do not use 0.11.2: it fails. 0.12.0 is the first release with the fix.\n")

    def test_history_phrase_wrapped(self):
        self.assertClean("an earlier run with\nLiteTune 0.12.0 on the CPU\n")

    def test_history_phrase_covers_only_its_version(self):
        self.assertStale("Do not use 0.11.2 or 0.13.1 here\n", "0.13.1")

    def test_history_phrase_must_contain_the_mention(self):
        # "with 0.13.1 on" is history; the same line's 0.12.4 is not.
        self.assertStale("with 0.13.1 on 2026-12-25, after 0.12.4\n", "0.12.4")

    def test_other_package_collision(self):
        self.assertClean("its converter litert-torch 0.11.1 with the builder\n")
        self.assertStale("its converter 0.11.1 with the builder\n", "0.11.1")

    def test_line_number(self):
        stale, _ = self.run_check("one\ntwo\npip install litetune==0.13.1\n")
        self.assertTrue(stale[0].startswith(f"{checker.DOCS[0]}:3:"), stale)

    def test_pin_is_reported(self):
        _, pinned = self.run_check("litetune @ git+https://github.com/DenisovAV/litetune@" + "a" * 40 + "\n")
        self.assertTrue(pinned)


class MainTest(unittest.TestCase):
    def setUp(self):
        self._fetch = checker.fetch_pypi

    def tearDown(self):
        checker.fetch_pypi = self._fetch

    def run_main(self, root: Path) -> tuple[int, str]:
        out = io.StringIO()
        with redirect_stdout(out):
            code = checker.main(["check", str(root)])
        return code, out.getvalue()

    def make_root(self, tmp: str, text: str) -> Path:
        root = Path(tmp)
        for rel in checker.DOCS:
            path = root / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding="utf-8")
        return root

    def test_unreadable_pypi_is_no_verdict(self):
        def fail():
            raise OSError("no network")

        checker.fetch_pypi = fail
        with tempfile.TemporaryDirectory() as tmp:
            code, out = self.run_main(self.make_root(tmp, CURRENT))
        self.assertEqual(code, 2)
        self.assertIn("NO VERDICT", out)

    def test_missing_file_is_no_verdict(self):
        checker.fetch_pypi = lambda: (LATEST, RELEASES)
        with tempfile.TemporaryDirectory() as tmp:
            code, out = self.run_main(Path(tmp))
        self.assertEqual(code, 2)
        self.assertIn("NO VERDICT", out)

    def test_stale_exits_1(self):
        checker.fetch_pypi = lambda: (LATEST, RELEASES)
        with tempfile.TemporaryDirectory() as tmp:
            code, out = self.run_main(self.make_root(tmp, "pip install litetune==0.13.1\n"))
        self.assertEqual(code, 1)
        self.assertIn("STALE", out)

    def test_current_exits_0(self):
        checker.fetch_pypi = lambda: (LATEST, RELEASES)
        with tempfile.TemporaryDirectory() as tmp:
            code, _ = self.run_main(self.make_root(tmp, CURRENT))
        self.assertEqual(code, 0)

    def test_pin_waives_and_exits_0(self):
        checker.fetch_pypi = lambda: (LATEST, RELEASES)
        text = "pip install litetune==0.13.1\nDenisovAV/litetune@" + "b" * 40 + "\n"
        with tempfile.TemporaryDirectory() as tmp:
            code, out = self.run_main(self.make_root(tmp, text))
        self.assertEqual(code, 0)
        self.assertIn("pin", out)


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
