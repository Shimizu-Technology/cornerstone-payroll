# Local production copy

A copy of Cornerstone Payroll on this Mac that runs the production code path (`RAILS_ENV=production`, `DEPLOYMENT_ENV=local`) with its own database, Redis, Clerk development instance and HTTPS hosts. Nothing in it touches production, staging, the shared local Postgres, Resend, R2 or PostHog.

```sh
ops/local-prod/up.sh       # bring it up (safe to rerun; migrates and rebuilds what changed)
ops/local-prod/smoke.sh    # check it end to end
ops/local-prod/down.sh     # stop everything; keeps the data
ops/local-prod/down.sh --purge   # stop and delete all of its data
ops/local-prod/maint.sh rls:status   # one owner maintenance task, identity-checked
ops/local-prod/test/run.sh       # the scripts' own tests (stubbed; starts nothing)
```

For a synthetic audit, use `audit.sh` instead (below).

Agents: set `DEV_LIFECYCLE_SESSION=<your session id>` (and `DEV_LIFECYCLE_OWNER=<your agent id>` in a subagent) when running `up.sh`, `down.sh` and `audit.sh`. Up then claims Caddy and the three Rails processes under that session's owner, and down releases them; a refused claim stops `up.sh`. Postgres and Redis are refused by dev-lifecycle's protected-name rule, so their validated pid files and `down.sh` cover them.

## What runs

