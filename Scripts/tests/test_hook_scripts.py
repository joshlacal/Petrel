"""Unit tests for Petrel local hook and CI guardrail wrapper scripts."""

from __future__ import annotations

import json
import os
import pathlib
import platform
import stat
import subprocess
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPTS_DIR = REPO_ROOT / "Scripts"


def _platform_suffix() -> str:
    os_name = platform.system()
    arch_name = platform.machine()
    if os_name == "Darwin":
        return "macos"
    if os_name == "Linux" and arch_name in ("x86_64", "amd64"):
        return "linux-amd64"
    raise unittest.SkipTest(f"Unsupported test platform: {os_name}/{arch_name}")


def _write_executable(path: pathlib.Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _init_git_repo(root: pathlib.Path) -> None:
    for cmd in (
        ["git", "init"],
        ["git", "config", "user.email", "test@example.com"],
        ["git", "config", "user.name", "Test User"],
    ):
        subprocess.run(cmd, cwd=root, check=True, capture_output=True)


class PetrelSwiftFormatWrapperTests(unittest.TestCase):
    def _make_stub_swiftformat(self, tools_root: pathlib.Path, args_log: pathlib.Path) -> None:
        platform_suffix = _platform_suffix()
        _write_executable(
            tools_root / f"swiftformat-0.61.1-{platform_suffix}" / "swiftformat",
            f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "--version" ]]; then
  echo "0.61.1"
  exit 0
