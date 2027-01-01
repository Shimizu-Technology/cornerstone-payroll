#!/usr/bin/env python3
"""Fail-closed change classification for .github/workflows/quality.yml."""
from __future__ import annotations

import os
from pathlib import Path
import re
import subprocess
import sys


# Paths under docs/ that are read directly by automated tests (api/spec or web).
TESTED_DOC_PREFIXES = (
    "docs/contracts/",
)
TESTED_DOC_EXACT_PATHS = frozenset({
    "docs/rollout/02-MOSA-CYCLE-RUNBOOK.md",
    "docs/OPERATOR_AND_RECOVERY_ACCEPTANCE.md",
})

# Paths under web/ that are read directly by backend RSpec specs.
BACKEND_TESTED_WEB_PATHS = frozenset({
    "web/src/lib/__fixtures__/draft-gross.json",
    # Hashed in ops/local-prod/fixtures.lock (api/spec/lib/local_prod/fixture_manifest_spec.rb).
    "web/deploy/employee/legal/employee-terms-2026-12-11.html",
    "web/deploy/employee/legal/employee-privacy-2026-12-15.html",
    "web/deploy/employee/_redirects",
})

# Dependency manifests, lockfiles, and audit configuration that gate blocking
# dependency audits in quality.yml (Policy A).
WEB_DEP_EXACT_PATHS = frozenset({
    "web/package.json",
    "web/package-lock.json",
    "web/npm-shrinkwrap.json",
    "web/yarn.lock",
    "web/pnpm-lock.yaml",
    "web/.npmrc",
    "web/scripts/audit-gate.mjs",
    "package.json",
    "package-lock.json",
    "npm-shrinkwrap.json",
    "yarn.lock",
    "pnpm-lock.yaml",
})
API_DEP_EXACT_PATHS = frozenset({
    "api/Gemfile",
    "api/Gemfile.lock",
    "api/.bundler-audit.yml",
    "api/config/bundler-audit.yml",
    "api/bin/bundler-audit",
    "Gemfile",
    "Gemfile.lock",
    ".bundler-audit.yml",
})

