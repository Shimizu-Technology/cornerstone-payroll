#!/usr/bin/env python3
"""Parse npm/bundler-audit JSON reports and file or update GitHub advisory issues."""
from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import quote, urlsplit, urlunsplit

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

_CONTROL_AND_WHITESPACE_RE = re.compile(r"[\x00-\x1f\x7f\t\r\n]+")
_MENTION_RE = re.compile(r"@(?=[A-Za-z0-9_-])")
_MD_ESCAPE_RE = re.compile(r"([\\`*_\[\]()!~|#{}])")
_AUTOLINK_SCHEME_RE = re.compile(r"(?i)\b([a-z][a-z0-9+.-]*):(?=//)")
_AUTOLINK_WWW_RE = re.compile(r"(?i)\bwww\.")
# Only comments written by the scheduled workflow can record a fingerprint.
FINGERPRINT_AUTHORS = frozenset({"github-actions", "github-actions[bot]"})
_DEDUPE_MARKER_RE = re.compile(
    r"^<!-- dependency-advisory: ecosystem=(?P<ecosystem>[a-z0-9_-]+) package=(?P<package>.+?) -->$"
)
_FINGERPRINT_MARKER_RE = re.compile(
    r"^<!-- dependency-advisory-fingerprint: sha256=(?P<sha256>[0-9a-f]{64}) -->$"
)


def _sanitize_single_line(raw: object, default: str = "") -> str:
    text = _CONTROL_AND_WHITESPACE_RE.sub(" ", str(raw if raw is not None else ""))
    text = re.sub(r" {2,}", " ", text).strip()
    return text or default


def _neutralize_mentions(text: str) -> str:
    return _MENTION_RE.sub("@\u200b", text)


def _neutralize_autolinks(text: str) -> str:
    # GitHub autolinks bare URLs; a zero-width space keeps advisory text inert.
    text = _AUTOLINK_SCHEME_RE.sub(lambda m: f"{m.group(1)}:\u200b", text)
    return _AUTOLINK_WWW_RE.sub(lambda m: f"{m.group(0)[:3]}\u200b.", text)


def _escape_markdown(raw: object, default: str = "") -> str:
    text = _sanitize_single_line(raw, default)
    text = text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
    text = _MD_ESCAPE_RE.sub(r"\\\1", text)
    return _neutralize_autolinks(_neutralize_mentions(text))


def _marker_token(value: str) -> str:
    cleaned = _sanitize_single_line(value, "unknown")
    cleaned = cleaned.replace("<!--", "").replace("-->", "").strip()
    return cleaned or "unknown"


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
        safe_pkg = _sanitize_single_line(self.package, "unknown")
        safe_sev = _sanitize_single_line(self.severity, "unknown")
        return f"Dependency advisory: {safe_pkg} ({safe_sev})"

    @property
    def marker(self) -> str:
        return (
            f"<!-- dependency-advisory: ecosystem={_marker_token(self.ecosystem)} "
            f"package={_marker_token(self.package)} -->"
        )

    @property
    def fingerprint(self) -> str:
        canonical = sorted(
            (
                _sanitize_single_line(f.advisory_id, "unknown"),
                _normalize_severity(f.severity),
                _sanitize_single_line(f.fixed_version, "None available"),
            )
            for f in self.findings
        )
        payload = json.dumps(canonical, separators=(",", ":"), ensure_ascii=True).encode("utf-8")
        return hashlib.sha256(payload).hexdigest()

    @property
    def fingerprint_marker(self) -> str:
        return f"<!-- dependency-advisory-fingerprint: sha256={self.fingerprint} -->"


def _normalize_severity(raw: object) -> str:
    value = str(raw or "").strip().lower()
    return value if value in SEVERITY_RANK else "unknown"


def _clean_text(raw: object, default: str = "") -> str:
    text = str(raw if raw is not None else "").replace("\r\n", "\n").strip()
    return text or default


def _code(raw: object, default: str = "unknown") -> str:
    safe = _sanitize_single_line(raw, default).replace("`", "'")
    return f"`{safe}`"


