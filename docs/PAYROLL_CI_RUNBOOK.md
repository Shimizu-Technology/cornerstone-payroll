# Payroll CI runner

Payroll CI can run on one x64 GitHub Actions runner named `asus-payroll-01`
with labels `self-hosted`, `linux`, `x64`, and `payroll`. GitHub-hosted
runners remain the default. Register the ASUS runner only while this repo is
private and access is limited to trusted collaborators. Anyone who can cause
arbitrary workflow code to run can execute it on the machine.

The runner uses the `runner` Linux account in the `PayrollCI` Ubuntu 24.04 WSL2
distribution on `asus-media`. Its rootless Docker daemon is dedicated to CI.
The ZAP lane requires Docker Engine 29.5 or newer and
`DOCKERD_ROOTLESS_ROOTLESSKIT_DETACH_NETNS` unset or enabled (`true` or `1`)
in the rootless Docker service environment. This lets the ZAP container reach
the web and API servers on `127.0.0.1` in host network mode.
WSL2 shares the ASUS's 6 GB memory cap with the on-demand `Ubuntu` distribution.
One registered runner allows one job at a time. Test databases bind to WSL
loopback on a fixed port, and browser jobs also use fixed ports. Keep one
runner slot per isolated environment. Windows drive automount and Windows
executable interop are disabled in `PayrollCI`.

The Windows scheduled task `PayrollActionsWSL` keeps the dedicated distribution
alive. Within it, the user units `docker.service` and
`payroll-actions.service` start at boot. Ruby and Node use
`/opt/hostedtoolcache`. Admins install `libvips-tools`, `postgresql-client`,
`lsof`, `jq`, `gh`, `build-essential`, `libpq-dev`, `libyaml-dev`, and Playwright's
Ubuntu libraries in `PayrollCI`. Jobs install the pinned browser binaries.
The ASUS uses the runner account's local npm download cache and Playwright
binaries. Quality and ZAP skip remote npm and Playwright caches on that
runner. Each Node.js job still runs `npm ci` against its lockfile, and
Playwright checks for its pinned browser versions.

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

Once the runner reports `online`, confirm the Docker server version with
`docker version` as the `runner` user and check the rootless Docker service's
environment, including overrides, for the setting above. ZAP requires
runner-owned report directories with no group or other write access. On each
ASUS run, the workflow removes group and other write bits from `_work`, its
repository directory, and the checkout. This is safe to repeat after workspace
recreation and does not modify file permissions.

## Verify before cutover

Repository maintainers and admins can select `use_asus` on a manual Quality
or Security ZAP Baseline run in the private repo. A job on the ASUS checks
the dispatcher’s current repository role through GitHub before any checkout
or tests. The override applies only to the selected run. Keep
`PAYROLL_CI_RUNNER=hosted` while verifying a branch:

```bash
repo=Shimizu-Technology/cornerstone-payroll
branch=your-verification-branch
gh workflow run quality.yml --repo "$repo" --ref "$branch" -f use_asus=true
gh workflow run security-zap-baseline.yml --repo "$repo" --ref "$branch" -f use_asus=true
```

Confirm the job details name `asus-payroll-01`. Verify connected
certification with a qualifying exact pair, and confirm the staged ARM images
on the next authorized staging publish. Compare the Quality run's elapsed time
and individual job times. Its jobs share one slot on the ASUS. Once verified,
set `PAYROLL_CI_RUNNER` to `asus` to enable the regular CI route.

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

The push-triggered audit checks the pushed range on `main` against GitHub's
merged PR records. Pushes with a skip instruction such as `[skip ci]` can bypass
that trigger. A weekly GitHub-hosted run checks commits added to `main` since
the last successful reconciliation. You can also run this check manually from
the **Main merge audit** workflow by selecting `main`. The first run starts
after PR #680, the first verified merge after earlier commit SHAs on `main`
were rewritten.

A failed audit lists unassociated commit SHAs. GitHub can leave rewritten
commits from a multi-commit rebase merge unassociated. Use merge or squash
for reliable attribution. If a rebase raises an alert, verify it against the
PR record. After reviewing an exception or a rewrite of `main`, run the
workflow manually on `main` and enter the full SHA through which you've
verified PR provenance in `reviewed_base_sha`. The run checks commits after
that SHA. A successful run records its main SHA as the next checkpoint.
Both checks run after changes land on `main` and rely on the workflow
remaining in place.
