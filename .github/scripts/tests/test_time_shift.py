import contextlib
import datetime as dt
import io
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

REPO_ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location('time_shift', Path(__file__).parents[1] / 'time_shift.py')
shift = importlib.util.module_from_spec(spec)
spec.loader.exec_module(shift)

RUN_URL = 'https://example.test/runs/1'
SHARDS = 3
INSTANTS = {'jan-6': '2027-01-06T12:00:00Z', 'mar-1': '2027-03-01T12:00:00Z', 'jan-1-next-year': '2027-01-01T12:00:00Z'}


def example(index, status='passed', file_path='./spec/a_spec.rb', line=1):
    return {
        'id': f'{file_path}[1:{index}]', 'file_path': file_path, 'line_number': line,
        'full_description': f'example {index}', 'status': status,
        'exception': {'message': f'boom {index}'} if status == 'failed' else None,
    }


class TargetDateTest(unittest.TestCase):
    def instant(self, target, today):
        return shift.clock_instant(target, dt.date.fromisoformat(today))

    def test_targets_from_december(self):
        self.assertEqual(self.instant('jan-6', '2026-12-02'), '2027-01-06T12:00:00Z')
        self.assertEqual(self.instant('mar-1', '2026-12-02'), '2027-03-01T12:00:00Z')
        self.assertEqual(self.instant('jan-1-next-year', '2026-12-02'), '2027-01-01T12:00:00Z')

    def test_next_occurrence_is_strictly_in_the_future(self):
        self.assertEqual(self.instant('jan-6', '2027-01-05'), '2027-01-06T12:00:00Z')
        self.assertEqual(self.instant('jan-6', '2027-01-06'), '2028-01-06T12:00:00Z')
        self.assertEqual(self.instant('mar-1', '2027-02-28'), '2027-03-01T12:00:00Z')
        self.assertEqual(self.instant('mar-1', '2027-03-01'), '2028-03-01T12:00:00Z')

    def test_following_year_january_first_even_early_in_the_year(self):
        self.assertEqual(self.instant('jan-1-next-year', '2027-01-01'), '2028-01-01T12:00:00Z')
        self.assertEqual(self.instant('jan-1-next-year', '2027-06-15'), '2028-01-01T12:00:00Z')

    def test_matrix_computes_every_instant_once_and_hands_it_to_each_group(self):
        instants, include = shift.matrix(dt.date(2026, 12, 31), 2)
        self.assertEqual(instants['jan-1-next-year'], '2027-01-01T12:00:00Z')
        self.assertEqual(len(include['include']), len(shift.TARGETS) * 2)
        for entry in include['include']:
            self.assertEqual(entry['at'], instants[entry['target']])
        self.assertEqual({(e['target'], e['group']) for e in include['include']}, {(t, g) for t in shift.TARGETS for g in (1, 2)})

    def test_matrix_command_prints_github_output_lines(self):
        buffer = io.StringIO()
        with contextlib.redirect_stdout(buffer):
            self.assertEqual(shift.main(['matrix', '--groups', '2', '--today', '2026-12-31']), 0)
        outputs = dict(line.split('=', 1) for line in buffer.getvalue().splitlines())
        self.assertEqual(json.loads(outputs['instants'])['jan-6'], '2027-01-06T12:00:00Z')
        self.assertEqual(len(json.loads(outputs['matrix'])['include']), 6)

    def test_unknown_target_is_rejected(self):
        with self.assertRaises(ValueError):
            shift.target_date('feb-30', dt.date(2026, 12, 2))


