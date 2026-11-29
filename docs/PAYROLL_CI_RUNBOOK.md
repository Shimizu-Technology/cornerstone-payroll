# Payroll CI runner

Payroll CI can run on one x64 GitHub Actions runner named `asus-payroll-01`
with labels `self-hosted`, `linux`, `x64`, and `payroll`. GitHub-hosted
runners remain the default. Register the ASUS runner only while this repo is
private and access is limited to trusted collaborators. Anyone who can cause
arbitrary workflow code to run can execute it on the machine.

The runner uses the `runner` Linux account in the `PayrollCI` Ubuntu 24.04 WSL2
distribution on `asus-media`. Its rootless Docker daemon is dedicated to CI.
Keep Docker Engine at 29.5 or newer so the ZAP container can reach WSL loopback
in host network mode.
WSL2 shares the ASUS's 6 GB memory cap with the on-demand `Ubuntu` distribution.
One registered runner allows one job at a time. Test databases bind to WSL
loopback. Windows drive automount and Windows executable interop are disabled
in `PayrollCI`.

The Windows scheduled task `PayrollActionsWSL` keeps the dedicated distribution
alive. Within it, the user units `docker.service` and
`payroll-actions.service` start at boot. Ruby and Node use
`/opt/hostedtoolcache`. Admins install `libvips-tools`, `postgresql-client`,
`lsof`, `jq`, `build-essential`, `libpq-dev`, `libyaml-dev`, and Playwright's
Ubuntu libraries in `PayrollCI`. Jobs install the pinned browser binaries.
After a Playwright version change, run `playwright install-deps chromium webkit`
as root in `PayrollCI` using the trusted Playwright package at the lockfile
version. Staging publishing builds `linux/arm64` through BuildKit emulation on
the ASUS. Verify that both staging images build for ARM64 before cutover.

## Activate or re-register

From an admin workstation with `gh` and the `asus-media` SSH alias, run the
following after the repository goes private. The registration token goes
directly from GitHub to the runner over SSH.

```bash
(
  set -euo pipefail
  repo=Shimizu-Technology/cornerstone-payroll
  [[ "$(gh api "repos/$repo" --jq .visibility)" == private ]]
  gh api -X POST "repos/$repo/actions/runners/registration-token" --jq .token |
    ssh -T asus-media 'wsl.exe -d PayrollCI -u runner --exec /usr/local/bin/payroll-actions-register'
)
```

Start the keepalive task, then verify the runner is online before routing jobs
to it. Drain and unregister an old registration before re-registering.

```bash
ssh asus-media 'schtasks.exe /Change /TN PayrollActionsWSL /ENABLE'
ssh asus-media 'schtasks.exe /Run /TN PayrollActionsWSL'
ssh asus-media 'wsl.exe -d PayrollCI -u runner --exec /usr/local/bin/payroll-actions-service restart'
gh api repos/Shimizu-Technology/cornerstone-payroll/actions/runners \
  --jq '.runners[] | {name,status,busy,labels:[.labels[].name]}'
```

Once the runner reports `online`, start fresh runs from the migration branch.

```bash
repo=Shimizu-Technology/cornerstone-payroll
branch=ci/payroll-asus-runner
gh variable set PAYROLL_CI_RUNNER --repo "$repo" --body asus
gh workflow run quality.yml --repo "$repo" --ref "$branch"
gh workflow run security-zap-baseline.yml --repo "$repo" --ref "$branch"
```

Confirm the job details name `asus-payroll-01`. Verify connected
certification with a qualifying exact pair, and confirm the staged ARM images
on the next authorized staging publish. Compare the Quality run's elapsed time
and individual job times. Its jobs share one slot on the ASUS.

## Inspect and restart

```bash
ssh asus-media 'schtasks.exe /Query /TN PayrollActionsWSL /V /FO LIST'
ssh asus-media 'wsl.exe -d PayrollCI -u runner --exec /usr/local/bin/payroll-actions-service status'
ssh asus-media 'wsl.exe -d PayrollCI -u runner --exec /usr/local/bin/payroll-actions-service restart'
```

Check `busy` before restarting. If the Windows task is down, run it with the
command above. If WSL reports `HCS/ERROR_NO_SYSTEM_RESOURCES`, use the hosted
fallback and check the Windows nonpaged pool. Coordinate any Windows reboot
with the media owner.

## Fall back or remove

Set `PAYROLL_CI_RUNNER` to `hosted` and start fresh runs. Ubuntu 24.04 x64
handles the checks and native Ubuntu 24.04 ARM handles staging publishing.
Cancel any obsolete runs that are queued for the ASUS. GitHub-hosted minutes
count against the private repository's allowance.

```bash
gh variable set PAYROLL_CI_RUNNER --repo Shimizu-Technology/cornerstone-payroll --body hosted
```

To unregister, switch CI to the hosted fallback and wait for the active ASUS
job to finish. The removal token goes directly from GitHub to the runner.

```bash
(
  set -euo pipefail
  repo=Shimizu-Technology/cornerstone-payroll
  gh api -X POST "repos/$repo/actions/runners/remove-token" --jq .token |
    ssh -T asus-media 'wsl.exe -d PayrollCI -u runner --exec /usr/local/bin/payroll-actions-register remove'
)
```

For permanent retirement, disable and end the `PayrollActionsWSL` task,
then terminate only `PayrollCI`. The original `Ubuntu` distribution remains
available to `asus-test`.

```bash
ssh asus-media 'schtasks.exe /Change /TN PayrollActionsWSL /DISABLE'
ssh asus-media 'schtasks.exe /End /TN PayrollActionsWSL'
ssh asus-media 'wsl.exe --terminate PayrollCI'
```

`wsl.exe --unregister PayrollCI` permanently erases that distribution's
runner configuration, images and caches. For routine disk maintenance,
review the dedicated rootless daemon's usage with `docker system df` and
remove specific unused images or old browser versions after draining CI.

## Main merge audit

Every push to `main` checks the pushed range against GitHub's merged PR records.
A failed **Main merge audit** run lists unassociated commit SHAs. GitHub can
leave rewritten commits from a multi-commit rebase merge unassociated. Use
merge or squash for reliable attribution, and check the PR record if a rebase
merge raises an alert. This runs after a push, so it cannot prevent the push
or protect itself from edits in that push.
