import importlib.util
import json
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPTS_DIR = Path(__file__).resolve().parents[1]

spec = importlib.util.spec_from_file_location(
    "dependency_advisories", SCRIPTS_DIR / "dependency_advisories.py"
)
dependency_advisories = importlib.util.module_from_spec(spec)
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
            self.assertNotEqual(proc.returncode, 0)
            self.assertFalse(json_out.exists())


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


class DependencyAdvisoriesWorkflowInvariantsTest(unittest.TestCase):
    WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "dependency-advisories.yml"

    def test_schedule_permissions_and_pinned_action_shas(self):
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


if __name__ == "__main__":
    unittest.main()
