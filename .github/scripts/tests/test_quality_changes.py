import gzip
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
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


def _build_merge_group_checkout(
    tmp: Path,
    commits: list[dict[str, str | None]],
    *,
    fetch_base: bool = True,
) -> tuple[Path, str, str]:
    """Create a shallow depth=1 checkout of a merge_group commit and optionally its base."""
    src = tmp / "mg_src"
    dst = tmp / "mg_dst"
    src.mkdir()
    _git(src, "init", "-b", "main")
    _git(src, "config", "user.email", "ci@example.test")
    _git(src, "config", "user.name", "CI")

    (src / "api").mkdir()
    (src / "api" / "base.rb").write_text("# base\n")
    _git(src, "add", ".")
    _git(src, "commit", "-m", "base")
    base_sha = _git(src, "rev-parse", "HEAD")

    for idx, commit_files in enumerate(commits):
        for rel_path, content in commit_files.items():
            target = src / rel_path
            if content is None:
                target.unlink()
            else:
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(content)
        _git(src, "add", "-A")
        _git(src, "commit", "-m", f"merge group commit {idx + 1}")
    head_sha = _git(src, "rev-parse", "HEAD")

    dst.mkdir()
    _git(dst, "init")
    _git(dst, "fetch", "--no-tags", "--depth=1", f"file://{src}", head_sha)
    _git(dst, "checkout", "--detach", "FETCH_HEAD")
    if fetch_base:
        _git(dst, "fetch", "--no-tags", "--depth=1", f"file://{src}", base_sha)
    return dst, base_sha, head_sha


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
                self.assertTrue(decision["web_deps_changed"])
                self.assertTrue(decision["api_deps_changed"])
                self.assertTrue(str(decision["reason"]).startswith("fail-closed:"))

    def test_dependency_change_flags_match_manifests_and_skip_non_dep_files(self):
        web_dep_cases = (
            ["web/package.json"],
            ["web/package-lock.json"],
            ["web/.npmrc"],
            ["web/scripts/audit-gate.mjs"],
            ["package.json"],
            ["package-lock.json"],
        )
        for paths in web_dep_cases:
            with self.subTest(web_paths=paths):
                decision = quality_changes.classify_paths(paths)
                self.assertTrue(decision["web_deps_changed"])
                self.assertFalse(decision["api_deps_changed"])

        api_dep_cases = (
            ["api/Gemfile"],
            ["api/Gemfile.lock"],
            ["api/.bundler-audit.yml"],
            ["api/config/bundler-audit.yml"],
            ["api/bin/bundler-audit"],
            ["Gemfile"],
            ["Gemfile.lock"],
        )
        for paths in api_dep_cases:
            with self.subTest(api_paths=paths):
                decision = quality_changes.classify_paths(paths)
                self.assertFalse(decision["web_deps_changed"])
                self.assertTrue(decision["api_deps_changed"])

        non_dep_cases = (
            ["web/src/App.tsx"],
            ["web/src/components/PayRunTable.tsx", "docs/README.md"],
            ["api/app/models/user.rb"],
            [".github/workflows/quality.yml"],
            ["ops/staging-v2/package-lock.json"],
            ["ops/local-prod/Gemfile.lock"],
        )
        for paths in non_dep_cases:
            with self.subTest(non_dep_paths=paths):
                decision = quality_changes.classify_paths(paths)
                self.assertFalse(decision["web_deps_changed"])
                self.assertFalse(decision["api_deps_changed"])


    def test_kiosk_relevant_paths_run_kiosk_e2e(self):
        for path in (
            "web/src/employee/kiosk.tsx",
            "web/src/employee/kiosk-api.ts",
            "web/src/employee/kiosk.test.tsx",
            "web/src/employee/kiosk/state.ts",
            "web/src/employee/kiosk/tokens.css",
            "web/src/employee/ui.tsx",
            "web/src/employee/brand.ts",
            "web/src/employee/employee.css",
            "web/src/ios-date-inputs.css",
            "web/src/EmployeeApp.tsx",
            "web/src/employee-main.tsx",
            "web/src/services/api.ts",
            "web/src/lib/utils.ts",
            "web/src/lib/legalText.tsx",
            "web/src/lib/legalTextParse.ts",
            "web/src/components/ui/button.tsx",
            "web/e2e/kiosk-redesign-taps.spec.ts",
            "web/e2e/kiosk-redesign-fixtures.ts",
            "web/e2e/helpers/google-fonts.ts",
            "web/e2e/fonts/fonts.css",
            "web/e2e/fonts/LDIoaomQNQcsA88c7O9yZ4KMCoOg4Ko20yygg_vb.woff2",
            "web/playwright.config.ts",
            "web/vite.config.ts",
            "web/package.json",
            "web/package-lock.json",
            ".github/workflows/quality.yml",
            ".github/scripts/quality_changes.py",
        ):
            with self.subTest(path=path):
                for paths in ([path], ["docs/README.md", path], ["web/src/pages/Reports.tsx", path]):
                    decision = quality_changes.classify_paths(paths)
                    self.assertTrue(decision["frontend"])
                    self.assertTrue(decision["kiosk"], paths)

    def test_kiosk_path_in_a_mixed_backend_diff_still_runs_kiosk_e2e(self):
        decision = quality_changes.classify_paths(["api/app/models/user.rb", "web/src/employee/kiosk.tsx"])
        self.assertEqual((decision["reason"], decision["frontend"], decision["kiosk"]), ("pr-full", True, True))

    def test_unrelated_frontend_paths_skip_kiosk_e2e(self):
        for paths in (
            ["web/src/pages/Reports.tsx"],
            ["web/src/pages/Reports.tsx", "web/src/components/reports/ReportDownloadMenu.tsx", "docs/README.md"],
            ["web/src/lib/__fixtures__/draft-gross.json"],
            ["web/e2e/public-home.spec.ts", "web/e2e/employee-mobile-w4.spec.ts"],
            ["web/src/index.css"],
            ["web/src/lib/payroll-tax-summary.ts"],
            ["api/app/models/user.rb", "web/src/pages/Reports.tsx"],
        ):
            with self.subTest(paths=paths):
                decision = quality_changes.classify_paths(paths)
                self.assertTrue(decision["frontend"])
                self.assertFalse(decision["kiosk"])

    def test_docs_only_and_backend_only_paths_skip_kiosk_e2e(self):
        for paths in (
            ["README.md", "docs/plans/something.md"],
            ["api/app/models/user.rb"],
            ["api/db/migrate/20261208000000_x.rb", "ops/staging-v2/compose.yml"],
        ):
            with self.subTest(paths=paths):
                decision = quality_changes.classify_paths(paths)
                self.assertFalse(decision["kiosk"])

    def test_empty_or_invalid_paths_fail_closed_to_kiosk_e2e(self):
        for bad in ([], [""], ["/etc/passwd"], ["../api/x.rb"], ["docs\\x.md"]):
            with self.subTest(bad=bad):
                self.assertTrue(quality_changes.classify_paths(bad)["kiosk"])

    def test_kiosk_patterns_cover_the_real_employee_import_graph(self):
        """Walks what `vite --surface employee` loads at /kiosk and what the kiosk specs import."""
        web = REPO_ROOT / "web"
        import_re = re.compile(
            r"""(?:import|export)\s+(?:[^'"()]*?from\s+)?['"]([^'"]+)['"]|import\(\s*['"]([^'"]+)['"]\s*\)""",
            re.S,
        )
        css_import_re = re.compile(r"""@import\s+(?:url\(\s*)?['"](\.[^'"]+)['"]""")
        pending = [web / "src" / "employee-main.tsx"] + sorted((web / "e2e").glob("kiosk-redesign-*.ts"))
        seen: set[Path] = set()
        while pending:
            file = pending.pop().resolve()
            if file in seen:
                continue
            seen.add(file)
            if file.suffix == ".css":
                # A stylesheet's own relative @imports (theme.css, ios-date-inputs.css) load too.
                for spec in css_import_re.findall(file.read_text(encoding="utf-8")):
                    target = file.parent / spec
                    if not target.is_file():
                        self.fail(f"{file.relative_to(REPO_ROOT)} imports {spec!r}, which does not resolve")
                    pending.append(target)
                continue
            if file.suffix not in (".ts", ".tsx"):
                continue
            for match in import_re.finditer(file.read_text(encoding="utf-8")):
                spec = match.group(1) or match.group(2)
                if spec in ("./App", "./App.tsx") and file.name == "employee-main.tsx":
                    spec = "./EmployeeApp.tsx"  # vite.config.ts aliases the entry on the employee surface
                if spec.startswith("@/"):
                    base = web / "src" / spec[2:]
                elif spec.startswith("."):
                    base = file.parent / spec
                else:
                    continue
                for candidate in (base, *(Path(f"{base}{ext}") for ext in (".ts", ".tsx", ".css")), base / "index.ts", base / "index.tsx"):
                    if candidate.is_file():
                        pending.append(candidate)
                        break
                else:
                    self.fail(f"{file.relative_to(REPO_ROOT)} imports {spec!r}, which does not resolve")
        self.assertGreater(len(seen), 100)
        uncovered = sorted(
            path for path in (file.relative_to(REPO_ROOT).as_posix() for file in seen)
            if not quality_changes.is_kiosk_path(path)
        )
        self.assertEqual(
            uncovered,
            [],
            "kiosk-e2e loads these files, but a PR changing only them would skip it; "
            "add them to KIOSK_PATH_PREFIXES or KIOSK_EXACT_PATHS in quality_changes.py",
        )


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

    def test_merge_group_push_and_other_events_always_run_kiosk_e2e(self):
        for event, ref, queue in (
            ("merge_group", "refs/heads/gh-readonly-queue/main/pr-1-abc", "true"),
            ("merge_group", "refs/heads/gh-readonly-queue/main/pr-1-abc", ""),
            ("push", "refs/heads/main", "true"),
            ("push", "refs/heads/main", ""),
            ("push", "refs/heads/staging-v2", "true"),
            ("workflow_dispatch", "refs/heads/main", "true"),
            ("schedule", "refs/heads/main", "true"),
            ("", "refs/heads/main", "true"),
        ):
            with self.subTest(event=event, ref=ref, queue=queue):
                decision = quality_changes.decide(event_name=event, ref=ref, merge_queue_enabled=queue)
                self.assertTrue(decision["kiosk"])

    def test_pr_targeting_staging_v2_always_runs_kiosk_e2e(self):
        decision = quality_changes.decide(event_name="pull_request", ref="refs/pull/1/merge", base_ref="staging-v2")
        self.assertTrue(decision["kiosk"])

    def test_merge_group_and_push_run_kiosk_e2e_even_for_diffs_that_skip_it_on_a_pr(self):
        for diff in (
            {"api/app/models/user.rb": "class User; end\n"},
            {"docs/guide.md": "hello\n"},
            {"web/src/pages/Reports.tsx": "export const a = 1;\n"},
        ):
            with self.subTest(diff=sorted(diff)):
                with tempfile.TemporaryDirectory() as tmp:
                    checkout, base_sha, head_sha = _build_merge_group_checkout(Path(tmp), commits=[diff])
                    merge_group = quality_changes.decide(
                        event_name="merge_group",
                        ref="refs/heads/gh-readonly-queue/main/pr-3-abc",
                        repo_dir=checkout,
                        merge_group_base_sha=base_sha,
                        merge_group_head_sha=head_sha,
                        diff_base_fetch_outcome="success",
                    )
                    push = quality_changes.decide(
                        event_name="push",
                        ref="refs/heads/staging-v2",
                        repo_dir=checkout,
                        push_before_sha=base_sha,
                        push_head_sha=head_sha,
                        diff_base_fetch_outcome="success",
                    )
                self.assertTrue(merge_group["kiosk"])
                self.assertTrue(push["kiosk"])

    def test_real_shallow_merge_checkout_pr_runs_kiosk_e2e_only_for_kiosk_paths(self):
        for pr_files, expected in (
            ({"web/src/pages/Reports.tsx": "export const a = 1;\n"}, False),
            ({"api/app/models/user.rb": "class User; end\n"}, False),
            ({"docs/guide.md": "hello\n"}, False),
            ({"web/src/employee/kiosk/state.ts": "export const a = 1;\n"}, True),
            ({"web/e2e/fonts/fonts.css": "/* f */\n", "web/src/pages/Reports.tsx": "x\n"}, True),
        ):
            with self.subTest(pr_files=sorted(pr_files)):
                with tempfile.TemporaryDirectory() as tmp:
                    checkout, pr_head = _build_pr_merge_checkout(
                        Path(tmp),
                        pr_commits=[pr_files],
                        main_extra_files={"web/src/employee/kiosk/main_only.ts": "// main advance\n"},
                    )
                    decision = quality_changes.decide(
                        event_name="pull_request",
                        ref="refs/pull/11/merge",
                        base_ref="main",
                        repo_dir=checkout,
                        expected_head_sha=pr_head,
                    )
                self.assertEqual(decision["kiosk"], expected)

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
            self.assertTrue(decision["web_deps_changed"])
            self.assertTrue(decision["api_deps_changed"])
            self.assertTrue(str(decision["reason"]).startswith("fail-closed:"))

    def test_pr_dependency_gating_with_real_shallow_merge_checkouts(self):
        with tempfile.TemporaryDirectory() as tmp:
            checkout, pr_head = _build_pr_merge_checkout(
                Path(tmp),
                pr_commits=[{"web/package-lock.json": '{"lockfileVersion": 3}\n'}],
            )
            decision = quality_changes.decide(
                event_name="pull_request",
                ref="refs/pull/20/merge",
                base_ref="main",
                repo_dir=checkout,
                expected_head_sha=pr_head,
            )
            self.assertEqual(
                (
                    decision["backend"],
                    decision["frontend"],
                    decision["browser"],
                    decision["web_deps_changed"],
                    decision["api_deps_changed"],
                    decision["reason"],
                ),
                (False, True, True, True, False, "pr-web-only"),
            )

        with tempfile.TemporaryDirectory() as tmp:
            checkout, pr_head = _build_pr_merge_checkout(
                Path(tmp),
                pr_commits=[{"web/src/App.tsx": "export const x = 1;\n"}],
            )
            decision = quality_changes.decide(
                event_name="pull_request",
                ref="refs/pull/21/merge",
                base_ref="main",
                repo_dir=checkout,
                expected_head_sha=pr_head,
            )
            self.assertEqual(
                (
                    decision["backend"],
                    decision["frontend"],
                    decision["browser"],
                    decision["web_deps_changed"],
                    decision["api_deps_changed"],
                    decision["reason"],
                ),
                (False, True, True, False, False, "pr-web-only"),
            )

    def test_merge_group_dependency_detection_and_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            checkout, base_sha, head_sha = _build_merge_group_checkout(
                Path(tmp),
                commits=[
                    {"web/src/App.tsx": "export const a = 1;\n"},
                    {"api/app/models/user.rb": "class User; end\n"},
                ],
            )
            decision = quality_changes.decide(
                event_name="merge_group",
                ref="refs/heads/gh-readonly-queue/main/pr-2-abc",
                repo_dir=checkout,
                merge_group_base_sha=base_sha,
                merge_group_head_sha=head_sha,
                diff_base_fetch_outcome="success",
            )
            self.assertEqual(
                (
                    decision["backend"],
                    decision["frontend"],
                    decision["browser"],
                    decision["web_deps_changed"],
                    decision["api_deps_changed"],
                    decision["reason"],
                ),
                (True, True, True, False, False, "merge-group"),
            )

            # A failed/skipped/missing fetch outcome must fail closed even when
            # the base commit already exists locally in the repository.
            for outcome in ("failure", "skipped", "cancelled", "", None):
                with self.subTest(fetch_outcome=outcome):
                    failed_fetch = quality_changes.decide(
                        event_name="merge_group",
                        ref="refs/heads/gh-readonly-queue/main/pr-2-abc",
                        repo_dir=checkout,
                        merge_group_base_sha=base_sha,
                        merge_group_head_sha=head_sha,
                        diff_base_fetch_outcome=outcome,
                    )
                    self.assertTrue(failed_fetch["web_deps_changed"])
                    self.assertTrue(failed_fetch["api_deps_changed"])
                    self.assertEqual(failed_fetch["reason"], "merge-group")

        with tempfile.TemporaryDirectory() as tmp:
            checkout, base_sha, head_sha = _build_merge_group_checkout(
                Path(tmp),
                commits=[
                    {"web/src/App.tsx": "export const a = 1;\n"},
                    {"api/Gemfile.lock": "GEM\n"},
                ],
            )
            decision = quality_changes.decide(
                event_name="merge_group",
                ref="refs/heads/gh-readonly-queue/main/pr-3-abc",
                repo_dir=checkout,
                merge_group_base_sha=base_sha,
                merge_group_head_sha=head_sha,
                diff_base_fetch_outcome="success",
            )
            self.assertFalse(decision["web_deps_changed"])
            self.assertTrue(decision["api_deps_changed"])

        # Missing base commit fails closed to run both audits.
        with tempfile.TemporaryDirectory() as tmp:
            checkout, base_sha, head_sha = _build_merge_group_checkout(
                Path(tmp),
                commits=[{"web/src/App.tsx": "export const a = 1;\n"}],
                fetch_base=False,
            )
            decision = quality_changes.decide(
                event_name="merge_group",
                ref="refs/heads/gh-readonly-queue/main/pr-4-abc",
                repo_dir=checkout,
                merge_group_base_sha=base_sha,
                merge_group_head_sha=head_sha,
                diff_base_fetch_outcome="success",
            )
            self.assertTrue(decision["web_deps_changed"])
            self.assertTrue(decision["api_deps_changed"])
            self.assertEqual(decision["reason"], "merge-group")

    def test_push_to_staging_v2_gates_dependencies_and_fails_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            checkout, before_sha, head_sha = _build_merge_group_checkout(
                Path(tmp),
                commits=[{"web/src/App.tsx": "export const a = 1;\n"}],
            )
            decision = quality_changes.decide(
                event_name="push",
                ref="refs/heads/staging-v2",
                merge_queue_enabled="true",
                repo_dir=checkout,
                push_before_sha=before_sha,
                push_head_sha=head_sha,
                diff_base_fetch_outcome="success",
            )
            self.assertEqual(
                (
                    decision["backend"],
                    decision["frontend"],
                    decision["browser"],
                    decision["web_deps_changed"],
                    decision["api_deps_changed"],
                    decision["reason"],
                ),
                (True, True, True, False, False, "push-full"),
            )

            # Failed fetch outcome fails closed even when before_sha is present locally.
            failed_fetch = quality_changes.decide(
                event_name="push",
                ref="refs/heads/staging-v2",
                merge_queue_enabled="true",
                repo_dir=checkout,
                push_before_sha=before_sha,
                push_head_sha=head_sha,
                diff_base_fetch_outcome="failure",
            )
            self.assertTrue(failed_fetch["web_deps_changed"])
            self.assertTrue(failed_fetch["api_deps_changed"])

            # All-zeros or missing `before` fails closed.
            for bad_before in ("0" * 40, "", None):
                with self.subTest(bad_before=bad_before):
                    zero_decision = quality_changes.decide(
                        event_name="push",
                        ref="refs/heads/staging-v2",
                        merge_queue_enabled="true",
                        repo_dir=checkout,
                        push_before_sha=bad_before,
                        push_head_sha=head_sha,
                        diff_base_fetch_outcome="success",
                    )
                    self.assertTrue(zero_decision["web_deps_changed"])
                    self.assertTrue(zero_decision["api_deps_changed"])

        with tempfile.TemporaryDirectory() as tmp:
            checkout, before_sha, head_sha = _build_merge_group_checkout(
                Path(tmp),
                commits=[{"web/.npmrc": "audit=true\n"}],
            )
            decision = quality_changes.decide(
                event_name="push",
                ref="refs/heads/staging-v2",
                repo_dir=checkout,
                push_before_sha=before_sha,
                push_head_sha=head_sha,
                diff_base_fetch_outcome="success",
            )
            self.assertTrue(decision["web_deps_changed"])
            self.assertFalse(decision["api_deps_changed"])

        with tempfile.TemporaryDirectory() as tmp:
            checkout, before_sha, head_sha = _build_merge_group_checkout(
                Path(tmp),
                commits=[{"api/config/bundler-audit.yml": "ignore: []\n"}],
            )
            decision = quality_changes.decide(
                event_name="push",
                ref="refs/heads/staging-v2",
                repo_dir=checkout,
                push_before_sha=before_sha,
                push_head_sha=head_sha,
                diff_base_fetch_outcome="success",
            )
            self.assertFalse(decision["web_deps_changed"])
            self.assertTrue(decision["api_deps_changed"])

    def test_push_to_main_never_blocks_on_dependency_audits(self):
        for flag in ("", "false", "true"):
            with self.subTest(flag=flag):
                decision = quality_changes.decide(
                    event_name="push",
                    ref="refs/heads/main",
                    merge_queue_enabled=flag,
                )
                self.assertFalse(decision["web_deps_changed"])
                self.assertFalse(decision["api_deps_changed"])

    def test_write_outputs_emits_dependency_change_flags(self):
        with tempfile.TemporaryDirectory() as tmp:
            out_file = Path(tmp) / "github_output.txt"
            quality_changes.write_outputs(
                quality_changes.classify_paths(["web/package-lock.json"]),
                out_file,
            )
            text = out_file.read_text(encoding="utf-8")
            self.assertIn("web_deps_changed=true\n", text)
            self.assertIn("api_deps_changed=false\n", text)
            self.assertIn("kiosk=true\n", text)

    def test_write_outputs_emits_kiosk_false_for_unrelated_frontend_changes(self):
        with tempfile.TemporaryDirectory() as tmp:
            out_file = Path(tmp) / "github_output.txt"
            quality_changes.write_outputs(
                quality_changes.classify_paths(["web/src/pages/Reports.tsx"]),
                out_file,
            )
            text = out_file.read_text(encoding="utf-8")
            self.assertIn("frontend=true\n", text)
            self.assertIn("kiosk=false\n", text)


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


