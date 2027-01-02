# Scheduled Clock Handoff Readiness Gate & Rehearsal (v1)

Phase 3 slice `p3.17`, issue #890. Orchestrates and verifies `p3.14` (converted historical statements and open obligations), `p3.15` (carried cutoff state and acknowledgments), `p3.16` (dated period ownership fence), and `p2.11` (native time pay authorization) before a company hands pay periods from the legacy external time source (AIRE) to native Payroll timekeeping.

The feature is dark-gated to demo companies with `timekeeping.phone_clock` and `timekeeping.cutoff_controls` switched on (404 before input validation or DB lookups otherwise). Every rehearsal and gate evaluation record is strictly non-payable (`disburses_money = false` enforced by a database check constraint) and demo-only (`BEFORE INSERT` database trigger).

## Release-blocking checks (fail closed)

`Timekeeping::HandoffRehearsal::ReadinessEvaluator.evaluate` assembles the full handoff inventory for `(company, native_effective_on)` and runs six checks:

| Check code | What blocks the switch | What clears |
|---|---|---|
| `unexplained_difference` | Unexplained shadow hours/money difference, failed `PayrollParallelRunReview`, unverified `ExternalWorkforceSnapshot`, checksum/reconciliation mismatch on `ExternalWorkforceStatementRecord` or `ExternalWorkforcePayrollObligation`, unresolved `TimeTrackingImport` reconciliation exceptions, or pending `TimeTrackingClassificationReconciliation` | Every difference reconciled or explicitly explained with disposition and owner |
| `undelivered_payment` | Open/pending `ExternalWorkforcePayrollObligation` (`pending_payment_attestation`, `unissued_manual_allocation`, `open_settlement_case`, `excluded_hours_obligation`), committed-but-unissued or pending-receipt `TimeTrackingManualAllocation`, `payment_failed` legacy `TimeTrackingImport` without `WageDeliveryAttestation`, committed legacy `PayrollItem` lacking method-appropriate delivery proof (`DirectDepositPaymentConfirmation`, a paper check recorded as issued under its current number (printing it is not enough), or `WageDeliveryAttestation`), or overdue/untargeted `PayrollLateCorrectionDisposition` | Method-appropriate settlement/delivery proof recorded, or explicitly routed forward with one timely paying path & owner |
| `delayed_receipt` | Pending/failed `AirePayrollEvent`, in-flight `TimeTrackingImport` (`previewed` or sync error), unresolved `TimeTrackingLateHoursRun`, pending legacy `AirePayrollCalendarPublication`, or pending-evidence delayed-receipt obligation | Accounted/settled, AND every pre-boundary legacy period (`end_date < native_effective_on`) verified to retain an open legacy completion path without reopening native periods |
| `precreated_draft` | Boundary-spanning non-voided `PayPeriod` (`boundary_overlaps_pay_period`) or precreated native draft (`start_date >= native_effective_on`) that already holds an external `TimeTrackingImport` | Precreated native drafts pinned to native timekeeping; `p3.16` fence refuses external writers (`period_owned_by_native_timekeeping`) |
| `published_calendar` | External `AirePayrollCalendarPeriod` spanning `native_effective_on`, undelivered pending publication on `>= native_effective_on`, or unresolved/conflicting `ExternalWorkforceCutoffCarryRecord`s (`p3.15`) | Already-published external calendar covering `>= native_effective_on` verified fenced (`period_owned_by_native_timekeeping`) with carried cutoff state & acknowledgments intact |
| `legacy_item_routed_forward` | Any legacy obligation/late correction/manual allocation from `< native_effective_on` routed forward to a native period that is missing its target, has an unverified evidence checksum, misses its Guam wage deadline (22 GCA § 3201, 7 days), has no owner, or has `0` or `> 1` paying paths (drop or double-pay risk) | Original evidence & SHA-256 checksum preserved, target `pay_date <=` Guam deadline, explicit owner recorded, and `paying_path_count == 1` |

