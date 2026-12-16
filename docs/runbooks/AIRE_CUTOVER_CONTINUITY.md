# AIRE cutover: statement and late legacy work continuity

This runbook covers what must stay true for workers and for late legacy paperwork while a company moves from the AIRE clock to the native clock (Phase 4, p4.02, #893). It describes one check, `timekeeping_cutover:verify_continuity`, the guard that late legacy work has to pass through, and the operator procedure for the period ownership fence that decides when the guard is active ([Period ownership fence](#operator-procedure-period-ownership-fence-1116)).

Neither adds a migration or changes what a worker or a client sees. The check only reads and rehearses. The guard runs on live paths only for a company whose period ownership fence ([TIMEKEEPING_PERIOD_OWNERSHIP_FENCE.md](../TIMEKEEPING_PERIOD_OWNERSHIP_FENCE.md)) is `native_active`. Every other company, including one with a fence in any other state, works exactly as before (see [Live paths](#live-paths)).

Never paste a worker's name, email, token, pay amount or bank detail into the cutover log, a ticket or chat. The check's output has none of those: only IDs, codes, counts and hashes. Its error messages never repeat what you typed.

## Where it may run

The check has two halves, and they do not run in the same places.

- **Reads.** Current and older statements, the links already issued, and the archived evidence are read with the database refusing every write. These can run anywhere, including against production.
- **Rehearsals.** Proving a link variation, a kiosk request through the real kiosk and delivery services, and the late legacy work guard needs rows. They write inside a savepoint that is always rolled back. Even so, a rolled-back write still advances database sequences, and a restored production copy holds real client data. So the rehearsals run only in an isolated environment: a non-production Rails environment, or a production build with `DEPLOYMENT_ENV` set to `rehearsal` (which must pass the rehearsal deployment's own checks: no live keys, no outbound credentials, local storage), `staging` or `local`. Follow [Recovery drill, section 4](RECOVERY_DRILL.md#4-isolation-and-safety-rules) for any database restored from production: confirm the target before every command, never start a worker against it, and quarantine its copied outbound queues.

On a production build that is not an isolated rehearsal, the rehearsals do not run at all. Each is reported `not_run`, the report is incomplete, and the task exits non-zero. That is the intended answer there: production can prove the reads, and a rehearsal copy proves the rest.

Inside a rehearsal every outbound path is refused before it dispatches, not just counted: mail is stopped by a mail interceptor before the delivery method runs, any job enqueue (single or bulk) raises before the queue adapter sees it, and the portal email transport raises before it sends. An attempt fails that rehearsal and the isolation check. SQL parameter logging is switched off for the whole run, so a denied-link audit write can't put a worker's name in a debug log.

## What must stay true

`native_effective_on` is the date the native clock takes over. Periods that ended before it are prior periods.

| # | Promise | How it is checked |
| - | ------- | ----------------- |
| 1 | A worker can still get a current pay stub and older ones, whether the worker is current or separated, and only from their own company. | Statements are read the way the employee app reads them. The check needs a current statement, older statements for the same worker, and history from before the boundary. Each is checked to belong to this company and this worker and looked up again by its ID. A separated worker with a former login is held to that login's access end date. |
| 2 | A pay stub link issued before the switch keeps working until it expires, is revoked or is used up. | Every still-valid link must have well-formed digests, belong to this company and worker, and point to a statement that still resolves, and at least one must have been issued before the boundary. In a rolled-back copy of that link (same expiry, same download allowance, only the token differs) the link is resolved outside any company scope and its page served inside it, as a real public request does. An expired, a used-up and a revoked copy are each refused. No file is read and no use is spent. |
| 3 | A kiosk-only worker (no employee app login) can still ask for a pay stub, and the office can still answer it. | In a rolled-back savepoint, a kiosk is paired and the worker signs in the way a real one does. The request goes through `Timekeeping::KioskStatementRequests`, and staff's view of it, the worker's statement list and a dismissal go through `WorkerStatements::Delivery`. The worker needs an address on file and a statement that can be sent, or the check cannot pass. Sending itself is not tried. No statement-path query writes a legacy table or reads the live legacy clock (its source, imports or AIRE), and clock ownership is unchanged. |
| 4 | Archived AIRE pay document evidence keeps its checksums. | For the newest verified external workforce snapshot, every `pay_document_*` record is re-hashed (SHA-256) and its stored bytes checked as canonical JSON. This is optional: with no verified snapshot it is `not_applicable` and does not hold the report back. |
| 5 | A late legacy correction, cancellation or receipt keeps its prior-period scope. | The guard allows it only for an obligation that exists in the company, covers exactly the period given, and ended before `native_effective_on`. A period that ends on the boundary, spans it or comes after it is refused with `prior_period_scope_required`. |
| 6 | A repeat or an interrupted retry keeps the original evidence. | See "Late legacy work" below. |
| 7 | Late legacy work cannot reopen the legacy clock. | The clock fingerprint (clock switches, native pay authorizations, the legacy time source, the period cutoffs, AIRE lock-time overrides and the period ownership fence's state, date, generation, activation and rollback times and bound source) must be the same before and after the work, or the work is undone with `legacy_clock_reopen_forbidden`. |
| 8 | Late legacy work cannot pay twice. | One live correction payment per obligation, and a cancelled or replaced payment can never run again. See below. |

## Run the check

```bash
cd api
bin/rails timekeeping_cutover:verify_continuity \
  COMPANY_ID=<id> NATIVE_EFFECTIVE_ON=2026-12-21 EXPECTED_COMPANY_NAME='<exact company name>'
```

- `COMPANY_ID` (a positive whole number) and `NATIVE_EFFECTIVE_ON` (YYYY-MM-DD) are required. `EXPECTED_COMPANY_NAME` is optional but worth setting: the task stops if the company's name differs.
- The first line on stderr is `DB target (<env>): <database> <host> <port>`, printed before anything is read. Stop if it is not the database you meant.
- stdout is one JSON report.
- The exit status is zero only when every mandatory check passed with evidence. stderr ends with `OK: ...` and the digest, or with `FAILED: ...` (a check failed) or `INCOMPLETE: ...` (nothing failed, but a mandatory check did not run or had nothing to check). Incomplete is not a pass.

Save the JSON and its `digest_sha256` in the cutover log. The digest covers the whole report in a fixed key order, so two runs over the same data give the same digest. Run it on the rehearsal copy until it passes, run the reads on production right before the window, and again after the switch and once the first post-cutover pay run is closed.

### What the rehearsal copy needs

A pass needs positive evidence, so the copy must hold it. Before a run, confirm in the copy:

- The company is a demo company in the pay stubs program (phone clock on, employee app pay stubs on), and an admin user exists in its organization.
- At least one worker has two or more posted pay stubs, with at least one dated before `native_effective_on`.
- At least one pay stub link was issued before `native_effective_on` and is still active (links last 72 hours, so issue it shortly before).
- At least one current worker has no employee app login, is assigned to an active site, has an address on file and a posted pay stub, and has no open request.

A copy without these gives an incomplete report, and the reasons below say which one is missing.

## Reading the report

The report has two parts, `statement_continuity` and `late_legacy_work`, and a top level `failed`, `incomplete` and `passed`.

Each check in `statement_continuity.checks` has one of four statuses:

- `pass`: the check ran and held.
- `fail`: the check ran and found a problem. The window does not start (or, after the switch, escalate) until it is fixed and a re-run passes.
- `not_applicable`: the check had nothing to check, with a `reason`.
- `not_run`: the check was not allowed to run here (see "Where it may run").

Every check except `archived_evidence_checksums` is mandatory. A mandatory check that is `not_applicable`, `not_run` or missing from the results makes `incomplete` true and `passed` false, and `incomplete_checks` names it. The summary counts all four statuses.

| Check | `not_applicable` reasons and what they mean |
| ----- | ------------------------------------------ |
| `current_and_historical_statements` | `no_statements`; `missing_older_statement_coverage` (no worker has two or more); `missing_historical_coverage` (nothing dated before the boundary). |
| `issued_link_continuity` | `no_links`, or `no_valid_pre_cutover_link` (links exist, but none is still valid and issued before the boundary). |
| `issued_link_resolution` | `statements_feature_off`, or `no_pre_cutover_link_to_resolve` (no pre-boundary link is active with a current worker and a statement that still resolves). |
| `kiosk_only_path` | `statements_feature_off`; `no_kiosk_only_worker_available` (everyone has a login or an open request); `no_kiosk_site_assignment`; `no_kiosk_worker_with_email_on_file`; `no_kiosk_worker_with_sendable_statement`; `no_operator_user`. |
| `archived_evidence_checksums` (optional) | `no_verified_snapshot`, or `no_pay_document_records` in the newest verified snapshot. |

Things worth knowing when a check fails:

- `current_and_historical_statements` reports `scope_violations` (a row from another company or worker), `round_trip_failures` (listed but not found again by its ID), `access_bound_violations` (a statement past a separated worker's access end) and `error_classes` (the class name of a read error, never its message). `truncated` and `workers_history_capped` say the sample was limited (500 workers, 25 pages each), not that anything failed.
- `issued_link_continuity` fails on `unreachable_feature_off`: a valid link exists but the statements feature is off, so the link would stop working. Turn the feature back on or revoke the links on purpose; do not let the switch strand them silently.
- `kiosk_only_path` reports `legacy_clock_tables_read` and `legacy_tables_written`; either must be empty. `legacy_history_tables_read` lists frozen paid-hours history a pay stub's own reads touch (for example `time_tracking_entry_allocations`). That is expected and does not fail the check.
- `rollback_isolation` is the proof that the rehearsal was clean: `persisted_changes` is empty (no watched table changed its row count or highest ID for this company) and `outbound` shows `mail`, `jobs` and `transport` all at 0. If it fails, treat the copy as unsafe, stop, and tell engineering.
- A rehearsal that raises fails with only its `error_class`.

## Late legacy work

A legacy correction, a legacy payment cancellation or a legacy delivery receipt can arrive after the switch, for a period that closed before it. `Timekeeping::Cutover::LegacyContinuityGuard` is how that work goes through. The live paths below reach it through `Timekeeping::Cutover::LiveLegacyWork`.

The caller gives the guard an `action_type` (`correction`, `cancellation` or `receipt`), a `target_obligation_key`, the period, an `idempotency_key` of its own choosing and the SHA-256 of the original evidence. A cancellation also names `target_payment_idempotency_key`, the key of the one payment it retires. The work itself runs as a block that returns a small hash.

- **Obligations.** Only `payroll_item:<id>`, `late_correction:<id>` and `late_hours_run:<id>` (checked against the run's origin pay period) are accepted; any other kind is `invalid_request`, including on a request object built earlier, which is revalidated every time. The obligation must exist in the company and cover exactly the period given (`obligation_not_found`, `obligation_period_mismatch`). The caller's dates are never trusted on their own, and the period must end before `native_effective_on`.
- **Repeat.** The same key with the same request returns the first outcome and runs nothing. No row is added.
- **Interrupted retry.** The guard saves a start row (the original evidence) before the work runs, inside the caller's transaction. What a retry finds depends on whether that transaction commits:
  - If the caller's whole transaction rolls back (a crash, or an error the caller doesn't handle, as on the exact-line correction, check delivery, void and reversal paths), the start row and the work roll back together. Nothing is recorded, and a retry starts from scratch as a new request.
  - If the caller handles the failure and commits anyway (the late-hours import: the saved claim and the run's error commit while the import savepoint rolls back), the start row survives. A retry with the same key finds it, keeps its evidence and runs the work once to completion, provided its payment is still allowed (see the next two points).

  Either way, retry with the same key.
- **Conflict.** The same key with different evidence, action, obligation, period or cancelled payment is `evidence_conflict`. Nothing is merged and nothing is written.
- **One live payment.** A correction is refused with `duplicate_payment_blocked` while another correction on the obligation is live (started and not retired), or a committed payroll already paid its late-correction plan. This check runs for a new correction and for a resumed one.
- **Retirement.** A cancellation retires exactly the payment key it names, and nothing else, and only when it completed with `status` `cancelled`. A cancellation that returns `pending` is recorded but retires nothing, so the payment stays live and a replacement is still refused until a confirmed cancellation completes. A retired key is `payment_retired` for good, including to finish an interrupted run: if payment A was interrupted, then cancelled, and replacement B went through, A cannot be resumed to pay a second time. Cancelling a different key frees nothing. Cancellations and receipts never create a payment and are never refused as duplicates.
- **Clock.** The work runs in its own savepoint. If the clock fingerprint differs afterward, the work is undone and no completion is recorded. The start row stays only where the caller's transaction commits anyway (see "Interrupted retry"). The fingerprint includes AIRE's lock-time overrides, so a change to a period's lock time is caught too.
- **Outcome.** The block's result may hold only these named fields, or the work is refused with `invalid_request`: `status` (one of `applied`, `cancelled`, `received`, `superseded`, `pending`); the record IDs `payment_id`, `payroll_item_id`, `pay_period_id`, `check_id`, `correction_id`, `cancellation_id`, `receipt_id`; the digests `source_sha256`, `receipt_sha256`, `payload_sha256`; the counts `applied_count`, `line_count`; the totals `paid_total`, `gross_total`, `net_total`; and `result_code`, which must be one of `paid_in_full`, `partial_payment`, `cancelled_in_full`, `receipt_recorded`, `no_change`. Any other field name, or any other value, is refused. No free text.

### Live paths

`LegacyContinuityGuard.for_active_cutover(company)` returns a guard only when the company's fence row is `native_active` with a `native_effective_on`. Otherwise it returns nothing and each path below runs exactly as it did before this change. Each path first takes Organization and then Company, the same order the fence transitions use, before any of its own row locks. Then it reads the fence row `FOR SHARE`, and takes the guard's advisory locks last. The held Company lock conflicts with the transitions' Company `FOR NO KEY UPDATE`, so a fence step waits for in-flight late work to commit, and late work that starts afterwards sees the new state. The fingerprint check still covers every fence column as a second line of defense (`legacy_clock_reopen_forbidden`).

| Path | When the guard runs | Action, obligation and key |
| ---- | ------------------- | -------------------------- |
| Exact-line accounting correction (`TimeTracking::ExactLineCorrectionService#confirm!`) | Every new correction (a confirm that replays a committed disposition returns it as before) | `correction` on `payroll_item:<original paycheck>`, keyed to the source, batch and exact line, evidence = the reviewed proof digest. A second live correction on the same original paycheck is `duplicate_payment_blocked`. |
| Late-hours payment (`TimeTracking::LateHoursRunService`, create, retry and resume) | The import step, after the source claim is saved | `correction` on `late_hours_run:<run>`, keyed to the run's request ID, evidence = the saved request, selection and claimed batch. The origin period must end before `native_effective_on`. A failed import keeps its start row, so a retry resumes it with the same evidence. |
| Late-hours cancellation (`LateHoursRunService#cancel!`) | Only when the guard saw that run's payment start | `cancellation` retiring the run's payment key. A claim that never reached the import cancels as before. |
| Check delivery (`PayrollItem#mark_delivered!`) | Paycheck period ends before `native_effective_on` | `receipt` on `payroll_item:<paycheck>`, keyed to the check number, evidence = delivery date, method and evidence reference. The same delivery again returns the first event; a different date, method or reference for the same check is `evidence_conflict`. |
| Check void (`PayrollItem#void!`) | Paycheck period ends before `native_effective_on` | `cancellation` on `payroll_item:<paycheck>`, retiring that check number's instrument key. |
| Paycheck reversal (`ReversePaycheckService`) | Paycheck period ends before `native_effective_on` | `cancellation` on `payroll_item:<paycheck>`, retiring that paycheck's key. Its check void inside it is recorded as its own cancellation. |

Check delivery, void, reprint and reversal for a native period (ending on or after `native_effective_on`) never go through the guard. Exact-line corrections and late-hours runs for those periods are refused earlier by the fence itself (`period_owned_by_native_timekeeping`). A refusal reaches the operator as the guard's fixed message (an ordinary 422) and never includes a name or an amount.

Two current limits: an exact-line corrective paycheck is accounting-only and can't be voided or reversed (both are held while a source accounting correction is linked), so no live path cancels one. And late-correction plans (`PayrollSourceFreshness`) apply only to payrolls with native time, which a prior legacy period never has, so they are not wired.

### The ledger

The saved rows go to the existing append-only audit log, action `timekeeping_cutover#legacy_work_started` / `timekeeping_cutover#legacy_work_completed`, record type `LegacyContinuityLedger`, actor "Cutover continuity guard". Each holds the SHA-256 of the idempotency key (never the key text, so a name typed into a key can't land there), the obligation record ID, the period, the evidence hash and the allowlisted outcome. Because nothing in that table can be edited or deleted, a wrong key is not fixable by deleting it.

The `late_legacy_work` part of the report is the guard's own rehearsal, run in a rolled-back savepoint with synthetic obligations that exist only while a rehearsal runs. It does not run outside an isolated environment (then it is `not_run` and `incomplete`). Each of these must show `passed: true`:

| Check | What it proves |
| ----- | -------------- |
| `correction_prior_period` | A prior-period correction runs once and saves its start and completion. |
| `identical_repeat_returns_original` | A repeat returns the original outcome and evidence, runs nothing and adds no row. |
| `interrupted_retry_resumes_original` | An interrupted run keeps its start row, and the retry completes it once. |
| `conflicting_retry_refused` | The same key with different evidence is refused and writes nothing. |
| `cancellation_and_receipt_prior_period` | A cancellation (naming its payment) and a receipt both go through for a prior period. |
| `duplicate_payment_refused` | A second live payment is refused, a replacement after a cancellation is allowed, and a second key on a live obligation is refused. |
| `retired_payment_not_resumed` | An interrupted payment that was cancelled and replaced is refused with `payment_retired` and never runs. |
| `prior_period_scope_enforced` | On the boundary and across it are refused, one day earlier is allowed, for all three actions. |
| `legacy_clock_not_reopened` | The real clock fingerprint did not move during the rehearsal, and a simulated change is refused. |
| `rollback_isolation` | Nothing was written, nothing was sent. |

The clock-reopen refusal is rehearsed with a simulated change, because the rehearsal must not touch real clock state. The real-change paths (a period cutoff, an AIRE lock-time override) are covered by the guard's spec, which changes them inside the work and sees it undone.

## If something fails

1. Don't start the window, or, if the switch has happened, stop new legacy paperwork and tell engineering.
2. Keep the JSON report and its digest. Don't paste anything else.
3. Fix the data or the setting the failing check names, then run the check again. A `fail` clears only when a fresh run passes, and an `INCOMPLETE` clears only when the missing evidence exists and the run passes.
4. An exit with `Set COMPANY_ID`, `Company not found`, `EXPECTED_COMPANY_NAME does not match` or a date message and no JSON means the task refused before reading.

## What this does not do

- It does not send a pay stub, spend a link's use, post a correction, cancel a check, or turn any switch on or off. The rehearsals roll back and refuse every outbound path.
- It does not change the period ownership fence. The live paths above use the guard only while the fence is `native_active`.
- It does not replace the AIRE history snapshot verification (`workforce_history:verify_snapshot`); check 4 only re-hashes pay document records of a snapshot that is already verified.

## Operator procedure: period ownership fence (#1116)

The fence decides who owns each pay period by date and is what turns the guard on. The full contract is in [TIMEKEEPING_PERIOD_OWNERSHIP_FENCE.md](../TIMEKEEPING_PERIOD_OWNERSHIP_FENCE.md). This is the operator's order of work.

**Gate.** A real company stays dark (`404 module_switched_off`) unless `PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED=true` is set for the approved cutover or an isolated rehearsal. `aire-services` reads the same variable. Demo companies are open without it. Most steps also need Phone clock and cutoff controls on; the two sequences below say when they may be off. Turn the variable on only for the window and only after the continuity check passes.

**Endpoints** (firm admins; under `/api/v1/admin`, scoped to the current company):

| Step | Request |
| ---- | ------- |
| Read state | `GET timekeeping_period_ownership_fence` |
| Read in-flight native work | `GET timekeeping_period_ownership_fence/inventory` |
| Start the handoff | `POST timekeeping_period_ownership_fence/begin_activation` with `native_effective_on` (and optionally `time_tracking_source_id`) |
| Finish the handoff | `POST timekeeping_period_ownership_fence/complete_activation` with `external_fence_verification`, the signed proof `aire-services` produces (omit only for a company with no active source) |
| Start a rollback | `POST timekeeping_period_ownership_fence/begin_rollback` |
| Finish a rollback | `POST timekeeping_period_ownership_fence/complete_rollback` |

Every `POST` sends a fresh `request_id` (a UUID you generate and write in the cutover log before sending), `expected_generation` (the `activation_generation` from your last read; `0` when there is no fence yet) and `reason` (1 to 500 characters, no names or amounts).

**Order with an active external source (AIRE).** Phone clock stays off while the source is active and unbound, so `GET`, `inventory` and `begin_activation` are open with the switches off (`armable?`).

1. `GET` the fence and its inventory. Close every open native shift and resolve any pay period that spans the date.
2. `begin_activation` with Phone clock off. It binds the active source. Pass the returned `external_fence_request` to `aire-services` exactly as received.
3. Turn on Phone clock and cutoff controls. Native dates stay closed while the fence is `activating_native`.
4. When `aire-services` returns its signed proof, send it unchanged as `external_fence_verification` in `complete_activation`. The fence becomes `native_active`, and from then on the live paths above use the guard for prior-period work.
5. Run `timekeeping_cutover:verify_continuity` again and save the report and digest.

**Order with no active external source (today's demo companies).** Nothing makes the company armable, so every step needs both switches on first. Calling `begin_activation` with either switch off is `404 module_switched_off`.

1. Turn on Phone clock and cutoff controls.
2. `GET` the fence and its inventory, and clear any open native shift or spanning pay period as above.
3. `begin_activation`. No source is bound, so there is no external proof to wait for.
4. `complete_activation` without `external_fence_verification`. The fence becomes `native_active`.
5. Run `timekeeping_cutover:verify_continuity` again and save the report and digest.

**Lost responses and retries.** If a response is lost, resend the same body with the same `request_id`. A response with `X-Idempotent-Replay: true` is the recorded result of the first attempt, not a new step; record it as such. Never reuse a `request_id` for a different step (`409 request_reused`). A `409 stale_fence_generation` means someone else moved the fence: `GET` it again, and decide before you send anything with the new generation.

**Aborting with the switches off.** If an activation stops before `native_active` and Phone clock or cutoff controls are off, `GET`, `inventory`, `begin_rollback` and `complete_rollback` stay open (`abortable?`). A retry of the `complete_rollback` that finished such an abort, with its original `request_id`, still replays its release after the fence is back to `legacy_only` (`abort_replayable?`). A fence that reached `native_active` needs both switches on to roll back.

**Rollback release.** `complete_rollback` answers with `external_release`. Pass it to `aire-services` byte for byte; it reopens its writer only after verifying the checksum, signature and a newer `activation_generation`. A replay returns the same release only while the fence is still `legacy_only` at that generation. After a later activation the replay carries no release, so never re-sign or rebuild one by hand.

**Logging.** The cutover log, tickets and chat get request IDs, generations, states, codes, counts and digests only. Never paste a worker's name, email, token, pay amount or bank detail, and never paste the proof or release signatures or the source shared secret.
