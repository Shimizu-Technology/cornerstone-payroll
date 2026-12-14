# AIRE Cutover: First Native Payroll Close Verification

This runbook walks operators through verifying a company's first native-timekeeping payroll close after cutting over from external AIRE time tracking (Phase 4, slice `p4.05`, Issue #896).

The verifier (`Timekeeping::Cutover::FirstNativeCloseVerifier`) and rake task (`timekeeping_cutover:verify_first_native_close`) are **strictly dark and read-only**: they write zero database rows, trigger zero emails/SMS/webhooks, make zero UI or live-company changes, and emit strictly **zero-PII** canonical JSON (record IDs, codes, dates, counts, `BigDecimal` totals, and SHA-256 digests only).

Never paste employee names, emails, SSNs, check numbers, or bank references into cutover logs, tickets, or chat. Record only the verifier's `report_sha256`, record IDs, dates, counts, and dollar/hour totals.

---

## Before you run

Confirm all of the following before verifying the first native close:

1. **Exact boundary date (`NATIVE_EFFECTIVE_ON`):** Confirm the Guam date (`YYYY-MM-DD`) on which Cornerstone native timekeeping became authoritative for the company. The first native pay period must satisfy `pay_period.start_date >= NATIVE_EFFECTIVE_ON`.
2. **Last legacy close completed:** If `NATIVE_EFFECTIVE_ON` falls mid-workweek, the final legacy AIRE batch covering the prior days of that workweek must be finalized and committed (or exported into an authoritative zero-PII JSON evidence file).
3. **Native hours applied and calculated:** Native shifts are approved, projected, applied (`NativeTimePayApplication` / `PayrollTimeAllocation`), and calculated.
4. **Database target check:** The rake task prints the exact `db_target` (database, host, port — no credentials) to `stderr` before reading any rows. Confirm it matches the intended environment before trusting the output.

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

1. A committed, non-voided, finalized legacy `TimeTrackingImport` in the database covers the entire prior-week span (`2026-12-27..2026-12-31`), **or**
2. You pass an authoritative zero-PII JSON file via `SPANNING_WORKWEEK_EVIDENCE_PATH`.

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

- Every `work_date` must fall strictly inside `spanning_workweek_start .. (NATIVE_EFFECTIVE_ON - 1 day)` (e.g., `2026-12-27..2026-12-31`). Dates `>= NATIVE_EFFECTIVE_ON` are rejected with `invalid_spanning_workweek_evidence`.
- If the company has no daily overtime threshold, an aggregate `"prior_regular_hours": "36.00"` is also accepted per employee; if a daily overtime threshold is configured, per-day `"days"` entries are required.
- Include zero-hour employees explicitly (`"days": []` or `"prior_regular_hours": "0.00"`) if they worked native hours during the spanning portion (`Fri Jan 1 – Sat Jan 2`) and you are using an explicit file.

### Optional legacy adjustments JSON format (`LEGACY_ADJUSTMENTS_PATH`)

Only explicitly bounded pre-boundary legacy adjustments (`original_work_date < NATIVE_EFFECTIVE_ON`) with a unique paying path are permitted on the first native payroll:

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

### Optional delivery / late-remediation JSON format (`DELIVERY_EVIDENCE_PATH`)

Database payment evidence (`CheckEvent` with `event_type: "delivered"` for paper checks; `DirectDepositPaymentConfirmation` for ACH) is primary. Use `DELIVERY_EVIDENCE_PATH` only to record approved late-delivery remediation or authoritative supplemental dates:

```json
{
  "remediations": [
    {
      "payroll_item_id": 88412,
      "remediation_recorded": true,
      "remediation_code": "bank_holiday_settlement_remediated",
      "remediated_on": "2027-01-20"
    }
  ]
}
```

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
- `checks.boundary_ownership.passed` is `true` (zero external regular imports claiming `>= 2027-01-01`, valid native linkage).
- `checks.spanning_workweek.passed` is `true` with `0.00` regular and overtime hour variance.
- `checks.money_reconciliation.passed` is `true` with `0.00` unexplained gross, deductions, net, and legacy-adjustment diffs.
- `checks.approval_freshness.passed` is `true` (`"state": "fresh"` or `"covered_by_late_correction_disposition"`).

