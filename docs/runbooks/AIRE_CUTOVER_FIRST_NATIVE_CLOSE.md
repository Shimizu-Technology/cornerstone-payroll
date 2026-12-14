# AIRE Cutover: First Native Payroll Close Verification

This runbook walks operators through verifying a company's first native-timekeeping payroll close after cutting over from external AIRE time tracking (Phase 4, slice `p4.05`, Issue #896).

The verifier (`Timekeeping::Cutover::FirstNativeCloseVerifier`) and rake task (`timekeeping_cutover:verify_first_native_close`) are **strictly dark and read-only**: all database reads run inside a `REPEATABLE READ` + `SET TRANSACTION READ ONLY` snapshot wrapped in `ActiveRecord::Base.while_preventing_writes`. They trigger zero emails/SMS/webhooks, make zero UI or live-company changes, and emit strictly **zero-PII** canonical JSON (record IDs, allowlisted enum codes, dates, counts, `BigDecimal` totals, and SHA-256 digests only).

Never paste employee names, emails, SSNs, check numbers, or bank references into cutover logs, tickets, or chat. Record only the verifier's `report_sha256`, record IDs, dates, counts, and dollar/hour totals.

---

## Before you run

Confirm all of the following before verifying the first native close:

1. **Exact boundary date (`NATIVE_EFFECTIVE_ON`):** Confirm the Guam date (`YYYY-MM-DD`) on which Cornerstone native timekeeping became authoritative for the company. The first native pay period must satisfy `pay_period.start_date >= NATIVE_EFFECTIVE_ON`.
2. **Ownership fence (`TimekeepingPeriodOwnershipFence`):** `TimekeepingPeriodOwnershipFence` must be deployed (`fence_checked: true`; if not deployed, the verifier fails closed with `fence_not_deployed`). The company's fence row must have `state == "native_active"`, `native_effective_on == NATIVE_EFFECTIVE_ON`, positive integer `activation_generation`, and — whenever `time_tracking_source_id` is set or the company is a live (non-demo) company — a `time_tracking_source_id` matching an actual `TimeTrackingSource` record owned by the company. Any violation fails closed (`period_ownership_fence_conflict`).
3. **Last legacy close completed:** If `NATIVE_EFFECTIVE_ON` falls mid-workweek, the final legacy AIRE regular batch covering the prior days of that workweek must be finalized and committed (or exported into an authoritative zero-PII JSON evidence file).
4. **Native hours applied and calculated:** Native shifts are approved, projected, applied through a genuine `NativeTimePayApplication` with an active covering `NativeTimePayAuthorization`, and calculated. Bare allocations without a `NativeTimePayApplication` fail closed (`missing_native_time_application`).
5. **Database target check:** The rake task unconditionally writes `db_target=<db> <host> <port>` to `stderr` (never suppressed by `ruby -W0`, zero credentials) **before** reading ENV or querying the database. Confirm it matches the intended environment before trusting the output.

---

## Mid-week boundaries and spanning-workweek overtime

Guam/FLSA weekly overtime (40.00 hours per workweek) is evaluated across the full company workweek (default Sunday–Saturday, midnight Guam time), even when `NATIVE_EFFECTIVE_ON` falls in the middle of a workweek.

### Concrete example: `NATIVE_EFFECTIVE_ON = 2027-01-01` (Friday)

- **Company workweek:** Sunday–Saturday (`starts_on_weekday = 0`, 40.00h weekly threshold).
- **Spanning workweek:** **Sun Dec 27, 2026 – Sat Jan 2, 2027**.
  - **Legacy portion (`< 2027-01-01`):** Sun Dec 27 – Thu Dec 31, 2026 (paid on the last legacy AIRE payroll).
  - **Native portion (`>= 2027-01-01`):** Fri Jan 1 – Sat Jan 2, 2027 (paid on the first native payroll, e.g., `2027-01-01..2027-01-14`).
