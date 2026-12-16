# AIRE retirement: worker statements and support with the prior service detached

This runbook covers one check for Phase 5 (p5.03, #899): `timekeeping_retirement:verify_statement_support`. Once the prior timekeeping service (`aire-services`) is detached, workers must still get their pay stubs and the help around them, and the native clock and the client portal must keep working. The check proves that on a rehearsal copy before anyone detaches the real thing.

It adds no migration and no new table, and it changes nothing a worker, a client or staff sees. It only reads and rehearses.

Never paste a worker's name, email, token, pay amount or bank detail into the retirement log, a ticket or chat. The check's output has none of those: only IDs, closed codes, counts, ISO dates and a digest. Its error messages never repeat what you typed.

## What must stay true

| # | Promise | How it is checked |
| - | ------- | ----------------- |
| 1 | A former worker who is still allowed in can open their pay stubs in the employee app. One who is not allowed in is turned away. | Every former login is opened the way the employee app opens it: an active login with payroll access, the link found among that login's portal-eligible links, the link openable from the company's own web address, and the company's pay stubs switch on. An eligible login must list its statements through `EmployeeStatements` (none dated after its access ends) and find each again by its ID. A login whose access already ended must be turned away. Then, on one eligible login, each refusal is rehearsed on its own: access ended, login revoked, login turned off, another login asking for that link, and the same worker's statements asked for under another company. |
| 2 | A kiosk-only worker (no employee app login) can still ask for a pay stub at the kiosk, and staff can still see and handle the request. | A kiosk is paired and the worker signs in the way a real one does. The request goes through `Timekeeping::KioskStatementRequests`; staff's view of it, the worker's statement list and a dismissal go through `WorkerStatements::Delivery`. The worker needs an address on file and a statement that can be sent, or the check cannot pass. Sending is never tried. |
| 3 | A pay stub link that was already emailed keeps the downloads it has left. Links that should not work still do not. | The newest live link is served by its own ID, and its page must show the same expiry and the same downloads left as before the run. A copy of it (only the token differs) is resolved through the public path, outside any company scope, then served inside it, and its PDF must still be found. Six refusals follow, each on its own copy: an unknown token, a link bound to another worker, an expired link, a revoked link, a used-up link (`uses_left` 0) and a link whose worker has since left. Each must be refused with its own code before any file is read or any use is spent. The live link's own file is never downloaded, so its count never moves. |
| 4 | The native phone clock, the kiosk and the client portal stay reachable. | The phone clock serves its status to a worker with an active login. A kiosk session starts for a worker assigned to a site. For a client manager, the client portal's Who's Working board is served and its pay stub list has printable stubs. "Client portal" here is the portal Cornerstone gives its client companies (`/api/v1/client`). |
| 5 | Nothing depends on the prior service, and nothing the rehearsal did is left behind. | Inside the rehearsal every legacy time source the company has is turned off. Any HTTP connection, and any attempt to build the legacy time tracking client, is refused before it opens and counted, including attempts at the legacy source's own host. No legacy table may be written. After the rollback, the time sources, the pay stub links, the employee logins, the employees, the organization's users and the clock fingerprint must be exactly as before, and mail, jobs and portal sends must all be zero. |

## Where it may run

The check has two parts.

- **Starting inventory.** It reads the company's starting state in a transaction the database holds read-only, which is always rolled back. This part can run anywhere, including production.
- **Rehearsal.** Checks 1 to 5 need rows. They write inside a savepoint that is always rolled back, and they run only in an isolated environment: a non-production Rails environment, or a production build with `DEPLOYMENT_ENV` set to `rehearsal` (which must pass the rehearsal deployment's own checks), `staging` or `local`. Follow [Recovery drill, section 4](RECOVERY_DRILL.md#4-isolation-and-safety-rules) for any database restored from production: confirm the target before every command, never start a worker against it, and quarantine its copied outbound queues.

On a production build that is not an isolated rehearsal, the rehearsal does not run. All five checks are reported `not_run`, the report is incomplete, and the task exits non-zero. That is the right answer there: production can show its starting inventory, and only a rehearsal copy proves the rest.

Detaching the legacy source inside the rehearsal does not touch `aire-services` itself. It turns the source rows off inside the rolled-back savepoint, and blocks the network so that any code still trying to reach the old service fails loudly instead of quietly working.

## Run the check

```bash
cd api
bin/rails timekeeping_retirement:verify_statement_support COMPANY_ID=<id> EXPECTED_COMPANY_NAME='<exact company name>'
```

- `COMPANY_ID` (a positive whole number) is required. `EXPECTED_COMPANY_NAME` is optional but worth setting: the task stops if the company's name differs.
- The first line on stderr is `DB target (<env>): <database> <host> <port>`, printed before anything is read. Stop if it is not the database you meant.
- stdout is one JSON report.
- The exit status is zero only when every mandatory check passed with evidence. stderr ends with `OK: ...` and the digest, `FAILED: ...` (a check failed) or `INCOMPLETE: ...` (nothing failed, but a mandatory check did not run or had nothing to check). Incomplete is not a pass.

Save the JSON and its `digest_sha256` in the retirement log. The digest covers the whole report in a fixed key order, so two runs over the same data on the same day give the same digest.

### What the rehearsal copy needs

A pass needs positive evidence, so the copy must hold it. Before a run, confirm in the copy:

- The phone clock and the employee app's pay stubs are on, and an admin user exists in the company's organization.
- A former worker has a former login whose access has not ended, and at least one posted pay stub dated on or before that end.
- A pay stub link is still active (links last 72 hours, so send one shortly before the run) for a current worker, with at least one download left. A second current worker exists for the wrong-worker refusal.
- A current worker with no employee app login is assigned to an active site, has an address on file and a posted pay stub, and has no open request.
- A current worker has an active employee app login that can use the phone clock.
- A client manager has access to the company, and the company has at least one finished pay run with printable pay stubs.

A copy without one of these gives an incomplete report, and the reason codes below say which one is missing.

## Reading the report

The top level has `contract`, `company_id`, `as_of`, `rehearsal_ran`, `checks`, `summary`, `incomplete`, `incomplete_checks`, `passed` and `digest_sha256`.

Each check has one of four statuses:

- `pass`: it ran and held.
- `fail`: it ran and found a problem. Don't detach anything until it is fixed and a fresh run passes.
- `not_applicable`: it had nothing to check, with a `reason`.
- `not_run`: it was not allowed to run here (see "Where it may run").

`starting_inventory` is not mandatory. It records the legacy sources (total and active), whether the phone clock, pay stub links and employee app pay stubs are on, former and revoked login counts, link states, and open kiosk requests. It fails only if a link has a malformed digest or belongs to another company or worker.

The other five are mandatory. One that is `not_applicable`, `not_run` or missing makes `incomplete` true and `passed` false, and `incomplete_checks` names it.

| Check | `not_applicable` reasons |
| ----- | ------------------------ |
| `former_worker_statement_access` | `employee_app_pay_stubs_off`; `no_former_worker_login`; `no_eligible_former_worker_with_statements` (former logins exist, but none is still allowed in with a statement); `no_second_login_for_wrong_login_probe`. |
| `kiosk_only_statement_support` | `statement_links_unavailable`; `no_kiosk_only_worker_available` (everyone has a login or an open request); `no_kiosk_site_assignment`; `no_kiosk_worker_with_email_on_file`; `no_kiosk_worker_with_sendable_statement`; `no_operator_user`. |
| `preexisting_link_allowance_and_denials` | `statement_links_unavailable`; `no_preexisting_active_link`; `no_second_worker_for_wrong_worker_probe`. |
| `active_clock_and_client_portal_reachability` | `phone_clock_off`; `no_phone_clock_worker`; `no_operator_user`; `no_kiosk_site_assignment`; `no_client_manager`. |
| `detached_legacy_isolation_and_rollback` | none: it passes or fails. |

What to look at when a check fails:

- `former_worker_statement_access`: `probes` shows `refused` or `opened` for each rehearsed refusal, and `opened` is the failure. `scope_violations` (a statement from another company or worker), `round_trip_failures` (listed but not found again), `access_bound_violations` (a statement dated after the login's access ends) and `error_classes` (a read error's class name, never its message) must all be zero.
- `preexisting_link_allowance_and_denials`: `own_page` and `active_copy` must be all `true`, and `uses_left_after` must equal `uses_left_before`. Each entry in `denials` gives its `denial_code`. The expected codes are `link_not_found`, `link_statement_unavailable` (wrong worker), `link_expired`, `link_revoked`, `link_used_up` and `link_inactive` (the worker has left). `no_file` false means a file was served where it should not have been.
- `kiosk_only_statement_support`: `legacy_clock_tables_read` and `legacy_tables_written` must be empty.
- `active_clock_and_client_portal_reachability`: `phone`, `kiosk` and `client_portal` hold the proof. Every value must be `true`, and `printable_pay_stubs` above zero.
- `detached_legacy_isolation_and_rollback`: `legacy_sources.active_after` must be 0. `legacy_network_attempts` counts `network`, `legacy_client` and `legacy_source_host`, and all must be 0. A rehearsal check that tried to reach the network fails with `error_class` `...NetworkFence::LegacyNetworkAttempt`, which names the dependency to remove. `legacy_tables_written` must be empty; `legacy_clock_tables_read` is listed for the record. `persisted_changes` must be empty, `outbound` must show `mail`, `jobs` and `transport` at 0, and every entry in `rows_unchanged` must be `true`. If this check fails, treat the copy as unsafe, stop, and tell engineering.
- Any check that raised fails with only its `error_class`.

## If something fails

1. Don't detach the prior service. Tell engineering.
2. Keep the JSON report and its digest. Don't paste anything else.
3. Fix the data or the code the failing check names, then run the check again. A `fail` clears only when a fresh run passes. An `INCOMPLETE` clears only when the missing evidence exists in the copy and the run passes.
4. An exit with `Set COMPANY_ID`, `COMPANY_ID must be a positive whole number`, `Company not found` or `EXPECTED_COMPANY_NAME does not match the company`, and no JSON, means the task refused before reading.

## What this does not do

- It does not detach `aire-services`, change a time source outside the rolled-back savepoint, send a pay stub, spend a link's use, or turn any switch on or off.
- It does not download the live link's PDF, so it proves the file is still found, not that storage serves its bytes. The download path's own specs cover storage.
- It does not replace the p4.02 continuity check ([AIRE_CUTOVER_CONTINUITY.md](AIRE_CUTOVER_CONTINUITY.md)), which covers links issued before the switch and late legacy work. Run both.