def _sanitize_https_url(raw: object) -> str | None:
    text = str(raw if raw is not None else "").strip()
    if not text or _CONTROL_AND_WHITESPACE_RE.search(text):
        return None
    try:
        parsed = urlsplit(text)
    except ValueError:
        return None
    if parsed.scheme.lower() != "https":
        return None
    if not parsed.hostname or parsed.username is not None or parsed.password is not None:
        return None
    forbidden_netloc = " \t\r\n()<>`\"'\\"
    if any(ch in parsed.netloc for ch in forbidden_netloc):
        return None
    if ("[" in parsed.netloc or "]" in parsed.netloc) and not (
        parsed.netloc.startswith("[") and "]" in parsed.netloc
    ):
        return None
    try:
        port = parsed.port
    except ValueError:
        return None
    host = parsed.hostname
    if ":" in host and not host.startswith("["):
        netloc = f"[{host}]"
    else:
        netloc = host
    if port is not None:
        netloc = f"{netloc}:{port}"
    # Keep existing percent escapes: decoding %2B to "+" would change the query's meaning.
    encoded_path = quote(parsed.path, safe="%/:@!$&*+,;=-._~")
    encoded_query = quote(parsed.query, safe="%=&/:@!+*,-._~")
    encoded_fragment = quote(parsed.fragment, safe="%/:@!+*,-._~")
    safe_url = urlunsplit(("https", netloc, encoded_path, encoded_query, encoded_fragment))
    if any(ch in safe_url for ch in " \t\r\n()<>`\"'"):
        return None
    return safe_url


def _format_advisory_link(advisory_id: str, url: str) -> str:
    safe_label = _escape_markdown(advisory_id, "unknown")
    clean_url = url.strip()
    safe_url = _sanitize_https_url(clean_url)
    if safe_url is not None:
        return f"[{safe_label}]({safe_url})"
    if clean_url:
        return f"{_code(advisory_id)} (non-HTTPS or invalid advisory URL omitted)"
    return f"{_code(advisory_id)} (no advisory URL)"


def extract_dedupe_marker(body: str) -> tuple[str, str] | None:
    if not body:
        return None
    first_line = body.replace("\r\n", "\n").split("\n", 1)[0].strip()
    match = _DEDUPE_MARKER_RE.match(first_line)
    if not match:
        return None
    return (match.group("ecosystem"), match.group("package"))


def extract_issue_fingerprint(body: str) -> str | None:
    if not body or extract_dedupe_marker(body) is None:
        return None
    lines = body.replace("\r\n", "\n").split("\n")
    if len(lines) < 2:
        return None
    match = _FINGERPRINT_MARKER_RE.match(lines[1].strip())
    return match.group("sha256") if match else None


def extract_comment_fingerprint(body: str) -> str | None:
    if not body:
        return None
    first_line = body.replace("\r\n", "\n").split("\n", 1)[0].strip()
    match = _FINGERPRINT_MARKER_RE.match(first_line)
    return match.group("sha256") if match else None


def last_recorded_fingerprint(issue: dict[str, object]) -> str | None:
    last_fp = extract_issue_fingerprint(str(issue.get("body") or ""))
    comments = issue.get("comments")
    if isinstance(comments, list):
        for comment in comments:
            if not isinstance(comment, dict):
                continue
            author = comment.get("author")
            login = author.get("login") if isinstance(author, dict) else None
            if login not in FINGERPRINT_AUTHORS:
                continue
            comment_fp = extract_comment_fingerprint(str(comment.get("body") or ""))
            if comment_fp is not None:
                last_fp = comment_fp
    return last_fp


def parse_web_report(path: Path) -> list[AdvisoryFinding]:
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or not isinstance(data.get("blocking"), list):
        raise ValueError(f"Invalid web audit report shape in {path}")
    findings: list[AdvisoryFinding] = []
    for entry in data["blocking"]:
        if not isinstance(entry, dict):
            raise ValueError(f"Invalid web audit entry in {path}: {entry!r}")
        package = _sanitize_single_line(entry.get("package"), "unknown")
        severity = _normalize_severity(entry.get("severity"))
        url = _clean_text(entry.get("url"))
        advisory_id = _sanitize_single_line(entry.get("id")) or (
            _sanitize_single_line(url.rsplit("/", 1)[-1], "unknown") if url else "unknown"
        )
        title = _clean_text(entry.get("title"), advisory_id)
        fixed_version = _sanitize_single_line(entry.get("fixed_version"), "None available")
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
        result_type = _sanitize_single_line(entry.get("type"), "unknown")
        if result_type == "unpatched_gem":
            gem = entry.get("gem") if isinstance(entry.get("gem"), dict) else {}
            advisory = entry.get("advisory") if isinstance(entry.get("advisory"), dict) else {}
            package = _sanitize_single_line(gem.get("name"), "unknown")
            installed_version = _sanitize_single_line(gem.get("version"))
            severity = _normalize_severity(advisory.get("criticality"))
            cve = _sanitize_single_line(advisory.get("cve"))
            ghsa = _sanitize_single_line(advisory.get("ghsa"))
            advisory_id = (
                _sanitize_single_line(advisory.get("id"))
                or (f"CVE-{cve}" if cve else "")
                or (f"GHSA-{ghsa}" if ghsa else "")
                or "unknown"
            )
            url = _clean_text(advisory.get("url"))
            title = _clean_text(advisory.get("title"), advisory_id)
            patched = advisory.get("patched_versions")
            if isinstance(patched, list) and patched:
                fixed_version = (
                    ", ".join(_sanitize_single_line(v) for v in patched if _sanitize_single_line(v))
                    or "None listed"
                )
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
            source = _sanitize_single_line(entry.get("source"), "unknown")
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