- **Worked hours example for one nonexempt hourly employee:**
  - Mon Dec 28 – Thu Dec 31 (legacy AIRE): `9.00h × 4 days = 36.00h` regular.
  - Fri Jan 1 (native): `8.00h` -> first `4.00h` are **regular** (reaching 40.00h for the Sun–Sat week), remaining `4.00h` are **overtime**.
  - Sat Jan 2 (native): `4.00h` -> all `4.00h` are **overtime**.
  - **Authoritative native split for Fri Jan 1 – Sat Jan 2:** `4.00h` regular + `8.00h` overtime (not `12.00h` regular + `0.00h` overtime).

If `NATIVE_EFFECTIVE_ON` is not the workweek start day (not Sunday for a Sunday–Saturday workweek), the verifier **fails closed** with `missing_spanning_workweek_evidence` unless either:

1. A committed **regular** (non-supplemental), non-voided, finalized legacy `TimeTrackingImport` in the database covers `2026-12-27..2026-12-31` **and** has allocations for every nonexempt hourly employee who worked native hours in the spanning workweek (absent employees are never assumed to have worked 0 hours), **or**
2. You pass an authoritative zero-PII JSON file via `SPANNING_WORKWEEK_EVIDENCE_PATH` with affirmative boolean `"authoritative": true`.

### Authoritative spanning-workweek evidence JSON format (`SPANNING_WORKWEEK_EVIDENCE_PATH`)

```json
{
  "authoritative": true,
  "employees": [
    {
      "employee_id": 1042,
      "days": [
        { "work_date": "2026-12-28", "hours": "9.00" },
        { "work_date": "2026-12-29", "hours": "9.00" },
        { "work_date": "2026-12-30", "hours": "9.00" },
        { "work_date": "2026-12-31", "hours": "9.00" }
      ]
    }
  ]
}
```

- `"authoritative": true` must be an exact JSON boolean `true` (missing flag or strings fail closed).
- `"days"` is **strictly required** to be a JSON array (`"days": null` or omitted `"days"` with aggregate fields like `prior_regular_hours` fails closed with `invalid_spanning_workweek_evidence`). Use `"days": []` explicitly for an employee who worked `0.00` prior-week hours.
- Pass hours as quoted decimal strings (`"9.00"`) or integers (`9`); binary floats are rejected to preserve exact `BigDecimal` arithmetic.
- Every `work_date` must fall strictly inside `spanning_workweek_start .. (NATIVE_EFFECTIVE_ON - 1 day)` (e.g., `2026-12-27..2026-12-31`). Dates `>= NATIVE_EFFECTIVE_ON` are rejected with `invalid_spanning_workweek_evidence`.

### Optional legacy adjustments JSON format (`LEGACY_ADJUSTMENTS_PATH`)

Only explicitly bounded pre-boundary legacy adjustments (`original_work_date < NATIVE_EFFECTIVE_ON`) with a unique paying path and a 1:1 unclaimed dollar slot on the paycheck are permitted on the first native payroll:

```json
[
  {
    "employee_id": 1042,
    "original_work_date": "2026-12-29",
    "kind": "non_taxable_addition",
    "label": "Legacy Dec 29 Meal Reimbursement",
    "reference_id": "aire-adj-2026-12-29-01",
    "amount": "45.50"
  }
]
```

- `amount` must be a non-zero quoted decimal string (`"45.50"`) or integer with at most 2 decimal places (sub-cent precision such as `"45.504"`, zero-dollar claims without a matching slot, and binary floats are rejected).
- `kind` must be one of the closed allowlist values: `any`, `carryover_hours`, `taxable_addition`, `non_taxable_addition`, `pre_tax_deduction`, `post_tax_deduction`.
- Each adjustment entry must match a single unclaimed paycheck slot 1:1 with exact unrounded amount equality (one slot can never be split across multiple references or combined across slots).

### Optional late-delivery remediation JSON format (`DELIVERY_EVIDENCE_PATH`)

Authoritative database payment evidence (`CheckEvent` with `event_type: "delivered"` for paper checks; `DirectDepositPaymentConfirmation` for ACH) is strictly required. `DELIVERY_EVIDENCE_PATH` **cannot** supply or fabricate missing check delivery or ACH settlement dates. Use it only to attach allowlisted late-delivery remediation codes (or to cross-check recorded dates):

