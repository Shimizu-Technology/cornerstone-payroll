#!/usr/bin/env python3
"""Parse npm/bundler-audit JSON reports and file or update GitHub advisory issues."""
from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass
import json
import os
from pathlib import Path
import subprocess
import sys

LABEL_NAME = "dependency-advisory"
LABEL_DESCRIPTION = "Dependency security advisory detected by scheduled audit"
LABEL_COLOR = "d93f0b"

SEVERITY_RANK = {
    "critical": 5,
    "high": 4,
    "moderate": 3,
    "medium": 3,
    "low": 2,
    "none": 1,
    "info": 1,
    "unknown": 0,
}


@dataclass(frozen=True)
class AdvisoryFinding:
    ecosystem: str
    package: str
    severity: str
    advisory_id: str
    title: str
    url: str
    fixed_version: str
    installed_version: str = ""


@dataclass(frozen=True)
class PackageAdvisoryGroup:
    ecosystem: str
    package: str
    severity: str
    findings: tuple[AdvisoryFinding, ...]

    @property
    def title(self) -> str:
        return f"Dependency advisory: {self.package} ({self.severity})"

    @property
    def marker(self) -> str:
        return f"<!-- dependency-advisory: ecosystem={self.ecosystem} package={self.package} -->"


def _normalize_severity(raw: object) -> str:
    value = str(raw or "").strip().lower()
    return value if value in SEVERITY_RANK else "unknown"


def _clean_text(raw: object, default: str = "") -> str:
    text = str(raw if raw is not None else "").replace("\r\n", "\n").strip()
    return text or default


def _code(text: str) -> str:
    safe = text.replace("`", "'")
    return f"`{safe}`"


def _format_advisory_link(advisory_id: str, url: str) -> str:
    clean_url = url.strip()
    if clean_url.startswith(("https://", "http://")):
        return f"[{advisory_id}]({clean_url})"
    if clean_url:
        return f"{advisory_id} ({_code(clean_url)})"
    return f"{_code(advisory_id)} (no advisory URL)"


def parse_web_report(path: Path) -> list[AdvisoryFinding]:
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or not isinstance(data.get("blocking"), list):
        raise ValueError(f"Invalid web audit report shape in {path}")
    findings: list[AdvisoryFinding] = []
    for entry in data["blocking"]:
        if not isinstance(entry, dict):
            raise ValueError(f"Invalid web audit entry in {path}: {entry!r}")
        package = _clean_text(entry.get("package"), "unknown")
        severity = _normalize_severity(entry.get("severity"))
        url = _clean_text(entry.get("url"))
        advisory_id = _clean_text(entry.get("id")) or (url.rsplit("/", 1)[-1] if url else "unknown")
        title = _clean_text(entry.get("title"), advisory_id)
        fixed_version = _clean_text(entry.get("fixed_version"), "None available")
        findings.append(
            AdvisoryFinding(
                ecosystem="npm",
                package=package,
                severity=severity,
                advisory_id=advisory_id,
                title=title,
                url=url,
                fixed_version=fixed_version,
            )
        )
    return findings


