"""Unit tests for Scripts/check-swiftlint-baseline.py."""

from __future__ import annotations

import importlib.util
import json
import pathlib
import subprocess
import sys
import tempfile
import time
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "Scripts" / "check-swiftlint-baseline.py"
REAL_BUDGET = REPO_ROOT / ".swiftlint-budget.json"

SPEC = importlib.util.spec_from_file_location("check_swiftlint_baseline", SCRIPT_PATH)
assert SPEC and SPEC.loader
RATCHET = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = RATCHET
SPEC.loader.exec_module(RATCHET)


def make_baseline_entry(file_path: str, rule_id: str, line: int = 1) -> dict:
    return {
        "text": "let example = 1",
        "violation": {
            "location": {
                "file": file_path,
                "line": line,
                "character": 1,
            },
            "ruleIdentifier": rule_id,
            "severity": "warning",
            "reason": f"Simulated {rule_id}",
        },
    }


def make_budget(files: dict[str, dict[str, int]]) -> dict:
    return {"files": files, "schemaVersion": 1}


def make_report_entry(
    file_path: str,
    rule_id: str,
    line: int = 1,
    character: int | None = 1,
    reason: str | None = None,
) -> dict:
    return {
        "file": file_path,
        "rule_id": rule_id,
        "line": line,
        "character": character,
        "severity": "Warning",
        "reason": reason if reason is not None else f"Simulated {rule_id}",
    }


class SwiftLintBudgetCheckerTests(unittest.TestCase):
    def _write_json(self, directory: pathlib.Path, name: str, payload: object) -> pathlib.Path:
        path = directory / name
        path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        return path

    def _run_cli(self, *args: str, stdin_text: str | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT_PATH), *args],
            input=stdin_text,
            text=True,
            capture_output=True,
        )

    def test_diff_budgets_equal_and_migration_pass(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            legacy = [
                make_baseline_entry("Sources/Petrel/Account/AccountManager.swift", "file_length", line=907),
                make_baseline_entry("Sources/Petrel/Account/AccountManager.swift", "identifier_name", line=20),
            ]
            budget = make_budget(
                {
                    "Sources/Petrel/Account/AccountManager.swift": {
                        "file_length": 1,
                        "identifier_name": 1,
                    }
                }
            )
            base = self._write_json(tmp_path, "base.json", legacy)
            head = self._write_json(tmp_path, "head.json", budget)

            proc = self._run_cli("--diff-budgets", str(base), str(head))
            self.assertEqual(proc.returncode, 0, msg=proc.stderr)
            self.assertIn("unchanged", proc.stdout)

    def test_diff_budgets_growth_and_new_file_fail(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            base = self._write_json(
                tmp_path,
                "base.json",
                make_budget({"Sources/Petrel/A.swift": {"identifier_name": 1}}),
            )
            head = self._write_json(
                tmp_path,
                "head.json",
                make_budget(
                    {
                        "Sources/Petrel/A.swift": {"identifier_name": 2},
                        "Sources/Petrel/New.swift": {"force_cast": 1},
                    }
                ),
            )

            proc = self._run_cli("--diff-budgets", str(base), str(head))
            self.assertEqual(proc.returncode, 1)
            self.assertIn("Sources/Petrel/A.swift | identifier_name: 1 -> 2 (+1)", proc.stderr)
            self.assertIn("Sources/Petrel/New.swift", proc.stderr)
            self.assertIn("[NEW FILE]", proc.stderr)

    def test_check_passes_with_shifted_lines_and_fails_with_exact_locations(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            repo_root = tmp_path / "repo"
            repo_root.mkdir()
            budget = self._write_json(
                tmp_path,
                "budget.json",
                make_budget({"Sources/Petrel/Account/AccountManager.swift": {"file_length": 1}}),
            )
            ok_report = self._write_json(
                tmp_path,
                "ok.json",
                [
                    make_report_entry(
                        str(repo_root / "Sources/Petrel/Account/AccountManager.swift"),
                        "file_length",
                        line=920,
                        character=None,
                        reason="File should contain 400 lines or less: currently contains 920",
                    )
                ],
            )
            proc_ok = self._run_cli(
                "--check",
                "--budget",
                str(budget),
                "--report",
                str(ok_report),
                "--repo-root",
                str(repo_root),
            )
            self.assertEqual(proc_ok.returncode, 0, msg=proc_ok.stderr)

            bad_report = self._write_json(
                tmp_path,
                "bad.json",
                [
                    make_report_entry(
                        str(repo_root / "Sources/Petrel/Account/AccountManager.swift"),
                        "file_length",
                        line=920,
                        character=1,
                    ),
                    make_report_entry(
                        str(repo_root / "Sources/Petrel/Account/AccountManager.swift"),
                        "force_cast",
                        line=55,
                        character=14,
                        reason="Force casts should be avoided",
                    ),
                ],
            )
            proc_bad = self._run_cli(
                "--check",
                "--budget",
                str(budget),
                "--report",
                str(bad_report),
                "--repo-root",
                str(repo_root),
            )
            self.assertEqual(proc_bad.returncode, 1)
            self.assertIn(
                "Sources/Petrel/Account/AccountManager.swift:55:14: force_cast — Force casts should be avoided",
                proc_bad.stderr,
            )

    def test_check_scoped_files_and_write_budget_and_malformed_json(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            repo_root = tmp_path / "repo"
            repo_root.mkdir()
            budget = self._write_json(
                tmp_path,
                "budget.json",
                make_budget({"Sources/Petrel/A.swift": {"identifier_name": 1}}),
            )
            report_entries = [
                make_report_entry(str(repo_root / "Sources/Petrel/A.swift"), "identifier_name", line=10),
                make_report_entry(str(repo_root / "Sources/Petrel/B.swift"), "force_cast", line=20),
            ]
            report = self._write_json(tmp_path, "live.json", report_entries)

            proc_scoped = self._run_cli(
                "--check",
                "--budget",
                str(budget),
                "--report",
                str(report),
                "--repo-root",
                str(repo_root),
                "--files",
                "Sources/Petrel/A.swift",
            )
            self.assertEqual(proc_scoped.returncode, 0, msg=proc_scoped.stderr)

            written = tmp_path / "written.json"
            proc_write = self._run_cli(
                "--write-budget",
                "--report",
                str(report),
                "--output",
                str(written),
                "--repo-root",
                str(repo_root),
            )
            self.assertEqual(proc_write.returncode, 0, msg=proc_write.stderr)
            self.assertEqual(
                json.loads(written.read_text(encoding="utf-8")),
                make_budget(
                    {
                        "Sources/Petrel/A.swift": {"identifier_name": 1},
                        "Sources/Petrel/B.swift": {"force_cast": 1},
                    }
                ),
            )

            empty = tmp_path / "empty.json"
            empty.write_text("", encoding="utf-8")
            proc_empty = self._run_cli("--check", "--budget", str(budget), "--report", str(empty))
            self.assertEqual(proc_empty.returncode, 2)
            self.assertIn("ERROR:", proc_empty.stderr)

    def test_real_repository_budget_parses_quickly(self) -> None:
        start = time.monotonic()
        counts = RATCHET.load_budget_counts(REAL_BUDGET, repo_root=REPO_ROOT)
        elapsed = time.monotonic() - start
        self.assertGreater(sum(counts.values()), 0)
        self.assertLess(elapsed, 1.0, f"Budget parse took {elapsed:.3f}s, expected < 1s")


if __name__ == "__main__":
    unittest.main()