```json
{
  "remediations": [
    {
      "payroll_item_id": 88412,
      "remediation_recorded": true,
      "remediation_code": "courier_delay",
      "remediated_on": "2027-01-20"
    }
  ]
}
```

- `remediation_code` must be one of the closed allowlist codes: `bank_holiday_delay`, `courier_delay`, `replacement_check_issued`, `ach_return_reissued`, `employee_pickup_delay`, `statutory_penalty_paid`, `approved_operator_remediation`. Free-text values are rejected and never echoed in output.

---

## Step 1: Pre-commit verification (before commitment and payment handoff)

Run the verifier in `STAGE=pre_commit` after calculation and fresh approval (staff approval, plus client approval if required), **before** committing the payroll:

```bash
cd api
bin/rails timekeeping_cutover:verify_first_native_close \
  COMPANY_ID=42 \
  PAY_PERIOD_ID=901 \
  NATIVE_EFFECTIVE_ON=2027-01-01 \
  STAGE=pre_commit \
  SPANNING_WORKWEEK_EVIDENCE_PATH=/path/to/spanning_2026_12_27_to_31.json
```

Confirm:

- Exit status is `0` (`"passed": true`).
- `checks.boundary_ownership.passed` is `true` (genuine `NativeTimePayApplication`, valid authorization, zero external regular imports or cross-period manual/entry allocations claiming `>= 2027-01-01`).
- `checks.spanning_workweek.passed` is `true` with `0.00` regular and overtime hour variance.
- `checks.money_reconciliation.passed` is `true` with `0.00` unexplained gross, deductions, net, and legacy-adjustment diffs.
- `checks.approval_freshness.passed` is `true` (`"state": "fresh"` or `"covered_by_late_correction_disposition"`).

Record the pre-commit `report_sha256` in the cutover log, then commit the pay period.

---

## Step 2: Handling late corrections after approval or commit

If any upstream shift, break, applied shift correction, review decision, exception, workweek setting, or native `DailyTimeRecord` changes after approval:

- The verifier **fails closed** with `stale_approval_after_correction` and blocks stale commitment or payment release.
- Choose **one** of the two authorized paths:
  1. **Before commit (preferred):** Unapprove, re-apply native time, recalculate, obtain fresh approval on the final payable revision (generating a fresh `PayrollSourceSeal` bound to the new `approved_at`), and re-run Step 1.
  2. **After approval/commit when recalculation is closed:** Record an approved, timely, single-payer `PayrollLateCorrectionDisposition` (`next_regular_payroll` or `corrective_paycheck`) with `deliver_by` on or before the next regular payday, and ensure the paying payroll's `pay_date <= deliver_by` (enforced unconditionally, even after the recovery payroll is committed). Re-run the verifier to confirm `state: "covered_by_late_correction_disposition"`.

If a payable item's money/hours (`payable_revision_digest`) changed after approval without re-approval, no disposition can bypass it — you must re-approve the final payable revision.

---

## Step 3: Record dated method-appropriate delivery or settlement evidence

Before running final close verification, record dated method-appropriate evidence in the database for every payable `PayrollItem` (`net_pay > 0.00`):

- **Paper checks (`paper_check`):** Record check print and `delivered` `CheckEvent` with `effective_on <= pay_date` and `evidence_type` (`hand_delivery`, `mail`, `courier`, `other`). If a check was voided and replaced or reprinted, verify the strict event ordering: every `voided` event must have a subsequent `replaced`/`reprinted` event, every `replaced`/`reprinted` event must follow a prior `voided` event, and the governing `delivered` event must apply to the final active `check_number` strictly **after** the last reprint/replacement, with reconciliation status `issued` or `cleared`.
- **Direct deposit (`direct_deposit`):** Record `DirectDepositPaymentConfirmation` with `settled_on <= pay_date` and bank reference (the verifier never prints the bank reference).

`AS_OF` is capped at the Guam business date (`PayrollBusinessClock.today`); future `AS_OF` values fail closed with `future_as_of_date`, and future-dated delivery/settlement records fail closed with `future_dated_delivery_evidence`.

