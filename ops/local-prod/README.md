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

**Rails process identity.** For staff, worker and employee, `up.sh` records each launch's pid and start time next to the pid file (`run/<name>.identity`). The start time is read in UTC with the C locale (`TZ=UTC LC_ALL=C ps -o lstart=`), so a time zone change doesn't alter it. The pair identifies the process, because a reused pid always has a later start time, and Puma's and Solid Queue's retitles change neither. `down.sh`, a restart and the reconcile below signal or claim only a live process with the recorded pid and start time. Its pid file and record are removed only once that process has been stopped. A record whose pid now has another start time is set aside in `run/<name>.rejected` and never signalled. A live process that holds the pid file, or writes this home's log for the service as its standard output from any checkout, is unresolved when no record vouches for it: `up.sh` keeps the files and won't start a second copy, and `down.sh` fails and names it instead of reporting a clean stop. Check it and stop it by hand; that includes Rails processes started before these records existed. Launches against one home take turns on an exclusive lock (`run/launch.lock`), and a copy that another still-running `up.sh` started is left to it. If `up.sh` dies after a Rails process started but before claiming it, the record still says `claim=pending`, and the next `up.sh` or `down.sh` claims it under its own session. If that session's baseline already held the process, which dev-lifecycle refuses to claim, it is stopped instead and reported.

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

Clerk keys are read from `~/.config/shimizu/clerk-payroll-local.env` and are never printed. Every Clerk call goes through the Clerk target guard (below).

### Clerk target guard

`clerk_guard.py` (scripts) and `LocalDeployment::ClerkTarget` (Rails, through the HTTP guard) refuse any Clerk request that changes something unless all of these hold:

- **The pin.** The operator-approved instance id is `instance_id` in `clerk-instance.pin`, committed and owned by Leon in `.github/CODEOWNERS`. It's read from the checked-out tree, never from the keys file. A `CLERK_INSTANCE_ID` in the keys file is ignored, and refused if it differs. Until the pin names an instance, real Clerk mode refuses to start.
- **No overrides in audit mode.** With `LOCAL_PROD_AUDIT_RUN` set, `LOCAL_PROD_CLERK_ENV` and `CLERK_ENV_FILE` are refused, and the keys come only from the default file.
- **The credential is the pinned instance's.** `sk_test_` only. `GET /v1/instance` must report the pinned id and `environment_type` `development`.
- **The frontend host is the pinned instance's.** Both publishable keys decode to one `*.clerk.accounts.dev` host, and `CLERK_ISSUER` is that host. The host's public JWKS and the Backend API's `GET /v1/jwks` must hold the same key ids and key material.
- **One verified snapshot.** `up.sh` reads the keys file once, with a strict grammar that refuses repeated keys. It verifies that exact set and writes it to the home's `clerk-target.env` (mode 600), with the non-secret target in `clerk-target.json`. Everything downstream reads only the snapshot:
  - Rails' env files;
  - both web builds' `VITE_CLERK_PUBLISHABLE_KEY`, which must decode to the verified host;
  - `clerk_setup.py`, which verifies again and must find the recorded target.
- **The browser checks what it loaded.** Before any sign-in, `qa_browser.mjs` compares the page's loaded Clerk host (`Clerk.frontendApi` and its publishable key) with the verified host. It refuses on a mismatch, with an empty pin, or with no verification.
- **The outgoing key is the verified one.** In `DEPLOYMENT_ENV=local`, every non-GET request to a Clerk host is refused unless its bearer token hashes to the verified secret key. That covers `PayrollInvitation`, `RevokeEmployeeAppClerkJob`, `ClerkInvitationService` and any later writer.
- **No unknown users.** Before provisioning or reconciling, the guard reads every page of `GET /users`. The count must agree with `GET /users/count` before and after, and invitation pages must agree with their `total_count`. A short or inconsistent listing refuses before any write. Each user must be one of the spec's two categories:
  - a managed identity: in `~/.cplp/clerk-inventory.json` with `external_id` `cplp:<key>`; or
  - a mirror-owned surplus user: its primary address exactly (case included) matches a `fixtures.json` address, and its `external_id` is unset or `cplp:`.
  Anything else stops the run with nothing changed.

