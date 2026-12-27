#!/usr/bin/env python3
"""Tests for check_litetune_docs.py. No network: PyPI is replaced by fixed data.

Each case writes the three codelab files into a temporary root and asserts what
the check reports. HISTORY is replaced per case, so the tests do not depend on
the real codelab text; only RealHistoryTest reads the real files, to count each
recorded phrase there. Run: python3 tool/check_litetune_docs_test.py
"""

from __future__ import annotations

import http.client
import importlib.util
import re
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
FIRST = checker.DOCS[0]
PIN = "pip install 'litetune @ git+https://github.com/DenisovAV/litetune@" + "a" * 40 + "'\n"


def write_docs(root: Path, first: str, others: str = CURRENT) -> None:
    for index, rel in enumerate(checker.DOCS):
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(first if index == 0 else others, encoding="utf-8")


class Base(unittest.TestCase):
    history: tuple = ()

    def setUp(self):
        self._history, self._fetch = checker.HISTORY, checker.fetch_pypi
        checker.HISTORY = self.history
        checker.fetch_pypi = lambda: (LATEST, RELEASES)

    def tearDown(self):
        checker.HISTORY, checker.fetch_pypi = self._history, self._fetch

    def run_check(self, first: str, others: str = CURRENT):
        with tempfile.TemporaryDirectory() as tmp:
            write_docs(Path(tmp), first, others)
            return checker.check(Path(tmp), LATEST, RELEASES)

    def assertStale(self, text: str, version: str):
        stale, _, _ = self.run_check(CURRENT + text)
        self.assertTrue(any(f"LiteTune {version}," in s for s in stale), stale)

    def assertClean(self, text: str):
        stale, waived, _ = self.run_check(CURRENT + text)
        self.assertEqual((stale, waived), ([], []))


class SpellingTest(Base):
    def test_current_docs_pass(self):
        self.assertClean("0.13.2's verifier runs the 0.21.0 wheel. LiteTune 0.13 is current.\n")

    def test_install_spellings(self):
        for line in (
            "pip install litetune==0.13.1",
            "pip install 'litetune>=0.13.1'",
            "litetune~=0.13.1",
            "litetune<0.13.1",
            "pip install 'litetune[gpu]==0.13.1'",
            "litetune@v0.13.1",
            "pip install git+https://github.com/DenisovAV/litetune.git@v0.13.1",
            "https://github.com/DenisovAV/litetune/releases/tag/v0.13.1",
        ):
            with self.subTest(line=line):
                self.assertStale(line + "\n", "0.13.1")

    def test_named_spellings(self):
        for line in ("run with litetune 0.13.1 from PyPI", "LiteTune v0.13.1", "print `litetune 0.13.1`"):
            with self.subTest(line=line):
                self.assertStale(line + "\n", "0.13.1")

    def test_named_across_a_line_break(self):
        self.assertStale("were run with litetune\n0.13.1 from PyPI\n", "0.13.1")

    def test_named_version_that_is_no_release(self):
        # A typo, an unreleased number or a pre-release after the name is still a claim.
        self.assertStale("pip install litetune==0.99.0\n", "0.99.0")
        self.assertStale("were run with litetune\n0.99.0 from PyPI\n", "0.99.0")
        self.assertStale("pip install litetune==0.14.0rc1\n", "0.14.0rc1")
        # The same spellings as the release-number cases above, with a number only the
        # name can mark as LiteTune's.
        for line in (
            "pip install git+https://github.com/DenisovAV/litetune.git@v0.99.0",
            "https://github.com/DenisovAV/litetune/releases/tag/v0.99.0",
            "pip install 'litetune[gpu]==0.99.0'",
        ):
            with self.subTest(line=line):
                self.assertStale(line + "\n", "0.99.0")

    def test_two_part_versions(self):
        self.assertStale("run with litetune 0.12\n", "0.12")
        self.assertStale("pip install 'litetune==0.12.*'\n", "0.12.*")
        self.assertClean("pip install 'litetune==0.13.*'\n")

    def test_operators_that_exclude_or_name_an_exact_version(self):
        for line, version in (
            ("pip install litetune==0.13", "0.13"),
            ("pip install 'litetune<0.13'", "0.13"),
            ("pip install 'litetune<=0.13.2'", "0.13.2"),
            ("pip install 'litetune!=0.13.2'", "0.13.2"),
        ):
            with self.subTest(line=line):
                self.assertStale(line + "\n", version)
        for line in ("pip install 'litetune==0.13.2.*'", "pip install 'litetune~=0.13'", "pip install 'litetune>=0.13.2'"):
            with self.subTest(line=line):
                self.assertClean(line + "\n")

    def test_bare_release_numbers(self):
        for line in ("0.13.1's verifier runs", "all three on 2026-12-25 with 0.13.1.", "The 0.13.1 files", "release v0.13.1"):
            with self.subTest(line=line):
                self.assertStale(line + "\n", "0.13.1")

    def test_bare_number_that_is_no_release_is_ignored(self):
        self.assertClean("LiteRT-LM 0.21.0 and litertlm_dart 0.21.0+2 and native-v0.20.2\n")

    def test_release_number_inside_a_longer_number_is_ignored(self):
        self.assertClean("flutter_x 0.13.10 and tool 0.12.0.1\n")
        self.assertClean("tag native-v0.13.1, package 10.13.1, build 1.0.13.1\n")

    def test_line_number(self):
        stale, _, _ = self.run_check("pip install litetune==0.13.2\ntwo\npip install litetune==0.13.1\n")
        self.assertTrue(stale[0].startswith(f"{FIRST}:3:"), stale)

    def test_line_text_beside_other_line_separators(self):
        # splitlines() would also split at U+2028 and form feed and print the wrong line.
        stale, _, _ = self.run_check("pip install litetune==0.13.2 \u2028 \x0c\npip install litetune==0.13.1\n")
        self.assertTrue(stale[0].endswith("pip install litetune==0.13.1"), stale)