class ResultsTest(unittest.TestCase):
    def write_target(self, root, target, statuses, groups=2, drop_shard=None, clock=None, skip_group=None, drop_shard_clock=None):
        """statuses: one list of example statuses per shard."""
        every = [[example(shard * 10 + n, status, file_path=f'./spec/s{shard}_spec.rb', line=n + 1) for n, status in enumerate(items)]
                 for shard, items in enumerate(statuses, start=1)]
        inventory = {'examples': [item for items in every for item in items]}
        for group in range(1, groups + 1):
            if group == skip_group:
                continue
            directory = root / f'time-shift-{target}-group-{group}'
            directory.mkdir(parents=True, exist_ok=True)
            (directory / f'inventory-group-{group}.json').write_text(json.dumps(inventory))
            (directory / 'future-clock-4242.json').write_text(json.dumps({'at': clock or INSTANTS[target]}))
        for shard, items in enumerate(every, start=1):
            if shard == drop_shard:
                continue
            directory = root / f'time-shift-{target}-group-{1 if shard <= SHARDS // 2 + 1 else 2}'
            if not directory.exists():
                continue
            (directory / f'shard-{shard}.json').write_text(json.dumps({'examples': items, 'summary': {'errors_outside_of_examples_count': 0}}))
            if shard != drop_shard_clock:
                (directory / f'future-clock-shard-{shard}.json').write_text(json.dumps({'at': clock or INSTANTS[target]}))

    def collect(self, build, targets=('jan-6',)):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            build(root)
            return shift.collect(root, list(targets), SHARDS, INSTANTS)

    def test_passing_run_has_no_failures(self):
        collected = self.collect(lambda root: self.write_target(root, 'jan-6', [['passed'], ['passed', 'pending'], ['passed']]))
        self.assertEqual(collected['jan-6'][0], {})
        self.assertEqual(collected['jan-6'][1], 4)

    def test_failures_are_listed_with_location_and_message(self):
        collected = self.collect(lambda root: self.write_target(root, 'jan-6', [['passed'], ['passed', 'failed'], ['passed']]))
        failures = collected['jan-6'][0]
        self.assertEqual(len(failures), 1)
        (item,) = failures.values()
        self.assertEqual(item['location'], 'spec/s2_spec.rb:2')
        self.assertEqual(item['message'], 'boom 21')

    def test_lost_shard_is_an_error_not_a_pass(self):
        with self.assertRaisesRegex(ValueError, 'shard 2 produced no results'):
            self.collect(lambda root: self.write_target(root, 'jan-6', [['passed'], ['passed'], ['passed']], drop_shard=2))

    def test_a_group_that_ran_a_different_year_is_an_error(self):
        with self.assertRaisesRegex(ValueError, 'ran with clock .2028-01-06T12:00:00Z. but was assigned .2027-01-06T12:00:00Z.'):
            self.collect(lambda root: self.write_target(root, 'jan-6', [['passed']] * 3, clock='2028-01-06T12:00:00Z'))

    def test_a_group_with_no_clock_report_is_an_error(self):
        def build(root):
            self.write_target(root, 'jan-6', [['passed']] * 3)
            for report in (root / 'time-shift-jan-6-group-2').glob('future-clock-*.json'):
                report.unlink()
        with self.assertRaisesRegex(ValueError, 'no clock report'):
            self.collect(build)

    def test_a_shard_without_its_own_clock_report_is_an_error(self):
        # The inventory process's report alone doesn't prove the shard's rspec ran shifted.
        with self.assertRaisesRegex(ValueError, 'shard-2 has no clock report'):
            self.collect(lambda root: self.write_target(root, 'jan-6', [['passed']] * 3, drop_shard_clock=2))

    def test_a_missing_group_artifact_is_an_error(self):
        with self.assertRaisesRegex(ValueError, 'group 2 produced no result artifact'):
            self.collect(lambda root: self.write_target(root, 'jan-6', [['passed']] * 3, skip_group=2))

    def test_a_target_without_an_assigned_instant_is_an_error(self):
        with tempfile.TemporaryDirectory() as temp:
            with self.assertRaisesRegex(ValueError, 'no assigned clock instant'):
                shift.collect(Path(temp), ['jan-6'], SHARDS, {})

    def test_missing_target_artifacts_are_an_error(self):
        with self.assertRaisesRegex(ValueError, 'no result artifacts'):
            self.collect(lambda root: self.write_target(root, 'jan-6', [['passed']] * 3), targets=('jan-6', 'mar-1'))

    def test_dropped_examples_are_an_error(self):
        def build(root):
            self.write_target(root, 'jan-6', [['passed'], ['passed', 'passed'], ['passed']])
            shard = root / 'time-shift-jan-6-group-1' / 'shard-2.json'
            report = json.loads(shard.read_text())
            report['examples'].pop()
            shard.write_text(json.dumps(report))
        with self.assertRaisesRegex(ValueError, 'coverage differs'):
            self.collect(build)

    def test_errors_outside_examples_count_as_a_failure(self):
        def build(root):
            self.write_target(root, 'jan-6', [['passed'], ['passed'], ['passed']])
            shard = root / 'time-shift-jan-6-group-1' / 'shard-1.json'
            report = json.loads(shard.read_text())
            report['summary']['errors_outside_of_examples_count'] = 2
            shard.write_text(json.dumps(report))
        failures = self.collect(build)['jan-6'][0]
        self.assertEqual(len(failures), 1)

    def test_fingerprint_ignores_run_to_run_noise_but_tracks_the_failure_set(self):
        one = self.collect(lambda root: self.write_target(root, 'jan-6', [['passed'], ['failed'], ['passed']]))
        again = self.collect(lambda root: self.write_target(root, 'jan-6', [['passed'], ['failed'], ['passed']]))
        other = self.collect(lambda root: self.write_target(root, 'jan-6', [['failed'], ['failed'], ['passed']]))
        self.assertEqual(shift.fingerprint(one), shift.fingerprint(again))
        self.assertNotEqual(shift.fingerprint(one), shift.fingerprint(other))

    def test_same_failure_on_a_different_date_changes_the_fingerprint(self):
        def build(root):
            self.write_target(root, 'jan-6', [['passed'], ['failed'], ['passed']])
            self.write_target(root, 'mar-1', [['passed'], ['failed'], ['passed']])
        both = self.collect(build, targets=('jan-6', 'mar-1'))
        only_jan = self.collect(lambda root: self.write_target(root, 'jan-6', [['passed'], ['failed'], ['passed']]))
        self.assertNotEqual(shift.fingerprint(both), shift.fingerprint(only_jan))