### Managed identities (`fixtures.json`)

`fixtures.json` (hashed in `fixtures.lock`) lists every identity, all `+clerk_test@example.com`:

| Key | Role | Grants |
|---|---|---|
| `payroll-admin` | `super_admin` | the staff admin |
| `qa-superadmin` | `super_admin` | |
| `qa-admin` | `org_admin` | may manage the employee-app switch |
| `qa-accountant` | `accountant` | Kitchen, Catering |
| `qa-manager` | `manager` | Kitchen |
| `qa-client-manager`, `qa-client-viewer` | `client` (manager, viewer) | Kitchen |
| `qa-time-supervisor` | `time_supervisor` | Kitchen, reviewer of the `kitchen-floor` group |
| `qa-employee-kitchen` | `portal_employee` | linked to Employee 01 |
| `qa-employee-catering` | `portal_employee` | linked to Employee 11 |
| `qa-tax-client` | `tax_client` | its own Tax profile, active self link |

Employee 07 on Kitchen keeps an unlinked address (`qa-employee-07+clerk_test@example.com`) for invitation tests.

`up.sh` runs `clerk_setup.py provision`: it creates what's missing and deletes nothing. So it refuses, before any write, while a surplus user holds an identity's address (an audit reset replaces that user). An audit run (start and reset) runs `clerk_setup.py reconcile`, with a re-read after each step:
1. delete mirror-owned surplus users (each re-read first);
2. revoke pending invitations;
3. remove extra addresses and phone numbers, and reset names, the primary address and `external_id`;
4. revoke all sessions;
5. provision, then compare every user and invitation with the manifest.

Provision and reset both refuse to finish while an identity that ever had TOTP lacks it, including one whose user was replaced: the requirement is kept per identity in the inventory. An operator clears it deliberately with `python3 -I ops/local-prod/qa_secrets.py totp-forget <key>`, and the next sign-in enrolls again.

**TOTP.** Each identity enrolls on its first sign-in, through its own session (`qa_browser.mjs`). The seed goes straight into Keychain item `cornerstone-local-qa-<role>` (for example `cornerstone-local-qa-admin`) through `qa_secrets.py`, which never prints it. Before Clerk is asked to verify the first code, the inventory records a pending requirement for that user; the enrollment is recorded only once Clerk answers `verified: true`. If that last record never gets written, the next provision or reset keeps the requirement when the user has TOTP or was replaced. `qa_secrets.py totp-code <key>` prints a current code.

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
- a fictional demo organization ("Cornerstone Payroll Local") with its demo office company (fixture key `cornerstone-office`) and the managed identities above with their grants (`local_prod:synthetic:bootstrap`, which runs `bootstrap.rb`);
- the Harbor Finch demo employers (`DemoCompany::Seed`);
- the Employee App Terms and Privacy Notice files `fixtures.lock` pins, recorded as a draft;
- Kitchen's timekeeping fixtures (`fixtures.json` `timekeeping`):
  - `timekeeping.phone_clock` on, through `ModuleSwitch` with an audit entry (demo setup reserves it; this is the recorded override);
  - one site pinned at fixed fictional coordinates, and an enabled location policy (`require`);
  - active site assignments for Employee 01 (phone) and Employee 02 (kiosk). Bootstrap refuses a worker who isn't active or has a termination (the seed terminates Employee 04);
  - Employee 02's kiosk PIN. `up.sh` generates it into Keychain item `cornerstone-local-kiosk-pin-employee-02`, and bootstrap gets it on standard input only. Read it with `security find-generic-password -a cornerstone-local-prod -s cornerstone-local-kiosk-pin-employee-02 -w`, piped straight into what needs it.

