import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time
import unittest


class QualityWorkersTest(unittest.TestCase):
    def run_workers(self, fail_shard, hold_shard='none', group=1, groups=1, workers=3):
        script = Path(__file__).resolve().parents[1] / 'quality-rspec-workers.sh'
        first_shard = (group - 1) * workers + 1
        expected_shards = [str(s) for s in range(first_shard, first_shard + workers)]
        total_shards = groups * workers

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            api_dir = root / 'api'
            api_dir.mkdir()
            commands = root / 'bin'
            commands.mkdir()

            psql = commands / 'psql'
            psql.write_text('''#!/bin/sh
echo "psql $*" >> "$MARKERS/calls.log"
case "$*" in
  *current_setting*) echo "fsync=off synchronous_commit=off full_page_writes=off autovacuum=off" ;;
esac
''')
            psql.chmod(0o755)

            createdb = commands / 'createdb'
            createdb.write_text('''#!/bin/sh
echo "createdb $*" >> "$MARKERS/calls.log"
''')
            createdb.chmod(0o755)

            bundle = commands / 'bundle'
            bundle.write_text('''#!/bin/sh
test "$DATABASE_URL" = "$TEST_DATABASE_URL" || exit 20
case "$DATABASE_URL" in */cornerstone_payroll_ci_template) ;; *) exit 21;; esac
test -n "$TEST_STORAGE_ROOT" || exit 22
echo "bundle $*" >> "$MARKERS/calls.log"
''')
            bundle.chmod(0o755)

            worker = commands / 'python3'
            worker.write_text('''#!/bin/sh
mode=$2
if [ "$mode" = "inventory" ]; then
  test "$DATABASE_URL" = "$TEST_DATABASE_URL" || exit 30
  case "$DATABASE_URL" in */cornerstone_payroll_ci_template) ;; *) exit 31;; esac
  echo "inventory $*" >> "$MARKERS/calls.log"
  exit 0
fi
if [ "$mode" != "run" ]; then
  exit 32
fi
shard=""
count=""
inventory=""
prev=""
for arg in "$@"; do
  case "$prev" in
    --shard) shard="$arg" ;;
    --count) count="$arg" ;;
    --inventory) inventory="$arg" ;;
  esac
  prev="$arg"
done
test "$DATABASE_URL" = "$TEST_DATABASE_URL" || exit 20
case "$DATABASE_URL" in */cornerstone_payroll_ci_"$shard"_test) ;; *) exit 21;; esac
test -n "$TEST_STORAGE_ROOT" || exit 22
test "$count" = "$EXPECTED_TOTAL" || exit 24
test "$inventory" = "../tmp/quality-rspec/results/inventory-group-${RSPEC_GROUP}.json" || exit 25
touch "$MARKERS/start-$shard"
# A sequential implementation deadlocks here and fails the timeout.
for attempt in 1 2 3 4 5 6 7 8 9 10; do
  all_started=1
  for expected in $EXPECTED_SHARDS; do
    if [ ! -f "$MARKERS/start-$expected" ]; then all_started=0; fi
  done
  if [ "$all_started" = "1" ]; then
    # The held shard keeps running until the test releases it.
    if [ "$shard" = "$HOLD_SHARD" ]; then
      while [ ! -f "$MARKERS/release" ]; do sleep 0.05; done
    fi
    touch "$MARKERS/done-$shard"
    test "$shard" != "$FAIL_SHARD"
    exit $?
  fi
  sleep 0.1
done
exit 23
''')
            worker.chmod(0o755)

            # Log to a file, not pipes: background workers inherit the parent's
            # pipes, so pipe completion would not prove the parent waited.
            log = root / 'parent.log'
            with open(log, 'w') as output:
                parent = subprocess.Popen(
                    ['bash', '-x', str(script)],
                    cwd=api_dir,
                    env={
                        **os.environ,
                        'PATH': f'{commands}:/usr/bin:/bin',
                        'MARKERS': temp,
                        'FAIL_SHARD': fail_shard,
                        'HOLD_SHARD': hold_shard,
                        'RSPEC_GROUP': str(group),
                        'RSPEC_GROUPS': str(groups),
                        'RSPEC_WORKERS': str(workers),
                        'EXPECTED_SHARDS': ' '.join(expected_shards),
                        'EXPECTED_TOTAL': str(total_shards),
                    },
                    stdout=output,
                    stderr=subprocess.STDOUT,
                )
                try:
                    if hold_shard != 'none':
                        # The xtrace shows each `wait` as the parent reaches it, so the
                        # third one proves it handled the failed shard and is now
                        # blocked on the held shard. Exiting first fails the test.
                        deadline = time.monotonic() + 10
                        while len(re.findall(r'^\++ wait \d+$', log.read_text(), re.M)) < workers:
                            self.assertIsNone(parent.poll(), log.read_text())
                            self.assertLess(time.monotonic(), deadline, log.read_text())
                            time.sleep(0.05)
                        self.assertIsNone(parent.poll(), log.read_text())
                        (root / 'release').touch()
                    returncode = parent.wait(timeout=10)
                finally:
                    if parent.poll() is None:
                        parent.kill()

            calls = (root / 'calls.log').read_text().splitlines()
            # Schema load and dry-run inventory happen once per runner group.
            self.assertEqual([c for c in calls if c.startswith('bundle ')], ['bundle exec rails db:schema:load db:integrity'])
            inventory_calls = [c for c in calls if c.startswith('inventory ')]
            self.assertEqual(len(inventory_calls), 1, calls)
            self.assertIn(f'inventory-group-{group}.json', inventory_calls[0])

            # Template DB is created once, then cloned once per worker shard.
            createdb_calls = [c for c in calls if c.startswith('createdb ')]
            self.assertEqual(len(createdb_calls), 1 + workers, createdb_calls)
            self.assertIn('cornerstone_payroll_ci_template', createdb_calls[0])
            self.assertNotIn('--template', createdb_calls[0])
            for idx, shard in enumerate(expected_shards, start=1):
                self.assertIn('--template cornerstone_payroll_ci_template', createdb_calls[idx])
                self.assertIn(f'cornerstone_payroll_ci_{shard}_test', createdb_calls[idx])

            # Postgres durability settings are tuned before schema load.
            psql_calls = [c for c in calls if c.startswith('psql ')]
            self.assertTrue(any('fsync = off' in c and 'synchronous_commit = off' in c and 'full_page_writes = off' in c and 'autovacuum = off' in c and 'pg_reload_conf()' in c for c in psql_calls), psql_calls)

            self.assertEqual(
                sorted(p.name for p in root.glob('done-*')),
                sorted(f'done-{s}' for s in expected_shards),
                log.read_text(),
            )
            return returncode

    def test_workers_overlap_and_all_complete(self):
        self.assertEqual(self.run_workers('none'), 0)

    def test_second_runner_group_runs_shards_four_to_six_of_six(self):
        self.assertEqual(self.run_workers('none', group=2, groups=2, workers=3), 0)

    def test_four_workers_per_group_each_get_their_own_database(self):
        # The script supports any worker count: shards 1-4 and 5-8 of 8, one database each.
        for group in (1, 2):
            with self.subTest(group=group):
                self.assertEqual(self.run_workers('none', group=group, groups=2, workers=4), 0)

    def test_worker_failure_fails_job_but_waits_for_other_workers(self):
        self.assertNotEqual(self.run_workers('2', hold_shard='3'), 0)

    def test_invalid_group_configuration_fails_fast(self):
        script = Path(__file__).resolve().parents[1] / 'quality-rspec-workers.sh'
        for bad_env in (
            {'RSPEC_GROUP': '0', 'RSPEC_GROUPS': '2', 'RSPEC_WORKERS': '3'},
            {'RSPEC_GROUP': '3', 'RSPEC_GROUPS': '2', 'RSPEC_WORKERS': '3'},
            {'RSPEC_GROUP': 'abc', 'RSPEC_GROUPS': '2', 'RSPEC_WORKERS': '3'},
        ):
            with self.subTest(bad_env=bad_env):
                res = subprocess.run(
                    ['bash', str(script)],
                    env={**os.environ, **bad_env},
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(res.returncode, 0)


class QualityPostgresTuningTest(unittest.TestCase):
    """The workers script must prove the asynchronous pg_reload_conf() took effect."""

    def run_script(self, applied_after, hang=False, extra_env=None, link_timeout=False):
        script = Path(__file__).resolve().parents[1] / 'quality-rspec-workers.sh'
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            api_dir = root / 'api'
            api_dir.mkdir()
            commands = root / 'bin'
            commands.mkdir()
            # The settings read "on" until the Nth poll, or forever when applied_after is None.
            psql = commands / 'psql'
            psql.write_text('''#!/bin/sh
echo "psql $*" >> "$MARKERS/calls.log"
echo "connect=$PGCONNECT_TIMEOUT options=$PGOPTIONS" >> "$MARKERS/psql-env.log"
case "$*" in
  *current_setting*)
    # A wedged server: the connection is open but no statement ever answers.
    if [ -n "$HANG" ]; then exec sleep 300; fi
    echo poll >> "$MARKERS/polls.log"
    polls=$(wc -l < "$MARKERS/polls.log")
    if [ -n "$APPLIED_AFTER" ] && [ "$polls" -ge "$APPLIED_AFTER" ]; then
      echo "fsync=off synchronous_commit=off full_page_writes=off autovacuum=off"
    else
      echo "fsync=on synchronous_commit=off full_page_writes=off autovacuum=on"
    fi
    ;;
esac
''')
            psql.chmod(0o755)
            for name in ('createdb', 'bundle', 'python3'):
                stub = commands / name
                stub.write_text(f'#!/bin/sh\necho "{name} $*" >> "$MARKERS/calls.log"\n')
                stub.chmod(0o755)
            if link_timeout:
                (commands / 'timeout').symlink_to(shutil.which('timeout'))
            started = time.monotonic()
            result = subprocess.run(
                ['bash', str(script)],
                cwd=api_dir,
                env={
                    **os.environ,
                    'PATH': f'{commands}:/usr/bin:/bin',
                    'MARKERS': temp,
                    'APPLIED_AFTER': '' if applied_after is None else str(applied_after),
                    'HANG': '1' if hang else '',
                    'PG_TUNING_ATTEMPTS': '5',
                    'PG_TUNING_INTERVAL': '0.01',
                    'RSPEC_WORKERS': '1',
                    **(extra_env or {}),
                },
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.elapsed = time.monotonic() - started
            calls = (root / 'calls.log').read_text().splitlines()
            self.psql_env = (root / 'psql-env.log').read_text().splitlines()
            return result, calls

    def test_polls_until_every_setting_reads_off_before_loading_template(self):
        result, calls = self.run_script(applied_after=3)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertIn('CI Postgres settings: fsync=off synchronous_commit=off full_page_writes=off autovacuum=off', result.stdout)
        first_createdb = next(i for i, call in enumerate(calls) if call.startswith('createdb '))
        polls = [i for i, call in enumerate(calls) if 'current_setting' in call]
        self.assertEqual(len(polls), 3, calls)
        self.assertLess(max(polls), first_createdb)

    def test_fails_before_loading_template_when_tuning_never_applies(self):
        result, calls = self.run_script(applied_after=None)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('CI Postgres tuning did not apply', result.stderr)
        self.assertIn('fsync=on', result.stderr)
        self.assertEqual([call for call in calls if call.startswith(('createdb ', 'bundle ', 'python3 '))], [])

    def test_every_psql_probe_has_a_connect_and_a_statement_timeout(self):
        result, _ = self.run_script(applied_after=1)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertGreaterEqual(len(self.psql_env), 3)
        for line in self.psql_env:
            self.assertRegex(line, r'^connect=\d+ options=.*-c statement_timeout=\d+$')

    def test_a_hung_postgres_probe_fails_with_the_diagnostic_inside_the_poll_deadline(self):
        if shutil.which('timeout') is None:
            self.skipTest('GNU timeout is not installed')
        result, calls = self.run_script(
            applied_after=None, hang=True, link_timeout=True,
            extra_env={'PG_TUNING_TIMEOUT': '3', 'PG_PROBE_TIMEOUT': '1', 'PG_TUNING_ATTEMPTS': '1000'},
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('CI Postgres tuning did not apply within 3s', result.stderr)
        self.assertLess(self.elapsed, 10)
        self.assertEqual([call for call in calls if call.startswith(('createdb ', 'bundle ', 'python3 '))], [])

    def test_the_probe_limit_never_outlasts_the_remaining_poll_deadline(self):
        # A 1s deadline caps a 5s per-probe limit, so the statement timeout is at most 1000 ms.
        result, _ = self.run_script(applied_after=None, extra_env={'PG_TUNING_TIMEOUT': '1', 'PG_TUNING_INTERVAL': '0.2'})
        self.assertNotEqual(result.returncode, 0)
        limits = [int(re.search(r'statement_timeout=(\d+)', line).group(1)) for line in self.psql_env[1:]]
        self.assertTrue(limits and all(limit <= 1000 for limit in limits), limits)