def load_and_validate_audit_report(
    ecosystem: str,
    report_path: Path | None,
    exit_code: int | None,
) -> tuple[list[AdvisoryFinding], str | None]:
    """Validate an audit tool's exit code together with its JSON report."""
    if report_path is None and exit_code is None:
        return ([], None)

    if exit_code is not None:
        if exit_code < 0:
            return ([], f"{ecosystem} dependency audit terminated by signal {-exit_code}.")
        if exit_code >= 128:
            return (
                [],
                f"{ecosystem} dependency audit terminated by signal {exit_code - 128} (exit {exit_code}).",
            )
        if exit_code not in (0, 1):
            return ([], f"{ecosystem} dependency audit exited with unexpected status {exit_code}.")

    if report_path is None or not report_path.exists():
        rc_note = f" (exit {exit_code})" if exit_code is not None else ""
        return ([], f"{ecosystem} dependency audit did not produce a JSON report{rc_note}.")

    try:
        if report_path.stat().st_size == 0:
            rc_note = f" (exit {exit_code})" if exit_code is not None else ""
            return ([], f"{ecosystem} dependency audit produced an empty JSON report{rc_note}.")
        if ecosystem == "npm":
            findings = parse_web_report(report_path)
        elif ecosystem == "bundler":
            findings = parse_bundler_audit_report(report_path)
        else:
            return ([], f"Unsupported audit ecosystem: {ecosystem}")
    except (OSError, UnicodeDecodeError, json.JSONDecodeError, ValueError) as error:
        return (
            [],
            f"{ecosystem} dependency audit report is unreadable or invalid: {_sanitize_single_line(error)}",
        )

    if exit_code == 0 and findings:
        return (
            [],
            f"{ecosystem} dependency audit exited 0 but reported {len(findings)} advisory finding(s).",
        )
    if exit_code == 1 and not findings:
        return (
            [],
            f"{ecosystem} dependency audit exited 1 but reported no advisory findings; refusing to treat as clean.",
        )

    return (findings, None)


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

    expected_ecosystem = _marker_token(group.ecosystem)
    expected_package = _marker_token(group.package)

    def _same_or_unmarked_ecosystem(issue: dict[str, object]) -> bool:
        marker = extract_dedupe_marker(str(issue.get("body") or ""))
        if marker is None:
            return True
        return marker[0] == expected_ecosystem

    ordered = sorted(open_issues, key=_issue_number)
    for issue in ordered:
        marker = extract_dedupe_marker(str(issue.get("body") or ""))
        if marker == (expected_ecosystem, expected_package):
            return issue
    for issue in ordered:
        if _same_or_unmarked_ecosystem(issue) and str(issue.get("title") or "") == group.title:
            return issue
    prefix = f"Dependency advisory: {_sanitize_single_line(group.package, 'unknown')} ("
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
        safe_title = _escape_markdown(finding.title, finding.advisory_id)
        lines.append(f"- **Advisory:** {_format_advisory_link(finding.advisory_id, finding.url)} — {safe_title}")
        lines.append(f"- **Fixed version:** {_code(finding.fixed_version)}")
    else:
        lines.append("- **Advisories:**")
        for finding in group.findings:
            safe_title = _escape_markdown(finding.title, finding.advisory_id)
            lines.append(
                f"  - {_format_advisory_link(finding.advisory_id, finding.url)} "
                f"({_code(finding.severity)}): {safe_title} — fixed version: {_code(finding.fixed_version)}"
            )

    safe_run_url = _sanitize_https_url(run_url) if run_url else None
    safe_sha = _sanitize_single_line(commit_sha)
    if safe_run_url or safe_sha:
        lines.append("")
        if safe_run_url:
            lines.append(f"Workflow run: {safe_run_url}")
        if safe_sha:
            lines.append(f"Commit: {_code(safe_sha[:12])}")
    return lines