After a reviewed change to a listed file, refresh its hash with `cd api && bundle exec rails local_prod:synthetic:relock` and review the diff. `api/spec/lib/local_prod/synthetic_seed_trace_spec.rb` fails when a synthetic seed autoloads an application file the lock lists neither as `data` nor as reviewed `code`.

A fresh build that fails marks its home `FAILED`; `up.sh` never reuses it. Purge it with `down.sh --purge`. A home seeded before the managed identities and timekeeping fixtures existed is refused too (bootstrap runs once); purge it and run `up.sh` again.

Bootstrap leaves the employee app switch off. `up.sh`'s last phase, `activate_tenants`, runs once RLS is enforced and Caddy and the employee API are healthy. `qa-admin` signs in with TOTP (the step-up) and turns on Kitchen's employee app and web address through the staff API. Catering stays off. Both outcomes are read back into `activation.json`, and a failure fails `up.sh`. Stub mode makes the same staff API calls with a stub session token (below). An RLS shadow run records the phase as skipped, because the switch needs enforced RLS.

### Signing in

- **Every identity:** its `+clerk_test` address, email code `424242`, then the TOTP code from `qa_secrets.py totp-code <key>`. There are no passwords.
- **Demo allow-list (`DEMO_EMAIL_ALLOWLIST`):** `up.sh` sets a safe fictional default list (`demo.client+clerk_test@example.com,demo.employee+clerk_test@example.com,demo.manager+clerk_test@example.com,demo.viewer+clerk_test@example.com`) so demo client logins and demo employee invitations can be tested. Override with `LOCAL_PROD_DEMO_EMAIL_ALLOWLIST='...'` before running `up.sh`.
- **Sign in as (`VIEW_AS_READY`):** `up.sh` sets `VIEW_AS_READY=true` by default (override with `LOCAL_PROD_VIEW_AS_READY=false`) so super admins granted `users.view_as_allowed=true` can test view-only support sessions.
- **Sessions:** Clerk keeps them per host, so the staff site and each employee address sign in separately.

### Clerk stub mode

`LOCAL_PROD_CLERK_MODE=stub` replaces `clerk_setup.py` with `clerk_stub.py`, which makes no Clerk request. It writes a fictional user id for every identity in `fixtures.json` and records, in `clerk-stub.json`, every Clerk connection anything in it attempted (`up.sh` and `smoke.sh` require none). The app gets inert Clerk settings and a stub MFA attestation that says so. Nothing reads the Clerk keys file, and `smoke.sh` skips the browser sign-in. A home keeps the Clerk mode it was built with. Without the flag, nothing changes.

```sh
LOCAL_PROD_CLERK_MODE=stub LOCAL_PROD_HOME=~/.cplp/$(openssl rand -hex 4) ops/local-prod/up.sh
```

Stub mode is its own token issuer, so the API can still be used as any managed identity (`stub_session.py`):

- `up.sh` creates an RSA key in `clerk-stub/signing-key.pem` (mode 600) and serves only its public JWKS at `https://clerk-stub.cornerstone.localhost:8443`. In stub mode only, `CLERK_API_BASE` points the API's token verifier there.
- `stub_session.py token HOME IDENTITY AZP` signs a short session token for an identity in `clerk.json`, shaped like Clerk's, with a second factor verified at sign-in. `stub_session.py request …` makes one API call with one. Tokens are never logged.
- `activate_tenants` uses one: `qa-admin` turns Kitchen's employee app and web address on through the staff API, and Catering stays off. `smoke.sh` checks the result as it does in real mode.
- A purge or reset deletes the key, so every token it signed stops working.

### Demo-shape guards

`up.sh` installs two `BEFORE INSERT OR UPDATE` row triggers on every run, after seeding and before bootstrap writes any organization or company (`local_prod:synthetic:install_guards`, `api/lib/local_prod/demo_guards.rb`):

