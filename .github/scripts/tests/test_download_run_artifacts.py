import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / 'download-run-artifacts.sh'

# Fake gh serving the two REST calls the script makes. FAKE_ARTIFACTS names a JSON list of
# {id, name, expired, files}. The listing is split across pages the way `--paginate` prints
# it (one JSON document per page). A zip request streams that artifact's files as a zip.
FAKE_GH = '''#!/usr/bin/env bash
n=$(( $(cat "$COUNTER" 2>/dev/null || echo 0) + 1 )); echo $n > "$COUNTER"
echo "$*" >> "$CALLS"
[[ "$1" == "api" ]] || exit 64
[[ -n "${HANG_FIRST:-}" && $n -eq 1 ]] && sleep 30
[[ -n "${FAIL_ALWAYS:-}" ]] && exit 1
exec python3 -I - "$@" <<'PY'
import io, json, os, sys, zipfile
args = sys.argv[1:]
artifacts = json.load(open(os.environ['FAKE_ARTIFACTS']))
path = [a for a in args if a.startswith('repos/')][0]
if path.endswith('/zip'):
    wanted = int(path.split('/')[-2])
    artifact = next(a for a in artifacts if a['id'] == wanted)
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, 'w') as archive:
        for name, content in artifact['files'].items():
            archive.writestr(name, content)
    data = buffer.getvalue()
    sys.stdout.buffer.write(data[: len(data) // 2] if os.environ.get('CORRUPT_ZIP') else data)
else:
    assert '/runs/1/artifacts' in path, path
    rows = [{k: v for k, v in a.items() if k != 'files'} for a in artifacts]
    for start in range(0, max(len(rows), 1), 2):
        print(json.dumps({'total_count': len(rows), 'artifacts': rows[start:start + 2]}))
PY
'''


