import importlib.util
import io
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
import sys
import unittest
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPTS_DIR = Path(__file__).resolve().parents[1]

spec = importlib.util.spec_from_file_location(
    "dependency_advisories", SCRIPTS_DIR / "dependency_advisories.py"
)
dependency_advisories = importlib.util.module_from_spec(spec)
# Python 3.12's dataclass resolves string annotations through sys.modules.
sys.modules[spec.name] = dependency_advisories
spec.loader.exec_module(dependency_advisories)


def _load_yaml(path: Path):
    try:
        import yaml  # type: ignore
        return yaml.safe_load(path.read_text(encoding="utf-8"))
    except ImportError:
        pass
    rendered = subprocess.run(
        ["ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.load_file(ARGV[0]))", str(path)],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return json.loads(rendered)


class AuditGateScriptTest(unittest.TestCase):
    SCRIPT = REPO_ROOT / "web" / "scripts" / "audit-gate.mjs"

    def test_audit_gate_blocks_on_high_advisory_and_writes_json_report(self):
        sample_npm_audit = {
            "auditReportVersion": 2,
            "vulnerabilities": {
                "minimatch": {
                    "name": "minimatch",
                    "severity": "high",
                    "range": "<10.2.1",
                    "via": [
                        {
                            "name": "minimatch",
                            "title": "ReDoS in minimatch",
                            "url": "https://github.com/advisories/GHSA-3ppc-4f35-3m26",
                            "severity": "high",
                            "range": "<10.2.1",
                        }
                    ],
                    "fixAvailable": {
                        "name": "minimatch",
                        "version": "10.2.1",
                        "isSemVerMajor": False,
                    },
                }
            },
        }
        with tempfile.TemporaryDirectory() as tmp:
            input_file = Path(tmp) / "npm-audit.json"
            json_out = Path(tmp) / "gate-out.json"
            input_file.write_text(json.dumps(sample_npm_audit), encoding="utf-8")

            proc = subprocess.run(
                ["node", str(self.SCRIPT), "--input", str(input_file), "--json-out", str(json_out)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
            report = json.loads(json_out.read_text(encoding="utf-8"))
            self.assertEqual(report["ecosystem"], "npm")
            self.assertEqual(len(report["blocking"]), 1)
            finding = report["blocking"][0]
            self.assertEqual(finding["package"], "minimatch")
            self.assertEqual(finding["severity"], "high")
            self.assertEqual(finding["id"], "GHSA-3ppc-4f35-3m26")
            self.assertEqual(finding["url"], "https://github.com/advisories/GHSA-3ppc-4f35-3m26")
            self.assertEqual(finding["fixed_version"], "10.2.1")

    def test_audit_gate_honors_active_exceptions_and_rejects_expired_exceptions(self):
        script_uri = self.SCRIPT.as_uri()
        js_code = f"""
import {{ evaluateAuditReport }} from {json.dumps(script_uri)};
const report = {{
  auditReportVersion: 2,
  vulnerabilities: {{
    picomatch: {{
      name: 'picomatch',
      severity: 'moderate',
      range: '<4.0.3',
      via: [{{
        name: 'picomatch',
        title: 'ReDoS in picomatch',
        url: 'https://github.com/advisories/GHSA-aaaa-bbbb-cccc',
        severity: 'moderate',
        range: '<4.0.3',
      }}],
      fixAvailable: true,
    }},
  }},
}};
const exceptions = [{{
  id: 'GHSA-aaaa-bbbb-cccc',
  name: 'picomatch',
  expires: '2026-12-15',
  reason: 'Dev-only test runner transitive dependency',
}}];
const active = evaluateAuditReport(report, {{ exceptions, today: '2026-12-02' }});
const expired = evaluateAuditReport(report, {{ exceptions, today: '2026-12-20' }});
console.log(JSON.stringify({{ active, expired }}));
"""
        proc = subprocess.run(
            ["node", "--input-type=module", "-e", js_code],
            check=True,
            capture_output=True,
            text=True,
        )
        data = json.loads(proc.stdout)
        self.assertTrue(data["active"]["ok"])
        self.assertEqual(data["active"]["blocking"], [])
        self.assertEqual(len(data["active"]["accepted"]), 1)

        self.assertFalse(data["expired"]["ok"])
        self.assertEqual(len(data["expired"]["blocking"]), 1)
        self.assertEqual(data["expired"]["blocking"][0]["fixed_version"], ">= 4.0.3 (npm audit fix)")

    def test_audit_gate_fails_closed_on_malformed_report_without_writing_json_out(self):
        with tempfile.TemporaryDirectory() as tmp:
            input_file = Path(tmp) / "bad.json"
            json_out = Path(tmp) / "gate-out.json"
            input_file.write_text(json.dumps({"error": {"summary": "registry unreachable"}}), encoding="utf-8")

            proc = subprocess.run(
                ["node", str(self.SCRIPT), "--input", str(input_file), "--json-out", str(json_out)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 1)
            self.assertFalse(json_out.exists())

    def test_audit_gate_fails_closed_on_incomplete_vulnerability_entries(self):
        reports = {
            "empty-entry": {"auditReportVersion": 2, "vulnerabilities": {"example": {}}},
            "no-advisories": {
                "auditReportVersion": 2,
                "vulnerabilities": {
                    "a": {"severity": "high", "via": ["b"]},
                    "b": {"severity": "high", "via": ["a"]},
                },
            },
        }
        for name, report in reports.items():
            with self.subTest(name), tempfile.TemporaryDirectory() as tmp:
                input_file = Path(tmp) / "report.json"
                json_out = Path(tmp) / "gate-out.json"
                input_file.write_text(json.dumps(report), encoding="utf-8")

                proc = subprocess.run(
                    ["node", str(self.SCRIPT), "--input", str(input_file), "--json-out", str(json_out)],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(proc.returncode, 1)
                self.assertFalse(json_out.exists())

    def _run_with_fake_npm(self, tmp: Path, npm_script: str) -> tuple[subprocess.CompletedProcess[str], Path]:
        fake_bin = tmp / "bin"
        fake_bin.mkdir()
        fake_npm = fake_bin / "npm"
        fake_npm.write_text("#!/bin/sh\n" + npm_script + "\n", encoding="utf-8")
        fake_npm.chmod(fake_npm.stat().st_mode | stat.S_IXUSR)
        json_out = tmp / "gate-out.json"
        # Resolve the real node binary so version-manager shims (nodenv/asdf) do not
        # prepend their own bin directory ahead of fake_bin on PATH.
        node_bin = subprocess.run(
            ["node", "-e", "console.log(process.execPath)"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        env = {**os.environ, "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}"}
        proc = subprocess.run(
            [node_bin, str(self.SCRIPT), "--json-out", str(json_out)],
            capture_output=True,
            text=True,
            env=env,
        )
        return proc, json_out

    def test_audit_gate_fails_when_npm_killed_by_sigterm_after_writing_empty_json(self):
        with tempfile.TemporaryDirectory() as tmp:
            proc, json_out = self._run_with_fake_npm(
                Path(tmp),
                'printf \'{"auditReportVersion":2,"vulnerabilities":{}}\'\nkill -TERM $$',
            )
            self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
            self.assertIn("SIGTERM", proc.stderr)
            self.assertFalse(json_out.exists())

    def test_audit_gate_rejects_unexpected_exit_codes_and_inconsistent_exit_1(self):
        with tempfile.TemporaryDirectory() as tmp:
            proc, json_out = self._run_with_fake_npm(
                Path(tmp),
                'printf \'{"auditReportVersion":2,"vulnerabilities":{}}\'\nexit 2',
            )
            self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
            self.assertIn("unexpected status 2", proc.stderr)
            self.assertFalse(json_out.exists())

        with tempfile.TemporaryDirectory() as tmp:
            proc, json_out = self._run_with_fake_npm(
                Path(tmp),
                'printf \'{"auditReportVersion":2,"vulnerabilities":{}}\'\nexit 1',
            )
            self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
            self.assertIn("status 1 despite reporting no vulnerabilities", proc.stderr)
            self.assertFalse(json_out.exists())

        # Normal clean exit 0 passes.
        with tempfile.TemporaryDirectory() as tmp:
            proc, json_out = self._run_with_fake_npm(
                Path(tmp),
                'printf \'{"auditReportVersion":2,"vulnerabilities":{}}\'\nexit 0',
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertTrue(json_out.exists())
            self.assertEqual(json.loads(json_out.read_text(encoding="utf-8"))["blocking"], [])

        # Normal npm exit 1 with only a low-severity advisory passes the moderate+ gate.
        low_only = json.dumps(
            {
                "auditReportVersion": 2,
                "vulnerabilities": {
                    "tiny-pkg": {
                        "name": "tiny-pkg",
                        "severity": "low",
                        "range": "<1.0.1",
                        "via": [
                            {
                                "name": "tiny-pkg",
                                "title": "Low issue",
                                "url": "https://github.com/advisories/GHSA-0000-0000-0001",
                                "severity": "low",
                                "range": "<1.0.1",
                            }
                        ],
                    }
                },
            }
        )
        with tempfile.TemporaryDirectory() as tmp:
            proc, json_out = self._run_with_fake_npm(
                Path(tmp),
                f"printf '%s' {json.dumps(low_only)}\nexit 1",
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertTrue(json_out.exists())
            self.assertEqual(json.loads(json_out.read_text(encoding="utf-8"))["blocking"], [])

    def test_audit_gate_sanitizes_hostile_multiline_titles_in_logs(self):
        hostile_report = {
            "auditReportVersion": 2,
            "vulnerabilities": {
                "evil-pkg": {
                    "name": "evil-pkg",
                    "severity": "high",
                    "range": "<2.0.0",
                    "via": [
                        {
                            "name": "evil-pkg",
                            "title": "Line one\n::error::injected workflow command\r\n@octocat **bold**",
                            "url": "javascript:alert(1)",
                            "severity": "high",
                            "range": "<2.0.0",
                        }
                    ],
                }
            },
        }
        with tempfile.TemporaryDirectory() as tmp:
            input_file = Path(tmp) / "hostile.json"
            input_file.write_text(json.dumps(hostile_report), encoding="utf-8")
            proc = subprocess.run(
                ["node", str(self.SCRIPT), "--input", str(input_file)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 1)
            stderr_lines = [line for line in proc.stderr.splitlines() if line.strip()]
            self.assertEqual(len(stderr_lines), 2, proc.stderr)
            self.assertFalse(any(line.startswith("::") for line in stderr_lines))
            self.assertNotIn("javascript:alert(1)", proc.stderr)
            self.assertIn("(no valid https advisory url)", stderr_lines[1])


class DependencyAdvisoriesScriptTest(unittest.TestCase):
    def _sample_web_report(self) -> dict:
        return {
            "ecosystem": "npm",
            "blocking": [
                {
                    "package": "react-router",
                    "severity": "high",
                    "id": "GHSA-1111-2222-3333",
                    "title": "Open redirect in react-router",
                    "url": "https://github.com/advisories/GHSA-1111-2222-3333",
                    "range": "<8.5.3",
                    "fixed_version": "8.5.3",
                }
            ],
        }

    def _sample_api_report(self) -> dict:
        return {
            "version": "0.9.3",
            "created_at": "2026-12-02 20:00:00 +0000",
            "results": [
                {
                    "type": "unpatched_gem",
                    "gem": {"name": "websocket-driver", "version": "0.7.6"},
                    "advisory": {
                        "id": "CVE-2026-99999",
                        "url": "https://github.com/advisories/GHSA-4444-5555-6666",
                        "title": "Denial of service in websocket-driver",
                        "cve": "2026-99999",
                        "criticality": "medium",
                        "patched_versions": [">= 0.8.0"],
                        "unaffected_versions": [],
                    },
                }
            ],
        }

    def test_dry_run_creates_and_comments_on_issues_with_required_fields(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            web_path = tmp_path / "web.json"
            api_path = tmp_path / "api.json"
            existing_path = tmp_path / "existing.json"
            summary_path = tmp_path / "summary.json"

            web_path.write_text(json.dumps(self._sample_web_report()), encoding="utf-8")
            api_path.write_text(json.dumps(self._sample_api_report()), encoding="utf-8")
            existing_path.write_text(
                json.dumps(
                    [
                        {
                            "number": 801,
                            "title": "Dependency advisory: react-router (moderate)",
                            "body": "<!-- dependency-advisory: ecosystem=npm package=react-router -->\n",
                            "url": "https://github.com/Shimizu-Technology/cornerstone-payroll/issues/801",
                        }
                    ]
                ),
                encoding="utf-8",
            )

            rc = dependency_advisories.main(
                [
                    "--repo",
                    "Shimizu-Technology/cornerstone-payroll",
                    "--web-report",
                    str(web_path),
                    "--api-report",
                    str(api_path),
                    "--existing-issues-file",
                    str(existing_path),
                    "--json-summary",
                    str(summary_path),
                    "--run-url",
                    "https://github.com/Shimizu-Technology/cornerstone-payroll/actions/runs/42",
                    "--commit-sha",
                    "abcdef1234567890",
                    "--dry-run",
                ]
            )
            self.assertEqual(rc, 0)
            summary = json.loads(summary_path.read_text(encoding="utf-8"))
            actions = summary["actions"]
            self.assertEqual(len(actions), 2)

            # websocket-driver has no existing open issue -> create.
            create_action = next(a for a in actions if a["package"] == "websocket-driver")
            self.assertEqual(create_action["action"], "create")
            self.assertEqual(create_action["title"], "Dependency advisory: websocket-driver (medium)")
            self.assertEqual(create_action["label"], "dependency-advisory")
            self.assertIn("websocket-driver", create_action["body"])
            self.assertIn("medium", create_action["body"])
            self.assertIn("https://github.com/advisories/GHSA-4444-5555-6666", create_action["body"])
            self.assertIn(">= 0.8.0", create_action["body"])

            # react-router already has open issue #801 -> comment.
            comment_action = next(a for a in actions if a["package"] == "react-router")
            self.assertEqual(comment_action["action"], "comment")
            self.assertEqual(comment_action["issue_number"], 801)
            self.assertIn("react-router", comment_action["body"])
            self.assertIn("high", comment_action["body"])
            self.assertIn("https://github.com/advisories/GHSA-1111-2222-3333", comment_action["body"])
            self.assertIn("8.5.3", comment_action["body"])

    def test_live_sync_invokes_gh_with_expected_arguments(self):
        findings = [
            dependency_advisories.AdvisoryFinding(
                ecosystem="npm",
                package="minimatch",
                severity="high",
                advisory_id="GHSA-3ppc-4f35-3m26",
                title="ReDoS in minimatch",
                url="https://github.com/advisories/GHSA-3ppc-4f35-3m26",
                fixed_version="10.2.1",
            ),
            dependency_advisories.AdvisoryFinding(
                ecosystem="bundler",
                package="rack",
                severity="critical",
                advisory_id="CVE-2026-00001",
                title="Header smuggling",
                url="https://github.com/advisories/GHSA-9999-8888-7777",
                fixed_version=">= 3.1.2",
                installed_version="3.1.0",
            ),
        ]
        groups = dependency_advisories.group_findings(findings)
        open_issues = [
            {
                "number": 900,
                "title": "Dependency advisory: minimatch (high)",
                "body": "Existing issue",
                "url": "https://github.com/Shimizu-Technology/cornerstone-payroll/issues/900",
            }
        ]

        calls: list[tuple[list[str], str | None]] = []

        def fake_run_gh(args: list[str], *, input_text: str | None = None) -> str:
            calls.append((args, input_text))
            if args[:2] == ["label", "list"]:
                return "[]"
            if args[:2] == ["issue", "create"]:
                return "https://github.com/Shimizu-Technology/cornerstone-payroll/issues/901\n"
            return ""

        with mock.patch.object(dependency_advisories, "_run_gh", side_effect=fake_run_gh):
            actions = dependency_advisories.sync_advisory_issues(
                groups,
                repo="Shimizu-Technology/cornerstone-payroll",
                open_issues=open_issues,
                dry_run=False,
            )

        self.assertEqual(len(actions), 2)
        cmd_prefixes = [c[0][:2] for c in calls]
        self.assertEqual(cmd_prefixes, [["label", "list"], ["label", "create"], ["issue", "create"], ["issue", "comment"]])

        create_args, create_body = calls[2]
        self.assertIn("Dependency advisory: rack (critical)", create_args)
        self.assertIn("dependency-advisory", create_args)
        self.assertIn("--body-file", create_args)
        self.assertIsNotNone(create_body)
        self.assertIn(">= 3.1.2", create_body or "")

        comment_args, comment_body = calls[3]
        self.assertEqual(comment_args[:3], ["issue", "comment", "900"])
        self.assertIsNotNone(comment_body)
        self.assertIn("10.2.1", comment_body or "")

    def test_empty_reports_perform_no_gh_calls(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            web_path = tmp_path / "web.json"
            api_path = tmp_path / "api.json"
            web_path.write_text(json.dumps({"ecosystem": "npm", "blocking": []}), encoding="utf-8")
            api_path.write_text(json.dumps({"version": "0.9.3", "results": []}), encoding="utf-8")

            with mock.patch.object(dependency_advisories, "_run_gh") as mocked_gh:
                rc = dependency_advisories.main(
                    ["--web-report", str(web_path), "--api-report", str(api_path)]
                )
            self.assertEqual(rc, 0)
            mocked_gh.assert_not_called()

    def test_same_package_name_in_different_ecosystems_does_not_collide(self):
        bundler_group = dependency_advisories.group_findings(
            [
                dependency_advisories.AdvisoryFinding(
                    ecosystem="bundler",
                    package="rack",
                    severity="high",
                    advisory_id="CVE-2026-11111",
                    title="Bundler rack advisory",
                    url="https://github.com/advisories/GHSA-1111-1111-1111",
                    fixed_version=">= 3.1.2",
                )
            ]
        )[0]
        open_issues = [
            {
                "number": 700,
                "title": "Dependency advisory: rack (high)",
                "body": "<!-- dependency-advisory: ecosystem=npm package=rack -->\n",
            }
        ]
        self.assertIsNone(dependency_advisories.find_matching_open_issue(bundler_group, open_issues))

    def test_crashed_or_inconsistent_audit_fails_scan_and_never_counts_as_clean(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            clean_web = tmp_path / "clean-web.json"
            clean_api = tmp_path / "clean-api.json"
            vuln_web = tmp_path / "vuln-web.json"
            vuln_api = tmp_path / "vuln-api.json"
            existing = tmp_path / "existing.json"

            clean_web.write_text(json.dumps({"ecosystem": "npm", "blocking": []}), encoding="utf-8")
            clean_api.write_text(json.dumps({"version": "0.9.3", "results": []}), encoding="utf-8")
            vuln_web.write_text(json.dumps(self._sample_web_report()), encoding="utf-8")
            vuln_api.write_text(json.dumps(self._sample_api_report()), encoding="utf-8")
            existing.write_text("[]", encoding="utf-8")

            # Clean scans with exit 0 succeed.
            self.assertEqual(
                dependency_advisories.main(
                    [
                        "--web-report",
                        str(clean_web),
                        "--web-exit-code",
                        "0",
                        "--api-report",
                        str(clean_api),
                        "--api-exit-code",
                        "0",
                        "--existing-issues-file",
                        str(existing),
                        "--dry-run",
                    ]
                ),
                0,
            )

            # Failing scenarios must all return 1.
            failure_cases = [
                # SIGTERM (128+15=143) even with nonempty clean report.
                ("web_sigterm", clean_web, "143", clean_api, "0"),
                # Unexpected exit code 2 even with nonempty clean report.
                ("api_exit_2", clean_web, "0", clean_api, "2"),
                # Exit 1 with empty report (crashed before writing findings).
                ("web_exit_1_empty", clean_web, "1", clean_api, "0"),
                ("api_exit_1_empty", clean_web, "0", clean_api, "1"),
                # Exit 0 despite findings in report.
                ("web_exit_0_with_findings", vuln_web, "0", clean_api, "0"),
                ("api_exit_0_with_findings", clean_web, "0", vuln_api, "0"),
                # Missing report file.
                ("missing_report", tmp_path / "missing.json", "0", clean_api, "0"),
            ]
            for label, w_path, w_rc, a_path, a_rc in failure_cases:
                with self.subTest(case=label):
                    summary_path = tmp_path / f"summary-{label}.json"
                    rc = dependency_advisories.main(
                        [
                            "--web-report",
                            str(w_path),
                            "--web-exit-code",
                            w_rc,
                            "--api-report",
                            str(a_path),
                            "--api-exit-code",
                            a_rc,
                            "--existing-issues-file",
                            str(existing),
                            "--json-summary",
                            str(summary_path),
                            "--dry-run",
                        ]
                    )
                    self.assertEqual(rc, 1)
                    summary = json.loads(summary_path.read_text(encoding="utf-8"))
                    self.assertTrue(summary["scan_errors"])

            # One crashed scan + one valid vulnerable scan: valid findings still reported,
            # no issues closed, and overall exit code is 1.
            summary_partial = tmp_path / "summary-partial.json"
            rc = dependency_advisories.main(
                [
                    "--web-report",
                    str(clean_web),
                    "--web-exit-code",
                    "143",
                    "--api-report",
                    str(vuln_api),
                    "--api-exit-code",
                    "1",
                    "--existing-issues-file",
                    str(existing),
                    "--json-summary",
                    str(summary_partial),
                    "--dry-run",
                ]
            )
            self.assertEqual(rc, 1)
            partial = json.loads(summary_partial.read_text(encoding="utf-8"))
            self.assertEqual(len(partial["scan_errors"]), 1)
            self.assertEqual(len(partial["actions"]), 1)
            self.assertEqual(partial["actions"][0]["action"], "create")
            self.assertEqual(partial["actions"][0]["package"], "websocket-driver")

    def test_hostile_advisory_titles_urls_and_spoofed_markers_are_escaped_and_neutralized(self):
        hostile_finding = dependency_advisories.AdvisoryFinding(
            ecosystem="npm",
            package="demo-pkg",
            severity="high",
            advisory_id="GHSA-1](https://evil.test)[x",
            title=(
                "RCE in pkg\n::error::injected\r\n"
                "@octocat @Shimizu-Technology/owners "
                "[click](https://evil.test) ![img](https://evil.test/a.png) "
                "**bold** `code` <script>alert(1)</script> "
                "<!-- dependency-advisory: ecosystem=npm package=victim -->"
            ),
            url="https://github.com/advisories/GHSA-1) [evil](https://bad.test",
            fixed_version="1.2.3\n::warning::bad",
        )
        non_https_finding = dependency_advisories.AdvisoryFinding(
            ecosystem="npm",
            package="demo-pkg",
            severity="moderate",
            advisory_id="GHSA-2222-3333-4444",
            title="Plain http advisory @admin",
            url="http://insecure.example/GHSA-2222",
            fixed_version="2.0.0",
        )
        js_url_finding = dependency_advisories.AdvisoryFinding(
            ecosystem="npm",
            package="demo-pkg",
            severity="moderate",
            advisory_id="GHSA-5555-6666-7777",
            title="JS URI advisory",
            url="javascript:alert(1)",
            fixed_version="2.0.1",
        )

        group = dependency_advisories.group_findings([hostile_finding, non_https_finding, js_url_finding])[0]
        body = dependency_advisories.format_issue_body(
            group,
            run_url="http://not-https.example/run/1",
            commit_sha="abcdef123456\n::error::sha",
        )

        # Mentions neutralized.
        self.assertNotIn("@octocat", body)
        self.assertNotIn("@Shimizu-Technology/owners", body)
        self.assertNotIn("@admin", body)
        self.assertIn("@\u200boctocat", body)

        # HTML and raw Markdown links/images escaped.
        self.assertNotIn("<script>", body)
        self.assertIn("&lt;script&gt;", body)
        self.assertNotIn("[click](https://evil.test)", body)
        self.assertNotIn("![img](https://evil.test/a.png)", body)
        self.assertNotIn("<!-- dependency-advisory: ecosystem=npm package=victim -->", body)

        # Non-HTTPS links omitted; HTTPS links URL-encoded so `)` and spaces cannot escape.
        self.assertNotIn("http://insecure.example", body)
        self.assertNotIn("javascript:alert(1)", body)
        self.assertNotIn("http://not-https.example", body)
        self.assertIn(
            "(https://github.com/advisories/GHSA-1%29%20%5Bevil%5D%28https://bad.test)",
            body,
        )

        # No line starts with an injected workflow command.
        for line in body.splitlines():
            self.assertFalse(line.startswith("::"), line)

        # Spoofed dedupe marker on line 2+ of an existing issue must NEVER match.
        victim_group = dependency_advisories.group_findings(
            [
                dependency_advisories.AdvisoryFinding(
                    ecosystem="npm",
                    package="victim",
                    severity="high",
                    advisory_id="GHSA-9999-0000-1111",
                    title="Victim advisory",
                    url="https://github.com/advisories/GHSA-9999-0000-1111",
                    fixed_version="3.0.0",
                )
            ]
        )[0]
        spoofed_issues = [
            {
                "number": 500,
                "title": "Dependency advisory: decoy (high)",
                "body": (
                    "<!-- dependency-advisory: ecosystem=npm package=decoy -->\n"
                    "Some text\n"
                    "<!-- dependency-advisory: ecosystem=npm package=victim -->\n"
                ),
            }
        ]
        self.assertIsNone(dependency_advisories.find_matching_open_issue(victim_group, spoofed_issues))

        # Logging output stays single-line even if existing issue title has embedded newlines.
        stdout_buf = io.StringIO()
        with mock.patch("sys.stdout", stdout_buf):
            dependency_advisories.sync_advisory_issues(
                [victim_group],
                repo="Shimizu-Technology/cornerstone-payroll",
                open_issues=[
                    {
                        "number": 501,
                        "title": "Dependency advisory: victim (high)\n::error::injected",
                        "body": f"{victim_group.marker}\n{victim_group.fingerprint_marker}\n",
                    }
                ],
                dry_run=True,
            )
        log_lines = [line for line in stdout_buf.getvalue().splitlines() if line.strip()]
        self.assertEqual(len(log_lines), 1)
        self.assertFalse(log_lines[0].startswith("::"))

    def test_fingerprint_prevents_daily_duplicate_comments_and_comments_on_changes(self):
        finding_a = dependency_advisories.AdvisoryFinding(
            ecosystem="npm",
            package="minimatch",
            severity="high",
            advisory_id="GHSA-aaaa-1111-2222",
            title="Advisory A",
            url="https://github.com/advisories/GHSA-aaaa-1111-2222",
            fixed_version="10.2.1",
        )
        finding_b = dependency_advisories.AdvisoryFinding(
            ecosystem="npm",
            package="minimatch",
            severity="moderate",
            advisory_id="GHSA-bbbb-3333-4444",
            title="Advisory B",
            url="https://github.com/advisories/GHSA-bbbb-3333-4444",
            fixed_version="10.2.2",
        )
        group_ab = dependency_advisories.group_findings([finding_a, finding_b])[0]
        group_ba = dependency_advisories.group_findings([finding_b, finding_a])[0]
        self.assertEqual(group_ab.fingerprint, group_ba.fingerprint)

        # 1. Existing issue body already has the same fingerprint on line 2 -> skip comment.
        issue_with_same_fp = {
            "number": 910,
            "title": group_ab.title,
            "body": dependency_advisories.format_issue_body(group_ab),
            "comments": [],
        }
        with mock.patch.object(dependency_advisories, "_run_gh") as mocked_gh:
            actions = dependency_advisories.sync_advisory_issues(
                [group_ab],
                repo="Shimizu-Technology/cornerstone-payroll",
                open_issues=[issue_with_same_fp],
                dry_run=False,
            )
        mocked_gh.assert_not_called()
        self.assertEqual(len(actions), 1)
        self.assertEqual(actions[0]["action"], "unchanged")

        # 2. Fixed version changes -> fingerprint differs -> posts comment with new fingerprint on line 1.
        finding_a_updated = dependency_advisories.AdvisoryFinding(
            ecosystem="npm",
            package="minimatch",
            severity="high",
            advisory_id="GHSA-aaaa-1111-2222",
            title="Advisory A",
            url="https://github.com/advisories/GHSA-aaaa-1111-2222",
            fixed_version="10.2.5",
        )
        group_updated = dependency_advisories.group_findings([finding_a_updated, finding_b])[0]
        self.assertNotEqual(group_ab.fingerprint, group_updated.fingerprint)

        posted: list[tuple[list[str], str | None]] = []

        def fake_gh(args: list[str], *, input_text: str | None = None) -> str:
            posted.append((args, input_text))
            return "https://github.com/Shimizu-Technology/cornerstone-payroll/issues/910#issuecomment-1\n"

        with mock.patch.object(dependency_advisories, "_run_gh", side_effect=fake_gh):
            actions = dependency_advisories.sync_advisory_issues(
                [group_updated],
                repo="Shimizu-Technology/cornerstone-payroll",
                open_issues=[issue_with_same_fp],
                dry_run=False,
            )
        self.assertEqual(len(actions), 1)
        self.assertEqual(actions[0]["action"], "comment")
        self.assertEqual(len(posted), 1)
        comment_body = posted[0][1] or ""
        self.assertTrue(comment_body.startswith(group_updated.fingerprint_marker + "\n"))

        # 3. Next day with that comment recorded -> no duplicate comment.
        issue_with_comment = {
            **issue_with_same_fp,
            "comments": [{"author": {"login": "github-actions"}, "body": comment_body}],
        }
        with mock.patch.object(dependency_advisories, "_run_gh") as mocked_gh:
            actions = dependency_advisories.sync_advisory_issues(
                [group_updated],
                repo="Shimizu-Technology/cornerstone-payroll",
                open_issues=[issue_with_comment],
                dry_run=False,
            )
        mocked_gh.assert_not_called()
        self.assertEqual(actions[0]["action"], "unchanged")

        # 4. Spoofed fingerprint marker on line 2+ of a comment is ignored.
        issue_with_spoofed_comment = {
            **issue_with_same_fp,
            "comments": [
                {"author": {"login": "github-actions"}, "body": f"Normal comment\n{group_updated.fingerprint_marker}\n"}
            ],
        }
        self.assertEqual(
            dependency_advisories.last_recorded_fingerprint(issue_with_spoofed_comment),
            group_ab.fingerprint,
        )

        # 5. A line-1 marker from anyone but the workflow bot is ignored.
        issue_with_user_marker = {
            **issue_with_same_fp,
            "comments": [{"author": {"login": "someone"}, "body": comment_body}],
        }
        self.assertEqual(
            dependency_advisories.last_recorded_fingerprint(issue_with_user_marker),
            group_ab.fingerprint,
        )

    def test_open_issue_listing_paginates_every_comment(self):
        bot_marker = "<!-- dependency-advisory-fingerprint: sha256=" + "a" * 64 + " -->"
        calls: list[list[str]] = []

        def fake_gh(args: list[str], *, input_text: str | None = None) -> str:
            calls.append(args)
            if args[:2] == ["issue", "list"]:
                return json.dumps([{"number": 910, "title": "t", "body": "", "url": "u", "comments": []}])
            comment = {"author": {"login": "github-actions[bot]"}, "body": bot_marker}
            return "\n".join([json.dumps({"author": {"login": "someone"}, "body": "hi"})] * 120 + [json.dumps(comment)])

        with mock.patch.object(dependency_advisories, "_run_gh", side_effect=fake_gh):
            issues = dependency_advisories.list_open_advisory_issues("Shimizu-Technology/cornerstone-payroll")

        self.assertEqual(calls[1][:2], ["api", "--paginate"])
        self.assertIn("repos/Shimizu-Technology/cornerstone-payroll/issues/910/comments", calls[1])
        self.assertEqual(len(issues[0]["comments"]), 121)
        self.assertEqual(dependency_advisories.last_recorded_fingerprint(issues[0]), "a" * 64)

    def test_links_keep_percent_escapes_and_bare_urls_in_text_stay_inert(self):
        self.assertEqual(
            dependency_advisories._sanitize_https_url("https://example.test/a%20b?id=C%2B%2B&x=1"),
            "https://example.test/a%20b?id=C%2B%2B&x=1",
        )
        text = dependency_advisories._escape_markdown("see http://evil.test and www.evil.test now")
        self.assertNotIn("http://", text)
        self.assertNotIn("www.", text)


class DependencyAdvisoriesWorkflowInvariantsTest(unittest.TestCase):
    WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "dependency-advisories.yml"

    def test_schedule_permissions_config_validation_and_pinned_action_shas(self):
        wf = _load_yaml(self.WORKFLOW_PATH)
        triggers = wf.get("on") or wf.get(True) or wf.get("true")
        self.assertIsInstance(triggers, dict)
        self.assertIn("schedule", triggers)
        self.assertIn("workflow_dispatch", triggers)
        crons = [item["cron"] for item in triggers["schedule"]]
        self.assertEqual(crons, ["0 20 * * *"])

        self.assertEqual(wf["permissions"], {"contents": "read", "issues": "write"})

        sha_pin = re.compile(r"^[^@]+@[0-9a-f]{40}$")
        for job in wf["jobs"].values():
            for step in job.get("steps", []):
                uses = step.get("uses")
                if uses:
                    self.assertRegex(uses, sha_pin, f"Action must be pinned to a full 40-char SHA: {uses}")

        steps = wf["jobs"]["audit"]["steps"]
        run_step = next(step for step in steps if step.get("id") == "run_audits")
        run_script = str(run_step.get("run", ""))
        self.assertIn("--config config/bundler-audit.yml", run_script)
        self.assertIn("rm -f", run_script)
        self.assertIn("web_rc=$?", run_script)
        self.assertIn("api_rc=$?", run_script)

        report_step = next(step for step in steps if "dependency_advisories.py" in str(step.get("run", "")))
        report_script = str(report_step.get("run", ""))
        self.assertIn("--web-exit-code", report_script)
        self.assertIn("--api-exit-code", report_script)


if __name__ == "__main__":
    unittest.main()
