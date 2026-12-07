import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('quality_rspec', Path(__file__).parents[1] / 'quality_rspec.py')
quality = importlib.util.module_from_spec(spec)
spec.loader.exec_module(quality)


class QualityRspecTest(unittest.TestCase):
    def test_partition_is_exhaustive_deterministic_and_balanced(self):
        files = ['a', 'b', 'c', 'd', 'e', 'new']
        timings = dict(zip(files[:-1], [8, 7, 6, 5, 4]))
        groups = quality.partition(files, 3, timings)
        self.assertEqual(sorted(sum(groups, [])), sorted(files))
        self.assertEqual(groups, quality.partition(list(reversed(files)), 3, timings))
        self.assertEqual(sorted(sum(timings.get(f, 6) for f in g) for g in groups), [12, 12, 12])

    def test_partition_six_shards_is_exhaustive_deterministic_and_balanced(self):
        files = [f'spec/file_{n:02d}_spec.rb' for n in range(12)]
        timings = {file: float(12 - idx) for idx, file in enumerate(files)}
        groups = quality.partition(files, 6, timings)
        self.assertEqual(len(groups), 6)
        self.assertEqual(sorted(sum(groups, [])), sorted(files))
        self.assertEqual(groups, quality.partition(list(reversed(files)), 6, timings))
        # Each of the 6 shards gets one heavy + one light file summing to 13.0.
        self.assertEqual([sum(timings[f] for f in g) for g in groups], [13.0] * 6)

    def test_cold_partition_includes_every_file_once(self):
        with tempfile.TemporaryDirectory() as temp:
            files = []
            for n in range(7):
                path = Path(temp) / str(n)
                path.write_text('x' * (n + 1))
                files.append(str(path))
            self.assertEqual(sorted(sum(quality.partition(files, 3, {}), [])), sorted(files))
            self.assertEqual(sorted(sum(quality.partition(files, 6, {}), [])), sorted(files))

    def reports(self, directory, actual, groups=None):
        count = len(actual)
        expected = [{'id': f'spec/a_spec.rb[1:{n}]'} for n in range(1, count + 1)]
        if groups is None:
            for n in range(1, count + 1):
                (directory / f'inventory-{n}.json').write_text(json.dumps({'examples': expected}))
        else:
            for g in range(1, groups + 1):
                (directory / f'inventory-group-{g}.json').write_text(json.dumps({'examples': expected}))
        for n in range(1, count + 1):
            examples = [{'id': item, 'file_path': './spec/a_spec.rb', 'run_time': 1} for item in actual[n - 1]]
            (directory / f'shard-{n}.json').write_text(json.dumps({'examples': examples, 'summary': {'failure_count': 0, 'pending_count': 0}}))

    def test_coverage_accepts_exact_partition_and_records_timings(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            self.reports(directory, [[f'spec/a_spec.rb[1:{n}]'] for n in range(1, 4)])
            quality.verify(directory, 3)
            self.assertEqual(json.loads((directory / 'timings.json').read_text()), {'spec/a_spec.rb': 3})

    def test_coverage_six_shards_two_groups_enforces_exact_once_and_group_inventories(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            self.reports(directory, [[f'spec/a_spec.rb[1:{n}]'] for n in range(1, 7)], groups=2)
            quality.verify(directory, 6, groups=2)
            self.assertEqual(json.loads((directory / 'timings.json').read_text()), {'spec/a_spec.rb': 6})

        for problem in ('missing_group_inventory', 'group_inventory_drift', 'missing_example', 'duplicate_across_groups', 'shard_failure', 'hook_error'):
            with self.subTest(problem=problem), tempfile.TemporaryDirectory() as temp:
                directory = Path(temp)
                actual = [[f'spec/a_spec.rb[1:{n}]'] for n in range(1, 7)]
                if problem == 'missing_example':
                    actual[4] = []
                if problem == 'duplicate_across_groups':
                    actual[3] = actual[0]
                self.reports(directory, actual, groups=2)
                if problem == 'missing_group_inventory':
                    (directory / 'inventory-group-2.json').unlink()
                if problem == 'group_inventory_drift':
                    (directory / 'inventory-group-2.json').write_text(json.dumps({'examples': [{'id': 'spec/a_spec.rb[1:1]'}]}))
                if problem == 'shard_failure':
                    path = directory / 'shard-5.json'
                    report = json.loads(path.read_text())
                    report['summary']['failure_count'] = 1
                    path.write_text(json.dumps(report))
                if problem == 'hook_error':
                    path = directory / 'shard-6.json'
                    report = json.loads(path.read_text())
                    report['summary']['errors_outside_of_examples_count'] = 1
                    path.write_text(json.dumps(report))
                with self.assertRaises((ValueError, FileNotFoundError)):
                    quality.verify(directory, 6, groups=2)

    def test_run_reuses_shared_inventory_without_running_dry_run(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp) / 'results'
            directory.mkdir()
            inventory_path = directory / 'inventory-group-2.json'
            examples = [
                {'id': f'spec/file_{n}_spec.rb[1:1]', 'file_path': f'./spec/file_{n}_spec.rb'}
                for n in range(1, 7)
            ]
            inventory_path.write_text(json.dumps({'examples': examples}))
            timings_path = Path(temp) / 'timings.json'
            timings_path.write_text(json.dumps({f'spec/file_{n}_spec.rb': float(n) for n in range(1, 7)}))

            env = {
                'RAILS_ENV': 'test',
                'DATABASE_URL': 'postgres://postgres:postgres@127.0.0.1:5432/cornerstone_payroll_ci_4_test',
                'TEST_DATABASE_URL': 'postgres://postgres:postgres@127.0.0.1:5432/cornerstone_payroll_ci_4_test',
            }
            with patch.dict('os.environ', env), patch.object(quality.subprocess, 'run') as command:
                quality.run(4, 6, directory, timings_path, inventory_path=inventory_path)
            # Only the shard execution runs; --dry-run is skipped when --inventory is provided.
            command.assert_called_once()
            argv = command.call_args[0][0]
            self.assertNotIn('--dry-run', argv)
            self.assertEqual(argv[:3], ['bundle', 'exec', 'rspec'])
            self.assertIn(str(directory / 'shard-4.json'), argv)
            assigned = json.loads((directory / 'files-4.json').read_text())
            self.assertEqual(len(assigned), 1)
            self.assertFalse((directory / 'inventory-4.json').exists())

    def test_collect_inventory_checks_disposable_db_and_validates_output(self):
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / 'inventory-group-1.json'
            bad_env = {
                'RAILS_ENV': 'test',
                'DATABASE_URL': 'postgres://postgres:postgres@127.0.0.1:5432/cornerstone_payroll_development',
                'TEST_DATABASE_URL': 'postgres://postgres:postgres@127.0.0.1:5432/cornerstone_payroll_development',
            }
            with patch.dict('os.environ', bad_env), patch.object(quality.subprocess, 'run') as command:
                with self.assertRaises(ValueError):
                    quality.collect_inventory(out)
                command.assert_not_called()

            good_env = {
                'RAILS_ENV': 'test',
                'DATABASE_URL': 'postgres://postgres:postgres@127.0.0.1:5432/cornerstone_payroll_ci_template',
                'TEST_DATABASE_URL': 'postgres://postgres:postgres@127.0.0.1:5432/cornerstone_payroll_ci_template',
            }

            def fake_dry_run(argv, check=True):
                Path(argv[argv.index('--out') + 1]).write_text(
                    json.dumps({'examples': [{'id': 'spec/a_spec.rb[1:1]', 'file_path': './spec/a_spec.rb'}]})
                )

            with patch.dict('os.environ', good_env), patch.object(quality.subprocess, 'run', side_effect=fake_dry_run) as command:
                collected = quality.collect_inventory(out)
            command.assert_called_once()
            self.assertIn('--dry-run', command.call_args[0][0])
            self.assertEqual(len(collected['examples']), 1)

    def test_coverage_rejects_suite_hook_errors_with_zero_example_failures(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            self.reports(directory, [[f'spec/a_spec.rb[1:{n}]'] for n in range(1, 4)])
            path = directory / 'shard-1.json'
            report = json.loads(path.read_text())
            report['summary']['errors_outside_of_examples_count'] = 1
            path.write_text(json.dumps(report))
            with self.assertRaisesRegex(ValueError, 'RSpec reported failures'):
                quality.verify(directory, 3)
            self.assertFalse((directory / 'timings.json').exists())

    def test_coverage_rejects_missing_duplicate_inventory_drift_and_failures(self):
        for problem in ('missing', 'duplicate', 'inventory', 'failure'):
            with self.subTest(problem=problem), tempfile.TemporaryDirectory() as temp:
                directory = Path(temp)
                actual = [[f'spec/a_spec.rb[1:{n}]'] for n in range(1, 4)]
                if problem == 'missing':
                    actual[1] = []
                if problem == 'duplicate':
                    actual[1] = actual[0]
                self.reports(directory, actual)
                if problem == 'inventory':
                    (directory / 'inventory-2.json').write_text('{"examples": []}')
                if problem == 'failure':
                    path = directory / 'shard-1.json'
                    report = json.loads(path.read_text())
                    report['summary']['failure_count'] = 1
                    path.write_text(json.dumps(report))
                with self.assertRaises(ValueError):
                    quality.verify(directory, 3)

    def test_unsafe_database_fails_before_invoking_rails(self):
        with patch.dict('os.environ', {'RAILS_ENV': 'test', 'DATABASE_URL': 'postgres://127.0.0.1/api_development', 'TEST_DATABASE_URL': 'postgres://127.0.0.1/cornerstone_payroll_ci_1'}), patch.object(quality.subprocess, 'run') as command:
            with self.assertRaises(ValueError):
                quality.run(1, 3, Path('/unused'), Path('/unused'))
            command.assert_not_called()

    def test_check_timings_accepts_measured_seconds_and_rejects_anything_that_skews_partitions(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'timings.json'
            path.write_text(json.dumps({'spec/models/a_spec.rb': 12.5, 'spec/b_spec.rb': 0}))
            quality.check_timings(path)
            for bad in ({}, [], {'spec/a_spec.rb': -1}, {'spec/a_spec.rb': 'slow'}, {'spec/a_spec.rb': True},
                        {'spec/a_spec.rb': None}, {'../evil.sh': 1}):
                path.write_text(json.dumps(bad))
                with self.subTest(bad=bad), self.assertRaises(ValueError):
                    quality.check_timings(path)
            path.write_text('{"spec/a_spec.rb": NaN}')
            with self.assertRaises(ValueError):
                quality.check_timings(path)


if __name__ == '__main__':
    unittest.main()