def parse_bundler_audit_report(path: Path) -> list[AdvisoryFinding]:
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or not isinstance(data.get("results"), list):
        raise ValueError(f"Invalid bundler-audit report shape in {path}")
    findings: list[AdvisoryFinding] = []
    for entry in data["results"]:
        if not isinstance(entry, dict):
            raise ValueError(f"Invalid bundler-audit result in {path}: {entry!r}")
        result_type = _clean_text(entry.get("type"), "unknown")
        if result_type == "unpatched_gem":
            gem = entry.get("gem") if isinstance(entry.get("gem"), dict) else {}
            advisory = entry.get("advisory") if isinstance(entry.get("advisory"), dict) else {}
            package = _clean_text(gem.get("name"), "unknown")
            installed_version = _clean_text(gem.get("version"))
            severity = _normalize_severity(advisory.get("criticality"))
            cve = _clean_text(advisory.get("cve"))
            ghsa = _clean_text(advisory.get("ghsa"))
            advisory_id = (
                _clean_text(advisory.get("id"))
                or (f"CVE-{cve}" if cve else "")
                or (f"GHSA-{ghsa}" if ghsa else "")
                or "unknown"
            )
            url = _clean_text(advisory.get("url"))
            title = _clean_text(advisory.get("title"), advisory_id)
            patched = advisory.get("patched_versions")
            if isinstance(patched, list) and patched:
                fixed_version = ", ".join(_clean_text(v) for v in patched if _clean_text(v)) or "None listed"
            else:
                fixed_version = "None listed"
            findings.append(
                AdvisoryFinding(
                    ecosystem="bundler",
                    package=package,
                    severity=severity,
                    advisory_id=advisory_id,
                    title=title,
                    url=url,
                    fixed_version=fixed_version,
                    installed_version=installed_version,
                )
            )
        elif result_type == "insecure_source":
            source = _clean_text(entry.get("source"), "unknown")
            findings.append(
                AdvisoryFinding(
                    ecosystem="bundler",
                    package=f"insecure-source ({source})",
                    severity="high",
                    advisory_id="insecure-source",
                    title=f"Insecure gem source: {source}",
                    url="",
                    fixed_version="Use https:// gem source in Gemfile",
                )
            )
        else:
            findings.append(
                AdvisoryFinding(
                    ecosystem="bundler",
                    package=f"bundler-audit-{result_type}",
                    severity="unknown",
                    advisory_id=result_type,
                    title=f"Unrecognized bundler-audit finding type: {result_type}",
                    url="",
                    fixed_version="Review bundler-audit output",
                )
            )
    return findings


def group_findings(findings: list[AdvisoryFinding]) -> list[PackageAdvisoryGroup]:
    buckets: dict[tuple[str, str], list[AdvisoryFinding]] = {}
    for finding in findings:
        key = (finding.ecosystem, finding.package)
        buckets.setdefault(key, []).append(finding)

    groups: list[PackageAdvisoryGroup] = []
    for (ecosystem, package) in sorted(buckets.keys()):
        seen: set[tuple[str, str]] = set()
        unique: list[AdvisoryFinding] = []
        for item in buckets[(ecosystem, package)]:
            dedupe_key = (item.advisory_id, item.url)
            if dedupe_key in seen:
                continue
            seen.add(dedupe_key)
            unique.append(item)
        unique.sort(
            key=lambda f: (-SEVERITY_RANK.get(f.severity, 0), f.advisory_id, f.url)
        )
        top_severity = unique[0].severity
        groups.append(
            PackageAdvisoryGroup(
                ecosystem=ecosystem,
                package=package,
                severity=top_severity,
                findings=tuple(unique),
            )
        )
    return groups


def find_matching_open_issue(
    group: PackageAdvisoryGroup,
    open_issues: list[dict[str, object]],
) -> dict[str, object] | None:
    def _issue_number(issue: dict[str, object]) -> int:
        try:
            return int(issue.get("number", 0))  # type: ignore[arg-type]
        except (TypeError, ValueError):
            return 0

    def _same_or_unmarked_ecosystem(issue: dict[str, object]) -> bool:
        body = str(issue.get("body") or "")
        if "<!-- dependency-advisory: ecosystem=" not in body:
            return True
        return f"<!-- dependency-advisory: ecosystem={group.ecosystem} " in body

    ordered = sorted(open_issues, key=_issue_number)
    for issue in ordered:
        body = str(issue.get("body") or "")
        if group.marker in body:
            return issue
    for issue in ordered:
        if _same_or_unmarked_ecosystem(issue) and str(issue.get("title") or "") == group.title:
            return issue
    prefix = f"Dependency advisory: {group.package} ("
    for issue in ordered:
        if _same_or_unmarked_ecosystem(issue) and str(issue.get("title") or "").startswith(prefix):
            return issue
    return None


