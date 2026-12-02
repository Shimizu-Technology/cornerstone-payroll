import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / 'download-run-artifacts.sh'


class DownloadRunArtifactsTest(unittest.TestCase):
    def run_script(self, tmp, fake_gh, *args, timeout_s='2'):
        bin_dir = tmp / 'bin'
        bin_dir.mkdir()
        gh = bin_dir / 'gh'
        gh.write_text(fake_gh)
        gh.chmod(gh.stat().st_mode | stat.S_IEXEC)
        env = {**os.environ, 'PATH': f'{bin_dir}:{os.environ["PATH"]}', 'GITHUB_RUN_ID': '1',
               'GITHUB_REPOSITORY': 'o/r', 'ARTIFACT_DOWNLOAD_TIMEOUT': timeout_s,
               'ARTIFACT_DOWNLOAD_ATTEMPTS': '3', 'COUNTER': str(tmp / 'count')}
        return subprocess.run(['bash', str(SCRIPT), *args], env=env, capture_output=True, text=True, timeout=60)

    # Fake gh: writes two artifacts into --dir; hangs on the first call when HANG_FIRST is set.
    FAKE = '''#!/usr/bin/env bash
n=$(( $(cat "$COUNTER" 2>/dev/null || echo 0) + 1 )); echo $n > "$COUNTER"
while [[ $# -gt 0 ]]; do [[ "$1" == "--dir" ]] && dir="$2"; shift; done
mkdir -p "$dir/a-1" "$dir/a-2"; echo one > "$dir/a-1/shard-1.json"; echo two > "$dir/a-2/shard-2.json"
{hang}
'''

    def test_a_hung_attempt_is_killed_and_retried(self):
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            fake = self.FAKE.replace('{hang}', '[[ $n -eq 1 ]] && sleep 30; exit 0')
            proc = self.run_script(tmp, fake, 'a-*', str(tmp / 'out'))
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            self.assertIn('attempt 2', proc.stdout)
            self.assertEqual((tmp / 'out' / 'a-1' / 'shard-1.json').read_text(), 'one\n')

    def test_merge_flattens_every_artifact_into_dest(self):
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            proc = self.run_script(tmp, self.FAKE.replace('{hang}', 'exit 0'), 'a-*', str(tmp / 'out'), '--merge')
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(sorted(p.name for p in (tmp / 'out').iterdir()), ['shard-1.json', 'shard-2.json'])

    def test_fails_closed_after_every_attempt_fails(self):
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            proc = self.run_script(tmp, '#!/usr/bin/env bash\nexit 1\n', 'a-*', str(tmp / 'out'))
            self.assertEqual(proc.returncode, 1)
            self.assertIn('after 3 attempts', proc.stdout)
            self.assertFalse((tmp / 'out').exists())


if __name__ == '__main__':
    unittest.main()