---

## Step 4: Final first-native close verification and sign-off policy

Run the full close verifier (default `STAGE=close`) after payment delivery/settlement evidence is recorded:

```bash
cd api
bin/rails timekeeping_cutover:verify_first_native_close \
  COMPANY_ID=42 \
  PAY_PERIOD_ID=901 \
  NATIVE_EFFECTIVE_ON=2027-01-01 \
  SPANNING_WORKWEEK_EVIDENCE_PATH=/path/to/spanning_2026_12_27_to_31.json
```

### Exit status vs. `on_time_delivery_verified` (close sign-off rule)

- **Clean on-time close:** CLI exits `0`, `"passed": true`, `"blockers": []`, **and** `"on_time_delivery_verified": true` (`late_remediated_count == 0`). Proceed directly to close sign-off.
- **Late delivery with allowlisted remediation:** CLI exits `0` and `"passed": true` (no unresolved blockers), **but `"on_time_delivery_verified"` remains `false`** (`late_remediated_count > 0`). **Do NOT treat CLI exit `0` alone as clean on-time close sign-off.** Final close sign-off requires `"on_time_delivery_verified": true` unless the lead explicitly reviews every late-remediated `payroll_item_id`, confirms the allowlisted `remediation_code` and `remediated_on` date, and records written sign-off for the documented late-delivery exception in the cutover log.
- **Any blocker (`"passed": false`):** CLI exits `1`. Do not sign off until every blocker is resolved and re-verified.

Save the zero-PII JSON output and its `report_sha256` to the cutover log.

---

## Blocker codes and remediation

