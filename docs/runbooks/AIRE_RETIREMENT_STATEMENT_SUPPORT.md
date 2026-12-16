# AIRE retirement: worker statements and support with the prior service detached

This runbook covers one check for Phase 5 (p5.03, #899): `timekeeping_retirement:verify_statement_support`. Once the prior timekeeping service (`aire-services`) is detached, workers must still get their pay stubs and the help around them, and the native clock and the client portals must keep working. The check proves that on a rehearsal copy before anyone detaches the real thing.

It adds no migration and no new table. The check itself only reads and rehearses. One small change ships with it: an emailed pay stub link whose pay stub is no longer that worker's to download now says "This link isn't active anymore" when it is opened, instead of showing the employer, the worker's first name and the pay date and then refusing the download (see [Link pages](#link-pages)).

Never paste a worker's name, email, token, pay amount or bank detail into the retirement log, a ticket or chat. The check's output has none of those: only IDs, closed codes, counts, ISO dates and a digest. Its error messages never repeat what you typed.

## What must stay true

| # | Promise | How it is checked |
| - | ------- | ----------------- |
| 1 | A former worker who is still allowed in can open their pay stubs in the employee app. One who is not allowed in is turned away. | Each former login is first judged eligible or not from its own rows: former, access not yet ended, not locked, and an active login. It is then opened the way the employee app opens it: an active login with payroll access, the link among that login's portal-eligible links, the link openable from the company's own web address, and the company's pay stubs switch on. The two answers must agree. An eligible login the app refuses fails the check, so does an ineligible one it opens, and an error is never counted as a refusal. An eligible login must list real statements through `EmployeeStatements` (a withdrawal notice alone doesn't count), none dated after its access ends, and every one of them must be found again by its ID. Then, on one eligible login, each refusal is rehearsed on its own: access ended, login revoked, login turned off, another login asking for that link, and the worker's statements asked for in a real second company, inside that company's own tenant scope. |
| 2 | A kiosk-only worker (no employee app login) can still ask for a pay stub at the kiosk, and staff can still see and handle the request. | The staff member is a real login that the admin controllers would let open the pay stub request list, dismiss a request and pair a kiosk for this company (the same staff workspace, capability, company access and practice copy checks they run). A kiosk is paired and the worker signs in the way a real one does. The request goes through `Timekeeping::KioskStatementRequests`; staff's view of it, the worker's statement list and a dismissal go through `WorkerStatements::Delivery`. The worker needs an address on file, a statement that can be sent, and an address a send would actually go to (the employee app on, and a demo company's allow list). Sending is never tried. |
| 3 | A pay stub link that was already emailed keeps the downloads it has left and still works. Links that should not work still do not. | The newest live link is chosen, and its downloads left, use count and expiry are written down in the read-only inventory, before anything is detached. Its page, served by its own ID, must show exactly those. A copy of it (only the token differs) is resolved through the public path outside any company scope, then served inside it. A second copy is redeemed once: the PDF comes back from storage and matches the posted document's SHA-256, exactly one use is spent, and the download is in the audit log. Six refusals follow, each on its own copy: an unknown token, a link bound to another worker, an expired link, a revoked link, a used-up link (`uses_left` 0) and a link whose worker has since left. Each must be refused on its page (no employer, name, date or allowance) and on download, with its own code, before any file is read or any use is spent. The live link itself is never downloaded, and its downloads left must be unchanged after the rollback. |
| 4 | The native phone clock, the kiosk and the client portals stay reachable. | The phone clock's own answers for a current worker with an active login: `can_clock?` must be true, and the status it serves must say `can_clock` too. A kiosk session starts for a worker assigned to a site. The company's client portal: a client login passes its gates (a client login with payroll access and access to the company), and the pay stub list it reads has printable stubs; a client manager gets client timekeeping and the Who's Working board. Each ready practice copy of the company (see [PRACTICE_COPIES.md](../PRACTICE_COPIES.md)) with a practice client login: the practice portal opens for that login and serves the copy's pay stub list, inside the copy's own tenant scope. Client timekeeping stays closed in a practice copy by design, so it is not asked for there. `exercised` in the report lists which of these ran. |
| 5 | Nothing depends on the prior service, and nothing the rehearsal did is left behind. | Inside the rehearsal every legacy time source the company has is turned off. While it runs, any HTTP connection from any thread, and any attempt to build the legacy time tracking client, is refused before it opens and counted, including attempts at the legacy source's own host. The mail interceptor is registered only for the rehearsal and removed when it ends, even on an error. No legacy table may be written. After the rollback, the time sources, the pay stub links, the employee logins, the employees, the organization's users, kiosk worker credentials, kiosk devices, kiosk sessions and the clock fingerprint must be exactly as before; mail, jobs and portal sends must all be zero; and the live link must have the same downloads left as at the start. |

## Where it may run

The check has two parts.

- **Starting inventory.** It reads the company's starting state in a transaction the database holds read-only, which is always rolled back. This part can run anywhere, including production.
- **Rehearsal.** Checks 1 to 5 need rows. They write inside a savepoint that is always rolled back. They run in a non-production Rails environment, or on a production build only with `DEPLOYMENT_ENV=rehearsal`, which must pass the rehearsal deployment's own checks. Unlike the p4.02 continuity check, a production build marked `staging` or `local` does not qualify. Follow [Recovery drill, section 4](RECOVERY_DRILL.md#4-isolation-and-safety-rules) for any database restored from production: confirm the target before every command, never start a worker against it, and quarantine its copied outbound queues.

On any other production build the rehearsal does not run. All five checks are reported `not_run` (reason `isolated_rehearsal_required`, or `isolated_environment_required` / `isolated_environment_invalid` from the shared isolation rules), the report is incomplete, and the task exits non-zero. That is the right answer there: production can show its starting inventory, and only a rehearsal copy proves the rest.

The redemption in check 3 reads the PDF from document storage. A rehearsal deployment keeps that storage on local disk. If storage were remote, the network fence would refuse the read and the check would fail, which is the intended answer.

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

- The phone clock and the employee app's pay stubs are on, and a staff login in the company's organization can manage the company's timekeeping and pay stub requests.
- A former worker has a former login whose access has not ended, and at least one posted pay stub (not withdrawn) dated on or before that end. A second company exists in the database.
- A pay stub link is still active (links last 72 hours, so send one shortly before the run) for a current worker, with at least one download left, and its PDF is in the copy's document storage. A second current worker exists for the wrong-worker refusal.
- A current worker with no employee app login is assigned to an active site, has an address on file that a send would go to, a posted pay stub, and no open request.
- A current worker has an active employee app login that can use the phone clock.
- A client login and a client manager have access to the company, and the company has at least one finished pay run with printable pay stubs.

A copy without one of these gives an incomplete report, and the reason codes below say which one is missing.

## Reading the report

The top level has `contract`, `company_id`, `as_of`, `rehearsal_ran`, `checks`, `summary`, `incomplete`, `incomplete_checks`, `passed` and `digest_sha256`.

Each check has one of four statuses:

- `pass`: it ran and held.
- `fail`: it ran and found a problem. Don't detach anything until it is fixed and a fresh run passes.
- `not_applicable`: it had nothing to check, or read only part of what it had to, with a `reason`.
- `not_run`: it was not allowed to run here (see "Where it may run").

`starting_inventory` is not mandatory. It records the legacy sources (total and active), whether the phone clock, pay stub links and employee app pay stubs are on, former and revoked login counts, link states, the live link's ID and downloads left, and open kiosk requests. It fails only if a link has a malformed digest or belongs to another company or worker.

The other five are mandatory. One that is `not_applicable`, `not_run` or missing makes `incomplete` true and `passed` false, and `incomplete_checks` names it.

| Check | `not_applicable` reasons |
| ----- | ------------------------ |
| `former_worker_statement_access` | `employee_app_pay_stubs_off`; `no_former_worker_login`; `statement_history_truncated` (a former worker's history ran past 25 pages, so not every statement was checked); `no_eligible_former_worker_with_statements`; `no_second_login_for_wrong_login_probe`; `no_second_company_for_wrong_company_probe`. |
| `kiosk_only_statement_support` | `statement_links_unavailable`; `no_kiosk_only_worker_available` (everyone has a login or an open request); `no_kiosk_site_assignment`; `no_kiosk_worker_with_email_on_file`; `no_kiosk_worker_with_sendable_statement`; `no_authorized_staff_user`. |
| `preexisting_link_allowance_and_denials` | `statement_links_unavailable`; `no_preexisting_active_link`; `no_second_worker_for_wrong_worker_probe`. |
| `active_clock_and_client_portal_reachability` | The first reason among its parts: `phone_clock_off`; `no_phone_clock_worker`; `no_authorized_staff_user`; `no_kiosk_site_assignment`; `no_client_portal_user`; `no_printable_pay_stubs`; `no_client_manager`. Every part is still tried and shown. |
| `detached_legacy_isolation_and_rollback` | none: it passes or fails. |

What to look at when a check fails:

- `former_worker_statement_access`: `eligible_refused` (an eligible login the app turned away) and `ineligible_opened` (an ineligible login it let in) must be 0. `probes` shows `refused` or `opened` for each rehearsed refusal, and `opened` is the failure. `scope_violations` (a statement from another company or worker), `round_trip_failures` (listed but not found again), `access_bound_violations` (a statement dated after the login's access ends) and `error_classes` (an error's class name, never its message) must be 0. `withdrawn_notices` counts withdrawal notices, which are listed but are not evidence.
- `kiosk_only_statement_support`: `recipient_eligible` must be true; `recipient_refusal` names why a send would not go (`no_email_on_file`, `employee_app_off`, `recipient_not_allowed`). `legacy_clock_tables_read` and `legacy_tables_written` must be empty.
- `preexisting_link_allowance_and_denials`: `own_page`, `active_copy` and `redemption` must be all `true`, and `uses_left_after` must equal `uses_left_before`. `redemption.refused_with` names a download that failed (for example `statement_unavailable` when the PDF is missing from storage). Each entry in `denials` gives its `denial_code`: `link_not_found`, `link_statement_unavailable` (wrong worker), `link_expired`, `link_revoked`, `link_used_up` and `link_inactive` (the worker has left). `page_refused` false means a refused link's page still named something; `no_file` false means a file was served where it should not have been.
- `active_clock_and_client_portal_reachability`: `phone`, `kiosk` and `client_portal` hold the proof, and any `false` fails the check. `phone.can_clock` is the phone clock's own answer. In `client_portal`, `practice_portals_refused` above 0 means a ready practice copy's client portal turned its login away. `practice_copies_without_login` counts ready copies with no practice login, which are skipped, not failed. A part that raised shows only its `error_class`.
- `detached_legacy_isolation_and_rollback`: `legacy_sources.active_after` must be 0. `legacy_network_attempts` counts `network`, `legacy_client` and `legacy_source_host`, and all must be 0. A rehearsal check that tried to reach the network fails with `error_class` `...NetworkFence::LegacyNetworkAttempt`, which names the dependency to remove. `legacy_tables_written` must be empty; `legacy_clock_tables_read` is listed for the record. `persisted_changes` must be empty, `outbound` must show `mail`, `jobs` and `transport` at 0, every entry in `rows_unchanged` must be `true`, and `live_link_uses_left_after_rollback` must equal the inventory's `live_link_uses_left`. If this check fails, treat the copy as unsafe, stop, and tell engineering.
- Any check that raised fails with only its `error_class`.

## Link pages

Opening an emailed pay stub link now checks that its pay stub is still that worker's to download, the same check a download already made. When it isn't (the pay stub was withdrawn, or the link names a pay stub that isn't the worker's), the page shows "This link isn't active anymore. Contact your employer if you need your pay stub." with no employer, first name, pay date or downloads left, and the audit log records the refusal as `statement_unavailable`. A download of that link is refused as before, with `link_statement_unavailable`. Links to pay stubs that are still there work exactly as before.

## If something fails

1. Don't detach the prior service. Tell engineering.
2. Keep the JSON report and its digest. Don't paste anything else.
3. Fix the data or the code the failing check names, then run the check again. A `fail` clears only when a fresh run passes. An `INCOMPLETE` clears only when the missing evidence exists in the copy and the run passes.
4. An exit with `Set COMPANY_ID`, `COMPANY_ID must be a positive whole number`, `Company not found` or `EXPECTED_COMPANY_NAME does not match the company`, and no JSON, means the task refused before reading.

## What this does not do

- It does not detach `aire-services`, change a time source outside the rolled-back savepoint, send a pay stub, spend a use on the live link, or turn any switch on or off. The one real download is of a disposable copy, inside the rolled-back savepoint.
- It does not replace the p4.02 continuity check ([AIRE_CUTOVER_CONTINUITY.md](AIRE_CUTOVER_CONTINUITY.md)), which covers links issued before the switch and late legacy work. Run both.