## Hard gate with `p3.16`

`Timekeeping::PeriodOwnershipFence::Transitions#begin_activation` and `#complete_activation` enforce `ReadinessEvaluator`:

- Any unresolved blocking check stops activation with `409 handoff_readiness_blocked` (before creating/advancing the fence on `begin_activation`, and recording `activation_refused` on `complete_activation`).
- Passing evaluations issue an immutable clearance receipt (`clearance_digest`) bound to `(company_id, native_effective_on, fence_generation, inventory_checksum)`. When supplied to `begin_activation` / `complete_activation`, a stale or mismatched clearance is refused with `409 stale_handoff_clearance`.

The clearance receipt is advisory. Both activation steps always evaluate live data, even when the caller omits the digest. `Transitions` accepts only matching `readiness_check` receipts. It rejects a drill receipt as activation proof. A drill’s `source_record_id` values can refer to rows rolled back with the savepoint. Use those IDs only to interpret the drill.

## Repeatable end-to-end rehearsal (Harbor Finch `#14`)

`POST /api/v1/admin/timekeeping_handoff_rehearsals/rehearse` (and `bin/rails timekeeping_handoff:rehearse`) runs a deterministic savepoint-isolated drill (`rehearsal_only: true, disburses_money: false`) that:

1. Injects an unexplained difference, undelivered payment, and delayed receipt and proves the switch is stopped (`handoff_readiness_blocked`).
2. Resolves them, verifies precreated draft pinning, carried cutoff state, and a legacy item routed forward with original checksum, Guam wage deadline, owner, and `paying_path_count == 1` -> proves clearance (`clearance_digest`).
3. Executes real `p3.16` `begin_activation` + `complete_activation`, verifies external claim refusal (`period_owned_by_native_timekeeping`), pre-boundary legacy completion open, and native clock open on `>= native_effective_on`.
4. Rehearses `begin_rollback` + `complete_rollback` (with signed `external_release`).
5. Rolls back the nested savepoint so live payroll, fences, calendars, and obligations remain untouched and zero emails are sent, then persists only the immutable rehearsal receipt and `AuditLog`.

Check `drill_passed` in the response or stored summary. A cleared inventory alone does not prove the drill passed. The switch must stop in Phase A, the draft must be pinned and the routed item verified in Phase B, and activation and all fence checks must finish in Phase C. When requested, rollback must return to `legacy_only`. The CLI exits unsuccessfully for an incomplete drill.

## Admin API & CLI

Firm admins only (`super_admin`, `org_admin`, `admin`; refuses `time_supervisor`, `manager`, `accountant`, employee, View As, and Clerk `act` impersonation with 403). Every response sets `Cache-Control: private, no-store`.

- `GET  /api/v1/admin/timekeeping_handoff_rehearsals`
- `GET  /api/v1/admin/timekeeping_handoff_rehearsals/readiness?native_effective_on=YYYY-MM-DD`
- `GET  /api/v1/admin/timekeeping_handoff_rehearsals/:id`
- `POST /api/v1/admin/timekeeping_handoff_rehearsals/evaluate`
- `POST /api/v1/admin/timekeeping_handoff_rehearsals/rehearse`
- `POST /api/v1/admin/timekeeping_handoff_rehearsals/pin_drafts`

CLI tasks: `timekeeping_handoff:readiness`, `timekeeping_handoff:evaluate`, `timekeeping_handoff:rehearse`.

## Storage

- `timekeeping_handoff_rehearsals` and `timekeeping_handoff_rehearsal_items` (migration `20261208140000`): `company_id NOT NULL`, composite tenant FKs, forced company RLS, registered in `api/lib/rls_tables.rb` and `api/lib/database_integrity.rb`, demo-only insert trigger, append-only immutability triggers, and retained-evidence rollback refusal even under `NOBYPASSRLS`.