Record the pre-commit `report_sha256` in the cutover log, then commit the pay period.

---

## Step 2: Handling late corrections after approval or commit

If any upstream shift, break, applied shift correction, review decision, exception, workweek setting, or native `DailyTimeRecord` changes after approval:

- The verifier **fails closed** with `stale_approval_after_correction` and blocks stale commitment or payment release.
- Choose **one** of the two authorized paths:
  1. **Before commit (preferred):** Unapprove, re-apply native time, recalculate, obtain fresh approval on the final payable revision, and re-run Step 1.
  2. **After approval/commit when recalculation is closed:** Record an approved, timely, single-payer `PayrollLateCorrectionDisposition` (`next_regular_payroll` or `corrective_paycheck`) with `deliver_by` on or before the next regular payday and link the paying payroll (`PayrollLateCorrectionDelivery` when created later). Re-run the verifier to confirm `state: "covered_by_late_correction_disposition"`.

If a payable item's money/hours (`payable_revision_digest`) changed after approval without re-approval, no disposition can bypass it — you must re-approve the final payable revision.

---

## Step 3: Record dated method-appropriate delivery or settlement evidence

Before running final close verification, record dated method-appropriate evidence for every payable `PayrollItem` (`net_pay > 0.00`):

- **Paper checks (`paper_check`):** Record check print and `delivered` `CheckEvent` with `effective_on <= pay_date` and `evidence_type` (`hand_delivery`, `mail`, `courier`, `other`). If a check was voided and reissued, verify the void/replacement chain ends in a `delivered` event on the **current** active `check_number` (a still-voided check fails closed with `voided_check_without_replacement`).
- **Direct deposit (`direct_deposit`):** Record `DirectDepositPaymentConfirmation` with `settled_on <= pay_date` and bank reference (the verifier never prints the bank reference).

---

## Step 4: Final first-native close verification

Run the full close verifier (default `STAGE=close`) after payment delivery/settlement evidence is recorded:

```bash
cd api
bin/rails timekeeping_cutover:verify_first_native_close \
  COMPANY_ID=42 \
  PAY_PERIOD_ID=901 \
  NATIVE_EFFECTIVE_ON=2027-01-01 \
  SPANNING_WORKWEEK_EVIDENCE_PATH=/path/to/spanning_2026_12_27_to_31.json
```

Confirm:

- Exit status is `0` (`"passed": true`).
- `"on_time_delivery_verified": true` (every payable item delivered/settled on or before `delivery_deadline`, default `pay_period.pay_date`).
- `"blockers": []`.
- Save the zero-PII JSON output and its `report_sha256` to the cutover log.

---

## Blocker codes and remediation