class PlaywrightContainerScriptsTest(unittest.TestCase):
    """pull-playwright-image.sh and run-in-playwright-container.sh against a stub docker."""

    PULL = SCRIPTS_DIR / "pull-playwright-image.sh"
    RUN = SCRIPTS_DIR / "run-in-playwright-container.sh"

    def _stub_docker(self, tmp: Path, body: str) -> dict:
        bin_dir = tmp / "bin"
        bin_dir.mkdir(exist_ok=True)
        docker = bin_dir / "docker"
        docker.write_text("#!/usr/bin/env bash\n" + body, encoding="utf-8")
        docker.chmod(0o755)
        # `sudo -n systemctl restart docker` is stubbed: it logs its arguments and exits
        # with $SUDO_EXIT (default 0).
        sudo = bin_dir / "sudo"
        sudo.write_text('#!/usr/bin/env bash\necho "$*" >> "$STUB_LOG"\nexit "${SUDO_EXIT:-0}"\n', encoding="utf-8")
        sudo.chmod(0o755)
        # macOS has no coreutils `timeout`; a shim keeps the script testable there.
        if shutil.which("timeout") is None:
            shim = bin_dir / "timeout"
            shim.write_text('#!/usr/bin/env bash\nshift 2\nexec "$@"\n', encoding="utf-8")
            shim.chmod(0o755)
        return {
            **os.environ,
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "PULL_BACKOFF_SECONDS": "0",
            "STUB_LOG": str(tmp / "calls.log"),
        }

    def _pull(self, tmp: Path, body: str, **extra_env):
        env = self._stub_docker(tmp, body)
        env.pop("RUNNER_ENVIRONMENT", None)
        env.update(extra_env)
        result = subprocess.run(["bash", str(self.PULL), "img:1"], capture_output=True, text=True, env=env)
        calls = (tmp / "calls.log").read_text(encoding="utf-8").splitlines() if (tmp / "calls.log").exists() else []
        return result, calls

    def test_pull_skips_an_image_already_on_the_runner(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, calls = self._pull(Path(tmp), 'echo "$1" >> "$STUB_LOG"; exit 0\n')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(calls, ["image"])

    def test_pull_retries_a_failed_attempt_then_succeeds(self):
        with tempfile.TemporaryDirectory() as tmp:
            body = (
                'echo "$1" >> "$STUB_LOG"\n'
                '[[ "$1" == image ]] && exit 1\n'
                '[[ "$(grep -c pull "$STUB_LOG")" -ge 2 ]] || exit 7\n'
            )
            result, calls = self._pull(Path(tmp), body)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(calls, ["image", "pull", "pull"])
            self.assertIn("::warning::", result.stdout)

    # A pull stub that times out (exit 124) on its first attempt, then succeeds.
    TIMEOUT_THEN_OK = (
        'echo "$1" >> "$STUB_LOG"\n'
        '[[ "$1" == image ]] && exit 1\n'
        '[[ "$1" == pull && "$(grep -c pull "$STUB_LOG")" -ge 2 ]] && exit 0\n'
        '[[ "$1" == pull ]] && exit 124\n'
        "exit 0\n"
    )
    RESTART = "-n systemctl restart docker"  # what the stub sudo logs

    def test_pull_restarts_docker_after_a_timeout_on_a_github_hosted_runner(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, calls = self._pull(
                Path(tmp), self.TIMEOUT_THEN_OK,
                RUNNER_ENVIRONMENT="github-hosted",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(calls, ["image", "pull", self.RESTART, "info", "pull"])

    def test_pull_restarts_docker_after_a_killed_attempt_too(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, calls = self._pull(
                Path(tmp), self.TIMEOUT_THEN_OK.replace("exit 124", "exit 137"),
                RUNNER_ENVIRONMENT="github-hosted",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(calls, ["image", "pull", self.RESTART, "info", "pull"])

    def test_pull_retries_even_when_the_docker_restart_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, calls = self._pull(
                Path(tmp), self.TIMEOUT_THEN_OK, RUNNER_ENVIRONMENT="github-hosted", SUDO_EXIT="1"
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("::warning::Docker daemon restart failed", result.stdout)
            self.assertEqual(calls, ["image", "pull", self.RESTART, "pull"])

    def test_pull_retries_even_when_the_docker_daemon_stays_unhealthy(self):
        with tempfile.TemporaryDirectory() as tmp:
            body = 'echo "$1" >> "$STUB_LOG"\n[[ "$1" == info ]] && exit 1\n' + self.TIMEOUT_THEN_OK.split("\n", 1)[1]
            result, calls = self._pull(
                Path(tmp), body, RUNNER_ENVIRONMENT="github-hosted", DOCKER_READY_WAIT_SECONDS="2"
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("::warning::Docker daemon not ready after 2s", result.stdout)
            self.assertEqual(calls, ["image", "pull", self.RESTART, "info", "info", "pull"])

    def test_pull_never_restarts_docker_off_github_hosted_runners(self):
        for label, extra in (("self-hosted", {"RUNNER_ENVIRONMENT": "self-hosted"}), ("unset", {})):
            with self.subTest(runner=label), tempfile.TemporaryDirectory() as tmp:
                result, calls = self._pull(
                    Path(tmp), self.TIMEOUT_THEN_OK, **extra
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(calls, ["image", "pull", "pull"])

    def test_pull_does_not_restart_docker_for_a_non_timeout_failure_or_the_last_attempt(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, calls = self._pull(
                Path(tmp), 'echo "$1" >> "$STUB_LOG"\nexit 7\n',
                RUNNER_ENVIRONMENT="github-hosted",
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn(self.RESTART, calls)
        with tempfile.TemporaryDirectory() as tmp:
            result, calls = self._pull(
                Path(tmp), 'echo "$1" >> "$STUB_LOG"\n[[ "$1" == image ]] && exit 1\n[[ "$1" == pull ]] && exit 124\nexit 0\n',
                RUNNER_ENVIRONMENT="github-hosted",
            )
            self.assertNotEqual(result.returncode, 0)
            # Restarts between attempts only: 3 attempts, 2 restarts, none after the last.
            self.assertEqual(calls.count("pull"), 3)
            self.assertEqual(calls.count(self.RESTART), 2)

    # docker stub for the cache-load path: `load` swallows stdin and marks the image present.
    LOADABLE = (
        'echo "$1" >> "$STUB_LOG"\n'
        'case "$1" in\n'
        '  image) [[ -f "$STUB_LOG.loaded" ]] ;;\n'
        '  load) cat > /dev/null; [[ "${LOAD_EXIT:-0}" == 0 ]] && : > "$STUB_LOG.loaded"; exit "${LOAD_EXIT:-0}" ;;\n'
        '  pull) exit 0 ;;\n'
        "esac\n"
    )

    def _cache_dir(self, tmp: Path, name: str, data: bytes) -> Path:
        cache = tmp / "cache"
        cache.mkdir()
        (cache / name).write_bytes(data)
        return cache

    def test_pull_loads_the_cached_archive_and_never_pulls(self):
        for name, data in (("image.tar.gz", gzip.compress(b"image")), ("image.tar.zst", b"image")):
            with self.subTest(archive=name), tempfile.TemporaryDirectory() as tmp:
                tmp_path = Path(tmp)
                cache = self._cache_dir(tmp_path, name, data)
                # A zstd stand-in that passes the file through, so the test needs no zstd binary.
                (tmp_path / "bin").mkdir()
                zstd = tmp_path / "bin" / "zstd"
                zstd.write_text('#!/usr/bin/env bash\n[[ "$1" == -dc ]] && exec cat "$2"\nexit 1\n', encoding="utf-8")
                zstd.chmod(0o755)
                result, calls = self._pull(tmp_path, self.LOADABLE, PLAYWRIGHT_IMAGE_CACHE_DIR=str(cache))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(calls, ["image", "load", "image"])  # inspect, load, verify
                self.assertNotIn("pull", calls)
                self.assertFalse((cache / name).exists(), "the archive is deleted after loading")

    def test_pull_falls_back_to_mcr_when_the_cache_archive_is_corrupt_or_will_not_load(self):
        cases = (
            ("corrupt archive", gzip.compress(b"image")[:8], {}),
            ("docker load fails", gzip.compress(b"image"), {"LOAD_EXIT": "1"}),
        )
        for label, data, extra in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as tmp:
                tmp_path = Path(tmp)
                cache = self._cache_dir(tmp_path, "image.tar.gz", data)
                result, calls = self._pull(
                    tmp_path, self.LOADABLE, PLAYWRIGHT_IMAGE_CACHE_DIR=str(cache), **extra
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("::warning::Could not load", result.stdout)
                self.assertEqual(calls[-1], "pull")
                self.assertFalse((cache / "image.tar.gz").exists())

    def test_pull_ignores_a_missing_empty_or_unset_cache_and_pulls(self):
        for label, prepare in (("unset", None), ("missing", "missing"), ("empty", "empty")):
            with self.subTest(cache=label), tempfile.TemporaryDirectory() as tmp:
                tmp_path = Path(tmp)
                extra = {}
                if prepare == "missing":
                    extra["PLAYWRIGHT_IMAGE_CACHE_DIR"] = str(tmp_path / "nope")
                elif prepare == "empty":
                    extra["PLAYWRIGHT_IMAGE_CACHE_DIR"] = str(self._cache_dir(tmp_path, "image.tar.zst", b""))
                result, calls = self._pull(tmp_path, self.LOADABLE, **extra)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(calls, ["image", "pull"])

    def test_pull_prefers_an_image_already_on_the_runner_over_the_cache(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            cache = self._cache_dir(tmp_path, "image.tar.gz", gzip.compress(b"image"))
            result, calls = self._pull(
                tmp_path, 'echo "$1" >> "$STUB_LOG"\nexit 0\n', PLAYWRIGHT_IMAGE_CACHE_DIR=str(cache)
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(calls, ["image"])
            self.assertTrue((cache / "image.tar.gz").exists())

    SAVE = SCRIPTS_DIR / "save-playwright-image.sh"
    SAVE_DOCKER = 'echo "$1" >> "$STUB_LOG"\n[[ "$1" == save ]] && printf "layers"\nexit "${SAVE_EXIT:-0}"\n'

    def test_save_writes_a_zstd_archive_when_zstd_is_available(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            env = self._stub_docker(tmp_path, self.SAVE_DOCKER)
            zstd = tmp_path / "bin" / "zstd"
            # Records its flags; `-o FILE` receives stdin; `-tq FILE` is the integrity check.
            zstd.write_text(
                '#!/usr/bin/env bash\necho "zstd $*" >> "$STUB_LOG"\n'
                'if [[ "$1" == -T0 ]]; then cat > "$5"; fi\n',
                encoding="utf-8",
            )
            zstd.chmod(0o755)
            cache = tmp_path / "out"
            result = subprocess.run(["bash", str(self.SAVE), "img:1", str(cache)], capture_output=True, text=True, env=env)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((cache / "image.tar.zst").read_bytes(), b"layers")
            log = (tmp_path / "calls.log").read_text(encoding="utf-8")
            self.assertIn(f"zstd -T0 -3 -q -o {cache}/image.tar.zst", log)
            self.assertIn(f"zstd -tq {cache}/image.tar.zst", log)

    def test_save_falls_back_to_gzip_without_zstd_and_fails_when_docker_save_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            env = self._stub_docker(tmp_path, self.SAVE_DOCKER)
            # A PATH holding only the stubs and the tools the script needs, so zstd is absent.
            tools = tmp_path / "bin"
            for tool in ("bash", "gzip", "mkdir", "rm", "wc", "cat", "env"):
                (tools / tool).symlink_to(shutil.which(tool))
            env["PATH"] = str(tools)
            cache = tmp_path / "out"
            result = subprocess.run([shutil.which("bash"), str(self.SAVE), "img:1", str(cache)], capture_output=True, text=True, env=env)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(gzip.decompress((cache / "image.tar.gz").read_bytes()), b"layers")
            self.assertIn("::warning::zstd not found", result.stdout)
            # A failing `docker save` fails the script instead of caching a partial archive.
            failing = subprocess.run(
                [shutil.which("bash"), str(self.SAVE), "img:1", str(cache)],
                capture_output=True, text=True, env={**env, "SAVE_EXIT": "1"},
            )
            self.assertNotEqual(failing.returncode, 0)

    def test_pull_fails_closed_after_every_attempt_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            body = 'echo "$1" >> "$STUB_LOG"\nexit 1\n'
            result, calls = self._pull(Path(tmp), body)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(calls.count("pull"), 3)
            self.assertIn("::error::Could not pull", result.stdout)

    def test_run_forwards_env_runs_as_runner_user_and_cleans_up(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            env = self._stub_docker(tmp_path, 'printf "%s\\n" "$@" >> "$STUB_LOG"\n')
            node_root = tmp_path / "toolcache" / "node" / "22" / "x64"
            (node_root / "bin").mkdir(parents=True)
            node = node_root / "bin" / "node"
            node.write_text("#!/bin/sh\n", encoding="utf-8")
            node.chmod(0o755)
            env.update(
                PATH=f"{node_root / 'bin'}:{env['PATH']}",
                PLAYWRIGHT_IMAGE="img:1",
                GITHUB_WORKSPACE=str(tmp_path),
                VITE_CLERK_PUBLISHABLE_KEY="",
            )
            env.pop("GITHUB_ACTIONS", None)
            result = subprocess.run(
                ["bash", str(self.RUN), "--env", "VITE_CLERK_PUBLISHABLE_KEY", "--", "npm", "run", "x"],
                capture_output=True, text=True, env=env, cwd=tmp,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            args = (tmp_path / "calls.log").read_text(encoding="utf-8").splitlines()
            self.assertIn("--ipc=host", args)
            self.assertIn(f"{os.getuid()}:{os.getgid()}", args)
            self.assertIn("VITE_CLERK_PUBLISHABLE_KEY=", args)
            self.assertIn(f"GITHUB_WORKSPACE={tmp_path}", args)
            self.assertTrue(any(a.startswith(f"{node_root.resolve()}:") and a.endswith(":ro") for a in args), args)
            at = args.index("playwright-run")
            self.assertEqual(args[at + 1:at + 4], ["npm", "run", "x"])
            self.assertIn("rm", args)


    def test_run_rejects_a_bad_env_name(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = self._stub_docker(Path(tmp), "exit 0\n")
            env["PLAYWRIGHT_IMAGE"] = "img:1"
            result = subprocess.run(
                ["bash", str(self.RUN), "--env", "BAD-NAME=1", "--", "true"],
                capture_output=True, text=True, env=env, cwd=tmp,
            )
            self.assertEqual(result.returncode, 2)
            self.assertIn("valid variable name", result.stderr)

    def test_pull_rejects_non_integer_settings(self):
        for name, value in (
            ("PULL_ATTEMPTS", "0"),
            ("PULL_ATTEMPT_TIMEOUT_SECONDS", "-5"),
            ("PULL_BACKOFF_SECONDS", "x"),
            ("PULL_BACKOFF_SECONDS", "08"),
            ("DOCKER_READY_WAIT_SECONDS", "08"),
            ("DOCKER_READY_WAIT_SECONDS", "-1"),
            ("DOCKER_READY_WAIT_SECONDS", "x"),
            ("DOCKER_READY_WAIT_SECONDS", "1+1"),
        ):
            with self.subTest(name=name, value=value), tempfile.TemporaryDirectory() as tmp:
                env = self._stub_docker(Path(tmp), "exit 1\n")
                env[name] = value
                result = subprocess.run(["bash", str(self.PULL), "img:1"], capture_output=True, text=True, env=env)
                self.assertEqual(result.returncode, 2)
                self.assertIn("::error::", result.stderr)


class OperatorArtifactSafetyFastPathTest(unittest.TestCase):
    SCRIPT = SCRIPTS_DIR / "check-operator-artifact-safety.sh"
    SPEC_PATH = REPO_ROOT / "api" / "spec" / "security" / "operator_artifact_safety_spec.rb"

    def test_real_repo_passes_operator_artifact_safety(self):
        result = subprocess.run(
            ["bash", str(self.SCRIPT), str(REPO_ROOT)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)

    def test_docs_only_pr_with_keyring_password_is_caught_by_fast_path_scan(self):
        with tempfile.TemporaryDirectory() as tmp:
            checkout, pr_head = _build_pr_merge_checkout(
                Path(tmp),
                pr_commits=[{"docs/guide.md": "export GOG_KEYRING_PASSWORD=dummy-secret\n"}],
            )
            decision = quality_changes.decide(
                event_name="pull_request",
                ref="refs/pull/747/merge",
                base_ref="main",
                repo_dir=checkout,
                expected_head_sha=pr_head,
            )
            self.assertEqual(
                (decision["backend"], decision["frontend"], decision["browser"], decision["reason"]),
                (False, False, False, "pr-docs-only"),
            )

            scan = subprocess.run(
                ["bash", str(self.SCRIPT), str(checkout)],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(scan.returncode, 0, "docs-only PR with keyring password must fail scan")
            self.assertIn("docs/guide.md", scan.stderr)

    def test_web_plus_docs_pr_with_spaced_keyring_password_is_caught(self):
        with tempfile.TemporaryDirectory() as tmp:
            checkout, pr_head = _build_pr_merge_checkout(
                Path(tmp),
                pr_commits=[{
                    "web/src/App.tsx": "export const ok = true;\n",
                    "docs/notes.md": "GOG_KEYRING_PASSWORD = leaked\n",
                }],
            )
            decision = quality_changes.decide(
                event_name="pull_request",
                ref="refs/pull/748/merge",
                base_ref="main",
                repo_dir=checkout,
                expected_head_sha=pr_head,
            )
            self.assertEqual(
                (decision["backend"], decision["frontend"], decision["browser"], decision["reason"]),
                (False, True, True, "pr-web-only"),
            )

            scan = subprocess.run(
                ["bash", str(self.SCRIPT), str(checkout)],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(scan.returncode, 0)
            self.assertIn("docs/notes.md", scan.stderr)

    def test_clean_docs_only_pr_passes_fast_path_scan(self):
        with tempfile.TemporaryDirectory() as tmp:
            checkout, _ = _build_pr_merge_checkout(
                Path(tmp),
                pr_commits=[{"docs/guide.md": "Clean operator documentation.\n"}],
            )
            scan = subprocess.run(
                ["bash", str(self.SCRIPT), str(checkout)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(scan.returncode, 0, scan.stderr + scan.stdout)

    def test_retired_path_and_forbidden_guidance_term_fail_scan(self):
        with tempfile.TemporaryDirectory() as tmp:
            checkout, _ = _build_pr_merge_checkout(
                Path(tmp),
                pr_commits=[{"scripts/mosa_run.sh": "#!/bin/sh\n"}],
            )
            scan = subprocess.run(["bash", str(self.SCRIPT), str(checkout)], capture_output=True, text=True)
            self.assertNotEqual(scan.returncode, 0)
            self.assertIn("scripts/mosa_run.sh", scan.stderr)

        with tempfile.TemporaryDirectory() as tmp:
            checkout, _ = _build_pr_merge_checkout(
                Path(tmp),
                pr_commits=[{"docs/OPERATOR_AND_RECOVERY_ACCEPTANCE.md": "Run payroll_items.destroy_all\n"}],
            )
            scan = subprocess.run(["bash", str(self.SCRIPT), str(checkout)], capture_output=True, text=True)
            self.assertNotEqual(scan.returncode, 0)
            self.assertIn("payroll_items.destroy_all", scan.stderr)

    def test_fast_path_script_stays_in_sync_with_rspec_security_spec(self):
        script_text = self.SCRIPT.read_text(encoding="utf-8")
        spec_text = self.SPEC_PATH.read_text(encoding="utf-8")
        for expected in (
            "scripts/download_mosa_attachments.sh",
            "scripts/download_mosa_attachments.py",
            "scripts/mosa_run.sh",
            "api/scripts/mosa_full_year_validation.rb",
            "api/scripts/mosa_backfill_employees.rb",
            "GOG_KEYRING_PASSWORD[[:space:]]*=",
            "docs/rollout/02-MOSA-CYCLE-RUNBOOK.md",
            "docs/OPERATOR_AND_RECOVERY_ACCEPTANCE.md",
            "payroll_items.destroy_all",
        ):
            self.assertIn(expected, spec_text)
            self.assertIn(expected, script_text)


class QualityWorkflowInvariantsTest(unittest.TestCase):
    WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "quality.yml"

    def _load_workflow(self, path=None):
        path = path or self.WORKFLOW_PATH
        try:
            import yaml  # type: ignore
            return yaml.safe_load(path.read_text(encoding="utf-8"))
        except ImportError:
            pass
        for cmd in (
            ["ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.load_file(ARGV[0]))", str(path)],
            ["yq", "-o=json", ".", str(path)],
        ):
            try:
                rendered = subprocess.run(cmd, check=True, capture_output=True, text=True).stdout
                return json.loads(rendered)
            except (FileNotFoundError, subprocess.CalledProcessError):
                continue
        self.fail(f"Could not parse {path.name} with PyYAML, ruby, or yq")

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
        self.assertIn("kiosk-e2e", jobs)
        self.assertIn("kiosk-e2e", jobs["frontend"]["needs"])
        self.assertEqual(jobs["kiosk-e2e"]["env"]["PLAYWRIGHT_IMAGE"], jobs["frontend-e2e"]["env"]["PLAYWRIGHT_IMAGE"])
        # The path filter: `changes` exports `kiosk`, and only kiosk-e2e consumes it.
        self.assertEqual(jobs["changes"]["outputs"]["kiosk"], "${{ steps.detect.outputs.kiosk }}")
        self.assertIn("needs.changes.outputs.kiosk != 'false'", jobs["kiosk-e2e"]["if"])
        self.assertIn("needs.changes.outputs.frontend != 'false'", jobs["kiosk-e2e"]["if"])
        for other in ("frontend-gate", "frontend-e2e"):
            self.assertNotIn("outputs.kiosk", jobs[other]["if"])
        self.assertEqual(
            jobs["frontend"]["steps"][0]["env"]["KIOSK_NEEDED"], "${{ needs.changes.outputs.kiosk }}"
        )

        # Every container job must set defaults.run.shell: bash.
        for job_id, job in jobs.items():
            if "container" in job:
                shell = job.get("defaults", {}).get("run", {}).get("shell")
                self.assertEqual(shell, "bash", f"container job {job_id} must set defaults.run.shell: bash")

        # The Playwright image is pulled by a bounded, retried step and run through docker
        # run: a job-level `container:` pull has no timeout or retry (#1314). Every step that
        # touches the browsers has its own timeout and a globalTimeout below it.
        for job_id in ("frontend-e2e", "kiosk-e2e"):
            job = jobs[job_id]
            self.assertNotIn("container", job, f"{job_id} must not use the unretried container: pull")
            steps = job["steps"]
            pulls = [step for step in steps if "pull-playwright-image.sh" in str(step.get("run", ""))]
            self.assertEqual(len(pulls), 1, job_id)
            self.assertLessEqual(pulls[0]["timeout-minutes"], 8, job_id)
            runs = [step for step in steps if "run-in-playwright-container.sh" in str(step.get("run", ""))]
            self.assertTrue(runs, job_id)
            self.assertLess(steps.index(pulls[0]), steps.index(runs[0]), job_id)
            for step in runs:
                self.assertIn("timeout-minutes", step, f"{job_id}: {step['name']}")
                self.assertLess(
                    int(step["env"]["E2E_GLOBAL_TIMEOUT_MS"]),
                    step["timeout-minutes"] * 60_000,
                    f"{job_id}: {step['name']} globalTimeout must fire before the step timeout",
                )
                self.assertIn("--env E2E_GLOBAL_TIMEOUT_MS", step["run"])
                # `exec` hands the runner's cancel signal to the wrapper's cleanup trap.
                self.assertTrue(
                    step["run"].startswith("exec bash ../.github/scripts/run-in-playwright-container.sh"),
                    f"{job_id}: {step['name']} must exec the wrapper",
                )
            self.assertLess(
                sum(step["timeout-minutes"] for step in pulls + runs), job["timeout-minutes"], job_id
            )
        for job_id in ("frontend-e2e", "kiosk-e2e"):
            pull = next(
                step for step in jobs[job_id]["steps"] if "pull-playwright-image.sh" in str(step.get("run", ""))
            )
            self.assertEqual(
                pull["env"]["RUNNER_ENVIRONMENT"], "${{ runner.environment }}", f"{job_id} pull step"
            )
        # One warmer pulls the image from MCR once and saves it to the Actions cache; every
        # E2E job restores it (github-hosted only) before the load-or-pull step.
        image_tag = jobs["frontend-e2e"]["env"]["PLAYWRIGHT_IMAGE"].rsplit(":", 1)[1]
        cache_key = f"playwright-docker-image-linux-x64-{image_tag}-v1"
        prepare = jobs["prepare-playwright-image"]
        self.assertEqual(prepare["runs-on"], "ubuntu-24.04")
        self.assertEqual(prepare["timeout-minutes"], 10)
        self.assertEqual(prepare["env"]["PLAYWRIGHT_IMAGE"], jobs["frontend-e2e"]["env"]["PLAYWRIGHT_IMAGE"])
        self.assertIn("needs.changes.result == 'success'", prepare["if"])
        self.assertIn("needs.changes.outputs.frontend != 'false'", prepare["if"])
        self.assertIn("vars.PAYROLL_CI_RUNNER != 'asus'", prepare["if"])
        lookup = next(step for step in prepare["steps"] if step.get("id") == "cache")
        self.assertEqual(lookup["uses"], "actions/cache/restore@v4")
        self.assertEqual(lookup["with"]["key"], cache_key)
        self.assertEqual(lookup["with"]["path"], "/tmp/playwright-image-cache")
        self.assertTrue(lookup["with"]["lookup-only"])
        # A lookup-only restore never saves, so the warmer saves with its own step, after the
        # archive exists and only on a miss.
        saves = [step for step in prepare["steps"] if str(step.get("uses", "")).startswith("actions/cache/save@")]
        self.assertEqual(len(saves), 1)
        self.assertEqual(saves[0]["uses"], "actions/cache/save@v4")
        self.assertEqual(saves[0]["with"]["key"], cache_key)
        self.assertEqual(saves[0]["with"]["path"], "/tmp/playwright-image-cache")
        self.assertEqual(saves[0]["if"], "steps.cache.outputs.cache-hit != 'true'")
        self.assertEqual(prepare["steps"][-1], saves[0])
        archive_step = next(s_ for s_ in prepare["steps"] if "save-playwright-image.sh" in s_.get("run", ""))
        self.assertLess(prepare["steps"].index(archive_step), prepare["steps"].index(saves[0]))
        miss_steps = [step for step in prepare["steps"] if step is not lookup and step is not saves[0]]
        for step in miss_steps:
            self.assertEqual(step["if"], "steps.cache.outputs.cache-hit != 'true'", step)
        self.assertEqual(
            [s_["run"].split()[1].rsplit("/", 1)[1] for s_ in miss_steps if "run" in s_],
            ["pull-playwright-image.sh", "save-playwright-image.sh"],
        )
        pull_step = next(s_ for s_ in miss_steps if "pull-playwright-image.sh" in s_.get("run", ""))
        self.assertEqual(pull_step["env"]["RUNNER_ENVIRONMENT"], "${{ runner.environment }}")
        for job_id in ("frontend-e2e", "kiosk-e2e"):
            job = jobs[job_id]
            self.assertIn("prepare-playwright-image", job["needs"], job_id)
            self.assertIn("needs.prepare-playwright-image.result == 'success'", job["if"], job_id)
            self.assertIn("needs.prepare-playwright-image.result == 'skipped'", job["if"], job_id)
            restores = [s_ for s_ in job["steps"] if str(s_.get("uses", "")).startswith("actions/cache/restore@")]
            self.assertEqual(len(restores), 1, job_id)
            self.assertEqual(restores[0]["uses"], "actions/cache/restore@v4")
            self.assertEqual(restores[0]["if"], "runner.environment == 'github-hosted'")
            self.assertEqual(restores[0]["with"]["key"], cache_key)
            self.assertEqual(restores[0]["with"]["path"], "/tmp/playwright-image-cache")
            load = next(s_ for s_ in job["steps"] if "pull-playwright-image.sh" in s_.get("run", ""))
            self.assertEqual(load["env"]["PLAYWRIGHT_IMAGE_CACHE_DIR"], "/tmp/playwright-image-cache")
            self.assertLess(job["steps"].index(restores[0]), job["steps"].index(load), job_id)
        self.assertIn("prepare-playwright-image", jobs["frontend"]["needs"])

        frontend_uploads = [
            step for step in jobs["frontend-e2e"]["steps"]
            if str(step.get("uses", "")).startswith("actions/upload-artifact@")
        ]
        self.assertEqual(len(frontend_uploads), 1)
        self.assertEqual(frontend_uploads[0].get("if"), "failure()")
        self.assertIn("web/playwright-report", frontend_uploads[0]["with"]["path"])
        self.assertIn("${{ strategy.job-index }}", frontend_uploads[0]["with"]["name"])

        # The Chromium and WebKit suites both run in a complete shard set (1/n .. n/n).
        frontend_strategy = jobs["frontend-e2e"]["strategy"]
        self.assertIs(frontend_strategy["fail-fast"], False)
        self.assertEqual(set(frontend_strategy["matrix"]), {"shard"})
        frontend_shards = frontend_strategy["matrix"]["shard"]
        shard_total = len(frontend_shards)
        self.assertGreaterEqual(shard_total, 1)
        self.assertEqual(frontend_shards, [f"{i}/{shard_total}" for i in range(1, shard_total + 1)])
        for script in ("test:e2e:public", "test:e2e:employee-webkit"):
            suite_steps = [step for step in jobs["frontend-e2e"]["steps"] if script in str(step.get("run", ""))]
            self.assertEqual(len(suite_steps), 1, script)
            self.assertNotIn("if", suite_steps[0], script)
            self.assertTrue(
                suite_steps[0]["run"].endswith(f'npm run {script} -- --shard="${{{{ matrix.shard }}}}"'), script
            )
        self.assertIn("frontend-e2e", jobs["frontend"]["needs"])

        # Pinned container image version matches PLAYWRIGHT_IMAGE_VERSION and lockfile.
        image = jobs["frontend-e2e"]["env"]["PLAYWRIGHT_IMAGE"]
        match = re.search(r":v([0-9]+\.[0-9]+\.[0-9]+)-", image)
        self.assertIsNotNone(match, image)
        image_version = match.group(1)
        guard_steps = [
            step for step in jobs["frontend-e2e"]["steps"]
            if step.get("name") == "Verify Playwright image matches package-lock.json"
        ]
        self.assertEqual(len(guard_steps), 1)
        self.assertEqual(guard_steps[0]["env"]["PLAYWRIGHT_IMAGE_VERSION"], image_version)

        lock_version = json.loads((REPO_ROOT / "web" / "package-lock.json").read_text(encoding="utf-8"))[
            "packages"
        ]["node_modules/@playwright/test"]["version"]
        self.assertEqual(image_version, lock_version)

        # kiosk-e2e pins the same container and checks it the same way.
        kiosk = jobs["kiosk-e2e"]
        kiosk_guards = [
            step for step in kiosk["steps"]
            if step.get("name") == "Verify Playwright image matches package-lock.json"
        ]
        self.assertEqual(len(kiosk_guards), 1)
        self.assertEqual(kiosk_guards[0]["env"]["PLAYWRIGHT_IMAGE_VERSION"], image_version)

        # Its matrix runs exactly the kiosk-* projects in playwright.config.ts, each shard set
        # complete (1/n .. n/n), with only the employee server and failure evidence uploaded.
        config = (REPO_ROOT / "web" / "playwright.config.ts").read_text(encoding="utf-8")
        config_projects = set(re.findall(r"name: '(kiosk-[a-z0-9-]+)'", config))
        self.assertTrue(config_projects, "playwright.config.ts defines kiosk projects")
        shards = {}
        for entry in kiosk["strategy"]["matrix"]["include"]:
            index, total = (int(n) for n in str(entry["shard"]).split("/"))
            shards.setdefault(entry["project"], {}).setdefault(entry["suite"], []).append((index, total))
        self.assertEqual(set(shards), config_projects)
        for project, suites in shards.items():
            # Unfiltered, or the tap matrix plus its exact complement: never one half alone.
            self.assertIn(set(suites), ({"all"}, {"taps", "rest"}), project)
            for suite, entries in suites.items():
                total = entries[0][1]
                self.assertEqual(
                    sorted(entries), [(i, total) for i in range(1, total + 1)], f"{project} {suite}"
                )
        run_steps = [step for step in kiosk["steps"] if step.get("name") == "Kiosk E2E"]
        self.assertEqual(len(run_steps), 1)
        self.assertIn('--shard="${{ matrix.shard }}"', run_steps[0]["run"])
        self.assertIn(
            "${{ matrix.suite == 'taps' && '--grep=kiosk-redesign-taps'"
            " || matrix.suite == 'rest' && '--grep-invert=kiosk-redesign-taps' || '' }}",
            run_steps[0]["run"],
        )
        self.assertTrue((REPO_ROOT / "web" / "e2e" / "kiosk-redesign-taps.spec.ts").is_file())
        self.assertIn("--env E2E_KIOSK_ONLY", run_steps[0]["run"])
        self.assertEqual(run_steps[0]["env"]["E2E_KIOSK_ONLY"], "1")
        uploads = [step for step in kiosk["steps"] if str(step.get("uses", "")).startswith("actions/upload-artifact@")]
        self.assertEqual(len(uploads), 1)
        self.assertEqual(uploads[0].get("if"), "failure()")
        self.assertIn("web/test-results", uploads[0]["with"]["path"])

        # Backend aggregator must run the lightweight operator artifact safety scan on fast paths.
        fast_path_scan_steps = [
            step for step in jobs["backend"]["steps"]
            if "check-operator-artifact-safety.sh" in str(step.get("run", ""))
        ]
        self.assertEqual(len(fast_path_scan_steps), 1)
        self.assertEqual(fast_path_scan_steps[0].get("if"), "needs.changes.outputs.backend == 'false'")

        # Policy A: dependency audits are fail-closed gated on changes outputs and
        # still run if the `changes` job itself fails.
        self.assertIn("web_deps_changed", jobs["changes"]["outputs"])
        self.assertIn("api_deps_changed", jobs["changes"]["outputs"])
        fetch_steps = [
            step for step in jobs["changes"]["steps"]
            if step.get("id") == "fetch_diff_base"
        ]
        self.assertEqual(len(fetch_steps), 1)
        self.assertNotIn("base64", str(fetch_steps[0].get("run", "")))
        self.assertNotIn("AUTHORIZATION", str(fetch_steps[0].get("run", "")))
        self.assertNotIn("GH_TOKEN", fetch_steps[0].get("env", {}))
        detect_step = next(step for step in jobs["changes"]["steps"] if step.get("id") == "detect")
        self.assertEqual(
            detect_step["env"].get("DIFF_BASE_FETCH_OUTCOME"),
            "${{ steps.fetch_diff_base.outcome }}",
        )
        self.assertEqual(
            detect_step["env"].get("PUSH_BEFORE_SHA"),
            "${{ github.event.before }}",
        )

        self.assertIn("needs.changes.result != 'success'", str(jobs["frontend-gate"].get("if", "")))
        self.assertIn("needs.changes.result != 'success'", str(jobs["backend-checks"].get("if", "")))

        web_audit_steps = [
            step for step in jobs["frontend-gate"]["steps"]
            if "npm run audit:gate" in str(step.get("run", ""))
        ]
        self.assertEqual(len(web_audit_steps), 1)
        self.assertEqual(
            web_audit_steps[0].get("if"),
            "${{ needs.changes.result != 'success' || needs.changes.outputs.web_deps_changed != 'false' }}",
        )
        api_audit_steps = [
            step for step in jobs["backend-checks"]["steps"]
            if "bundler-audit check" in str(step.get("run", ""))
        ]
        self.assertEqual(len(api_audit_steps), 1)
        self.assertEqual(
            api_audit_steps[0].get("if"),
            "${{ needs.changes.result != 'success' || needs.changes.outputs.api_deps_changed != 'false' }}",
        )
        self.assertIn("--config config/bundler-audit.yml", str(api_audit_steps[0].get("run", "")))

        # Backend RSpec matrix: 2 runners x 3 workers (6 shards), fail-fast disabled,
        # YJIT enabled, PG16 on tmpfs, pinned timings cache key, exact-once verification.
        specs_job = jobs["backend-specs"]
        self.assertEqual(specs_job["strategy"]["fail-fast"], False)
        self.assertEqual(specs_job["strategy"]["matrix"]["group"], [1, 2])
        self.assertEqual(specs_job["env"]["RUBY_YJIT_ENABLE"], "1")
        self.assertEqual(specs_job["env"]["RSPEC_GROUPS"], "2")
        self.assertEqual(specs_job["env"]["RSPEC_WORKERS"], "3")
        pg = specs_job["services"]["postgres"]
        self.assertEqual(
            pg["image"],
            "ghcr.io/shimizu-technology/cornerstone-payroll-ci-postgres:16.16"
            "@sha256:8c56a5f8982cf54400049fdfa1887ac6c3894f9a3c2e1c96646a69a7b9751084",
        )
        self.assertEqual(pg["env"]["POSTGRES_INITDB_ARGS"], "--nosync")
        self.assertIn("--mount type=tmpfs,destination=/var/lib/postgresql/data", pg["options"])

        upload_steps = [s for s in specs_job["steps"] if str(s.get("uses", "")).startswith("actions/upload-artifact@")]
        self.assertEqual(len(upload_steps), 1)
        self.assertEqual(upload_steps[0]["with"]["name"], "backend-specs-group-${{ matrix.group }}")

        verify_steps = [s for s in jobs["backend"]["steps"] if "quality_rspec.py verify" in str(s.get("run", ""))]
        self.assertEqual(len(verify_steps), 1)
        # The verified shard count must always be groups x workers, or coverage proof fails closed.
        shards = int(specs_job["env"]["RSPEC_GROUPS"]) * int(specs_job["env"]["RSPEC_WORKERS"])
        self.assertIn(f"--count {shards} ", verify_steps[0]["run"])
        self.assertIn(f"--groups {specs_job['env']['RSPEC_GROUPS']}", verify_steps[0]["run"])

        # Timings key is pinned once in `changes` so both shard runners compute identical partitions.
        self.assertIn("rspec_timings_key", jobs["changes"]["outputs"])
        restore_steps = [s for s in specs_job["steps"] if str(s.get("uses", "")).startswith("actions/cache/restore@")]
        self.assertEqual(len(restore_steps), 1)
        self.assertEqual(restore_steps[0]["with"]["key"], "${{ needs.changes.outputs.rspec_timings_key }}")
        self.assertNotIn("restore-keys", restore_steps[0]["with"])

    def test_ci_service_images_avoid_docker_hub(self):
        # Docker Hub's anonymous limits failed every backend and browser lane on Dec 16 2026.
        # public.ecr.aws's postgres hit "Data limit exceeded" on Dec 24 2026, so service and job
        # containers pull from this repo's GHCR mirror (or Microsoft's registry), never public.ecr.aws.
        allowed = ("ghcr.io/shimizu-technology/", "mcr.microsoft.com/")
        for path in sorted((REPO_ROOT / ".github" / "workflows").glob("*.yml")):
            for job_id, job in (self._load_workflow(path).get("jobs") or {}).items():
                images = [svc.get("image", "") for svc in (job.get("services") or {}).values()]
                container = job.get("container")
                if container:
                    images.append(container if isinstance(container, str) else container.get("image", ""))
                for image in images:
                    self.assertTrue(image.startswith(allowed), f"{path.name} {job_id} pulls {image!r} from outside the GHCR mirror")

        mirror = self._load_workflow(REPO_ROOT / ".github" / "workflows" / "ci-image-mirror.yml")
        # Each target tag maps to the digest of the source it copies.
        target_digests = {
            entry["target"]: entry["source"].rpartition("@")[2]
            for entry in mirror["jobs"]["mirror"]["strategy"]["matrix"]["include"]
        }
        for entry in mirror["jobs"]["mirror"]["strategy"]["matrix"]["include"]:
            self.assertRegex(entry["source"], r"@sha256:[0-9a-f]{64}$", "mirror sources must be digest-pinned")
        # postgres is mirrored too (public.ecr.aws hit "Data limit exceeded" on Dec 24 2026);
        # the tag names the exact upstream release it copies.
        sources = {entry["target"]: entry["source"] for entry in mirror["jobs"]["mirror"]["strategy"]["matrix"]["include"]}
        self.assertRegex(
            sources.get("ghcr.io/shimizu-technology/cornerstone-payroll-ci-postgres:16.16", ""),
            r"^docker\.io/library/postgres:16\.16@sha256:[0-9a-f]{64}$",
        )
        for path in sorted((REPO_ROOT / ".github" / "workflows").glob("*.yml")):
            workflow = self._load_workflow(path)
            for job_id, job in (workflow.get("jobs") or {}).items():
                for name, svc in (job.get("services") or {}).items():
                    if not svc["image"].startswith("ghcr.io/shimizu-technology/"):
                        continue
                    where = f"{path.name} {job_id} {name}"
                    # Pinned to the reviewed digest, so republishing the tag cannot change the image.
                    target, sep, digest = svc["image"].partition("@")
                    self.assertEqual(sep, "@", f"{where} must pin its GHCR image as tag@sha256:<digest>")
                    self.assertIn(target, target_digests, f"{where} uses a GHCR image ci-image-mirror.yml does not copy")
                    self.assertEqual(
                        digest, target_digests[target], f"{where} digest differs from the source ci-image-mirror.yml copies"
                    )
                    self.assertIn("credentials", svc, f"{where} needs credentials to pull the private GHCR mirror")
                    # Job-level permissions replace the workflow's, so check whichever applies.
                    perms = job.get("permissions", workflow.get("permissions")) or {}
                    self.assertEqual(perms.get("packages"), "read", f"{where} needs packages: read to pull the mirror")
                    if name == "postgres":
                        self.assertEqual(target, "ghcr.io/shimizu-technology/cornerstone-payroll-ci-postgres:16.16")

    def test_rspec_timings_refresh_writes_the_cache_quality_restores(self):
        wf = self._load_workflow()
        refresh = self._load_workflow(REPO_ROOT / ".github" / "workflows" / "rspec-timings-refresh.yml")
        jobs = wf["jobs"]
        restore = next(
            step for step in jobs["changes"]["steps"]
            if str(step.get("uses", "")).startswith("actions/cache/restore@") and step.get("id") == "rspec_timings"
        )
        save = next(
            step for step in refresh["jobs"]["refresh"]["steps"]
            if str(step.get("uses", "")).startswith("actions/cache/save@")
        )
        # A cache's path is part of its version: a different path would never be restored.
        self.assertEqual(save["with"]["path"], restore["with"]["path"])
        self.assertTrue(save["with"]["key"].startswith(restore["with"]["restore-keys"]))
        triggers = refresh.get("on") or refresh.get(True) or refresh.get("true")
        # GitHub gives workflow_run (and other untrusted triggers) a read-only cache token.
        self.assertEqual(set(triggers), {"push", "workflow_dispatch"})
        self.assertEqual(triggers["push"]["branches"], ["main"])
        self.assertEqual(refresh["jobs"]["refresh"]["if"], "github.ref == 'refs/heads/main'")
        # Only a successful merge-group run may refresh the shared timings, and every step after the
        # lookup is skipped when there is none.
        steps = refresh["jobs"]["refresh"]["steps"]
        lookup = next(index for index, step in enumerate(steps) if step.get("id") == "source")
        self.assertIn("event=merge_group&head_sha=$GITHUB_SHA", steps[lookup]["run"])
        for expected in ('"$event" != "merge_group"', '"$conclusion" != "success"'):
            self.assertIn(expected, steps[lookup + 1]["run"])
        for step in steps[lookup + 1:]:
            self.assertEqual(step.get("if"), "steps.source.outputs.run_id != ''", step.get("name"))

    def test_web_gate_bundle_script_matches_build_without_the_second_typecheck(self):
        scripts = json.loads((REPO_ROOT / "web" / "package.json").read_text(encoding="utf-8"))["scripts"]
        self.assertEqual(scripts["build"], "tsc -b && vite build")
        # `npm run build` runs postbuild; the gate's build:bundle must do the same without `tsc -b`.
        self.assertEqual(scripts["build:bundle"], f"vite build && {scripts['postbuild']}")
        self.assertIn("npm run build:bundle", (REPO_ROOT / "web" / "scripts" / "gate.sh").read_text(encoding="utf-8"))

    def test_staging_v2_configuration_leaves_main_pushes_but_keeps_the_staging_gate(self):
        wf = self._load_workflow()
        job = wf["jobs"]["staging-v2-configuration"]
        # ops/staging-v2/pair_evidence.py requires this exact job name on staging-v2 runs.
        self.assertEqual(job["name"], "Staging v2 configuration")
        for expected in ("refs/heads/staging-v2", "github.base_ref == 'staging-v2'", "workflow_dispatch"):
            self.assertIn(expected, job["if"])
        self.assertNotIn("refs/heads/main", job["if"])
        self.assertNotIn("github.event_name == 'push' ||", job["if"])
        self.assertIn("staging-v2-configuration", wf["jobs"]["publish-staging-v2-images"]["needs"])
        self.assertIn("staging-v2-configuration", wf["jobs"]["connected-payroll"]["needs"])

        main_side = self._load_workflow(REPO_ROOT / ".github" / "workflows" / "staging-v2-config.yml")
        triggers = main_side.get("on") or main_side.get(True) or main_side.get("true")
        self.assertEqual(triggers["push"]["branches"], ["main"])
        self.assertIn("ops/staging-v2/**", triggers["push"]["paths"])
        self.assertEqual(triggers["push"]["paths"], triggers["pull_request"]["paths"])
        # The same shared checks run in both places.
        for workflow in (wf["jobs"]["staging-v2-configuration"], main_side["jobs"]["staging-v2-config"]):
            self.assertIn("./.github/actions/staging-v2-config", [step.get("uses") for step in workflow["steps"]])

    def test_frontend_aggregator_script_fail_closed_matrix(self):
        wf = self._load_workflow()
        script = wf["jobs"]["frontend"]["steps"][0]["run"]

        cases = [
            # (event, changes, needed, reason, gate, e2e, expect_ok)
            ("pull_request", "success", "true", "pr-full", "success", "success", True),
            ("pull_request", "success", "true", "fail-closed:detection-error", "success", "success", True),
            ("merge_group", "success", "true", "merge-group", "success", "success", True),
            ("pull_request", "success", "false", "pr-docs-only", "skipped", "skipped", True),
            # Detector failure/cancellation must fail even when upstream jobs succeeded.
            ("pull_request", "failure", "true", "pr-full", "success", "success", False),
            ("pull_request", "failure", "", "", "success", "success", False),
            ("pull_request", "cancelled", "true", "pr-full", "success", "success", False),
            ("pull_request", "cancelled", "", "", "skipped", "skipped", False),
            ("pull_request", "failure", "false", "pr-docs-only", "skipped", "skipped", False),
            # Empty, unknown, wrong-event, or wrong-lane skip reasons must fail.
            ("pull_request", "success", "false", "", "skipped", "skipped", False),
            ("pull_request", "success", "false", "unknown-reason", "skipped", "skipped", False),
            ("pull_request", "success", "false", "pr-web-only", "skipped", "skipped", False),
            ("pull_request", "success", "false", "main-push-merge-queue", "skipped", "skipped", False),
            ("merge_group", "success", "false", "pr-docs-only", "skipped", "skipped", False),
            ("push", "success", "false", "pr-docs-only", "skipped", "skipped", False),
            # Upstream failures, cancellations, or unexpected skips must fail.
            ("pull_request", "success", "false", "pr-docs-only", "skipped", "failure", False),
            ("pull_request", "success", "false", "pr-docs-only", "cancelled", "skipped", False),
            ("pull_request", "success", "true", "pr-full", "success", "failure", False),
            ("pull_request", "success", "true", "pr-full", "success", "cancelled", False),
            ("pull_request", "success", "true", "pr-full", "skipped", "success", False),
            ("pull_request", "success", "", "pr-full", "success", "success", False),
        ]
        # The kiosk shards report like frontend-e2e unless a case says otherwise; KIOSK_NEEDED
        # defaults to "true" (a path-filter hit), so the cases above stay kiosk-required.
        cases = [
            (event, changes, needed, reason, gate, e2e, e2e, "true", ok)
            for event, changes, needed, reason, gate, e2e, ok in cases
        ]
        cases += [
            # (event, changes, needed, reason, gate, e2e, kiosk, kiosk_needed, expect_ok)
            ("pull_request", "success", "true", "pr-full", "success", "success", "success", "true", True),
            ("pull_request", "success", "true", "pr-full", "success", "success", "failure", "true", False),
            ("pull_request", "success", "true", "pr-full", "success", "success", "cancelled", "true", False),
            ("pull_request", "success", "true", "pr-full", "success", "success", "skipped", "true", False),
            ("merge_group", "success", "true", "merge-group", "success", "success", "failure", "true", False),
            ("pull_request", "success", "false", "pr-docs-only", "skipped", "skipped", "failure", "false", False),
            ("pull_request", "success", "false", "pr-docs-only", "skipped", "skipped", "success", "false", False),
            # A pull_request that touches no kiosk path may skip kiosk-e2e, nothing else.
            ("pull_request", "success", "true", "pr-web-only", "success", "success", "skipped", "false", True),
            ("pull_request", "success", "true", "pr-full", "success", "success", "skipped", "false", True),
            ("pull_request", "success", "true", "pr-web-only", "success", "success", "success", "false", True),
            ("pull_request", "success", "true", "pr-web-only", "success", "success", "failure", "false", False),
            ("pull_request", "success", "true", "pr-web-only", "success", "success", "cancelled", "false", False),
            ("pull_request", "success", "true", "pr-web-only", "skipped", "success", "skipped", "false", False),
            ("pull_request", "success", "true", "pr-web-only", "success", "skipped", "skipped", "false", False),
            ("pull_request", "success", "true", "pr-web-only", "success", "failure", "skipped", "false", False),
            ("pull_request", "failure", "true", "pr-web-only", "success", "success", "skipped", "false", False),
            # Anywhere else, and whenever the filter's answer is missing or unknown, kiosk-e2e must pass.
            ("merge_group", "success", "true", "merge-group", "success", "success", "skipped", "false", False),
            ("push", "success", "true", "push-full", "success", "success", "skipped", "false", False),
            ("workflow_dispatch", "success", "true", "event-workflow_dispatch", "success", "success", "skipped", "false", False),
            ("merge_group", "success", "true", "merge-group", "success", "success", "success", "true", True),
            ("push", "success", "true", "push-full", "success", "success", "success", "true", True),
            ("pull_request", "success", "true", "pr-web-only", "success", "success", "skipped", "", False),
            ("pull_request", "success", "true", "pr-web-only", "success", "success", "skipped", "unknown", False),
            ("pull_request", "success", "true", "pr-web-only", "success", "success", "skipped", "true", False),
        ]
        for event, changes, needed, reason, gate, e2e, kiosk, kiosk_needed, expect_ok in cases:
            with self.subTest(event=event, changes=changes, needed=needed, reason=reason, gate=gate, e2e=e2e, kiosk=kiosk, kiosk_needed=kiosk_needed):
                res = subprocess.run(
                    ["bash", "-c", script],
                    env={
                        **os.environ,
                        "EVENT_NAME": event,
                        "CHANGES_RESULT": changes,
                        "LANE_NEEDED": needed,
                        "KIOSK_NEEDED": kiosk_needed,
                        "SKIP_REASON": reason,
                        "GATE_RESULT": gate,
                        "E2E_RESULT": e2e,
                        "KIOSK_RESULT": kiosk,
                    },
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(res.returncode == 0, expect_ok, res.stderr + res.stdout)

    def test_backend_and_browser_aggregator_scripts_fail_closed(self):
        wf = self._load_workflow()
        backend_script = wf["jobs"]["backend"]["steps"][0]["run"]
        browser_script = wf["jobs"]["browser"]["steps"][0]["run"]

        backend_cases = [
            # (event, changes, needed, reason, checks, specs, expect_ok)
            ("pull_request", "success", "true", "pr-full", "success", "success", True),
            ("pull_request", "success", "true", "fail-closed:detection-error", "success", "success", True),
            ("merge_group", "success", "true", "merge-group", "success", "success", True),
            ("pull_request", "success", "false", "pr-docs-only", "skipped", "skipped", True),
            ("pull_request", "success", "false", "pr-web-only", "skipped", "skipped", True),
            # Detector failure/cancellation must fail even if upstream jobs succeeded.
            ("pull_request", "failure", "true", "pr-full", "success", "success", False),
            ("pull_request", "failure", "", "", "success", "success", False),
            ("pull_request", "cancelled", "true", "pr-full", "success", "success", False),
            ("pull_request", "cancelled", "", "", "skipped", "skipped", False),
            ("pull_request", "failure", "false", "pr-web-only", "skipped", "skipped", False),
            # Empty, unknown, or wrong-event skip reasons must fail.
            ("pull_request", "success", "false", "", "skipped", "skipped", False),
            ("pull_request", "success", "false", "unknown-reason", "skipped", "skipped", False),
            ("pull_request", "success", "false", "main-push-merge-queue", "skipped", "skipped", False),
            ("merge_group", "success", "false", "pr-docs-only", "skipped", "skipped", False),
            ("push", "success", "false", "pr-web-only", "skipped", "skipped", False),
            # Upstream failures/cancellations/missing lane value must fail.
            ("pull_request", "success", "true", "pr-full", "success", "cancelled", False),
            ("pull_request", "success", "false", "pr-web-only", "skipped", "failure", False),
            ("pull_request", "success", "", "pr-full", "success", "success", False),
        ]
        for event, changes, needed, reason, checks, specs, expect_ok in backend_cases:
            with self.subTest(job="backend", event=event, changes=changes, needed=needed, reason=reason, checks=checks, specs=specs):
                res = subprocess.run(
                    ["bash", "-c", backend_script],
                    env={
                        **os.environ,
                        "EVENT_NAME": event,
                        "CHANGES_RESULT": changes,
                        "LANE_NEEDED": needed,
                        "SKIP_REASON": reason,
                        "CHECKS_RESULT": checks,
                        "SPECS_RESULT": specs,
                    },
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(res.returncode == 0, expect_ok, res.stderr + res.stdout)

        browser_cases = [
            # (event, changes, needed, reason, browser, expect_ok)
            ("pull_request", "success", "true", "pr-full", "success", True),
            ("pull_request", "success", "true", "fail-closed:detection-error", "success", True),
            ("merge_group", "success", "true", "merge-group", "success", True),
            ("pull_request", "success", "false", "pr-docs-only", "skipped", True),
            # Detector failure/cancellation must fail even if browser_e2e succeeded.
            ("pull_request", "failure", "true", "pr-full", "success", False),
            ("pull_request", "failure", "", "", "success", False),
            ("pull_request", "cancelled", "true", "pr-full", "success", False),
            ("pull_request", "cancelled", "", "", "skipped", False),
            ("pull_request", "failure", "false", "pr-docs-only", "skipped", False),
            # Empty, unknown, wrong-event, or wrong-lane skip reasons must fail.
            ("pull_request", "success", "false", "", "skipped", False),
            ("pull_request", "success", "false", "unknown-reason", "skipped", False),
            ("pull_request", "success", "false", "pr-web-only", "skipped", False),
            ("pull_request", "success", "false", "main-push-merge-queue", "skipped", False),
            ("merge_group", "success", "false", "pr-docs-only", "skipped", False),
            ("push", "success", "false", "pr-docs-only", "skipped", False),
            # Upstream failures/cancellations/skips must fail.
            ("pull_request", "success", "true", "pr-full", "cancelled", False),
            ("pull_request", "success", "true", "pr-full", "skipped", False),
            ("pull_request", "success", "false", "pr-docs-only", "failure", False),
            ("pull_request", "success", "", "pr-full", "success", False),
        ]
        for event, changes, needed, reason, browser, expect_ok in browser_cases:
            with self.subTest(job="browser", event=event, changes=changes, needed=needed, reason=reason, browser=browser):
                res = subprocess.run(
                    ["bash", "-c", browser_script],
                    env={
                        **os.environ,
                        "EVENT_NAME": event,
                        "CHANGES_RESULT": changes,
                        "LANE_NEEDED": needed,
                        "SKIP_REASON": reason,
                        "BROWSER_RESULT": browser,
                    },
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(res.returncode == 0, expect_ok, res.stderr + res.stdout)


if __name__ == "__main__":
    unittest.main()