class HistoryTest(Base):
    history = (
        (FIRST, "Do not use 0.11.2: it fails", 1),
        (FIRST, "an earlier run with LiteTune 0.12.0 on", 1),
        (FIRST, "its converter litert-torch 0.11.1", 1),
    )
    TEXT = (
        "Do not use 0.11.2: it fails.\nfrom an earlier run with\nLiteTune 0.12.0 on the CPU."
        "\nits converter litert-torch 0.11.1 too.\n"
    )

    def test_recorded_phrases_pass_wrapped_or_not(self):
        self.assertClean(self.TEXT)

    def test_phrase_covers_only_the_mention_inside_it(self):
        self.assertStale(self.TEXT + "Do not use 0.11.2: it fails, nor 0.13.1\n", "0.13.1")

    def test_a_second_copy_of_a_phrase_fails(self):
        stale, _, _ = self.run_check(CURRENT + self.TEXT + "Do not use 0.11.2: it fails.\n")
        self.assertTrue(any("found 2 time(s), recorded 1" in s for s in stale), stale)

    def test_a_dead_phrase_fails(self):
        stale, _, _ = self.run_check(CURRENT + "its converter litert-torch 0.11.1 too.\n")
        self.assertTrue(any("found 0 time(s), recorded 1" in s for s in stale), stale)

    def test_a_phrase_counts_only_in_its_file(self):
        # Another file carrying the same words, unrecorded there, is stale.
        stale, _, _ = self.run_check(CURRENT + self.TEXT, CURRENT + "Do not use 0.11.2: it fails.\n")
        self.assertTrue(any(s.startswith(checker.DOCS[1]) and "0.11.2," in s for s in stale), stale)

    def test_collision_needs_its_record(self):
        self.assertStale(self.TEXT + "its converter 0.11.1 with the builder\n", "0.11.1")


class RealHistoryTest(unittest.TestCase):
    def test_every_phrase_occurs_as_recorded_in_the_real_files(self):
        root = HERE.parent
        for file, phrase, count in checker.HISTORY:
            with self.subTest(file=file, phrase=phrase):
                flat, _ = checker.flatten((root / file).read_text(encoding="utf-8"))
                self.assertEqual(len(re.findall(re.escape(phrase), flat)), count)

    def test_every_phrase_names_a_version_and_its_file(self):
        for file, phrase, count in checker.HISTORY:
            with self.subTest(phrase=phrase):
                self.assertIn(file, checker.DOCS)
                self.assertRegex(phrase, r"\d+\.\d+\.\d+")
                self.assertGreaterEqual(len(phrase.split()), 4, "too short to be one sentence's words")
                self.assertGreaterEqual(count, 1)