# Paths whose change can break the kiosk Playwright projects (kiosk-e2e): the kiosk specs and
# their fonts, the Playwright and Vite config, the dependency manifests, this workflow and
# detector, and everything the employee dev server loads at /kiosk (the import closure of
# web/src/employee-main.tsx with App aliased to EmployeeApp.tsx, plus the kiosk specs'
# own imports). Prefixes cover whole directories; the exact paths are the shared files
# outside them. A test walks the real import graph, so a new shared import fails CI here
# instead of silently skipping kiosk-e2e.
KIOSK_PATH_PREFIXES = (
    "web/src/employee/",
    "web/src/support/",
    "web/src/providers/",
    "web/src/types/",
    "web/src/components/ui/",
    "web/src/components/account/",
    "web/e2e/kiosk",
    "web/e2e/fonts/",
    "web/build/",
    "web/public/",
)
KIOSK_EXACT_PATHS = frozenset({
    ".github/workflows/quality.yml",
    ".github/scripts/quality_changes.py",
    ".github/scripts/check-playwright-container-version.sh",
    ".github/scripts/pull-playwright-image.sh",
    ".github/scripts/save-playwright-image.sh",
    ".github/scripts/run-in-playwright-container.sh",
    ".node-version",
    "web/playwright.config.ts",
    "web/e2e/helpers/google-fonts.ts",
    "web/e2e/helpers/refresh-session.ts",
    "web/vite.config.ts",
    "web/tsconfig.json",
    "web/tsconfig.app.json",
    "web/tsconfig.node.json",
    "web/package.json",
    "web/package-lock.json",
    "web/.npmrc",
    "web/src/EmployeeApp.tsx",
    "web/src/employee-main.tsx",
    "web/src/theme.css",
    "web/src/ios-date-inputs.css",
    "web/src/components/AppErrorFallback.tsx",
    "web/src/components/ErrorBoundary.tsx",
    "web/src/components/StagingContext.css",
    "web/src/components/StagingContext.tsx",
    "web/src/components/documents/PdfPreview.tsx",
    "web/src/components/payroll/PayLateHours.tsx",
    "web/src/lib/analytics-routes.ts",
    "web/src/lib/analytics.ts",
    "web/src/lib/clerkReverificationCopy.ts",
    "web/src/lib/connector-health.ts",
    "web/src/lib/display-date.ts",
    "web/src/lib/display-phone.ts",
    "web/src/lib/employee-hours-evidence.ts",
    "web/src/lib/employee-profile.ts",
    "web/src/lib/error-recovery.ts",
    "web/src/lib/file-purpose.ts",
    "web/src/lib/firmName.ts",
    "web/src/lib/legalText.tsx",
    "web/src/lib/legalTextParse.ts",
    "web/src/lib/live-elapsed.ts",
    "web/src/lib/payroll-source-freshness-event.ts",
    "web/src/lib/payrollBusinessDate.ts",
    "web/src/lib/phoneLoginSections.ts",
    "web/src/lib/public-routes.ts",
    "web/src/lib/reload-page.ts",
    "web/src/lib/report-period.ts",
    "web/src/lib/routes.ts",
    "web/src/lib/safe-url.ts",
    "web/src/lib/secondFactorSession.ts",
    "web/src/lib/sentry.ts",
    "web/src/lib/sentry-sdk.ts",
    "web/src/lib/stale-chunk-reload.ts",
    "web/src/lib/staging.ts",
    "web/src/lib/tenant-subdomain.ts",
    "web/src/lib/timekeeping-live-refresh.ts",
    "web/src/lib/timekeeping-work-choices.ts",
    "web/src/lib/tracked-fetch.ts",
    "web/src/lib/useOptionalStepUpRequest.ts",
    "web/src/lib/useStepUpPost.ts",
    "web/src/lib/useStepUpRequest.ts",
    "web/src/lib/utils.ts",
    "web/src/lib/work-duration.ts",
    "web/src/lib/work-lines.ts",
    "web/src/lib/year-end.ts",
    "web/src/services/api.ts",
    "web/src/services/clientEmployeeLifecycle.ts",
    "web/src/services/employee-intake-api.ts",
    "web/src/services/hours-source-choice.ts",
    "web/src/services/payrollSubmissions.ts",
    "web/src/services/platform-entitlements.ts",
    "web/src/services/w4-paper-entry.ts",
    "web/src/services/worksheet-draft-prompt.ts",
    "web/src/services/write-maintenance.ts",
})

SHA_RE = re.compile(r"^[0-9a-fA-F]{40}$")
ZERO_SHA = "0" * 40


def full_decision(
    reason: str,
    sample_paths: list[str] | None = None,
    *,
    web_deps_changed: bool = True,
    api_deps_changed: bool = True,
    kiosk: bool = True,
) -> dict[str, object]:
    return {
        "backend": True,
        "frontend": True,
        "browser": True,
        "kiosk": kiosk,
        "web_deps_changed": web_deps_changed,
        "api_deps_changed": api_deps_changed,
        "reason": reason,
        "sample_paths": sample_paths or [],
    }


def normalize_path(raw: str) -> str:
    if not raw or "\x00" in raw or "\\" in raw:
        raise ValueError(f"invalid path: {raw!r}")
    if raw.startswith("/"):
        raise ValueError(f"absolute path not allowed: {raw!r}")
    parts = raw.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise ValueError(f"non-canonical path segment: {raw!r}")
    return raw


def is_safe_doc_path(path: str) -> bool:
    if path in TESTED_DOC_EXACT_PATHS:
        return False
    if any(path.startswith(prefix) for prefix in TESTED_DOC_PREFIXES):
        return False
    if path.startswith("docs/"):
        return True
    if "/" not in path and path.endswith(".md"):
        return True
    return False


def is_safe_web_path(path: str) -> bool:
    if path in BACKEND_TESTED_WEB_PATHS:
        return False
    return path.startswith("web/")


