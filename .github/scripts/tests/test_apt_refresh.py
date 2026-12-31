import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / 'apt-refresh.sh'

# sudo and dpkg do nothing of their own, `timeout` cuts off a stalled command, and apt-get logs
# each call with the mirror listed first. STALL and FAIL name the calls (by number) that hang or fail.
FAKES = {
    'sudo': 'exec "$@"',
    'dpkg': 'echo amd64',
    'systemctl': 'echo "systemctl $*" >> "$CALLS"',
    'mkdir': 'exit 0',
    'install': 'cp "${@: -2:1}" "${@: -1}"',
    'tee': 'case "$1" in "$APT_DIR"/*) exec cat > "$1";; *) exec cat > /dev/null;; esac',
    'timeout': """shift; limit="$1"; shift
exec python3 -I - "$limit" "$@" <<'PY'
import subprocess, sys
try:
    sys.exit(subprocess.run(sys.argv[2:], timeout=float(sys.argv[1])).returncode)
except subprocess.TimeoutExpired:
    sys.exit(124)
PY""",
    'apt-get': """n=$(( $(cat "$COUNTER" 2>/dev/null || echo 0) + 1 )); echo $n > "$COUNTER"
echo "$* @ $(head -1 "$APT_DIR/apt-mirrors.txt" 2>/dev/null | cut -f1)" >> "$CALLS"
case " ${STALL:-} " in *" $n "*) exec sleep 30;; esac
case " ${FAIL:-} " in *" $n "*|*" all "*) exit 100;; esac
exit 0""",
}
AZURE = 'http://azure.archive.ubuntu.com/ubuntu/'
UBUNTU = 'http://archive.ubuntu.com/ubuntu/'
SECURITY = 'https://security.ubuntu.com/ubuntu/'
INSTALL = 'install -y --no-install-recommends'


class AptRefreshTest(unittest.TestCase):
    def run_script(self, *packages, **env):
        with tempfile.TemporaryDirectory() as folder:
            tmp = Path(folder)
            for name in ('bin', 'apt/apt.conf.d', 'apt/sources.list.d'):
                (tmp / name).mkdir(parents=True)
            for name, body in FAKES.items():
                fake = tmp / 'bin' / name
                fake.write_text(f'#!/usr/bin/env bash\n{body}\n')
                fake.chmod(0o755)
            mirrors = tmp / 'apt/apt-mirrors.txt'
            mirrors.write_text(f'# mirrors\n{AZURE}\tpriority:1\n{SECURITY}\ttype:index priority:2\n')
            calls = tmp / 'calls'
            calls.touch()
            result = subprocess.run(['bash', str(SCRIPT), *packages], capture_output=True, text=True, timeout=60, env={
                **os.environ, 'PATH': f'{tmp / "bin"}:{os.environ["PATH"]}', 'APT_DIR': str(tmp / 'apt'), 'CALLS': str(calls),
                'COUNTER': str(tmp / 'count'), 'APT_RETRY_DELAY': '0', 'APT_REFRESH_LIMIT': '1', 'APT_DOWNLOAD_LIMIT': '1', **env})
            return result, calls.read_text().splitlines(), mirrors.read_text().splitlines()

    def test_only_refreshes_when_no_package_is_named(self):
        result, calls, mirrors = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, [f'update --error-on=any @ {AZURE}'])
        self.assertEqual(mirrors, [f'{AZURE}\tpriority:1', f'{UBUNTU}\tpriority:2', f'{SECURITY}\ttype:index priority:3'])

    def test_downloads_then_installs_the_named_packages(self):
        result, calls, _ = self.run_script('one', 'two')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, [f'update --error-on=any @ {AZURE}', f'{INSTALL} --download-only one two @ {AZURE}',
                                 f'{INSTALL} one two @ {AZURE}'])

    def test_a_stalled_refresh_is_cut_off_and_the_next_mirror_goes_first(self):
        result, calls, mirrors = self.run_script('one', STALL='1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls[:2], [f'update --error-on=any @ {AZURE}', f'update --error-on=any @ {UBUNTU}'])
        self.assertEqual(mirrors, [f'{UBUNTU}\tpriority:1', f'{SECURITY}\ttype:index priority:2', f'{AZURE}\tpriority:3'])

    def test_a_stalled_package_download_is_cut_off_too(self):
        result, calls, _ = self.run_script('one', STALL='2')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call.split(' @ ')[1] for call in calls], [AZURE, AZURE, UBUNTU, UBUNTU, UBUNTU])

    def test_a_failed_install_fails_the_step(self):
        result, calls, _ = self.run_script('one', FAIL='3')
        self.assertEqual(result.returncode, 100)
        self.assertEqual(len(calls), 3)

    def test_gives_up_after_six_attempts_and_changes_dns_after_two(self):
        result, calls, _ = self.run_script('one', FAIL='all')
        self.assertEqual(result.returncode, 1)
        self.assertIn('could not be downloaded after 6 attempts', result.stdout)
        self.assertEqual(sum(call.startswith('update') for call in calls), 6)
        self.assertEqual(calls.index('systemctl restart systemd-resolved'), 2)


if __name__ == '__main__':
    unittest.main()