| Blocker code | Gate | Meaning & operator action |
| --- | --- | --- |
| `pay_period_not_payable` | Boundary | Period is voided, parallel-run, retired history, or test workspace. Point at the live committed/approved first native period. |
| `pay_period_before_native_effective_on` | Boundary | `pay_period.start_date < NATIVE_EFFECTIVE_ON`. Verify the cutover date or select the first period starting on/after cutover. |
| `missing_native_time_linkage` | Boundary | Hourly items with worked hours lack `NativeTimePayApplication` / native `PayrollTimeAllocation` linkage. Apply reviewed Payroll time. |
| `native_authorization_invalid` | Boundary | Recorded `NativeTimePayAuthorization` is revoked or does not cover the pay period. |
| `external_batch_claims_native_time` | Boundary | A regular external AIRE `TimeTrackingImport` or cross-period allocation claims dates `>= NATIVE_EFFECTIVE_ON`. Void/remove the overlapping external claim. |
| `external_allocation_on_or_after_native_boundary` | Boundary | An external entry or manual allocation on this run has `original_work_date >= NATIVE_EFFECTIVE_ON`. |
| `external_regular_allocation_in_native_period` | Boundary | External allocation has `source_kind: "current"` instead of bounded `"carryover"` / `"correction"`. |
| `duplicate_legacy_paying_path` | Boundary | Carried legacy entry is also paid on another live pay period. Enforce a unique paying path. |
| `period_ownership_fence_conflict` | Fence | Active `TimekeepingPeriodOwnershipFence` disagrees with native ownership for this period. |
| `missing_spanning_workweek_evidence` | Spanning WW | Mid-week cutover lacks authoritative prior-week legacy hours (e.g., Sun Dec 27–Thu Dec 31 for Fri Jan 1, 2027). Supply `SPANNING_WORKWEEK_EVIDENCE_PATH` or confirm the prior finalized legacy batch. |
| `invalid_spanning_workweek_evidence` | Spanning WW | Supplied prior-week evidence has out-of-range dates (`>= NATIVE_EFFECTIVE_ON`), invalid hours, or lacks day-level breakdown under daily OT rules. |
| `spanning_workweek_overtime_mismatch` | Spanning WW | Paycheck regular/OT hours do not reconcile to `0.00h` variance against combined prior-week legacy + native hours across the spanning workweek. |
| `hours_reconciliation_mismatch` | Spanning WW | Paycheck regular/OT hours or native allocations do not reconcile to `0.00h` variance against projected native days + bounded carryover. |
| `gross_pay_reconciliation_mismatch` | Money | Gross pay differs from BigDecimal wage/earnings formula by `>= $0.01`. Recalculate payroll. |
| `deductions_reconciliation_mismatch` | Money | Total deductions differ from taxes + retirement + itemized/post-tax deductions by `>= $0.01`. Recalculate payroll. |
| `net_pay_reconciliation_mismatch` | Money | `gross_pay - total_deductions + non_taxable_additions` differs from `net_pay` by `>= $0.01`. |
| `legacy_adjustment_on_or_after_boundary` | Money | Legacy adjustment entry has `original_work_date >= NATIVE_EFFECTIVE_ON`. |
| `legacy_adjustment_duplicate_paying_path` | Money | Duplicate `reference_id` in legacy adjustments. |
| `legacy_adjustment_money_mismatch` | Money | Expected carried legacy adjustment amount differs from applied amount on the paycheck by `>= $0.01`. |
| `pay_period_not_approved` | Approval | Pay period is still `draft` or `calculated`. Approve before verifying. |
| `missing_approval_seal` / `missing_commit_seal` | Approval | Missing `PayrollSourceSeal` for staff/client approval or commit. |
| `client_approval_incomplete` | Approval | Client approval is required and the current review package is not approved. |
| `stale_approval_after_correction` | Approval | Payable revision, recalculation, re-apply, or upstream native time changed after approval/commit without an approved timely single-payer `PayrollLateCorrectionDisposition`. |
| `late_correction_disposition_overdue` | Approval | Covering `PayrollLateCorrectionDisposition` passed `deliver_by` without being delivered on a committed target payroll. |
| `invalid_late_correction_disposition` | Approval | Covering disposition violates timeliness, approval, or single-payer uniqueness rules. |
| `pay_period_not_committed_for_delivery` | Delivery | Default `close` verification requires a committed pay period. Use `STAGE=pre_commit` before commit. |
| `missing_delivery_evidence` | Delivery | Payable item has no valid dated paper-check `delivered` event or ACH `DirectDepositPaymentConfirmation`. |
| `voided_check_without_replacement` | Delivery | Paper check item is still voided with no delivered replacement check. |
| `delivery_method_mismatch` | Delivery | Supplemental delivery evidence method disagrees with the item's `effective_payment_delivery_method`. |
| `delivery_evidence_date_conflict` | Delivery | Supplemental delivery date conflicts with recorded database evidence. |
| `future_dated_delivery_evidence` | Delivery | Recorded delivery/settlement date is after `AS_OF`. |
| `late_delivery_without_remediation` | Delivery | Delivery/settlement date is after `DELIVERY_DEADLINE` (default `pay_period.pay_date`) with no recorded remediation. |