class DownloadRunArtifactsTest(unittest.TestCase):
    def run_script(self, tmp, artifacts, *args, timeout_s='5', extra_env=None, run_id='1'):
        bin_dir = tmp / 'bin'
        bin_dir.mkdir()
        gh = bin_dir / 'gh'
        gh.write_text(FAKE_GH)
        gh.chmod(gh.stat().st_mode | stat.S_IEXEC)
        listing = tmp / 'artifacts.json'
        listing.write_text(json.dumps(artifacts))
        env = {**os.environ, 'PATH': f'{bin_dir}:{os.environ["PATH"]}', 'GITHUB_RUN_ID': run_id,
               'GITHUB_REPOSITORY': 'o/r', 'ARTIFACT_DOWNLOAD_TIMEOUT': timeout_s,
               'ARTIFACT_DOWNLOAD_ATTEMPTS': '3', 'ARTIFACT_DOWNLOAD_RETRY_DELAY': '0', 'COUNTER': str(tmp / 'count'),
               'CALLS': str(tmp / 'calls'), 'FAKE_ARTIFACTS': str(listing), **(extra_env or {})}
        return subprocess.run(['bash', str(SCRIPT), *args], env=env, capture_output=True, text=True, timeout=60)

    @staticmethod
    def artifact(artifact_id, name, files, expired=False, created_at=None):
        row = {'id': artifact_id, 'name': name, 'expired': expired, 'files': files}
        if created_at:
            row['created_at'] = created_at
        return row

    def two_artifacts(self):
        return [self.artifact(11, 'a-1', {'shard-1.json': 'one'}), self.artifact(12, 'a-2', {'shard-2.json': 'two'})]

    def test_a_hung_attempt_is_killed_and_retried(self):
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            proc = self.run_script(tmp, self.two_artifacts(), 'a-*', str(tmp / 'out'),
                                   timeout_s='2', extra_env={'HANG_FIRST': '1'})
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            self.assertIn('attempt 2', proc.stdout)
            self.assertEqual((tmp / 'out' / 'a-1' / 'shard-1.json').read_text(), 'one')

    def test_merge_flattens_every_artifact_into_dest(self):
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            proc = self.run_script(tmp, self.two_artifacts(), 'a-*', str(tmp / 'out'), '--merge')
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(sorted(p.name for p in (tmp / 'out').iterdir()), ['shard-1.json', 'shard-2.json'])

    def test_only_artifacts_matching_the_pattern_are_downloaded(self):
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            artifacts = self.two_artifacts() + [self.artifact(13, 'other', {'x.json': 'x'})]
            proc = self.run_script(tmp, artifacts, 'a-*', str(tmp / 'out'))
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(sorted(p.name for p in (tmp / 'out').iterdir()), ['a-1', 'a-2'])

    def test_full_rerun_keeps_only_the_newest_attempt_per_name(self):
        # Attempt 1 failed both groups; attempt 3 passed both. Only attempt 3 may reach dest.
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            artifacts = [
                self.artifact(30, 'g-1', {'shard-1.json': 'attempt3-pass'}),
                self.artifact(10, 'g-1', {'shard-1.json': 'attempt1-FAIL'}),
                self.artifact(20, 'g-1', {'shard-1.json': 'attempt2-FAIL'}),
                self.artifact(31, 'g-2', {'shard-2.json': 'attempt3-pass'}),
                self.artifact(11, 'g-2', {'shard-2.json': 'attempt1-FAIL'}),
            ]
            proc = self.run_script(tmp, artifacts, 'g-*', str(tmp / 'out'), '--merge')
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            self.assertEqual((tmp / 'out' / 'shard-1.json').read_text(), 'attempt3-pass')
            self.assertEqual((tmp / 'out' / 'shard-2.json').read_text(), 'attempt3-pass')

    def test_partial_rerun_keeps_the_earlier_artifact_of_a_job_that_did_not_rerun(self):
        # "Re-run failed jobs": group 1 passed in attempt 1 and stayed; group 2 reran in attempt 2.
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            artifacts = [
                self.artifact(10, 'g-1', {'shard-1.json': 'attempt1-pass'}),
                self.artifact(11, 'g-2', {'shard-2.json': 'attempt1-FAIL'}),
                self.artifact(20, 'g-2', {'shard-2.json': 'attempt2-pass'}),
            ]
            proc = self.run_script(tmp, artifacts, 'g-*', str(tmp / 'out'))
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            self.assertEqual((tmp / 'out' / 'g-1' / 'shard-1.json').read_text(), 'attempt1-pass')
            self.assertEqual((tmp / 'out' / 'g-2' / 'shard-2.json').read_text(), 'attempt2-pass')

    def test_partial_rerun_trusts_created_at_over_a_lower_id(self):
        # Seen on run 47812363613: the rerun's group-2 artifact got a LOWER id than attempt 1's.
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            artifacts = [
                self.artifact(16058251006, 'g-1', {'shard-1.json': 'attempt1-pass'}, created_at='2026-12-07T11:59:21Z'),
                self.artifact(16057851066, 'g-2', {'shard-2.json': 'attempt1-FAIL'}, created_at='2026-12-07T11:58:14Z'),
                self.artifact(16057384737, 'g-2', {'shard-2.json': 'attempt2-pass'}, created_at='2026-12-07T12:20:03Z'),
            ]
            proc = self.run_script(tmp, artifacts, 'g-*', str(tmp / 'out'), '--merge')
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            self.assertEqual((tmp / 'out' / 'shard-1.json').read_text(), 'attempt1-pass')
            self.assertEqual((tmp / 'out' / 'shard-2.json').read_text(), 'attempt2-pass')

    def test_expired_artifacts_are_ignored(self):
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            artifacts = [
                self.artifact(10, 'g-1', {'shard-1.json': 'older-live'}),
                self.artifact(20, 'g-1', {'shard-1.json': 'newer-expired'}, expired=True),
            ]
            proc = self.run_script(tmp, artifacts, 'g-*', str(tmp / 'out'), '--merge')
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            self.assertEqual((tmp / 'out' / 'shard-1.json').read_text(), 'older-live')

    def test_artifact_run_id_reads_another_runs_artifacts_and_must_be_numeric(self):
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            proc = self.run_script(tmp, self.two_artifacts(), 'a-*', str(tmp / 'out'), extra_env={'ARTIFACT_RUN_ID': '1'}, run_id='99')
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            self.assertIn('/runs/1/artifacts', (tmp / 'calls').read_text())

        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            bad = self.run_script(tmp, self.two_artifacts(), 'a-*', str(tmp / 'out'), extra_env={'ARTIFACT_RUN_ID': '1/../2'})
            self.assertEqual(bad.returncode, 2, bad.stderr + bad.stdout)

    def test_a_corrupt_zip_fails_the_attempt_instead_of_passing_partial_files(self):
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            proc = self.run_script(tmp, self.two_artifacts(), 'a-*', str(tmp / 'out'), extra_env={'CORRUPT_ZIP': '1'})
            self.assertEqual(proc.returncode, 1)
            self.assertFalse((tmp / 'out').exists())

    def test_fails_closed_when_no_artifact_matches(self):
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            proc = self.run_script(tmp, [self.artifact(10, 'other', {'x': 'x'})], 'a-*', str(tmp / 'out'))
            self.assertEqual(proc.returncode, 1)
            self.assertIn('after 3 attempts', proc.stdout)
            self.assertFalse((tmp / 'out').exists())

    def test_fails_closed_after_every_attempt_fails(self):
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            proc = self.run_script(tmp, self.two_artifacts(), 'a-*', str(tmp / 'out'),
                                   extra_env={'FAIL_ALWAYS': '1'})
            self.assertEqual(proc.returncode, 1)
            self.assertIn('after 3 attempts', proc.stdout)
            self.assertFalse((tmp / 'out').exists())


if __name__ == '__main__':
    unittest.main()