def _format_details_lines(
    group: PackageAdvisoryGroup,
    run_url: str = "",
    commit_sha: str = "",
) -> list[str]:
    installed_versions = sorted(
        {f.installed_version for f in group.findings if f.installed_version}
    )
    pkg_line = f"- **Package:** {_code(group.package)} ({_code(group.ecosystem)})"
    if installed_versions:
        pkg_line += f" — installed {', '.join(_code(v) for v in installed_versions)}"

    lines = [
        pkg_line,
        f"- **Severity:** {_code(group.severity)}",
    ]

    if len(group.findings) == 1:
        finding = group.findings[0]
        lines.append(f"- **Advisory:** {_format_advisory_link(finding.advisory_id, finding.url)} — {finding.title}")
        lines.append(f"- **Fixed version:** {_code(finding.fixed_version)}")
    else:
        lines.append("- **Advisories:**")
        for finding in group.findings:
            lines.append(
                f"  - {_format_advisory_link(finding.advisory_id, finding.url)} "
                f"({_code(finding.severity)}): {finding.title} — fixed version: {_code(finding.fixed_version)}"
            )

    if run_url or commit_sha:
        lines.append("")
        if run_url:
            lines.append(f"Workflow run: {run_url}")
        if commit_sha:
            lines.append(f"Commit: {_code(commit_sha[:12])}")
    return lines


def format_issue_body(
    group: PackageAdvisoryGroup,
    run_url: str = "",
    commit_sha: str = "",
) -> str:
    lines = [
        group.marker,
        "A scheduled dependency audit on `main` detected an active security advisory.",
        "",
        *_format_details_lines(group, run_url=run_url, commit_sha=commit_sha),
    ]
    return "\n".join(lines) + "\n"


def format_comment_body(
    group: PackageAdvisoryGroup,
    run_url: str = "",
    commit_sha: str = "",
) -> str:
    lines = [
        "Scheduled dependency audit on `main` still detects an active security advisory.",
        "",
        *_format_details_lines(group, run_url=run_url, commit_sha=commit_sha),
    ]
    return "\n".join(lines) + "\n"


def _run_gh(args: list[str], *, input_text: str | None = None) -> str:
    proc = subprocess.run(
        ["gh", *args],
        input=input_text,
        text=True,
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"gh {' '.join(args[:3])} failed (exit {proc.returncode}): {proc.stderr.strip() or proc.stdout.strip()}"
        )
    return proc.stdout


def list_open_advisory_issues(repo: str) -> list[dict[str, object]]:
    args = [
        "issue",
        "list",
        "--state",
        "open",
        "--label",
        LABEL_NAME,
        "--limit",
        "200",
        "--json",
        "number,title,body,url",
    ]
    if repo:
        args.extend(["--repo", repo])
    raw = _run_gh(args)
    data = json.loads(raw or "[]")
    if not isinstance(data, list):
        raise RuntimeError("gh issue list did not return a JSON list")
    return data


def ensure_label_exists(repo: str) -> None:
    list_args = ["label", "list", "--search", LABEL_NAME, "--limit", "100", "--json", "name"]
    if repo:
        list_args.extend(["--repo", repo])
    raw = _run_gh(list_args)
    labels = json.loads(raw or "[]")
    if any(isinstance(item, dict) and item.get("name") == LABEL_NAME for item in labels):
        return
    create_args = [
        "label",
        "create",
        LABEL_NAME,
        "--description",
        LABEL_DESCRIPTION,
        "--color",
        LABEL_COLOR,
        "--force",
    ]
    if repo:
        create_args.extend(["--repo", repo])
    _run_gh(create_args)