def format_issue_body(
    group: PackageAdvisoryGroup,
    run_url: str = "",
    commit_sha: str = "",
) -> str:
    lines = [
        group.marker,
        group.fingerprint_marker,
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
        group.fingerprint_marker,
        "Scheduled dependency audit on `main` detected updated security advisory details.",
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
        err_text = _sanitize_single_line(proc.stderr or proc.stdout, "unknown gh error")
        raise RuntimeError(
            f"gh {' '.join(args[:3])} failed (exit {proc.returncode}): {err_text}"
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
        "number,title,body,url,comments",
    ]
    if repo:
        args.extend(["--repo", repo])
    raw = _run_gh(args)
    data = json.loads(raw or "[]")
    if not isinstance(data, list):
        raise RuntimeError("gh issue list did not return a JSON list")
    # `gh issue list` returns at most 100 comments per issue; the latest fingerprint can be past that.
    for issue in data:
        if isinstance(issue, dict) and issue.get("number") is not None:
            issue["comments"] = list_issue_comments(repo, int(issue["number"]))  # type: ignore[arg-type]
    return data


def list_issue_comments(repo: str, issue_number: int) -> list[dict[str, object]]:
    raw = _run_gh(
        [
            "api",
            "--paginate",
            f"repos/{repo or '{owner}/{repo}'}/issues/{issue_number}/comments",
            "--jq",
            ".[] | {author: {login: .user.login}, body: .body}",
        ]
    )
    comments: list[dict[str, object]] = []
    for line in raw.splitlines():
        if line.strip():
            comments.append(json.loads(line))
    return comments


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
            display_title = _sanitize_single_line(existing.get("title") or group.title, group.title)
            previous_fingerprint = last_recorded_fingerprint(existing)
            if previous_fingerprint == group.fingerprint:
                action_record: dict[str, object] = {
                    "action": "unchanged",
                    "ecosystem": group.ecosystem,
                    "package": group.package,
                    "severity": group.severity,
                    "issue_number": issue_number,
                    "title": display_title,
                    "fingerprint": group.fingerprint,
                    "dry_run": dry_run,
                }
                prefix = "[dry-run] " if dry_run else ""
                print(
                    f"{prefix}Skipped duplicate comment on issue #{issue_number}: "
                    f"{display_title} (fingerprint unchanged)"
                )
                actions.append(action_record)
                continue

            body = format_comment_body(group, run_url=run_url, commit_sha=commit_sha)
            action_record = {
                "action": "comment",
                "ecosystem": group.ecosystem,
                "package": group.package,
                "severity": group.severity,
                "issue_number": issue_number,
                "title": display_title,
                "fingerprint": group.fingerprint,
                "body": body,
                "dry_run": dry_run,
            }
            if dry_run:
                print(f"[dry-run] Would comment on issue #{issue_number}: {display_title}")
            else:
                comment_args = ["issue", "comment", str(issue_number), "--body-file", "-"]
                if repo:
                    comment_args.extend(["--repo", repo])
                output = _sanitize_single_line(_run_gh(comment_args, input_text=body))
                action_record["result"] = output
                print(f"Commented on issue #{issue_number}: {display_title}")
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
                "fingerprint": group.fingerprint,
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
                output = _sanitize_single_line(_run_gh(create_args, input_text=body))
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
    parser.add_argument("--web-exit-code", type=int, default=None)
    parser.add_argument("--api-report", type=Path, default=None)
    parser.add_argument("--api-exit-code", type=int, default=None)
    parser.add_argument("--existing-issues-file", type=Path, default=None)
    parser.add_argument("--json-summary", type=Path, default=None)
    parser.add_argument("--run-url", default=_default_run_url())
    parser.add_argument("--commit-sha", default=os.environ.get("GITHUB_SHA", ""))
    parser.add_argument("--dry-run", action="store_true")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    findings: list[AdvisoryFinding] = []
    scan_errors: list[str] = []

    web_findings, web_error = load_and_validate_audit_report(
        "npm", args.web_report, args.web_exit_code
    )
    if web_error is not None:
        scan_errors.append(web_error)
        print(f"::error::{_sanitize_single_line(web_error)}", file=sys.stderr)
    else:
        findings.extend(web_findings)

    api_findings, api_error = load_and_validate_audit_report(
        "bundler", args.api_report, args.api_exit_code
    )
    if api_error is not None:
        scan_errors.append(api_error)
        print(f"::error::{_sanitize_single_line(api_error)}", file=sys.stderr)
    else:
        findings.extend(api_findings)

    groups = group_findings(findings)
    if not groups:
        if not scan_errors:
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
            "scan_errors": scan_errors,
        }
        args.json_summary.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

    return 1 if scan_errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
