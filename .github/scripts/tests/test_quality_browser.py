import importlib.util
import json
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location('quality_browser', Path(__file__).parents[1] / 'quality_browser.py')
browser = importlib.util.module_from_spec(spec)
spec.loader.exec_module(browser)


def report(project, titles, status='expected', runs=1, describe=None):
    """A minimal Playwright JSON report with one file suite holding the given spec titles."""
    specs = [
        {'title': title, 'file': f'{project}.spec.ts', 'tests': [
            {'projectName': project, 'status': status, 'results': [{'status': 'passed'}] * runs}
        ]}
        for title in titles
    ]
    file_suite = {'title': f'{project}.spec.ts', 'specs': [] if describe else specs, 'suites': []}
    if describe:
        file_suite['suites'].append({'title': describe, 'specs': specs, 'suites': []})
    return {'suites': [file_suite], 'errors': []}


class QualityBrowserTest(unittest.TestCase):
    def write_lane(self, root, shard, lane, inventory, results):
        directory = root / f'browser-reports-{shard}'
        directory.mkdir(parents=True, exist_ok=True)
        (directory / f'inventory-{lane}.json').write_text(json.dumps(inventory))
        if results is not None:
            (directory / f'results-{lane}.json').write_text(json.dumps(results))

    def write_all(self, root, mutate=None):
        lanes = {
            'release': ('release', 'gate0-release', ['a', 'b']),
            'refresh': ('acceptance', 'payroll-refresh', ['c']),
            'pay-items': ('acceptance', 'pay-items', ['d', 'e']),
        }
        for lane, (shard, project, titles) in lanes.items():
            self.write_lane(root, shard, lane, report(project, titles, status='skipped', runs=0), report(project, titles))
        if mutate:
            mutate(root)

    def verify(self, mutate=None, lanes=('release', 'refresh', 'pay-items')):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.write_all(root, mutate)
            browser.verify(root, list(lanes))

    def test_every_listed_test_ran_exactly_once(self):
        self.verify()

    def test_nested_describe_titles_are_part_of_the_test_id(self):
        tests = browser.flatten(report('pay-items', ['x'], describe='group'))
        self.assertEqual(tests[0][0], 'pay-items|pay-items.spec.ts|group > x')

    def test_missing_lane_fails(self):
        def drop(root):
            for path in root.rglob('*-refresh.json'):
                path.unlink()
        with self.assertRaisesRegex(ValueError, 'missing'):
            self.verify(drop)

    def test_unexpected_extra_lane_fails(self):
        def extra(root):
            self.write_lane(root, 'acceptance', 'public', report('public', ['z']), report('public', ['z']))
        with self.assertRaisesRegex(ValueError, 'unexpected'):
            self.verify(extra)

    def test_lane_running_in_two_shards_fails(self):
        def duplicate(root):
            self.write_lane(root, 'release', 'refresh', report('payroll-refresh', ['c']), report('payroll-refresh', ['c']))
        with self.assertRaisesRegex(ValueError, 'ran in 2 shards'):
            self.verify(duplicate)

    def test_lost_test_fails(self):
        def lose(root):
            self.write_lane(root, 'release', 'release', report('gate0-release', ['a', 'b']), report('gate0-release', ['a']))
        with self.assertRaisesRegex(ValueError, 'coverage differs'):
            self.verify(lose)

    def test_duplicated_test_fails(self):
        def duplicate(root):
            self.write_lane(root, 'release', 'release', report('gate0-release', ['a', 'b']), report('gate0-release', ['a', 'b', 'b']))
        with self.assertRaisesRegex(ValueError, 'coverage differs'):
            self.verify(duplicate)

    def test_empty_inventory_fails(self):
        def empty(root):
            self.write_lane(root, 'release', 'release', report('gate0-release', []), report('gate0-release', []))
        with self.assertRaisesRegex(ValueError, 'listed no tests'):
            self.verify(empty)

    def test_missing_results_report_fails(self):
        def no_results(root):
            (root / 'browser-reports-release' / 'results-release.json').unlink()
        with self.assertRaisesRegex(ValueError, 'no results'):
            self.verify(no_results)

    def test_wrong_project_fails(self):
        def wrong(root):
            self.write_lane(root, 'release', 'release', report('public', ['a']), report('public', ['a']))
        with self.assertRaisesRegex(ValueError, 'must only cover project'):
            self.verify(wrong)

    def test_failed_or_flaky_test_fails(self):
        for status in ('unexpected', 'flaky'):
            def fail(root, status=status):
                self.write_lane(root, 'release', 'release', report('gate0-release', ['a', 'b']), report('gate0-release', ['a', 'b'], status=status))
            with self.subTest(status=status), self.assertRaisesRegex(ValueError, 'non-passing'):
                self.verify(fail)

    def test_retried_test_fails(self):
        def retried(root):
            self.write_lane(root, 'release', 'release', report('gate0-release', ['a', 'b']), report('gate0-release', ['a', 'b'], runs=2))
        with self.assertRaisesRegex(ValueError, 'exactly once'):
            self.verify(retried)

    def test_playwright_errors_outside_tests_fail(self):
        broken = report('gate0-release', ['a', 'b'])
        broken['errors'] = [{'message': 'boom'}]
        def error(root):
            self.write_lane(root, 'release', 'release', report('gate0-release', ['a', 'b']), broken)
        with self.assertRaisesRegex(ValueError, 'outside of tests'):
            self.verify(error)

    def test_lane_mapping_matches_package_scripts_and_playwright_projects(self):
        scripts = json.loads((REPO_ROOT / 'web' / 'package.json').read_text())['scripts']
        config = (REPO_ROOT / 'web' / 'playwright.config.ts').read_text()
        for lane, project in browser.LANE_PROJECTS.items():
            with self.subTest(lane=lane):
                self.assertIn(f'--project={project}', scripts[f'test:e2e:{lane}'])
                self.assertIn(f"name: '{project}'", config)

    def test_every_spec_file_in_a_release_project_is_matched_by_exactly_one_project(self):
        config = (REPO_ROOT / 'web' / 'playwright.config.ts').read_text()
        matches = re.findall(r"name: '([^']+)',\n\s+use: [^\n]+\n\s+testMatch: /([^/]+)/", config)
        specs = sorted(p.name for p in (REPO_ROOT / 'web' / 'e2e').glob('*.spec.ts'))
        for lane_project in browser.LANE_PROJECTS.values():
            patterns = [re.compile(pattern) for name, pattern in matches if name == lane_project]
            self.assertEqual(len(patterns), 1, lane_project)
            self.assertTrue([name for name in specs if patterns[0].search(name)], lane_project)