| What | Where | Notes |
|---|---|---|
| Staff site | `https://payroll.cornerstone.localhost:8443` | Built `staff` surface, Netlify `_headers` and `_redirects` translated to Caddy |
| Staff API | `https://api.cornerstone.localhost:8443` → Puma `127.0.0.1:3110` | `APP_PROCESS_ROLE` unset (`all`) |
| Worker | `bin/jobs` | Solid Queue, same database |
| Employee API | `https://employee-api.cornerstone.localhost:8443` → Puma `127.0.0.1:3111` | `employee_web`, pool 3, one Puma process, guard `raise` |
| Employee app | `https://<slug>.cornerstone.localhost:8443` (`harborfinch`, `harborfinch-catering`) | Built `employee` surface |
| PostgreSQL 16 | `127.0.0.1:55432`, its own cluster | Owner `cornerstone_owner` (bypasses RLS, like Neon's owner); runtime role `payroll_app` (no BYPASSRLS) |
| Redis | `127.0.0.1:56379` | Shared rate-limit store for web and employee API |
| Caddy | `:8443`, admin `127.0.0.1:2099` | mkcert certificate for `*.cornerstone.localhost` |

All state lives in `~/.local/share/cornerstone-local-prod` (override with `LOCAL_PROD_HOME`; audit runs use a short home, `~/.cplp/<8 hex>`):

- `secrets.env`, `env/*.env` (mode 600);
- `pg/`, `redis/`, `logs/`, `run/` (pid files);
- `certs/`, `mail/` (captured mail, one JSON file per message), `web/`, `Caddyfile`;
- `storage/` (Active Storage and the R2 service's disk objects, through `LOCAL_STORAGE_ROOT`).

Clerk keys are read from `~/.config/shimizu/clerk-payroll-local.env` and are never printed. `clerk_setup.py` changes an instance only if it is a development instance and either:
- its id matches an optional `CLERK_INSTANCE_ID=ins_…` line in that file, or
- it already allows at least one origin, and every one is under `.localhost`.

A brand-new instance with no allowed origins needs the `CLERK_INSTANCE_ID` line.

So a staging or shared test instance is never repointed.

### Safety rails

- **Settings come only from the generated env files, read one way.** Every process (Rails maintenance, bootstrap, the servers, `maint.sh`, `smoke.sh`) gets them through `validated_env.py`: it reads the file once with a strict grammar (no `export`, substitutions or repeated keys), refuses any database setting that isn't the mirror's own, and execs the command with exactly those values. Nothing sources the files. The API skips `api/.env` when `DEPLOYMENT_ENV=local`. `up.sh` stops if `web/` has a `.env*` file other than `.env.example`.
- **Secrets stay off the command line.** psql reads passwords from `pgpass` (mode 600), and SQL that sets passwords goes in on stdin.
- **Pid files are checked before anything is signalled.** A pid must be a positive integer, and its process's command line must match the service (Puma on its own port, `bin/jobs`, this Caddyfile, Redis on 56379, Postgres on this data directory). Anything else is reported and left alone.
- **Ports are checked before each start.** `preflight_target` checks every mirror port (8443, 2099, 55432, 56379, 3110, 3111) on loopback before PostgreSQL starts; one held by anything but this home's own service stops the run. After Caddy starts, its own listeners must be loopback only (TCP 8443 and 2099, plus UDP 8443 for HTTP/3, recorded in `caddy-listeners`). Tailscale's tailnet listener on 8443 is another process and is left alone.
- **The database target is printed and checked before PostgreSQL starts** (`preflight_target`): `maint.env` must point at `cornerstone_payroll` on `127.0.0.1:55432`, and an inherited `*DATABASE_URL`, `PGSERVICE`, `PGHOSTADDR` or non-local `PGHOST` stops the run.
- **Cluster identity, in two stages.** Stage 1 runs after PostgreSQL starts and before any role or database is created: the home is canonical with its marker (and, for an audit run, a matching `run.json`), the data directory is the real `pg/data`, `postmaster.pid` names a running `postgres -D` on it, `postgresql.conf` and `postmaster.pid` both say port 55432, and the server on the private socket reports the same data directory, port and socket directory. Stage 2 repeats it and adds a TCP connection to `127.0.0.1:55432` as `cornerstone_owner` that must report the mirror database, its owner and the same data directory. Stage 2 runs before the schema load and before every later write (`db:safe_prepare`, the seed, `rls:*`, bootstrap) and before `down.sh --purge` of a home under `~/.cplp`.
- **The PostgreSQL socket path must stay under 100 bytes** (macOS's limit is 104 with its terminator), so a long `LOCAL_PROD_HOME` is refused before anything is created.
- **The data directory must be the mirror's own.** `LOCAL_PROD_HOME` is normalised (no trailing slash, real parent directory). It must not be a symlink, and its marker must not be one. It must not be a shared or top-level directory (`/`, `/Users`, `/tmp`, `$TMPDIR`, `$HOME`, `~/.local`, `~/.local/share`, `~/.config`, `~/Desktop`, `~/Documents`, `~/Downloads`, `~/Library`), nor a directory containing this repo.
- **`up.sh` never adopts an existing directory.** It uses a missing or empty directory, or one already carrying the `.cornerstone-local-prod` marker.
- **`down.sh --purge` deletes only a marked directory.** It checks that directory the same way, and nothing may still be using it: no live mirror service, no process naming the directory, nothing on the mirror's ports.

### Database and RLS

`up.sh` follows the RLS runbook:
- on a fresh build, an emptiness check (no relations, functions, types, schemas or extensions beyond PostgreSQL's own and `plpgsql`), then `db:schema:load`;
- `db:safe_prepare` on the owner connection (it sees an initialized database and never seeds);
- idempotent loading of `db/cache_schema.rb`, `db/queue_schema.rb` and `db/cable_schema.rb` into their configured databases when their tables are not yet present (`solid_cache_entries`, `solid_queue_jobs`, `solid_cable_messages`);
- `db/rls_runtime_role.sql` (with the interactive `\password` replaced by a generated password);
- `rls:install` (shadow), then `local_prod:synthetic:seed` (never `db:seed`);
- `rls:enforce` (all protected tables enabled and forced).

| | Shadow (`LOCAL_PROD_RLS_PHASE=shadow`) | Enforced (default) |
|---|---|---|
| Staff web, worker guard | `log` | `raise`, `RLS_EXPECT_ENFORCED=true` |
| Employee API guard | `raise` | `raise`, `RLS_EXPECT_ENFORCED=true` |

Every app process gets complete URLs: `DATABASE_URL` (owner; cache, queue and cable pools) and `RLS_DATABASE_URL` (`payroll_app`; the primary pool). `MIGRATION_DATABASE_URL` is given only to owner maintenance commands. Local mode refuses `PG*` routing variables, so none are exported.

`up.sh` never un-enforces a database. Asked for shadow on an enforced database, it stops with a message. To run in shadow, start from fresh data (`down.sh --purge`, then `LOCAL_PROD_RLS_PHASE=shadow up.sh`), or run `rls:disable` first.

To rehearse a rollback, run any `rls:*` task through `maint.sh`, which checks cluster identity, prints the target and runs the task with `maint.env` in a clean environment. Never source the env files into your own shell.

```sh
ops/local-prod/maint.sh rls:status
```

### Data

The first `up.sh` seeds only the files listed in `fixtures.lock`, each checked against its SHA-256 before the first one runs (one mismatch stops the run with nothing written). `db/seeds.rb` itself refuses `DEPLOYMENT_ENV=local` and `staging`.
- the tax tables and consent wording (`local_prod:synthetic:seed`: the reference seed files, in `db/seeds.rb`'s order);
- a fictional demo organization ("Cornerstone Payroll Local") with its demo office company (fixture key `cornerstone-office`) and one super admin (`payroll.admin+clerk_test@example.com`) (`local_prod:synthetic:bootstrap`, which runs `bootstrap.rb`);
- the Harbor Finch demo employers (`DemoCompany::Seed`);
- the Employee App Terms and Privacy Notice files `fixtures.lock` pins, recorded as a draft.

After a reviewed change to a listed file, refresh its hash with `cd api && bundle exec rails local_prod:synthetic:relock` and review the diff. `api/spec/lib/local_prod/synthetic_seed_trace_spec.rb` fails when a synthetic seed autoloads an application file the lock lists neither as `data` nor as reviewed `code`.

A fresh build that fails marks its home `FAILED`; `up.sh` never reuses it. Purge it with `down.sh --purge`.

The employee app switch, subdomains and invitations stay off. Turn them on in the app, as staff would in production.

### Signing in

- **Staff:** `payroll.admin+clerk_test@example.com`. The password is `LP_STAFF_PASSWORD` in `secrets.env`.
- **Other `+clerk_test` addresses:** use email code `424242`.
- **Demo allow-list (`DEMO_EMAIL_ALLOWLIST`):** `up.sh` sets a safe fictional default list (`demo.client+clerk_test@example.com,demo.employee+clerk_test@example.com,demo.manager+clerk_test@example.com,demo.viewer+clerk_test@example.com`) so demo client logins and demo employee invitations can be tested. Override with `LOCAL_PROD_DEMO_EMAIL_ALLOWLIST='...'` before running `up.sh`.
- **Sign in as (`VIEW_AS_READY`):** `up.sh` sets `VIEW_AS_READY=true` by default (override with `LOCAL_PROD_VIEW_AS_READY=false`) so super admins granted `users.view_as_allowed=true` can test view-only support sessions.
- **Sessions:** Clerk keeps them per host, so the staff site and each employee address sign in separately.

### Clerk stub mode

`LOCAL_PROD_CLERK_MODE=stub` replaces `clerk_setup.py` with `clerk_stub.py`, which makes no Clerk request: it writes a fictional staff user id and records, in `clerk-stub.json`, every Clerk connection anything in it attempted (`up.sh` and `smoke.sh` require none). The app gets inert Clerk settings, nothing reads the Clerk keys file, and `smoke.sh` skips the browser sign-in. A home keeps the Clerk mode it was built with. Without the flag, nothing changes.

```sh
LOCAL_PROD_CLERK_MODE=stub LOCAL_PROD_HOME=~/.cplp/$(openssl rand -hex 4) ops/local-prod/up.sh
```

## Synthetic audit runs (`audit.sh`)

```sh
ops/local-prod/audit.sh start   # a new ~/.cplp/<8 hex> home, run.json, then up.sh
ops/local-prod/audit.sh reset   # purge the verified home, then a new one at the same SHA
ops/local-prod/audit.sh abort   # stop and purge the current run's home
```

- One run at a time: `start`, `reset` and `abort` hold an exclusive lock on `~/.cplp/audit.lock`. A second one refuses. A lock whose recorded holder is gone is broken only when no mirror process is running.
- `start` needs a committed checkout. It writes the home's `run.json` (run id, full SHA, home, start time) before `up.sh`, and runs `up.sh` with `LOCAL_PROD_AUDIT_RUN` set; `up.sh` then refuses without a matching `run.json`, and refuses `LOCAL_PROD_CLERK_ENV` and `LOCAL_PROD_PG_BIN`. Until the Clerk guard arrives (M1.2), audit runs use Clerk stub mode.
- A failed start purges its `FAILED` home. `~/.cplp/current.json` names the run in progress.
- The dev-lifecycle baseline, status and machine profile at start go in the home's `lifecycle/`.
- `checkpoint`, `finish` and `verify` refuse until M1.4.

## Trusting the certificate (once per Mac)

Servers and the smoke check trust mkcert's root through `certs/ca-bundle.pem`. A browser on this Mac needs it in the keychain, once:

```sh
mkcert -install
```

It asks for the Mac's login password at `Password:` in Terminal (this is `sudo`, to add the root to the System keychain). macOS may then show a dialog asking to change certificate trust settings: enter the same password and click **Update Settings**. Undo it with `mkcert -uninstall`.

## Known differences from production

- **Two-step sign-in is off** (`REQUIRE_MFA=false`). The Clerk development instance has no authenticator app or backup codes turned on, and the Backend API can't change that. So the switch page's MFA check shows *waived*, as in production before the MFA rollout. Because local-prod sets `DEPLOYMENT_ENV=local`, the G-20 live-client RLS/MFA drift gate (`EmployeeAppSwitch::Enforcement`) is intentionally inactive here so live-shaped companies stay testable with `LOCAL_PROD_REQUIRE_MFA=false` or `LOCAL_PROD_RLS_PHASE=shadow`. In production (`DEPLOYMENT_ENV=production`, or if `DEPLOYMENT_ENV` is missing under `RAILS_ENV=production`), that gate requires `REQUIRE_MFA=true`, `RLS_CONTEXT_GUARD_MODE=raise`, `RLS_DATABASE_URL` as non-bypass `payroll_app`, and all protected tables enforced with the kill switch off. To rehearse the full production posture locally, enable Authenticator app (and the `two_factor_enabled` session-token claim) for "Cornerstone Payroll Local" in the Clerk dashboard, run `up.sh` with `LOCAL_PROD_RLS_PHASE=enforced` (the default) and `LOCAL_PROD_REQUIRE_MFA=true`, and add `CLERK_MFA_ATTESTED_INSTANCE_ID` and `CLERK_MFA_EVIDENCE_REF` to `up.sh`'s common environment for the readiness check. With it on and no second factor available, every sign-in (staff, client and employee) stops at two-step setup, which is how the gate itself can be checked.
- **`production:readiness` fails these lines on purpose:**
  - "this is a hosted deployment, not a local production copy";
  - live Clerk keys (`pk_live_`);
  - R2 as the storage service, and Resend credentials;
  - the R2 and Resend live probes.
- **Mail is captured, not sent.** Each message is a JSON file in `mail/`, including invite links.
- **External services are refused:** OpenRouter (AI intake), Resend, R2, AIRE and time-tracking hosts. Outbound traffic is allowed only to loopback and Clerk.
- **Port 8443 appears in every URL.** Port 443 on this Mac belongs to Tailscale.