class PinTest(Base):
    def test_pin_waives_its_own_file_only(self):
        stale, waived, pinned = self.run_check(
            PIN + "pip install litetune==0.13.1\n", "pip install litetune==0.12.0\n"
        )
        self.assertEqual(pinned, [FIRST])
        self.assertTrue(waived and all(w.startswith(FIRST) for w in waived), waived)
        self.assertTrue(stale and not any(s.startswith(FIRST) for s in stale), stale)

    def test_a_sha_in_prose_is_no_pin(self):
        _, _, pinned = self.run_check(CURRENT + "From 2026-12-15 it pinned DenisovAV/litetune@" + "b" * 40 + ".\n")
        self.assertEqual(pinned, [])


class BareOnlyTest(Base):
    def test_a_file_with_only_a_bare_release_number_has_a_verdict(self):
        self.assertEqual(self.run_check("0.13.2's verifier runs.\n")[:2], ([], []))
        self.assertTrue(self.run_check("0.13.1's verifier runs.\n")[0])


class PypiTest(unittest.TestCase):
    def test_a_broken_http_read_is_no_verdict(self):
        def broken(url, timeout):
            raise http.client.IncompleteRead(b"{")

        saved = checker.urllib.request.urlopen
        checker.urllib.request.urlopen = broken
        try:
            with self.assertRaises(checker.NoVerdict):
                checker.fetch_pypi()
        finally:
            checker.urllib.request.urlopen = saved

    def test_parse(self):
        self.assertEqual(
            checker.parse_pypi({"info": {"version": "0.13.2"}, "releases": {"0.13.2": [], "0.13.1": []}}),
            ("0.13.2", {"0.13.2", "0.13.1"}),
        )

    def test_unusable_data_is_no_verdict(self):
        for data in (
            {},
            {"info": {}},
            {"info": {"version": "0.13.2"}},
            {"info": {"version": "0.13.2"}, "releases": {}},
            {"info": {"version": "0.13.3"}, "releases": {"0.13.2": []}},
            {"info": {"version": None}, "releases": {"0.13.2": []}},
            [],
        ):
            with self.subTest(data=data), self.assertRaises(checker.NoVerdict):
                checker.parse_pypi(data)


class MainTest(Base):
    def run_main(self, first: str | None, others: str = CURRENT, raw: bytes | None = None) -> tuple[int, str]:
        out = io.StringIO()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            if first is not None:
                write_docs(root, first, others)
            if raw is not None:
                (root / FIRST).write_bytes(raw)
            with redirect_stdout(out):
                code = checker.main(["check", str(root)])
        return code, out.getvalue()

    def test_current_exits_0(self):
        self.assertEqual(self.run_main(CURRENT)[0], 0)

    def test_stale_exits_1(self):
        code, out = self.run_main("pip install litetune==0.13.1\n")
        self.assertEqual(code, 1)
        self.assertIn("STALE", out)

    def test_pin_exits_3_with_the_waived_lines(self):
        code, out = self.run_main(PIN + "pip install litetune==0.13.1\n")
        self.assertEqual(code, 3)
        self.assertIn("WAIVED by pin", out)

    def test_stale_beside_a_pin_exits_1(self):
        self.assertEqual(self.run_main(PIN, "pip install litetune==0.12.0\n")[0], 1)

    def test_no_verdict_cases_exit_2(self):
        cases = {
            "missing files": lambda: self.run_main(None),
            "a file naming no version": lambda: self.run_main("moved to step_05\n"),
            "a file that is not UTF-8": lambda: self.run_main(CURRENT, raw=b"pip install litetune==0.13.2 \xff\n"),
        }
        for name, run in cases.items():
            with self.subTest(case=name):
                code, out = run()
                self.assertEqual(code, 2)
                self.assertIn("NO VERDICT", out)

    def test_unreadable_pypi_exits_2(self):
        def unreadable():
            raise checker.NoVerdict("PyPI unreadable (no network)")

        checker.fetch_pypi = unreadable
        code, out = self.run_main(CURRENT)
        self.assertEqual(code, 2)
        self.assertIn("NO VERDICT", out)


if __name__ == "__main__":
    result = unittest.main(exit=False).result
    sys.exit(0 if result.wasSuccessful() and result.testsRun > 0 else 1)
