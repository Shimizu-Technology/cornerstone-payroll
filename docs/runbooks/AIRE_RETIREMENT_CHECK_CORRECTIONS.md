# AIRE retirement: check corrections with the prior service detached

This runbook covers Phase 5 slice p5.04 (#901): voiding and reissuing a legacy AIRE paper check, and correcting a legacy AIRE payroll, once the prior timekeeping service (`aire-services`) is detached. It also covers the rehearsal that proves it: `timekeeping_retirement:verify_check_corrections`.

Everything here is **dark**. It runs only when both are true:

- `RETIREMENT_DETACHED_CHECK_CORRECTIONS_ENABLED` is `true` (spaces trimmed, any case), and
- the company is a demo company, or the build is not production, or it is a production build with `DEPLOYMENT_ENV=rehearsal` that passes the rehearsal deployment's own checks.

No real company in production can turn it on in this release. With the flag unset or `false`, every check action, PDF, void, reissue, renumbering, replacement, payment-method change and payroll correction runs exactly as before.

Never paste a worker's name, a bank reference, a check amount or a bank detail into the retirement log, a ticket or chat. The rehearsal's report has none of those: only IDs, closed codes, counts, ISO dates and digests.

## What must stay true

| # | Promise | How it is enforced |
| - | ------- | ------------------ |
| 1 | A replacement check is never released, and a whole-payroll void never releases a check's obligation, on the strength of a recovered paper check alone. Mobile or remote deposit may already be in flight. | Positive bank proof (`check_non_clearing_proofs`), bound to the exact paycheck, check number (by identity, so `03000` is `3000`) and cents. Four kinds only, each with the pending-presentment dispositions it may carry, checked by Ruby and by PostgreSQL `CHECK` constraints: a confirmed stop payment, a dishonored check with a stop placed, a stale-dated check the bank confirms it will not honor (at least 180 days after the check date), or a Positive Pay void together with the payer's own destruction attestation (a separate reference, never folded into the bank's, and never for a delivered check). A stop payment needs its expiry, and must still be in force on the Guam business date when the check is released. |
| 2 | A check that cleared is never retired. | The check's clearing history is read directly (`check_reconciliation_events`, newest `cleared` or `clearing_reversed` for the check number by identity). The status a check list shows says `voided` before `cleared`, so it is never trusted for this. The database's insert guard reads the same history again. |
| 3 | An interrupted or repeated action cannot issue twice or pay the same hours twice. | One transaction, in a fixed order, under the check write lock and the paycheck's row lock: the gate and the actor's authority, then the idempotency lookup, then every check, then the void event, the replacement number, the reissue event, the audit log, the proof (with its complete result) and finally the paycheck's new number. A retry with the same key and request gets the stored result and writes nothing. A different request under that key is a conflict. At most one retirement exists per check (a unique index). Any failure rolls everything back, the reserved number included. |
| 4 | The replacement keeps the original's identifiers and final disposition, and is released only while the original stays blocked. | The original check number, spelled exactly as the paycheck had it, stays on the paycheck (`reprint_of_check_number`), on the `voided` event and on the proof, which records `final_disposition`. Pay, taxes and hours never change. The obligation and its reserved AIRE hours stay with the paycheck. Every release of the replacement (its PDF, a batch download, a print run, marking it printed or prepared, and delivery) re-checks every original it replaced: the original's stop payment (renewals included) must still be in force today, and the original must show no unreversed clearing. A lapsed stop payment holds the replacement until it is renewed. |
| 5 | Every other way to change or print a detached check is closed. | One policy (`DetachedInstrumentRetirementPolicy`) under the same locks: reprint, replacement, payment-method change and renumbering an issued check are refused; a standalone void needs proof for the current check (or a zero-net statement with no instrument at all), never the absence of check activity; a single PDF, a batch download and a confirmed print run are re-read under lock and refused if the check number or cents changed, the check was voided since, or proof retired that number. A print run's stored bytes are read and integrity-checked first, then the check write lock is taken before the release fence and every paycheck in its manifest is verified. |
| 5a | A whole-payroll void never skips a paycheck. | Every detached paycheck of the payroll, including ones already voided, unnumbered or dispositioned, must be a genuine zero-net statement with no instrument evidence at all, or have its check covered: active whole-payroll proof for a live check, active proof for a check already voided, and every earlier check it replaced still blocked. A check voided earlier without bank proof holds the whole-payroll void. |
| 6 | Proof is evidence and never changes. | Append-only: row-level `BEFORE UPDATE OR DELETE` and statement-level `BEFORE TRUNCATE` triggers refuse every change. A stop payment is renewed by a new row naming the proof it extends (`stop_payment_renewal`), which works after the check was reissued. The migration refuses to roll back once any proof exists. |
| 7 | Receipts, status and time evidence stay readable, with no call to AIRE. | Retained AIRE receipts are verified locally, field by field, exactly as the client's historical check does, without building a `TimeTracking::Client`. A correction committed while detached records its corrected-hours link with a local acceptance receipt (`detached_local_retirement`, contract `payroll_obligation_correction_detached_v1`) naming the verified AIRE snapshot and the predecessor's local void evidence, and queues nothing for AIRE. A commit that recorded no AIRE acknowledgement never asks to dispatch an empty list (which would sweep every pending one). |

## The v1 scope

Supported, for a payroll that ended before the native cutover's effective date, whose AIRE source is turned off with its installation identity pinned, with a verified retained AIRE snapshot:

- an authorized void and reissue of a paper check whose time came wholly from exact, unchanged AIRE direct allocations, whose original AIRE receipt for that check number is on file and was confirmed by AIRE before detachment or appears in the verified snapshot;
- an authorized historical financial correction: proof for every check in the payroll, the ordinary whole-payroll void, and a corrective run of the same work.

Refused, fail closed: manual allocations (including a paycheck whose only work was manual), mixed sources, partial or changed hours, a changed wage rate, a successor chain that is ambiguous, cyclic, disconnected or owned by another live corrective payroll, corrected-hours paychecks, ambiguous ancestry, a pending manual payment resolution or cancellation, a linked exact source accounting correction, a duplicate-check link, a missing or foreign snapshot, a payroll on or after the cutover, a bank transfer already confirmed, or a check already voided or reversed.

## Who may do it

The same authority as voiding a whole payroll (`break_glass`: super admin, organization admin or admin), with payroll access, in the company's organization, with access to the company. It is checked again under the locks, before any stored result is read.

## The actions (dark endpoints)

All three answer 404 unless the gate is on for the company.

```
POST /api/v1/admin/payroll_items/:payroll_item_id/detached_check_corrections/reissue
POST /api/v1/admin/payroll_items/:payroll_item_id/detached_check_corrections/whole_payroll_void_proof
POST /api/v1/admin/payroll_items/:payroll_item_id/detached_check_corrections/stop_payment_renewal
```

Body fields: `proof_kind`, `pending_presentment_disposition`, `evidence_reference`, `destruction_attestation_reference` (Positive Pay only), `confirmed_on`, `stop_payment_expires_on`, `external_workforce_snapshot_id`, `original_check_number`, `original_amount_cents` (whole cents, a whole number), `reason` (10 characters or more), `idempotency_key` (1 to 100 characters), `replacement_check_number` (reissue only, optional), `prior_proof_id` (renewal only).

`201` is a first recording, `200` with `"replayed": true` a retry, `409` a different request under a used key, `403` missing authority, `422` a refusal.

### A historical correction, in order

1. Record whole-payroll proof for every paycheck in the payroll that still has a check.
2. Void the payroll as usual (admin override). The preflight refuses until step 1 is complete; a delivered check is reversed only with active proof.
3. Create, calculate, approve and commit the correction run as usual. Each corrected line is accepted locally; nothing is sent to AIRE. A demo company records the same local acceptance.
4. Print and deliver the corrected checks as usual. Release is held if a predecessor's stop payment has lapsed: renew it first.

Notes on the steps:

- After a detached reissue (`#9000` reissued as `#9001`), record whole-payroll proof for the current check, `#9001`. AIRE's original receipt still names `#9000`; it is found through the paycheck's own reissue proof, never from another check. The void also needs `#9000`'s stop payment still in force and `#9000` never cleared.
- A detached corrective payroll whose check went out on paper can itself be voided the same way: record whole-payroll proof for its check (its accepted corrected-hours chain is verified offline in place of an AIRE receipt), then void it.
- If the bank later reports that a retired check cleared, record it in the check register with `instrument_check_number` set to the retired number (for example `9000`). Only a cleared, or a reversal of that clearing, can be recorded against a retired check, and only one its paycheck's reissue proof names. The replacement is then held.
- The preflight lists the delivered checks it accepted on bank proof in `bank_proof_backed_payroll_item_ids` (and `bank_proof_backed: true` on each of those `employee_checks`). The admin override's unpaid acknowledgement (`web/src/components/payroll/CorrectionPanel.tsx`) still asks the operator to confirm that every listed payment was not issued, which is not true for a stopped delivered check. Splitting that acknowledgement for bank-proof-backed checks is a frontend follow-up after January 16, and must land before the gate is switched on for a real company.
- A single-paycheck reversal checks only its own paycheck's proof (at its void); the payroll-wide detached check applies to whole-payroll voids.
- Check PDFs, batch downloads and print-run packages stay held for a paycheck with recorded proof even if the gate's flag is later turned off. Print-run packages are re-checked under the check write lock after the stored file is read.

A correction AIRE accepted before it was detached keeps working: its void receipt (delivered to AIRE before detachment) and its retained acceptance are verified offline, with no new proof.

The AIRE cockpit, with the gate on and its source detached, never calls AIRE: live reads answer that the source is detached, and the manual review and payment evidence pages show saved history.

## The rehearsal

```bash
cd api
RETIREMENT_DETACHED_CHECK_CORRECTIONS_ENABLED=true \
  bin/rails timekeeping_retirement:verify_check_corrections COMPANY_ID=<id> ACTOR_ID=<admin user id> EXPECTED_COMPANY_NAME='<exact company name>'
```

- The first line on stderr is `DB target (<env>): <database> <host> <port>`, printed before anything is read. Stop if it is not the database you meant.
- The starting inventory reads in a transaction the database holds read-only. The rest runs in a savepoint that is always rolled back, only in a non-production environment or on a validated `DEPLOYMENT_ENV=rehearsal` build. Follow [Recovery drill, section 4](RECOVERY_DRILL.md#4-isolation-and-safety-rules) for any database restored from production.
- Inside the savepoint it takes the financial lock prefix (organization, then the check write lock) first, then turns the company's legacy time sources off. While it runs, every HTTP connection and every attempt to build the legacy time tracking client is refused and counted, and mail, jobs and portal sends are refused.

| Check | Passes when |
| ----- | ----------- |
| `starting_inventory` | It read the company's sources, cutover, verified snapshot and the newest eligible legacy check. |
| `non_clearing_proof_gate` | A bare paper return, a Positive Pay void without the destruction reference, an unresolved pending presentment, an expired stop payment, a future confirmation, a cleared check, a check with proof that then cleared and was marked voided (the whole-payroll void's own preflight must refuse it), partial hours, a second retired source (mixed), a manual allocation, and a mismatched check number or amount are each refused, and no proof is written. A database refusal counts only when it is the proof table's own guard, by its message. |
| `detached_void_reissue` | The reissue succeeds with pay unchanged, keeps the original number and final disposition, a retry replays with nothing issued, a second attempt on the retired check is refused, and a stale PDF is refused. |
| `detached_financial_correction` | Proof is recorded for every check (and replays), the payroll is voided, the correction run commits, every corrected link is accepted locally and verified offline with no AIRE outbox row, every corrected check is ready for payment, and a second correction of the same hours is refused. |
| `detached_historical_readers` | With AIRE detached, the candidate's retained receipts, the allocation status summary, payment cancellation sync and employee hours evidence (saved history only) are read, and every accepted corrected-hours receipt is verified offline. |
| `detached_legacy_isolation_and_rollback` | Zero HTTP, zero client builds, zero sends; every source was off inside the rehearsal; and a SHA-256 of every row of `payroll_items`, `payroll_item_earnings`, `payroll_item_deductions`, `payroll_time_allocations`, `pay_periods`, `pay_period_correction_events`, `time_tracking_sources`, `time_tracking_entry_allocations`, `employee_ytd_totals`, `company_ytd_totals`, `payroll_liability_postings`, `payroll_liability_entries`, `employee_loans`, `loan_transactions`, `employee_documents`, `form500_filings`, `check_print_runs`, `check_print_generations`, `check_non_clearing_proofs`, `check_events`, `check_reconciliation_events`, `time_tracking_financial_correction_links`, `aire_payroll_entry_acknowledgements` and `audit_logs`, plus the company's next check number, is the same after the rollback as before. |

The exit status is zero only when every mandatory check passed with evidence. `INCOMPLETE` is not a pass: reasons include `detached_gate_disabled`, `actor_not_authorized`, `isolated_rehearsal_required` and `no_eligible_legacy_check` (the copy needs a committed paper check before the cutover, from one AIRE source, with its original AIRE receipt, a `native_active` period ownership fence and a verified AIRE snapshot). Save the JSON and its `digest_sha256` in the retirement log.

## Rolling back

Roll back application code, not the schema. Once any proof exists the migration refuses to drop `check_non_clearing_proofs`. With the flag unset, nothing reads the table.
