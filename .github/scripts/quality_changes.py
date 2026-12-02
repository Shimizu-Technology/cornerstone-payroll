#!/usr/bin/env python3
"""Fail-closed change classification for .github/workflows/quality.yml."""
from __future__ import annotations

import os
from pathlib import Path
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
})


def full_decision(reason: str, sample_paths: list[str] | None = None) -> dict[str, object]:
    return {
        "backend": True,
        "frontend": True,
        "browser": True,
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


def classify_paths(paths: list[str]) -> dict[str, object]:
    if not paths:
        return full_decision("fail-closed:empty-diff")
    try:
        normalized = [normalize_path(path) for path in paths]
    except ValueError:
        return full_decision("fail-closed:invalid-path")

    if all(is_safe_doc_path(path) for path in normalized):
        return {
            "backend": False,
            "frontend": False,
            "browser": False,
            "reason": "pr-docs-only",
            "sample_paths": normalized[:5],
        }

    if all(is_safe_web_path(path) or is_safe_doc_path(path) for path in normalized):
        return {
            "backend": False,
            "frontend": True,
            "browser": True,
            "reason": "pr-web-only",
            "sample_paths": [path for path in normalized if is_safe_web_path(path)][:5],
        }

    full_triggers = [
        path for path in normalized if not (is_safe_web_path(path) or is_safe_doc_path(path))
    ]
    return full_decision("pr-full", sample_paths=full_triggers[:5])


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


def decide(
    event_name: str,
    ref: str,
    base_ref: str = "",
    merge_queue_enabled: str = "",
    repo_dir: Path | None = None,
    expected_head_sha: str | None = None,
) -> dict[str, object]:
    if event_name == "merge_group":
        return full_decision("merge-group")

    if event_name == "push":
        if ref == "refs/heads/main" and merge_queue_enabled == "true":
            return {
                "backend": False,
                "frontend": False,
                "browser": False,
                "reason": "main-push-merge-queue",
                "sample_paths": [],
            }
        return full_decision("push-full")

    if event_name == "pull_request":
        if base_ref == "staging-v2":
            return full_decision("pr-staging-v2")
        try:
            paths = pr_changed_paths(repo_dir or Path.cwd(), expected_head_sha)
        except Exception as error:
            print(
                f"::warning::Change detection failed ({error}); failing closed to run all lanes.",
                file=sys.stderr,
            )
            return full_decision("fail-closed:detection-error")
        return classify_paths(paths)

    return full_decision(f"event-{event_name or 'unknown'}")


def _bool_str(value: bool) -> str:
    return "true" if value else "false"


def write_outputs(decision: dict[str, object], output_path: Path | None) -> None:
    lines = [
        f"backend={_bool_str(bool(decision['backend']))}",
        f"frontend={_bool_str(bool(decision['frontend']))}",
        f"browser={_bool_str(bool(decision['browser']))}",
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