fi
printf 'SWIFTFORMAT:%s\\n' "$*" > "{args_log}"
""",
        )

    def _make_poisoned_path(self, fake_bin_dir: pathlib.Path) -> str:
        for tool in ("swiftformat", "mint"):
            _write_executable(
                fake_bin_dir / tool,
                f"#!/usr/bin/env bash\necho 'ERROR: unpinned PATH {tool} invoked' >&2\nexit 99\n",
            )
        return f"{fake_bin_dir}:{os.environ.get('PATH', '')}"

    def test_run_swiftformat_uses_cached_pinned_binary_and_ignores_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            tools_root = tmp_path / "tools"
            args_log = tmp_path / "args.log"
            self._make_stub_swiftformat(tools_root, args_log)

            env = os.environ.copy()
            env["SWIFTFORMAT_TOOLS_ROOT"] = str(tools_root)
            env["PATH"] = self._make_poisoned_path(tmp_path / "bad-path")

            proc_full = subprocess.run(
                [str(SCRIPTS_DIR / "run-swiftformat.sh")],
                cwd=REPO_ROOT,
                env=env,
                text=True,
                capture_output=True,
            )
            self.assertEqual(proc_full.returncode, 0, msg=proc_full.stderr)
            self.assertEqual(
                args_log.read_text(encoding="utf-8").strip(),
                "SWIFTFORMAT:Sources Tests --lint",
            )

            proc_scoped = subprocess.run(
                [str(SCRIPTS_DIR / "run-swiftformat.sh"), "Sources/Petrel/Core/Client.swift"],
                cwd=REPO_ROOT,
                env=env,
                text=True,
                capture_output=True,
            )
            self.assertEqual(proc_scoped.returncode, 0, msg=proc_scoped.stderr)
            self.assertEqual(
                args_log.read_text(encoding="utf-8").strip(),
                "SWIFTFORMAT:--lint Sources/Petrel/Core/Client.swift",
            )

            proc_fix = subprocess.run(
                [str(SCRIPTS_DIR / "run-swiftformat.sh"), "--fix", "Sources/Petrel/Core/Client.swift"],
                cwd=REPO_ROOT,
                env=env,
                text=True,
                capture_output=True,
            )
            self.assertEqual(proc_fix.returncode, 0, msg=proc_fix.stderr)
            self.assertEqual(
                args_log.read_text(encoding="utf-8").strip(),
                "SWIFTFORMAT:Sources/Petrel/Core/Client.swift",
            )


class PetrelBudgetRatchetWrapperTests(unittest.TestCase):
    SCRIPT = SCRIPTS_DIR / "check-swiftlint-budget-ratchet.sh"

    def test_staged_growth_fails_and_shrink_passes_including_partial_staging(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            root = pathlib.Path(tmpdir)
            _init_git_repo(root)
            budget = root / ".swiftlint-budget.json"
            base_budget = {
                "files": {"Sources/Petrel/A.swift": {"identifier_name": 1}},
                "schemaVersion": 1,
            }
            budget.write_text(json.dumps(base_budget, indent=2) + "\n", encoding="utf-8")
            subprocess.run(["git", "add", ".swiftlint-budget.json"], cwd=root, check=True)
            subprocess.run(["git", "commit", "-m", "base"], cwd=root, check=True, capture_output=True)

            # Stage a ceiling increase -> must fail.
            grown = {
                "files": {"Sources/Petrel/A.swift": {"identifier_name": 2}},
                "schemaVersion": 1,
            }
            budget.write_text(json.dumps(grown, indent=2) + "\n", encoding="utf-8")
            subprocess.run(["git", "add", ".swiftlint-budget.json"], cwd=root, check=True)

            proc_grow = subprocess.run(
                [str(self.SCRIPT), "--staged"],
                cwd=root,
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc_grow.returncode, 1, msg=proc_grow.stdout + proc_grow.stderr)
            self.assertIn("Sources/Petrel/A.swift", proc_grow.stderr)

            # Stage a shrink while leaving unstaged growth in working tree -> staged check must pass.
            shrunk = {"files": {}, "schemaVersion": 1}
            budget.write_text(json.dumps(shrunk, indent=2) + "\n", encoding="utf-8")
            subprocess.run(["git", "add", ".swiftlint-budget.json"], cwd=root, check=True)
            budget.write_text(json.dumps(grown, indent=2) + "\n", encoding="utf-8")

            proc_shrink = subprocess.run(
                [str(self.SCRIPT), "--staged"],
                cwd=root,
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc_shrink.returncode, 0, msg=proc_shrink.stderr)

    def test_base_ref_mode_and_empty_self_check(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            root = pathlib.Path(tmpdir)
            _init_git_repo(root)
            budget = root / ".swiftlint-budget.json"
            base_budget = {
                "files": {"Sources/Petrel/A.swift": {"identifier_name": 1}},
                "schemaVersion": 1,
            }
            budget.write_text(json.dumps(base_budget, indent=2) + "\n", encoding="utf-8")
            subprocess.run(["git", "add", ".swiftlint-budget.json"], cwd=root, check=True)
            subprocess.run(["git", "commit", "-m", "base"], cwd=root, check=True, capture_output=True)
            base_sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()

            grown = {
                "files": {
                    "Sources/Petrel/A.swift": {"identifier_name": 1},
                    "Sources/Petrel/New.swift": {"force_unwrapping": 1},
                },
                "schemaVersion": 1,
            }
            budget.write_text(json.dumps(grown, indent=2) + "\n", encoding="utf-8")

            proc_fail = subprocess.run(
                [str(self.SCRIPT), "--base-ref", base_sha],
                cwd=root,
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc_fail.returncode, 1)
            self.assertIn("Sources/Petrel/New.swift", proc_fail.stderr)

            proc_self = subprocess.run(
                [str(self.SCRIPT), "--base-ref", ""],
                cwd=root,
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc_self.returncode, 0, msg=proc_self.stderr)


class PetrelWorkflowShaPinsTests(unittest.TestCase):
    SCRIPT = SCRIPTS_DIR / "check-workflow-sha-pins.sh"

    def test_repo_workflows_pass_sha_pin_check(self) -> None:
        proc = subprocess.run(
            [str(self.SCRIPT)],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("Every action is pinned to a commit SHA", proc.stdout)

    def test_unpinned_action_fails_sha_pin_check(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            bad_wf = pathlib.Path(tmpdir) / "bad.yml"
            bad_wf.write_text(
                "jobs:\n  test:\n    steps:\n      - uses: actions/checkout@v4\n",
                encoding="utf-8",
            )
            proc = subprocess.run(
                [str(self.SCRIPT), str(bad_wf)],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 1)
            self.assertIn("actions/checkout@v4", proc.stderr)


if __name__ == "__main__":
    unittest.main()