| Blocker code | Gate | Meaning & operator action |
| --- | --- | --- |
| `pay_period_not_payable` | Boundary | Period is voided, parallel-run, retired history, or test workspace. Point at the live committed/approved first native period. |
| `pay_period_before_native_effective_on` | Boundary | `pay_period.start_date < NATIVE_EFFECTIVE_ON`. Verify the cutover date or select the first period starting on/after cutover. |
| `missing_native_time_application` | Boundary | Hourly native items lack a genuine `NativeTimePayApplication` row. Bare allocations or markers cannot bypass this gate. |
| `missing_native_time_linkage` | Boundary | Hourly native item is missing from `NativeTimePayApplication` lines, missing native `PayrollTimeAllocation` rows, or missing native source markers. |
| `native_authorization_invalid` | Boundary | Recorded `NativeTimePayAuthorization` is revoked or does not cover the pay period. |
| `external_batch_claims_native_time` | Boundary | An applied regular external AIRE `TimeTrackingImport` or entry allocation on any live company period claims dates `>= NATIVE_EFFECTIVE_ON`. |
| `external_allocation_on_or_after_native_boundary` | Boundary | An external entry or manual allocation on any live company period has `original_work_date >= NATIVE_EFFECTIVE_ON`. |
| `external_regular_allocation_in_native_period` | Boundary | External allocation has `source_kind: "current"` instead of bounded `"carryover"` / `"correction"`. |
| `duplicate_legacy_paying_path` | Boundary | Carried legacy entry is also paid on another live pay period. Enforce a unique paying path. |
| `fence_not_deployed` | Fence | `TimekeepingPeriodOwnershipFence` model/table is not deployed (`fence_checked: false`). Deploy `p3.16` before live close sign-off. |
| `period_ownership_fence_conflict` | Fence | `TimekeepingPeriodOwnershipFence` is missing, not in state `native_active`, has a mismatched `native_effective_on`, has nil/non-positive `activation_generation`, or has a nil/mismatched `time_tracking_source_id`. |
| `missing_spanning_workweek_evidence` | Spanning WW | Mid-week cutover lacks authoritative prior-week legacy hours (e.g., Sun Dec 27–Thu Dec 31 for Fri Jan 1, 2027), lacks affirmative `"authoritative": true`, or omits a nonexempt hourly worker with spanning native hours. |
| `invalid_spanning_workweek_evidence` | Spanning WW | Supplied prior-week evidence has out-of-range dates (`>= NATIVE_EFFECTIVE_ON`), non-array `days`, float/invalid hours, or lacks day-level breakdown under daily OT rules. |
| `spanning_workweek_overtime_mismatch` | Spanning WW | Paycheck regular/OT hours do not reconcile to `0.00h` variance against combined prior-week legacy + native hours across the spanning workweek. |
| `hours_reconciliation_mismatch` | Spanning WW | Paycheck regular/OT hours or native allocations do not reconcile to `0.00h` variance against projected native days + bounded carryover. |
| `gross_pay_reconciliation_mismatch` | Money | Gross pay differs from pure-`BigDecimal` wage/earnings formula or earnings lines by `>= $0.01`. Recalculate payroll. |
| `deductions_reconciliation_mismatch` | Money | Total deductions differ from `taxes + non_tax_deductions` by `>= $0.01`. Recalculate payroll. |
| `net_pay_reconciliation_mismatch` | Money | Independent `gross - taxes - non_tax_deductions + non_taxable_additions` or non-taxable earnings lines differ from `net_pay` by `>= $0.01`. |
| `legacy_adjustment_invalid_kind` | Money | Legacy adjustment `kind` is not in the closed allowlist. |
| `legacy_adjustment_on_or_after_boundary` | Money | Legacy adjustment entry has `original_work_date >= NATIVE_EFFECTIVE_ON`. |
| `legacy_adjustment_duplicate_paying_path` | Money | Duplicate `reference_id` in legacy adjustments. |
| `legacy_adjustment_money_mismatch` | Money | Expected carried legacy adjustment amount (or 1:1 remaining unclaimed paycheck slot) differs by `>= $0.01`, or binary float input was supplied. |
| `pay_period_not_approved` | Approval | Pay period is still `draft` or `calculated`. Approve before verifying. |
| `missing_approval_seal` / `missing_commit_seal` | Approval | Missing `PayrollSourceSeal` bound to the current `approved_at` / `committed_at` (older seals are never reused). |
| `client_approval_incomplete` | Approval | Client approval is required and the current review package is not approved. |
| `stale_approval_after_correction` | Approval | Payable revision, recalculation, re-apply, or upstream native time changed after approval/commit without an approved timely single-payer `PayrollLateCorrectionDisposition`. |
| `late_correction_disposition_overdue` | Approval | Covering `PayrollLateCorrectionDisposition` passed `deliver_by` without being delivered on a committed target payroll. |
| `invalid_late_correction_disposition` | Approval | Covering disposition violates timeliness (`deliver_by` or target `pay_date > deliver_by`, even if committed), approval, or single-payer uniqueness rules. |
| `pay_period_not_committed_for_delivery` | Delivery | Default `close` verification requires a committed pay period. Use `STAGE=pre_commit` before commit. |
| `missing_delivery_evidence` | Delivery | Payable item has no valid authoritative DB paper-check `delivered` event or ACH `DirectDepositPaymentConfirmation`. |
| `voided_check_without_replacement` | Delivery | Paper check item is still voided with no delivered replacement check. |
| `invalid_check_replacement_chain` | Delivery | Paper check replacement/reprint chain is incomplete (unvoided prior check, missing replacement/reprint event, undelivered successor, or `replacement_required` reconciliation status). |
| `delivery_method_mismatch` | Delivery | Supplemental delivery evidence method is not allowlisted or disagrees with the item's `effective_payment_delivery_method`. |
| `delivery_evidence_date_conflict` | Delivery | Supplemental delivery date conflicts with recorded database evidence. |
| `future_as_of_date` | Delivery | Supplied `AS_OF` is after Guam business today (`PayrollBusinessClock.today`). |
| `future_dated_delivery_evidence` | Delivery | Recorded delivery/settlement date is after `AS_OF` or Guam business today. |
| `late_delivery_without_remediation` | Delivery | Delivery/settlement date is after `DELIVERY_DEADLINE` (default `pay_period.pay_date`) with no recorded remediation. |
| `invalid_delivery_remediation` | Delivery | Remediation entry uses a non-allowlisted `remediation_code` or invalid/future `remediated_on` date. |