- an organization must have `demo = true`;
- a company must be one of the two demo shapes, NULLs refused:
  - `demo` true, `live` payroll, no test-workspace purpose (the converted shape);
  - `demo` false, `migration_rehearsal` payroll, purpose `demo` (what `DemoCompany::Seed` builds before `DemoCompany::ConvertToFlag` converts it).

So bootstrap's seed and conversion run under them. Their functions live in the owner's `local_prod_guard` schema, with `EXECUTE` revoked from `PUBLIC` and `payroll_app` (PostgreSQL checks it only when a trigger is created, so they still fire for `payroll_app`). They are enabled `ALWAYS` and named to fire before the app's own guards.

The installer runs cluster identity (stage 1, then stage 2) first and refuses any other target with no DDL. The triggers are never in a migration, `db/schema.rb` or `DatabaseIntegrity`'s snapshot, and `spec/lib/local_prod/demo_guards_spec.rb` keeps it that way. `smoke.sh` reads them back through `maint.sh local_prod:synthetic:guards`: table, events, timing, row level, enabled state, function, its body hash and grants.

### Captured mail and the decision log

In `mail/`:

- `local-*.json`: one captured message each, with its `message_id`;
- `attachments/<message_id>/`: each attachment's bytes, with its SHA-256 in the message file;
- `events.jsonl`: one line per decision (`LocalDeployment::MailEvents`). A sender opens a message before any recipient filtering:
  - `{event: "message", upstream_recipients}`: the recipients as configured;
  - one `{event: "recipient", recipient, outcome, reason}` per recipient, under the same `message_id`.

The four outcomes are:
- `captured`: written to `mail/`;
- `suppressed`: dropped by `DemoOutbound`;
- `skipped`: no delivery attempted, for example with notifications off;
- `refused`: refused to the caller, for example an emailed invite to an address that isn't on the demo's list.

A suppressed or refused message has no capture file: its event is the evidence. A local capture is never counted as a delivery: invitations report `captured`, the pay-period-not-ready reminder records `captured`, and portal notifications are `skipped` with `local_captured`. Hosted deployments write none of this.

### Live acceptance tests (M1.3)

`test/acceptance.py` checks a running stub-mode home under `~/.cplp`. Rails probes run through `test/acceptance/rails.sh`, which checks cluster identity first. API calls use stub session tokens. Evidence goes to `OUT_DIR`.

```sh
export LOCAL_PROD_HOME=~/.cplp/<id> LOCAL_PROD_AUDIT_RUN=<run id> LOCAL_PROD_CLERK_MODE=stub DEV_LIFECYCLE_SESSION=<session>
python3 -I ops/local-prod/test/acceptance.py guards OUT_DIR        # readback, then every shape as the owner and as payroll_app
python3 -I ops/local-prod/test/acceptance.py isolation OUT_DIR     # API and payroll_app SQL, with positive controls
python3 -I ops/local-prod/test/acceptance.py capture OUT_DIR       # reminder, invitations, an attachment; the decision log
python3 -I ops/local-prod/test/acceptance.py wrong-target OUT_DIR  # five wrong targets: statement log and checksums unchanged
python3 -I ops/local-prod/test/acceptance.py reset OUT_DIR         # change everything, audit.sh reset, prove it is gone
```

`capture` and `reset` change the run, so run them on a run you will reset or abort. `wrong-target` turns on statement logging, creates a decoy database and a decoy cluster on port 55433 in its own `~/.cplp` home, and removes all three when it ends.

The bootstrap gives the probes known records (`fixtures.json`, `isolation` and `capture`). Kitchen and Catering each get:
- an employee;
- a staff-assisted shift (two `timekeeping_punches` rows);
- a legacy timecard with a `punch_entries` row;
- a client document.

The capture fixtures are:
- a Kitchen reminder to one approved and one unapproved address;
- Employee 03 with an address that isn't on Kitchen's list.