def issue(number, body, author='github-actions', labels=('time-bomb',)):
    return {'number': number, 'body': body, 'author': {'login': author}, 'labels': [{'name': name} for name in labels]}


class FakeGh:
    def __init__(self, open_issues=None):
        self.open_issues = open_issues or []
        self.calls = []

    def __call__(self, *args, input_text=None):
        self.calls.append((args, input_text))
        if args[:2] == ('issue', 'list'):
            return json.dumps(self.open_issues)
        if args[:2] == ('issue', 'create'):
            return 'https://example.test/issues/9\n'
        return ''

    def verbs(self):
        return [' '.join(args[:2]) for args, _ in self.calls]


class ReportTest(unittest.TestCase):
    instants = {'jan-6': '2027-01-06T12:00:00Z'}

    def collected(self, failing):
        failures = {f'./spec/a_spec.rb[1:{n}]': {'location': f'spec/a_spec.rb:{n}', 'description': f'example {n}', 'message': 'boom'} for n in failing}
        return {'jan-6': (failures, 10)}

    def report(self, collected, open_issue=None, open_issues=None):
        gh = FakeGh(open_issues if open_issues is not None else [open_issue] if open_issue else [])
        with patch.object(shift, 'gh', gh):
            shift.report(collected, self.instants, RUN_URL)
        return gh

    def test_new_failures_open_one_labeled_issue(self):
        gh = self.report(self.collected([1, 2]))
        self.assertEqual(gh.verbs(), ['issue list', 'label create', 'issue create'])
        create_args, body = gh.calls[-1]
        self.assertIn(shift.LABEL, create_args)
        self.assertIn('`spec/a_spec.rb:1`', body)
        self.assertIn(f'{shift.MARKER}:{shift.fingerprint(self.collected([1, 2]))}', body)

    def test_unchanged_failure_set_posts_nothing(self):
        body = shift.render_body(self.collected([1, 2]), self.instants, 'https://example.test/runs/old')
        gh = self.report(self.collected([1, 2]), open_issue=issue(5, body))
        self.assertEqual(gh.verbs(), ['issue list'])

    def test_changed_failure_set_updates_body_and_comments_once(self):
        body = shift.render_body(self.collected([1, 2]), self.instants, RUN_URL)
        gh = self.report(self.collected([1, 3]), open_issue=issue(5, body))
        self.assertEqual(gh.verbs(), ['issue list', 'issue edit', 'issue comment'])
        self.assertIn('`spec/a_spec.rb:3`', gh.calls[1][1])

    def automation_body(self):
        return shift.render_body(self.collected([1]), self.instants, RUN_URL)

    def test_clean_run_closes_the_automations_own_issue(self):
        gh = self.report(self.collected([]), open_issue=issue(5, self.automation_body()))
        self.assertEqual(gh.verbs(), ['issue list', 'issue close'])

    def test_a_clean_run_never_touches_another_time_bomb_issue(self):
        body = self.automation_body()
        unrelated = [
            issue(3, 'A person filed this by hand.', author='leonshimizu'),
            issue(4, body, author='leonshimizu'),  # marker copied by a human
            issue(6, 'Bot issue without the marker.'),
            issue(7, body, labels=('bug',)),  # marker but not the label
            issue(8, f'intro\n{shift.AUTOMATION_MARKER}\n'),  # marker not on the first line
        ]
        for report_collected in (self.collected([]), self.collected([1, 2])):
            gh = self.report(report_collected, open_issues=unrelated)
            self.assertNotIn('issue close', gh.verbs())
            self.assertNotIn('issue edit', gh.verbs())
            self.assertNotIn('issue comment', gh.verbs())
        self.assertEqual(self.report(self.collected([1]), open_issues=unrelated).verbs(), ['issue list', 'label create', 'issue create'])

    def test_the_automations_issue_is_found_among_other_time_bomb_issues(self):
        gh = self.report(self.collected([]), open_issues=[issue(3, 'hand-filed', author='leonshimizu'), issue(5, self.automation_body())])
        self.assertEqual(gh.verbs(), ['issue list', 'issue close'])
        self.assertEqual(gh.calls[-1][0][2], '5')

    def test_issue_list_asks_for_the_author_and_labels_it_filters_on(self):
        gh = self.report(self.collected([]))
        args = gh.calls[0][0]
        self.assertIn('author,labels', args[args.index('--json') + 1])
        self.assertEqual(args[args.index('--limit') + 1], '100')

    def test_spec_output_is_escaped_in_the_issue(self):
        hostile = {'./spec/a_spec.rb[1:1]': {
            'location': 'spec/a`_spec.rb:1',
            'description': 'pings @octocat <script>alert(1)</script> [x](https://evil.test) **bold** https://evil.test www.evil.test',
            'message': 'oops @org/team <img src=x> `code`',
        }}
        body = shift.render_body({'jan-6': (hostile, 5)}, self.instants, RUN_URL)
        self.assertNotIn('@octocat', body)
        self.assertNotIn('@org', body)
        for raw in ('<script>', '<img', '[x](', '**bold**', 'https://evil.test', 'www.evil.test'):
            self.assertNotIn(raw, body)
        self.assertIn('&lt;script&gt;', body)
        self.assertIn('`spec/a\'_spec.rb:1`', body)

    def test_a_marker_shaped_description_cannot_spoof_the_fingerprint(self):
        spoof = f'<!-- {shift.MARKER}:{"a" * 16} -->'
        failures = {'k': {'location': 'spec/a_spec.rb:1', 'description': spoof, 'message': spoof}}
        collected = {'jan-6': (failures, 3)}
        body = shift.render_body(collected, self.instants, RUN_URL)
        self.assertEqual(shift.previous_fingerprint(body), shift.fingerprint(collected))
        self.assertEqual(body.count(f'<!-- {shift.MARKER}:'), 1)
        # Even raw marker text in the middle of a body is ignored; only the last line counts.
        forged = f'{shift.AUTOMATION_MARKER}\n{spoof}\nbody\n<!-- {shift.MARKER}:{"b" * 16} -->\n'
        self.assertEqual(shift.previous_fingerprint(forged), 'b' * 16)
        self.assertIsNone(shift.previous_fingerprint(f'{shift.AUTOMATION_MARKER}\n{spoof}\nno footer\n'))

    def test_the_body_starts_with_the_automation_marker(self):
        self.assertEqual(self.automation_body().splitlines()[0], shift.AUTOMATION_MARKER)

    def test_clean_run_without_an_issue_does_nothing(self):
        self.assertEqual(self.report(self.collected([])).verbs(), ['issue list'])

    def test_huge_failure_lists_stay_under_the_github_body_limit(self):
        body = shift.render_body(self.collected(range(1, 5000)), self.instants, RUN_URL)
        self.assertLess(len(body), 65_536)
        self.assertIn(f'{shift.MARKER}:', body)

    def test_incomplete_results_exit_nonzero_without_touching_issues(self):
        with tempfile.TemporaryDirectory() as temp, patch.object(shift, 'gh') as gh:
            self.assertEqual(shift.main(['report', '--results', temp, '--targets', 'jan-6', '--instants', json.dumps(INSTANTS)]), 1)
            gh.assert_not_called()

    def test_missing_instants_exit_nonzero_without_touching_issues(self):
        with tempfile.TemporaryDirectory() as temp, patch.object(shift, 'gh') as gh:
            self.assertEqual(shift.main(['report', '--results', temp, '--targets', 'jan-6', '--instants', '']), 1)
            gh.assert_not_called()


