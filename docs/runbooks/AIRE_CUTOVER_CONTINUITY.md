# AIRE cutover: statement and late legacy work continuity

This runbook covers what must stay true for workers and for late legacy paperwork while a company moves from the AIRE clock to the native clock (Phase 4, p4.02, #893). It describes one read-only check, `timekeeping_cutover:verify_continuity`, and the guard that late legacy work has to pass through.

Both are dark. Nothing in the live app calls them yet, they add no migration, and they change nothing a worker or a client can see. Run the check as many times as you like; it leaves nothing behind.

Never paste a worker's name, email, token, pay amount or bank detail into the cutover log, a ticket or chat. The check's output has none of those: only IDs, codes, counts and hashes.

## What must stay true

`native_effective_on` is the date the native clock takes over. Periods that ended before it are prior periods.

| # | Promise | How it is checked |
| - | ------- | ----------------- |
| 1 | A worker can still get a current pay stub and an older one, whether the worker is current or separated, and only from their own company. | Statements are read the way the employee app reads them. Each is counted before or on/after the boundary, checked to belong to this company and this worker, and looked up again by its ID. A separated worker with a former login is held to that login's access end date. |
| 2 | A pay stub link issued before the switch keeps working until it expires, is revoked or is used up. | Every still-valid link must have a well-formed token digest, belong to this company and worker, and point to a statement that still resolves. In a rolled-back copy, an active link resolves to its company and serves its page, and an expired, used-up and revoked copy are each refused. No file is read and no use is spent. |
| 3 | A kiosk-only worker (no employee app login) can still ask for a pay stub, and the office can still answer it. | In a rolled-back copy, the request a kiosk makes is recorded, a second open request is refused, a statement is there for staff to send, and the request can be fulfilled. The request and link shapes hold no pay, address or token. Not one query touches `time_tracking_*` or `aire_*` tables, and clock ownership is unchanged. |
| 4 | Archived AIRE pay document evidence keeps its checksums. | For the newest verified external workforce snapshot, every `pay_document_*` record is re-hashed (SHA-256) and its stored bytes checked as canonical JSON. |
| 5 | A late legacy correction, cancellation or receipt keeps its prior-period scope. | The guard allows it only when the period ended before `native_effective_on`. A period that ends on the boundary, spans it or comes after it is refused with `prior_period_scope_required`. |
| 6 | A repeat or an interrupted retry keeps the original evidence. | See "Late legacy work" below. |
| 7 | Late legacy work cannot reopen the legacy clock. | The clock fingerprint (clock switches, native pay authorizations, the legacy time source and the period cutoffs) must be the same before and after the work, or the work is undone with `legacy_clock_reopen_forbidden`. |
| 8 | Late legacy work cannot pay twice. | One live correction payment per obligation, until a completed cancellation retires it. A second one is refused with `duplicate_payment_blocked`. |

## Run the check

Run it from a Rails console host for the environment you mean to check. It never writes, so production is fine, but name the target first and read it back.

```bash
cd api
bin/rails timekeeping_cutover:verify_continuity \
  COMPANY_ID=<id> NATIVE_EFFECTIVE_ON=2026-12-21 EXPECTED_COMPANY_NAME='<exact company name>'
```

- `COMPANY_ID` and `NATIVE_EFFECTIVE_ON` (YYYY-MM-DD) are required. `EXPECTED_COMPANY_NAME` is optional but worth setting: the task stops if the company's name differs.
- The first line on stderr is `DB target (<env>): <database> <host> <port>`, printed before anything is read. Stop if it is not the database you meant.
- stdout is one JSON report. stderr ends with `OK: ... Digest <sha256>` or, when something failed, `FAILED: ...`.
- The exit status is non-zero if any check failed.

Save the JSON and its `digest_sha256` in the cutover log. The digest covers the whole report in a fixed key order, so two runs over the same data give the same digest. Re-run it right before the window, right after the switch, and again once the first post-cutover pay run is closed.

## Reading the report

The report has two parts, `statement_continuity` and `late_legacy_work`, and a top-level `passed`.

Each check in `statement_continuity.checks` has one of three statuses:

- `pass`: the check ran and held.
- `fail`: the check ran and found a problem. The window does not start (or, after the switch, escalate) until it is fixed and a re-run passes.
- `not_applicable`: the check had nothing to check, with a `reason`. That is not a pass. Read the reason and decide whether the gap matters.

| Check | `not_applicable` reasons and what they mean |
| ----- | ------------------------------------------ |
| `current_and_historical_statements` | Nobody in the company has a statement yet. |
| `issued_link_continuity` | No pay stub link was ever issued. |
| `issued_link_resolution` | `statements_feature_off`: pay stub links are served only for a demo company with the phone clock and pay stubs on, so a company outside that program has no links to carry over. `no_valid_link_to_resolve`: no active link, with a worker who is still current and a statement that still resolves, exists to copy. |
| `kiosk_only_path` | `statements_feature_off` as above, or `no_kiosk_only_worker_available`: every current worker either has an employee app login or already has an open request. |
| `archived_evidence_checksums` | `no_verified_snapshot`, or `no_pay_document_records` in the newest verified snapshot. |

Things worth knowing when a check fails:

- `current_and_historical_statements` reports `scope_violations` (a row from another company or worker), `round_trip_failures` (listed but not found again by its ID), `access_bound_violations` (a statement past a separated worker's access end) and `error_classes` (the class name of a read error, never its message). `truncated` and `workers_history_capped` say the sample was limited (500 workers, 25 pages each), not that anything failed.
- `issued_link_continuity` fails on `unreachable_feature_off`: a valid link exists but the statements feature is off, so the link would stop working. Turn the feature back on or revoke the links on purpose; do not let the switch strand them silently.
- `rollback_isolation` is the proof that the check itself was clean: `persisted_changes` is empty (no watched table changed its row count or highest ID for this company) and `outbound` shows `mail`, `jobs` and `transport` all at 0. If it fails, treat the run as unsafe, stop, and tell engineering. The rehearsals roll back, but a sequence number may advance; that is not a change.
- A rehearsal that raises fails with only its `error_class`.

## Late legacy work

A legacy correction, a legacy payment cancellation or a legacy delivery receipt can arrive after the switch, for a period that closed before it. `Timekeeping::Cutover::LegacyContinuityGuard` is how that work is meant to go through once the cutover wires it in.

The caller gives the guard four things plus the period: an `action_type` (`correction`, `cancellation` or `receipt`), a `target_obligation_key` such as `payroll_item:123` or `late_correction:45`, an `idempotency_key` of its own choosing, and the SHA-256 of the original evidence. The work itself runs as a block that returns a small hash of IDs, codes, counts and totals.

- **Scope.** A `payroll_item:` or `late_correction:` obligation must exist in the company and cover exactly the period given (`obligation_not_found`, `obligation_period_mismatch`). The period must end before `native_effective_on`.
- **Repeat.** The same key with the same request returns the first outcome and runs nothing. No row is added.
- **Interrupted retry.** The guard saves a start row (the original evidence) before the work runs. If the process dies after that, the same request with the same key finds the start row, keeps its evidence and runs the work once to completion. Use the same key to retry. A different key is treated as a different request, and for a correction it is refused while the first is still unfinished.
- **Conflict.** The same key with different evidence, action, obligation or period is `evidence_conflict`. Nothing is merged and nothing is written.
- **One live payment.** For a correction, another live correction on the obligation, or a late-correction plan a committed payroll already paid, is `duplicate_payment_blocked`. A completed cancellation retires the live payment, so one replacement is then allowed. Cancellations and receipts never create a payment and are never refused as duplicates.
- **Clock.** The work runs in its own savepoint. If the clock fingerprint differs afterward, the work is undone, no completion is recorded and the start row stays so a corrected retry can resume.

The saved rows go to the existing append-only audit log, action `timekeeping_cutover#legacy_work_started` / `timekeeping_cutover#legacy_work_completed`, record type `LegacyContinuityLedger`, actor "Cutover continuity guard". Each carries the key, action, obligation, period, evidence hash and outcome, never a name or an account number. Because nothing can be edited or deleted there, a wrong key is not fixable by deleting it. Pick keys carefully, for example `late-<obligation>-<evidence hash prefix>`.

The `late_legacy_work` part of the report is the guard's own rehearsal, run in a rolled-back savepoint with synthetic obligations. Each of these must show `passed: true`:

| Check | What it proves |
| ----- | -------------- |
| `correction_prior_period` | A prior-period correction runs once and saves its start and completion. |
| `identical_repeat_returns_original` | A repeat returns the original outcome and evidence, runs nothing and adds no row. |
| `interrupted_retry_resumes_original` | An interrupted run keeps its start row, and the retry completes it once. |
| `conflicting_retry_refused` | The same key with different evidence is refused and writes nothing. |
| `cancellation_and_receipt_prior_period` | A cancellation and a receipt both go through for a prior period. |
| `duplicate_payment_refused` | A second live payment is refused, a replacement after a cancellation is allowed, and a second key on a live obligation is refused. |
| `prior_period_scope_enforced` | On the boundary and across it are refused, one day earlier is allowed, for all three actions. |
| `legacy_clock_not_reopened` | The real clock fingerprint did not move during the rehearsal, and a simulated change is refused. |
| `rollback_isolation` | Nothing was written, nothing was sent. |

The clock-reopen refusal is rehearsed with a simulated change, because the rehearsal must not touch real clock state. The real-change path is covered by the guard's spec, which changes a period cutoff inside the work and sees it undone.

## If something fails

1. Don't start the window, or, if the switch has happened, stop new legacy paperwork and tell engineering.
2. Keep the JSON report and its digest. Don't paste anything else.
3. Fix the data or the setting the failing check names, then run the check again. A `fail` clears only when a fresh run passes.
4. A `FAILED` exit with no JSON means the task refused before reading: a missing company, a name that didn't match, or a bad date. The stderr line says which.

## What this does not do

- It does not send a pay stub, create or use a link, answer a kiosk request, post a correction, cancel a check, or turn any switch on or off.
- It does not wire the guard into the live late-work paths. A later cutover slice does that, and until then no late legacy work is processed through it.
- It does not replace the AIRE history snapshot verification (`workforce_history:verify_snapshot`); check 4 only re-hashes pay document records of a snapshot that is already verified.