The demo organization's own list also holds its staff identities' addresses, so staff notices reach them.

## Synthetic audit runs (`audit.sh`)

```sh
ops/local-prod/audit.sh start   # a new ~/.cplp/<8 hex> home, run.json, then up.sh
ops/local-prod/audit.sh reset   # purge the verified home, then a new one at the same SHA
ops/local-prod/audit.sh abort   # stop and purge the current run's home
```

- One run at a time: `start`, `reset` and `abort` hold an exclusive lock on `~/.cplp/audit.lock`. A second one refuses. A lock whose recorded holder is gone is broken only when no mirror process is running.
- `start` needs a committed checkout. It writes the home's `run.json` (run id, full SHA, home, start time) before `up.sh`, and runs `up.sh` with `LOCAL_PROD_AUDIT_RUN` set. `up.sh` then refuses without a matching `run.json`, and refuses `LOCAL_PROD_CLERK_ENV`, `CLERK_ENV_FILE`, `LOCAL_PROD_PG_BIN` and `LOCAL_PROD_REQUIRE_MFA=false`. An audit run uses real Clerk mode with `clerk_setup.py reconcile`, or `LOCAL_PROD_CLERK_MODE=stub`. `run.json` and `current.json` record the mode, and a reset keeps it.
- A failed start purges its `FAILED` home. `~/.cplp/current.json` names the run in progress.
- The dev-lifecycle baseline, status and machine profile at start go in the home's `lifecycle/`.
- `checkpoint`, `finish` and `verify` refuse until M1.4.

## Trusting the certificate (once per Mac)

Servers and the smoke check trust mkcert's root through `certs/ca-bundle.pem`. A browser on this Mac needs it in the keychain, once:

```sh
mkcert -install
```

It asks for the Mac's login password at `Password:` in Terminal (this is `sudo`, to add the root to the System keychain). macOS may then show a dialog asking to change certificate trust settings: enter the same password and click **Update Settings**. Undo it with `mkcert -uninstall`.

## Operator setup (once, in the Clerk dashboard)

Real Clerk mode needs these steps in the "Cornerstone Payroll Local" development instance. Only an operator does them; agents never do. Until they're done, use `LOCAL_PROD_CLERK_MODE=stub`.