class WorkflowTest(unittest.TestCase):
    PATH = REPO_ROOT / '.github' / 'workflows' / 'time-shift.yml'

    def load(self):
        try:
            import yaml  # type: ignore
            return yaml.safe_load(self.PATH.read_text(encoding='utf-8'))
        except ImportError:
            rendered = subprocess.run(
                ['ruby', '-ryaml', '-rjson', '-e', 'puts JSON.generate(YAML.load_file(ARGV[0]))', str(self.PATH)],
                check=True, capture_output=True, text=True,
            ).stdout
            return json.loads(rendered)

    # Psych reads the bare `on:` key as boolean true, which JSON.generate writes as "true".
    def triggers(self, wf):
        return wf.get('on') or wf.get(True) or wf.get('true')

    def test_trigger_lookup_handles_the_ruby_fallback_key(self):
        for key in ('on', True, 'true'):
            self.assertEqual(self.triggers({key: {'workflow_dispatch': None}}), {'workflow_dispatch': None})

    def test_only_scheduled_and_manual_triggers(self):
        wf = self.load()
        triggers = self.triggers(wf)
        self.assertEqual(set(triggers), {'schedule', 'workflow_dispatch'})
        self.assertEqual(triggers['schedule'], [{'cron': '0 17 * * *'}])

    def test_least_privilege_permissions(self):
        wf = self.load()
        self.assertEqual(wf['permissions'], {'contents': 'read'})
        # packages: read pulls the CI postgres mirror from this repo's GHCR.
        self.assertEqual(wf['jobs']['time-shift']['permissions'], {'contents': 'read', 'packages': 'read'})
        self.assertEqual(wf['jobs']['report']['permissions'], {'contents': 'read', 'issues': 'write'})
        self.assertEqual(wf['jobs']['clock']['permissions'], {'contents': 'read'})

    def test_every_action_is_pinned_to_a_full_sha(self):
        for job_id, job in self.load()['jobs'].items():
            for step in job['steps']:
                if 'uses' in step:
                    with self.subTest(job=job_id, uses=step['uses']):
                        self.assertRegex(step['uses'], r'@[0-9a-f]{40}$')

    def test_matrix_targets_match_the_script_and_spec_failures_do_not_fail_the_job(self):
        job = self.load()['jobs']['time-shift']
        self.assertEqual(job['strategy']['matrix'], '${{ fromJSON(needs.clock.outputs.matrix) }}')
        self.assertEqual(job['needs'], ['clock'])
        self.assertEqual(job['env']['RSPEC_GROUPS'], '2')
        self.assertEqual(job['env']['RSPEC_WORKERS'], '3')
        self.assertIn('SPEC_EXAMPLE_TIMEOUT', job['env'])
        workers = [step for step in job['steps'] if 'quality-rspec-workers.sh' in str(step.get('run', ''))]
        self.assertEqual(len(workers), 1)
        self.assertTrue(workers[0]['continue-on-error'])
        # The instant comes from the clock job's matrix, not a per-group computation.
        self.assertEqual(job['env']['SPEC_FUTURE_CLOCK_AT'], '${{ matrix.at }}')
        self.assertIn('SPEC_FUTURE_CLOCK_REPORT', job['env'])
        self.assertNotIn('env', workers[0])
        report = self.load()['jobs']['report']
        run = [step['run'] for step in report['steps'] if 'time_shift.py report' in str(step.get('run', ''))]
        self.assertEqual(len(run), 1)
        self.assertIn('--shards 6', run[0])
        self.assertIn('--groups 2', run[0])
        self.assertEqual(report['needs'], ['clock', 'time-shift'])
        self.assertEqual(report['steps'][-1]['env']['CLOCK_INSTANTS'], '${{ needs.clock.outputs.instants }}')

    def test_instants_are_computed_in_one_job_only(self):
        wf = self.load()
        self.assertEqual(wf['jobs']['clock']['outputs'], {'instants': '${{ steps.pick.outputs.instants }}', 'matrix': '${{ steps.pick.outputs.matrix }}'})
        for job_id, job in wf['jobs'].items():
            computing = [step for step in job['steps'] if 'time_shift.py date' in str(step.get('run', '')) or 'time_shift.py matrix' in str(step.get('run', ''))]
            self.assertEqual(len(computing), 1 if job_id == 'clock' else 0, job_id)


if __name__ == '__main__':
    unittest.main()