class QualityBrowserWorkflowTest(unittest.TestCase):
    WORKFLOW_PATH = REPO_ROOT / '.github' / 'workflows' / 'quality.yml'

    def load_workflow(self):
        try:
            import yaml  # type: ignore
            return yaml.safe_load(self.WORKFLOW_PATH.read_text(encoding='utf-8'))
        except ImportError:
            rendered = subprocess.run(
                ['ruby', '-ryaml', '-rjson', '-e', 'puts JSON.generate(YAML.load_file(ARGV[0]))', str(self.WORKFLOW_PATH)],
                check=True, capture_output=True, text=True,
            ).stdout
            return json.loads(rendered)

    def test_each_lane_runs_in_exactly_one_browser_shard(self):
        job = self.load_workflow()['jobs']['browser-e2e']
        shards = job['strategy']['matrix']['shard']
        self.assertEqual(job['strategy']['fail-fast'], False)
        self.assertEqual(len(shards), len(set(shards)))
        lane_steps = [
            (step, re.search(r'quality-browser-lane\.sh (\S+) (\S+)', step['run']))
            for step in job['steps'] if 'quality-browser-lane.sh' in str(step.get('run', ''))
        ]
        self.assertEqual(sorted(match.group(1) for _, match in lane_steps), sorted(browser.LANE_PROJECTS))
        for step, match in lane_steps:
            self.assertEqual(match.group(2), f'test:e2e:{match.group(1)}')
            # A lane step must be pinned to a single shard, or it would run in both.
            self.assertRegex(step['if'], r"matrix\.shard == '[a-z-]+'")
        pinned = {re.search(r"matrix\.shard == '([a-z-]+)'", step['if']).group(1) for step, _ in lane_steps}
        self.assertEqual(pinned, set(shards), 'every shard must run at least one lane')

    def test_aggregator_verifies_every_lane_and_keeps_fail_closed_gate_first(self):
        steps = self.load_workflow()['jobs']['browser']['steps']
        self.assertIn('Browser lane failed', steps[0]['run'])
        verify = [step for step in steps if 'quality_browser.py verify' in str(step.get('run', ''))]
        self.assertEqual(len(verify), 1)
        self.assertEqual(set(verify[0]['run'].split('--lanes ')[1].split()), set(browser.LANE_PROJECTS))
        self.assertEqual(verify[0]['if'], "needs.changes.outputs.browser != 'false'")
        self.assertEqual(steps.index(verify[0]) > 0, True)


if __name__ == '__main__':
    unittest.main()