def is_web_dep_path(path: str) -> bool:
    return path in WEB_DEP_EXACT_PATHS


def is_api_dep_path(path: str) -> bool:
    return path in API_DEP_EXACT_PATHS


def is_kiosk_path(path: str) -> bool:
    return path in KIOSK_EXACT_PATHS or path.startswith(KIOSK_PATH_PREFIXES)


def classify_paths(paths: list[str]) -> dict[str, object]:
    if not paths:
        return full_decision("fail-closed:empty-diff")
    try:
        normalized = [normalize_path(path) for path in paths]
    except ValueError:
        return full_decision("fail-closed:invalid-path")

    web_deps_changed = any(is_web_dep_path(path) for path in normalized)
    api_deps_changed = any(is_api_dep_path(path) for path in normalized)
    kiosk_changed = any(is_kiosk_path(path) for path in normalized)

    if all(is_safe_doc_path(path) for path in normalized):
        return {
            "backend": False,
            "frontend": False,
            "browser": False,
            "kiosk": False,
            "web_deps_changed": web_deps_changed,
            "api_deps_changed": api_deps_changed,
            "reason": "pr-docs-only",
            "sample_paths": normalized[:5],
        }

    if all(is_safe_web_path(path) or is_safe_doc_path(path) for path in normalized):
        return {
            "backend": False,
            "frontend": True,
            "browser": True,
            "kiosk": kiosk_changed,
            "web_deps_changed": web_deps_changed,
            "api_deps_changed": api_deps_changed,
            "reason": "pr-web-only",
            "sample_paths": [path for path in normalized if is_safe_web_path(path)][:5],
        }

    full_triggers = [
        path for path in normalized if not (is_safe_web_path(path) or is_safe_doc_path(path))
    ]
    return full_decision(
        "pr-full",
        sample_paths=full_triggers[:5],
        web_deps_changed=web_deps_changed,
        api_deps_changed=api_deps_changed,
        kiosk=kiosk_changed,
    )