def sync_advisory_issues(
    groups: list[PackageAdvisoryGroup],
    *,
    repo: str,
    open_issues: list[dict[str, object]],
    dry_run: bool = False,
    run_url: str = "",
    commit_sha: str = "",
) -> list[dict[str, object]]:
    actions: list[dict[str, object]] = []
    label_ensured = False

    for group in groups:
        existing = find_matching_open_issue(group, open_issues)
        if existing is not None:
            issue_number = int(existing["number"])  # type: ignore[arg-type]
            body = format_comment_body(group, run_url=run_url, commit_sha=commit_sha)
            action_record: dict[str, object] = {
                "action": "comment",
                "ecosystem": group.ecosystem,
                "package": group.package,
                "severity": group.severity,
                "issue_number": issue_number,
                "title": str(existing.get("title") or group.title),
                "body": body,
                "dry_run": dry_run,
            }
            if dry_run:
                print(f"[dry-run] Would comment on issue #{issue_number}: {action_record['title']}")
            else:
                comment_args = ["issue", "comment", str(issue_number), "--body-file", "-"]
                if repo:
                    comment_args.extend(["--repo", repo])
                output = _run_gh(comment_args, input_text=body).strip()
                action_record["result"] = output
                print(f"Commented on issue #{issue_number}: {action_record['title']}")
            actions.append(action_record)
        else:
            body = format_issue_body(group, run_url=run_url, commit_sha=commit_sha)
            action_record = {
                "action": "create",
                "ecosystem": group.ecosystem,
                "package": group.package,
                "severity": group.severity,
                "title": group.title,
                "label": LABEL_NAME,
                "body": body,
                "dry_run": dry_run,
            }
            if dry_run:
                print(f"[dry-run] Would create issue: {group.title} (label={LABEL_NAME})")
            else:
                if not label_ensured:
                    ensure_label_exists(repo)
                    label_ensured = True
                create_args = [
                    "issue",
                    "create",
                    "--title",
                    group.title,
                    "--label",
                    LABEL_NAME,
                    "--body-file",
                    "-",
                ]
                if repo:
                    create_args.extend(["--repo", repo])
                output = _run_gh(create_args, input_text=body).strip()
                action_record["result"] = output
                print(f"Created issue: {group.title} -> {output}")
            actions.append(action_record)

    return actions


def _default_run_url() -> str:
    server = os.environ.get("GITHUB_SERVER_URL", "").rstrip("/")
    repo = os.environ.get("GITHUB_REPOSITORY", "").strip("/")
    run_id = os.environ.get("GITHUB_RUN_ID", "").strip()
    if server and repo and run_id:
        return f"{server}/{repo}/actions/runs/{run_id}"
    return ""


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", ""))
    parser.add_argument("--web-report", type=Path, default=None)
    parser.add_argument("--api-report", type=Path, default=None)
    parser.add_argument("--existing-issues-file", type=Path, default=None)
    parser.add_argument("--json-summary", type=Path, default=None)
    parser.add_argument("--run-url", default=_default_run_url())
    parser.add_argument("--commit-sha", default=os.environ.get("GITHUB_SHA", ""))
    parser.add_argument("--dry-run", action="store_true")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    findings: list[AdvisoryFinding] = []
    if args.web_report is not None:
        findings.extend(parse_web_report(args.web_report))
    if args.api_report is not None:
        findings.extend(parse_bundler_audit_report(args.api_report))

    groups = group_findings(findings)
    if not groups:
        print("No dependency advisories detected.")
        actions: list[dict[str, object]] = []
    else:
        if args.existing_issues_file is not None:
            open_issues = json.loads(args.existing_issues_file.read_text(encoding="utf-8"))
        else:
            open_issues = list_open_advisory_issues(args.repo)
        actions = sync_advisory_issues(
            groups,
            repo=args.repo,
            open_issues=open_issues,
            dry_run=args.dry_run,
            run_url=args.run_url,
            commit_sha=args.commit_sha,
        )

    if args.json_summary is not None:
        args.json_summary.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "findings": [asdict(f) for f in findings],
            "actions": actions,
        }
        args.json_summary.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