1. **Turn on MFA.** Under User & authentication, turn on Authenticator application (TOTP). Leave Clerk's own **Require multi-factor authentication** off, as in production: `REQUIRE_MFA` enforces it, and each identity enrolls on its first sign-in.
2. **Keep email-code sign-in.** Email verification code must stay a sign-in option. `+clerk_test` addresses take `424242`.
3. **Add the session claim.** Under Sessions, add `"two_factor_enabled": "{{user.two_factor_enabled}}"` to the session token's custom claims.
4. **Check Test mode.** Make sure Test mode is on.
5. **Save the evidence.** Take one dated screenshot showing Test mode, Authenticator application and the session-token claim. Save it as `~/.config/shimizu/clerk-payroll-local-mfa-YYYY-MM-DD.png`.
6. **Fill in the pin.** Copy the instance id (`ins_…`, from the dashboard's instance settings). Then fill in `ops/local-prod/clerk-instance.pin`:
   ```
   instance_id=ins_…
   mfa_evidence=clerk-payroll-local-mfa-YYYY-MM-DD.png
   mfa_evidence_sha256=<shasum -a 256 of the screenshot>
   ```
   Commit it through a PR (Leon owns it in CODEOWNERS).
7. **Install the browser.** Real mode signs in with Playwright's Chromium: run `(cd web && npx playwright install chromium)` once. `up.sh` checks for it before building.
8. **Check the target.** Run `python3 -I ops/local-prod/clerk_guard.py verify ~/.config/shimizu/clerk-payroll-local.env` once. It makes read-only requests only. It prints the verified instance, its frontend host and the key's SHA-256.

The first real `up.sh` or `audit.sh start` refuses any user the instance already has that isn't a fixture identity. Delete those users in the dashboard first.

## Known differences from production

- **Two-step sign-in is on** (`REQUIRE_MFA=true`) in both service environments. `CLERK_MFA_ATTESTED_INSTANCE_ID` is the pinned instance, and `CLERK_MFA_EVIDENCE_REF` is the dated screenshot and its SHA-256, so the switch page's `mfa` check passes. `readiness.rb` and the smoke check no longer accept *waived*. Stub mode writes a stub attestation that names no instance. Outside audit runs, `LOCAL_PROD_REQUIRE_MFA=false` still turns MFA off. Because local-prod sets `DEPLOYMENT_ENV=local`, the G-20 live-client RLS/MFA drift gate (`EmployeeAppSwitch::Enforcement`) is intentionally inactive here. In production (`DEPLOYMENT_ENV=production`, or if `DEPLOYMENT_ENV` is missing under `RAILS_ENV=production`), that gate requires all of these:
  - `REQUIRE_MFA=true`;
  - `RLS_CONTEXT_GUARD_MODE=raise`;
  - `RLS_DATABASE_URL` as the non-bypass `payroll_app`;
  - every protected table enforced, with the kill switch off.
- **The kiosk lookup key is derived here.** `Timekeeping::KioskLookupKey` derives it from the mirror's own `SECRET_KEY_BASE` only when `DEPLOYMENT_ENV=local` passes `LocalDeployment.validate!`. Hosted production and staging still need the `TIMEKEEPING_KIOSK_PIN_LOOKUP_KEY_V*` credential (`ProductionReadiness` checks it).
- **The W-9 taxpayer ID fingerprint key is derived here too.** `W9TinFingerprint` derives it the same way, under the same `LocalDeployment.validate!` check. Tax ID history rows and W-9 fingerprints written here use that derived key, not the production `W9_TIN_FINGERPRINT_KEY_V*` credential. They are only for local testing: they never match production fingerprints, and nothing copies them to or compares them with another environment. Hosted production and staging still need the credential and refuse contractor taxpayer ID changes without it.

## Timekeeping journeys (real Clerk mode)

```sh
ops/local-prod/journeys/run.sh
```

Headless Playwright runs both journeys, because T3's preview tools can't emulate geolocation:
- **Phone clock-in** (`journeys/phone_clock.mjs`). The browser grants geolocation inside the Kitchen site's radius, and `qa-employee-kitchen` clocks in.
- **Kiosk** (`journeys/kiosk.mjs`). `qa-admin` creates a time clock for the Kitchen site, the kiosk pairs, and Employee 02 clocks in with the PIN from Keychain.

The phone journey agrees to the current Employee App Terms first; the employee API refuses everything else until then. `journeys/punches.rb` then reads `timekeeping_punches` as `payroll_app` in Kitchen's context and matches this run's own actions:
- a `phone` row for Employee 01, with the phone journey's action key and location result `inside`;
- a `kiosk` row for Employee 02, with the kiosk journey's action key, on the device that journey created and paired.

These scripts call Clerk's frontend API and the app's APIs directly. These stay with the operator, and with M1.4's independent journey run, to accept by hand:
- the rendered sign-in forms and factor selection;
- the enrollment prompts and redirects;
- role navigation through the UI.
- **`production:readiness` fails these lines on purpose:**
  - "this is a hosted deployment, not a local production copy";
  - live Clerk keys (`pk_live_`);
  - R2 as the storage service, and Resend credentials;
  - the R2 and Resend live probes.
- **Mail is captured, not sent.** Each message is a JSON file in `mail/`, including invite links.
- **External services are refused:** OpenRouter (AI intake), Resend, R2, AIRE and time-tracking hosts. Outbound traffic is allowed only to loopback and Clerk.
- **Port 8443 appears in every URL.** Port 443 on this Mac belongs to Tailscale.