def _git(repo_dir: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(
        ["git", "-C", str(repo_dir), *args],
        check=check,
        capture_output=True,
    )


def pr_changed_paths(repo_dir: Path, expected_head_sha: str | None = None) -> list[str]:
    parent1 = _git(repo_dir, "rev-parse", "--verify", "--quiet", "HEAD^1", check=False)
    parent2 = _git(repo_dir, "rev-parse", "--verify", "--quiet", "HEAD^2", check=False)
    parent3 = _git(repo_dir, "rev-parse", "--verify", "--quiet", "HEAD^3", check=False)
    if parent1.returncode != 0 or parent2.returncode != 0 or parent3.returncode == 0:
        raise RuntimeError("HEAD is not a standard 2-parent pull_request merge commit")

    actual_head_sha = parent2.stdout.decode("utf-8", errors="strict").strip()
    if expected_head_sha:
        expected = expected_head_sha.strip()
        if actual_head_sha != expected:
            raise RuntimeError(
                f"HEAD^2 ({actual_head_sha}) does not match PR head ({expected})"
            )

    diff = _git(repo_dir, "diff", "--name-only", "--no-renames", "-z", "HEAD^1", "HEAD")
    raw_entries = diff.stdout.split(b"\x00")
    paths = [entry.decode("utf-8", errors="strict") for entry in raw_entries if entry]
    if not paths:
        raise RuntimeError("git diff HEAD^1 HEAD returned no changed files")
    return paths


def commit_range_changed_paths(
    repo_dir: Path,
    base_sha: str,
    expected_head_sha: str | None = None,
    *,
    label: str = "diff",
) -> list[str]:
    base = base_sha.strip()
    if not SHA_RE.match(base) or base == ZERO_SHA:
        raise RuntimeError(f"{label} base_sha is missing, all zeros, or invalid: {base_sha!r}")

    head_proc = _git(repo_dir, "rev-parse", "--verify", "--quiet", "HEAD^{commit}", check=False)
    if head_proc.returncode != 0:
        raise RuntimeError("HEAD is not a valid commit")
    actual_head_sha = head_proc.stdout.decode("utf-8", errors="strict").strip()
    if expected_head_sha:
        expected = expected_head_sha.strip()
        if actual_head_sha != expected:
            raise RuntimeError(
                f"HEAD ({actual_head_sha}) does not match {label} head ({expected})"
            )

    base_proc = _git(repo_dir, "rev-parse", "--verify", "--quiet", f"{base}^{{commit}}", check=False)
    if base_proc.returncode != 0:
        raise RuntimeError(f"{label} base_sha ({base}) is not available locally")

    diff = _git(repo_dir, "diff", "--name-only", "--no-renames", "-z", base, "HEAD")
    raw_entries = diff.stdout.split(b"\x00")
    paths = [entry.decode("utf-8", errors="strict") for entry in raw_entries if entry]
    if not paths:
        raise RuntimeError(f"git diff {base} HEAD returned no changed files")
    return paths


def merge_group_changed_paths(
    repo_dir: Path,
    base_sha: str,
    expected_head_sha: str | None = None,
) -> list[str]:
    return commit_range_changed_paths(
        repo_dir,
        base_sha,
        expected_head_sha,
        label="merge_group",
    )


def decide(
    event_name: str,
    ref: str,
    base_ref: str = "",
    merge_queue_enabled: str = "",
    repo_dir: Path | None = None,
    expected_head_sha: str | None = None,
    merge_group_base_sha: str | None = None,
    merge_group_head_sha: str | None = None,
    push_before_sha: str | None = None,
    push_head_sha: str | None = None,
    diff_base_fetch_outcome: str | None = None,
) -> dict[str, object]:
    if event_name == "merge_group":
        if diff_base_fetch_outcome != "success":
            print(
                f"::warning::Merge group base fetch did not succeed (outcome={diff_base_fetch_outcome!r}); failing closed to run dependency audits.",
                file=sys.stderr,
            )
            return full_decision("merge-group")
        try:
            paths = merge_group_changed_paths(
                repo_dir or Path.cwd(),
                merge_group_base_sha or "",
                merge_group_head_sha,
            )
            classified = classify_paths(paths)
        except Exception as error:
            print(
                f"::warning::Merge group dependency diff failed ({error}); failing closed to run dependency audits.",
                file=sys.stderr,
            )
            return full_decision("merge-group")
        if str(classified["reason"]).startswith("fail-closed:"):
            return full_decision("merge-group")
        return full_decision(
            "merge-group",
            sample_paths=list(classified.get("sample_paths") or []),
            web_deps_changed=bool(classified["web_deps_changed"]),
            api_deps_changed=bool(classified["api_deps_changed"]),
        )

    if event_name == "push":
        if ref == "refs/heads/main":
            if merge_queue_enabled == "true":
                return {
                    "backend": False,
                    "frontend": False,
                    "browser": False,
                    # kiosk-e2e still needs frontend != false, so it skips with the rest.
                    "kiosk": True,
                    "web_deps_changed": False,
                    "api_deps_changed": False,
                    "reason": "main-push-merge-queue",
                    "sample_paths": [],
                }
            # Only push to main may skip blocking audits; the merge queue already ran them.
            return full_decision(
                "push-full",
                web_deps_changed=False,
                api_deps_changed=False,
            )

        # Pushes to non-main branches (e.g. staging-v2) keep fail-closed dependency-diff gating.
        if diff_base_fetch_outcome != "success":
            print(
                f"::warning::Push base fetch did not succeed for {ref or 'unknown'} (outcome={diff_base_fetch_outcome!r}); failing closed to run dependency audits.",
                file=sys.stderr,
            )
            return full_decision("push-full")
        try:
            paths = commit_range_changed_paths(
                repo_dir or Path.cwd(),
                push_before_sha or "",
                push_head_sha,
                label="push",
            )
            classified = classify_paths(paths)
        except Exception as error:
            print(
                f"::warning::Push dependency diff failed for {ref or 'unknown'} ({error}); failing closed to run dependency audits.",
                file=sys.stderr,
            )
            return full_decision("push-full")
        if str(classified["reason"]).startswith("fail-closed:"):
            return full_decision("push-full")
        return full_decision(
            "push-full",
            sample_paths=list(classified.get("sample_paths") or []),
            web_deps_changed=bool(classified["web_deps_changed"]),
            api_deps_changed=bool(classified["api_deps_changed"]),
        )

    if event_name == "pull_request":
        try:
            paths = pr_changed_paths(repo_dir or Path.cwd(), expected_head_sha)
        except Exception as error:
            print(
                f"::warning::Change detection failed ({error}); failing closed to run all lanes.",
                file=sys.stderr,
            )
            if base_ref == "staging-v2":
                return full_decision("pr-staging-v2")
            return full_decision("fail-closed:detection-error")
        decision = classify_paths(paths)
        if base_ref == "staging-v2":
            return full_decision(
                "pr-staging-v2",
                sample_paths=list(decision.get("sample_paths") or []),
                web_deps_changed=bool(decision["web_deps_changed"]),
                api_deps_changed=bool(decision["api_deps_changed"]),
            )
        return decision

    return full_decision(f"event-{event_name or 'unknown'}")


def _bool_str(value: bool) -> str:
    return "true" if value else "false"


def write_outputs(decision: dict[str, object], output_path: Path | None) -> None:
    lines = [
        f"backend={_bool_str(bool(decision['backend']))}",
        f"frontend={_bool_str(bool(decision['frontend']))}",
        f"browser={_bool_str(bool(decision['browser']))}",
        f"kiosk={_bool_str(bool(decision['kiosk']))}",
        f"web_deps_changed={_bool_str(bool(decision['web_deps_changed']))}",
        f"api_deps_changed={_bool_str(bool(decision['api_deps_changed']))}",
        f"reason={decision['reason']}",
    ]
    if output_path is not None:
        with output_path.open("a", encoding="utf-8") as handle:
            for line in lines:
                handle.write(f"{line}\n")
    for line in lines:
        print(line)
    samples = decision.get("sample_paths") or []
    if samples:
        print(f"sample_paths={', '.join(str(p) for p in samples)}")


def main() -> int:
    event_name = os.environ.get("GITHUB_EVENT_NAME", "")
    ref = os.environ.get("GITHUB_REF", "")
    base_ref = os.environ.get("GITHUB_BASE_REF", "")
    merge_queue_enabled = os.environ.get("MERGE_QUEUE_ENABLED", "")
    expected_head_sha = os.environ.get("PR_HEAD_SHA", "") or None
    merge_group_base_sha = os.environ.get("MERGE_GROUP_BASE_SHA", "") or None
    merge_group_head_sha = os.environ.get("MERGE_GROUP_HEAD_SHA", "") or None
    push_before_sha = os.environ.get("PUSH_BEFORE_SHA", "") or None
    push_head_sha = os.environ.get("PUSH_HEAD_SHA", "") or os.environ.get("GITHUB_SHA", "") or None
    diff_base_fetch_outcome = os.environ.get("DIFF_BASE_FETCH_OUTCOME", "") or None
    repo_dir = Path(os.environ.get("GITHUB_WORKSPACE", os.getcwd()))
    output_env = os.environ.get("GITHUB_OUTPUT", "")
    output_path = Path(output_env) if output_env else None

    try:
        decision = decide(
            event_name=event_name,
            ref=ref,
            base_ref=base_ref,
            merge_queue_enabled=merge_queue_enabled,
            repo_dir=repo_dir,
            expected_head_sha=expected_head_sha,
            merge_group_base_sha=merge_group_base_sha,
            merge_group_head_sha=merge_group_head_sha,
            push_before_sha=push_before_sha,
            push_head_sha=push_head_sha,
            diff_base_fetch_outcome=diff_base_fetch_outcome,
        )
    except Exception as error:
        print(
            f"::warning::Unexpected change-detection failure ({error}); failing closed to run all lanes.",
            file=sys.stderr,
        )
        decision = full_decision("fail-closed:unexpected-error")

    write_outputs(decision, output_path)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
