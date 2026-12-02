import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPTS_DIR = Path(__file__).resolve().parents[1]

spec = importlib.util.spec_from_file_location("quality_changes", SCRIPTS_DIR / "quality_changes.py")
quality_changes = importlib.util.module_from_spec(spec)
spec.loader.exec_module(quality_changes)


def _git(cwd: Path, *args: str) -> str:
    return subprocess.run(
        ["git", *args],
        cwd=cwd,
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()


def _build_pr_merge_checkout(
    tmp: Path,
    pr_commits: list[dict[str, str | None]],
    main_extra_files: dict[str, str] | None = None,
    rename_pair: tuple[str, str] | None = None,
) -> tuple[Path, str]:
    """Create a shallow depth=2 checkout of a 2-parent merge commit like GitHub pull_request."""
    src = tmp / "src"
    dst = tmp / "dst"
    src.mkdir()
    _git(src, "init", "-b", "main")
    _git(src, "config", "user.email", "ci@example.test")
    _git(src, "config", "user.name", "CI")

    (src / "api").mkdir()
    (src / "api" / "base.rb").write_text("# base\n")
    _git(src, "add", ".")
    _git(src, "commit", "-m", "base")

    _git(src, "checkout", "-b", "feature")
    for idx, commit_files in enumerate(pr_commits):
        for rel_path, content in commit_files.items():
            target = src / rel_path
            if content is None:
                target.unlink()
            else:
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(content)
        if rename_pair and idx == len(pr_commits) - 1:
            old_path, new_path = rename_pair
            (src / new_path).parent.mkdir(parents=True, exist_ok=True)
            _git(src, "mv", old_path, new_path)
        _git(src, "add", "-A")
        _git(src, "commit", "-m", f"pr commit {idx + 1}")
    pr_head = _git(src, "rev-parse", "HEAD")

    _git(src, "checkout", "main")
    if main_extra_files:
        for rel_path, content in main_extra_files.items():
            target = src / rel_path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(content)
        _git(src, "add", "-A")
        _git(src, "commit", "-m", "main advanced")

    _git(src, "merge", "--no-ff", "feature", "-m", "synthetic PR merge")
    merge_sha = _git(src, "rev-parse", "HEAD")

    dst.mkdir()
    _git(dst, "init")
    _git(dst, "fetch", "--no-tags", "--depth=2", f"file://{src}", merge_sha)
    _git(dst, "checkout", "--detach", "FETCH_HEAD")
    return dst, pr_head


class QualityChangesClassificationTest(unittest.TestCase):
    def test_safe_docs_only_paths_skip_all_heavy_lanes(self):
        decision = quality_changes.classify_paths([
            "README.md",
            "BUILD_PLAN.md",
            "docs/README.md",
            "docs/plans/something.md",
            "docs/evidence/screenshot.png",
        ])
        self.assertEqual(
            (decision["backend"], decision["frontend"], decision["browser"], decision["reason"]),
            (False, False, False, "pr-docs-only"),
        )

    def test_tested_doc_paths_always_trigger_full_run(self):
        tested_paths = [
            "docs/contracts/C3_BUSINESS_CALENDAR.md",
            "docs/contracts/fixtures/remittance_estimate.v1.json",
            "docs/rollout/02-MOSA-CYCLE-RUNBOOK.md",
            "docs/OPERATOR_AND_RECOVERY_ACCEPTANCE.md",
        ]
        for path in tested_paths:
            with self.subTest(path=path):
                decision = quality_changes.classify_paths(["docs/README.md", path])
                self.assertEqual(
                    (decision["backend"], decision["frontend"], decision["browser"], decision["reason"]),
                    (True, True, True, "pr-full"),
                )

    def test_web_only_skips_backend_but_runs_frontend_and_browser(self):
        for paths in (
            ["web/src/App.tsx", "web/e2e/public-home.spec.ts"],
            ["web/src/App.tsx", "docs/README.md"],
            ["web/package-lock.json"],
        ):
            with self.subTest(paths=paths):
                decision = quality_changes.classify_paths(paths)
                self.assertEqual(
                    (decision["backend"], decision["frontend"], decision["browser"], decision["reason"]),
                    (False, True, True, "pr-web-only"),
                )

    def test_backend_tested_web_fixture_triggers_full_run(self):
        decision = quality_changes.classify_paths([
            "web/src/App.tsx",
            "web/src/lib/__fixtures__/draft-gross.json",
        ])
        self.assertEqual(
            (decision["backend"], decision["frontend"], decision["browser"], decision["reason"]),
            (True, True, True, "pr-full"),
        )

    def test_code_ci_and_unknown_paths_trigger_full_run(self):
        for path in (
            "api/app/models/user.rb",
            ".github/workflows/quality.yml",
            ".github/scripts/quality_changes.py",
            ".coderabbit.yaml",
            ".node-version",
            "ops/staging-v2/compose.yml",
            "scripts/security/zap_baseline_employee.sh",
            "unexpected/file.txt",
        ):
            with self.subTest(path=path):
                decision = quality_changes.classify_paths([path])
                self.assertEqual(
                    (decision["backend"], decision["frontend"], decision["browser"], decision["reason"]),
                    (True, True, True, "pr-full"),
                )

    def test_empty_or_invalid_paths_fail_closed(self):
        for bad in ([], [""], ["/etc/passwd"], ["../api/x.rb"], ["docs/../api/x.rb"], ["docs\\x.md"]):
            with self.subTest(bad=bad):
                decision = quality_changes.classify_paths(bad)
                self.assertTrue(decision["backend"])
                self.assertTrue(decision["frontend"])
                self.assertTrue(decision["browser"])
                self.assertTrue(str(decision["reason"]).startswith("fail-closed:"))


class QualityChangesEventRoutingTest(unittest.TestCase):
    def test_merge_group_always_runs_all_lanes(self):
        decision = quality_changes.decide(
            event_name="merge_group",
            ref="refs/heads/gh-readonly-queue/main/pr-1-abc",
            merge_queue_enabled="true",
        )
        self.assertEqual(
            (decision["backend"], decision["frontend"], decision["browser"], decision["reason"]),
            (True, True, True, "merge-group"),
        )

    def test_push_to_main_defaults_to_full_run_until_variable_is_enabled(self):
        for flag in ("", "false", "0", "TRUE"):
            with self.subTest(flag=flag):
                decision = quality_changes.decide(
                    event_name="push",
                    ref="refs/heads/main",
                    merge_queue_enabled=flag,
                )
                self.assertEqual(
                    (decision["backend"], decision["frontend"], decision["browser"], decision["reason"]),
                    (True, True, True, "push-full"),
                )

    def test_push_to_main_skips_heavy_lanes_when_merge_queue_enabled(self):
        decision = quality_changes.decide(
            event_name="push",
            ref="refs/heads/main",
            merge_queue_enabled="true",
        )
        self.assertEqual(
            (decision["backend"], decision["frontend"], decision["browser"], decision["reason"]),
            (False, False, False, "main-push-merge-queue"),
        )

    def test_push_to_staging_v2_always_runs_full_even_when_merge_queue_enabled(self):
        decision = quality_changes.decide(
            event_name="push",
            ref="refs/heads/staging-v2",
            merge_queue_enabled="true",
        )
        self.assertEqual(
            (decision["backend"], decision["frontend"], decision["browser"], decision["reason"]),
            (True, True, True, "push-full"),
        )

    def test_pr_targeting_staging_v2_runs_full(self):
        decision = quality_changes.decide(
            event_name="pull_request",
            ref="refs/pull/1/merge",
            base_ref="staging-v2",
        )
        self.assertEqual(
            (decision["backend"], decision["frontend"], decision["browser"], decision["reason"]),
            (True, True, True, "pr-staging-v2"),
        )

    def test_workflow_dispatch_and_unknown_events_run_full(self):
        for event in ("workflow_dispatch", "schedule", ""):
            with self.subTest(event=event):
                decision = quality_changes.decide(event_name=event, ref="refs/heads/main", merge_queue_enabled="true")
                self.assertTrue(decision["backend"] and decision["frontend"] and decision["browser"])

    def test_real_shallow_merge_checkout_docs_only_ignores_main_advances(self):
        with tempfile.TemporaryDirectory() as tmp:
            checkout, pr_head = _build_pr_merge_checkout(
                Path(tmp),
                pr_commits=[{"docs/guide.md": "hello\n"}, {"README.md": "updated\n"}],
                main_extra_files={"api/app/models/unrelated.rb": "# main advance\n"},
            )
            decision = quality_changes.decide(
                event_name="pull_request",
                ref="refs/pull/10/merge",
                base_ref="main",
                repo_dir=checkout,
                expected_head_sha=pr_head,
            )
            self.assertEqual(
                (decision["backend"], decision["frontend"], decision["browser"], decision["reason"]),
                (False, False, False, "pr-docs-only"),
            )

    def test_real_shallow_merge_checkout_rename_from_api_to_docs_runs_full(self):
        with tempfile.TemporaryDirectory() as tmp:
            checkout, pr_head = _build_pr_merge_checkout(
                Path(tmp),
                pr_commits=[{}],
                rename_pair=("api/base.rb", "docs/moved.md"),
            )
            decision = quality_changes.decide(
                event_name="pull_request",
                ref="refs/pull/11/merge",
                base_ref="main",
                repo_dir=checkout,
                expected_head_sha=pr_head,
            )
            self.assertEqual(
                (decision["backend"], decision["frontend"], decision["browser"], decision["reason"]),
                (True, True, True, "pr-full"),
            )

    def test_detection_errors_fail_closed_and_run_everything(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            # 1. Non-git directory fails closed.
            decision = quality_changes.decide(
                event_name="pull_request",
                ref="refs/pull/12/merge",
                base_ref="main",
                repo_dir=tmp_path,
            )
            self.assertEqual(
                (decision["backend"], decision["frontend"], decision["browser"]),
                (True, True, True),
            )
            self.assertTrue(str(decision["reason"]).startswith("fail-closed:"))

            # 2. Mismatched PR_HEAD_SHA fails closed.
            checkout, _ = _build_pr_merge_checkout(
                tmp_path,
                pr_commits=[{"docs/only.md": "hi\n"}],
            )
            decision = quality_changes.decide(
                event_name="pull_request",
                ref="refs/pull/13/merge",
                base_ref="main",
                repo_dir=checkout,
                expected_head_sha="0" * 40,
            )
            self.assertEqual(
                (decision["backend"], decision["frontend"], decision["browser"]),
                (True, True, True),
            )
            self.assertTrue(str(decision["reason"]).startswith("fail-closed:"))


class PlaywrightContainerVersionGuardTest(unittest.TestCase):
    SCRIPT = SCRIPTS_DIR / "check-playwright-container-version.sh"
    LOCKFILE = REPO_ROOT / "web" / "package-lock.json"

    def _lockfile_version(self) -> str:
        data = json.loads(self.LOCKFILE.read_text(encoding="utf-8"))
        return data["packages"]["node_modules/@playwright/test"]["version"]

    def test_guard_passes_on_matching_version_under_sh_and_bash(self):
        version = self._lockfile_version()
        for shell in ("sh", "bash"):
            with self.subTest(shell=shell):
                result = subprocess.run(
                    [shell, str(self.SCRIPT), version, str(self.LOCKFILE)],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(version, result.stdout)

    def test_guard_fails_closed_on_mismatch_under_sh_and_bash(self):
        for shell in ("sh", "bash"):
            with self.subTest(shell=shell):
                result = subprocess.run(
                    [shell, str(self.SCRIPT), "0.0.0-fake", str(self.LOCKFILE)],
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Playwright version drift", result.stderr)

    def test_guard_fails_closed_on_missing_args_or_lockfile(self):
        result_empty = subprocess.run(
            ["sh", str(self.SCRIPT), "", str(self.LOCKFILE)],
            capture_output=True,
            text=True,
            env={k: v for k, v in os.environ.items() if k != "PLAYWRIGHT_IMAGE_VERSION"},
        )
        self.assertNotEqual(result_empty.returncode, 0)

        result_missing = subprocess.run(
            ["sh", str(self.SCRIPT), "1.61.1", "/nonexistent/package-lock.json"],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(result_missing.returncode, 0)


class QualityWorkflowInvariantsTest(unittest.TestCase):
    WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "quality.yml"

    def _load_workflow(self):
        try:
            import yaml  # type: ignore
            return yaml.safe_load(self.WORKFLOW_PATH.read_text(encoding="utf-8"))
        except ImportError:
            pass
        for cmd in (
            ["ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.load_file(ARGV[0]))", str(self.WORKFLOW_PATH)],
            ["yq", "-o=json", ".", str(self.WORKFLOW_PATH)],
        ):
            try:
                rendered = subprocess.run(cmd, check=True, capture_output=True, text=True).stdout
                return json.loads(rendered)
            except (FileNotFoundError, subprocess.CalledProcessError):
                continue
        self.fail("Could not parse quality.yml with PyYAML, ruby, or yq")

    def test_required_check_names_merge_group_and_container_shell(self):
        wf = self._load_workflow()
        triggers = wf.get("on") or wf.get(True) or wf.get("true")
        self.assertIsInstance(triggers, dict)
        self.assertIn("merge_group", triggers)
        self.assertIn("checks_requested", triggers["merge_group"]["types"])

        jobs = wf["jobs"]
        # Exact required check names (no `name:` override on the aggregator jobs).
        for required_job in ("backend", "frontend", "browser"):
            self.assertIn(required_job, jobs)
            self.assertNotIn("name", jobs[required_job], f"{required_job} must keep exact check name")

        # Non-required standalone employee-webkit job must be removed.
        self.assertNotIn("employee-webkit", jobs)
        self.assertIn("frontend-gate", jobs)
        self.assertIn("frontend-e2e", jobs)

        # Every container job must set defaults.run.shell: bash.
        for job_id, job in jobs.items():
            if "container" in job:
                shell = job.get("defaults", {}).get("run", {}).get("shell")
                self.assertEqual(shell, "bash", f"container job {job_id} must set defaults.run.shell: bash")

        # Pinned container image version matches PLAYWRIGHT_IMAGE_VERSION and lockfile.
        image = jobs["frontend-e2e"]["container"]["image"]
        match = re.search(r":v([0-9]+\.[0-9]+\.[0-9]+)-", image)
        self.assertIsNotNone(match, image)
        image_version = match.group(1)
        guard_steps = [
            step for step in jobs["frontend-e2e"]["steps"]
            if step.get("name") == "Verify Playwright container matches package-lock.json"
        ]
        self.assertEqual(len(guard_steps), 1)
        self.assertEqual(guard_steps[0]["env"]["PLAYWRIGHT_IMAGE_VERSION"], image_version)

        lock_version = json.loads((REPO_ROOT / "web" / "package-lock.json").read_text(encoding="utf-8"))[
            "packages"
        ]["node_modules/@playwright/test"]["version"]
        self.assertEqual(image_version, lock_version)

    def test_frontend_aggregator_script_fail_closed_matrix(self):
        wf = self._load_workflow()
        script = wf["jobs"]["frontend"]["steps"][0]["run"]

        cases = [
            # (changes, needed, gate, e2e, expect_ok)
            ("success", "true", "success", "success", True),
            ("failure", "", "success", "success", True),
            ("success", "false", "skipped", "skipped", True),
            ("success", "false", "skipped", "failure", False),
            ("success", "false", "cancelled", "skipped", False),
            ("failure", "false", "skipped", "skipped", False),
            ("cancelled", "", "skipped", "skipped", False),
            ("success", "true", "success", "failure", False),
            ("success", "true", "success", "cancelled", False),
            ("success", "true", "skipped", "success", False),
            ("success", "", "skipped", "skipped", False),
        ]
        for changes, needed, gate, e2e, expect_ok in cases:
            with self.subTest(changes=changes, needed=needed, gate=gate, e2e=e2e):
                res = subprocess.run(
                    ["bash", "-c", script],
                    env={
                        **os.environ,
                        "CHANGES_RESULT": changes,
                        "LANE_NEEDED": needed,
                        "SKIP_REASON": "pr-docs-only",
                        "GATE_RESULT": gate,
                        "E2E_RESULT": e2e,
                    },
                    capture_output=True,
                    text=True,
                )
                if expect_ok:
                    self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
                else:
                    self.assertNotEqual(res.returncode, 0, f"expected failure for {(changes, needed, gate, e2e)}")


    def test_backend_and_browser_aggregator_scripts_fail_closed(self):
        wf = self._load_workflow()
        backend_script = wf["jobs"]["backend"]["steps"][0]["run"]
        browser_script = wf["jobs"]["browser"]["steps"][0]["run"]

        backend_cases = [
            ("success", "true", "success", "success", True),
            ("success", "false", "skipped", "skipped", True),
            ("failure", "", "success", "success", True),
            ("failure", "false", "skipped", "skipped", False),
            ("cancelled", "", "skipped", "skipped", False),
            ("success", "true", "success", "cancelled", False),
            ("success", "false", "skipped", "failure", False),
        ]
        for changes, needed, checks, specs, expect_ok in backend_cases:
            with self.subTest(job="backend", changes=changes, needed=needed, checks=checks, specs=specs):
                res = subprocess.run(
                    ["bash", "-c", backend_script],
                    env={
                        **os.environ,
                        "CHANGES_RESULT": changes,
                        "LANE_NEEDED": needed,
                        "SKIP_REASON": "pr-web-only",
                        "CHECKS_RESULT": checks,
                        "SPECS_RESULT": specs,
                    },
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(res.returncode == 0, expect_ok, res.stderr + res.stdout)

        browser_cases = [
            ("success", "true", "success", True),
            ("success", "false", "skipped", True),
            ("failure", "", "success", True),
            ("failure", "false", "skipped", False),
            ("cancelled", "", "skipped", False),
            ("success", "true", "cancelled", False),
            ("success", "true", "skipped", False),
            ("success", "false", "failure", False),
        ]
        for changes, needed, browser, expect_ok in browser_cases:
            with self.subTest(job="browser", changes=changes, needed=needed, browser=browser):
                res = subprocess.run(
                    ["bash", "-c", browser_script],
                    env={
                        **os.environ,
                        "CHANGES_RESULT": changes,
                        "LANE_NEEDED": needed,
                        "SKIP_REASON": "pr-docs-only",
                        "BROWSER_RESULT": browser,
                    },
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(res.returncode == 0, expect_ok, res.stderr + res.stdout)


if __name__ == "__main__":
    unittest.main()
