#!/usr/bin/env python3
"""Offline tests for check_litetune_docs.py. Run: python3 tool/check_litetune_docs_test.py"""

import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

_spec = importlib.util.spec_from_file_location("check", Path(__file__).with_name("check_litetune_docs.py"))
check = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(check)

RELEASES = {"0.3.0", "0.11.2", "0.12.0", "0.13.1", "0.13.2"}
CURRENT = "pip install litetune==0.13.2\n0.13.2's verifier runs LiteRT-LM 0.21.0.\n"


def problems(text: str) -> list[str]:
    with tempfile.TemporaryDirectory() as tmp:
        for rel in check.DOCS:
            (Path(tmp) / rel).parent.mkdir(parents=True, exist_ok=True)
            (Path(tmp) / rel).write_text(text, encoding="utf-8")
        return check.problems(Path(tmp), "0.13.2", RELEASES)


class CheckTest(unittest.TestCase):
    def test_current_text_passes(self):
        self.assertEqual(problems(CURRENT), [])

    def test_old_install_line_fails(self):
        self.assertTrue(any("0.13.1" in p for p in problems(CURRENT + "pip install litetune==0.13.1\n")))

    def test_bare_old_release_fails(self):
        self.assertTrue(any("0.13.1" in p for p in problems(CURRENT + "0.13.1's verifier\n")))

    def test_wrapped_history_phrase_passes(self):
        self.assertEqual(problems(CURRENT + "Do not use\n0.11.2: it stops.\n"), [])

    def test_numbers_that_are_no_release_are_ignored(self):
        self.assertEqual(problems(CURRENT + "LiteRT-LM 0.21.0, litertlm_dart 0.21.0+2, build 0.13.1+2, native-v0.13.1\n"), [])

    def test_missing_install_line_fails(self):
        self.assertTrue(any("install line" in p for p in problems("0.13.2's verifier\n")))


if __name__ == "__main__":
    result = unittest.main(exit=False).result
    sys.exit(0 if result.wasSuccessful() and result.testsRun else 1)
