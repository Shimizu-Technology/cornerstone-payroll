# Corrective paychecks for multi-rate workers

**Status:** Revision 3, after the cross-family re-review of revision 2 (`16bd903`, NEEDS_CHANGES). Design only: no code or migration in this PR. Frozen files can be built from Jan 2 but merge only after AIRE's Jan 1–15 payroll commits (target Jan 16). Step 2 (per-day segments) is the first frozen-file merge after that, and must be in before AIRE's native cutover (about Feb 1).
**Date:** Dec 21 2026
**Follows:** the follow-up logged on #1500 ("Corrective paychecks don't support multi-rate (non-certified) workers or workers with no original item") and finding P0-1 of the second PR 6 review (`TIMEKEEPING_WF_PR6_CUTOFF_ENFORCEMENT_2026-12-21.md`).

Line references are to `origin/main` at `6bb0f5985`; payroll and timekeeping files are unchanged on `fcb54cd4a`. Paths are relative to `api/` unless they start with `docs/`.

## Scope

**In scope:** a corrective paycheck for a multi-rate, non-certified hourly worker who **has** an item on the original run. The fix adds late approved days, or reprices non-hours inputs, with FLSA weekly overtime at the 29 CFR 778.115 weighted regular rate.

**Out of scope:**
- **A worker missing from the run.** Revision 2's off-cycle adjustment run is moved to "Deferred: missing-worker late add" at the end. Until that design exists, a missing worker keeps using today's paths.
- **The correction-run lineage target** (revision 1's step 5). Deferred.

### Revision history

| Revision | Review | What changed |
|---|---|---|
| 1 (`f286b0c`) | NEEDS_CHANGES: 6 P0s | — |
| 2 (`16bd903`) | NEEDS_CHANGES: 3 P0s, 6 P1s, 3 P2s | Persisted per-day segments, in-memory reprice token, earnings deltas, off-cycle run, `void!` bug recorded |
| 3 (this) | — | Scope cut to workers with an original item (below); off-cycle run deferred. Every other finding is fixed as follows. |

| Revision 2 finding | Fixed in |
|---|---|
| P0-1: neighbor days came only from `boundary_workweek_revisions` | §4.4: live neighbor discovery, with the 0-OT-at-cutoff example worked through |
| P0-2: off-cycle run lifecycle, dedupe and migration | Deferred section |
| P0-3: QOC mixed delta and target | §8: the input is always the absolute lineage target; three cases shown |
| P1-1, P1-2, P1-6: withholding, delivery target, close verifier for the off-cycle run | Deferred section |
| P1-3: `with_reprice` coverage, single-rate rewrites, ledger versions | §4.5 |
| P1-4: AIRE code-keyed categories, `unplaced_unpaid_seconds`, the fields overtime allocation needs | §4.3 |
| P1-5: late-day validation, non-hours corrections, leave buckets, idempotency, lock order | §4.1, §4.2, §4.7 |
| P2-1: merge timing and file inventory | Status line, §13 |
| P2-2: W-2GU wording | §8, §14 |
| P2-3: line references | Throughout |

## 1. The gap today

A late correction to a committed run can be paid in two ways: a corrective paycheck (a supplemental run, `IssueCorrectivePaycheckService`) or a full correction run (`PayPeriodCorrectionService`). For a staffing worker paid at more than one rate, the corrective paycheck is refused.

| Case | Where it stops |
|---|---|
| Non-certified multi-rate correction, any change to `wage_rate_hours` | `app/services/issue_corrective_paycheck_service.rb:341-345` raises `UnsupportedEmployeeError` |
| Non-certified original with any rate bucket that isn't a single bucket at the item's pay rate | `verified_single_rate_row` (`issue_corrective_paycheck_service.rb:526-562`), reached from 346, from `effective_inputs` (620-624) and from `build_and_calculate_item` (748-751) |
| Changed buckets on a Payroll time paycheck, even with those guards lifted | `Timekeeping::NativeExactPay.honored` raises `CHANGED` (`app/services/timekeeping/native_exact_pay.rb:60-64`) |

Without exact cents, `HourlyPayrollCalculator#calculate_multi_rate_gross_pay` prices each bucket's overtime at its own rate × 1.5 (`app/services/hourly_payroll_calculator.rb:216`). For two or more rates, that underpays under 29 CFR 778.115, which is why the single-rate guard exists.

## 2. What the original run stores, and why a rebuild isn't safe

| Stored | Where | Enough to reprice a workweek? |
|---|---|---|
| Rate buckets for the period, with `regular_pay`, `overtime_pay`, `exact_rate` | `custom_columns_data["wage_rate_hours"]` (`app/services/timekeeping/native_pay_apply.rb:850-855`, assigned at 878) | No: period totals |
| Per day: regular and overtime hours | `payroll_time_allocations` (`db/schema.rb:7132-7146`; written at `native_pay_apply.rb:901-908`) | No: no rate |
| Per day: record id, revision, hours | Application evidence `lines[].days` (`native_pay_apply.rb:914-932`, stored at 386-398) | No: no rate split |
| Neighbor days in the preview's context | `evidence["boundary_workweek_revisions"]` (`native_pay_apply.rb:396`; built at `native_hours_worksheet_preview.rb:573-585`) | Incomplete (§4.4) |
| `rate_segments`, per workweek per rate | Preview only (`build_rate_segments`, `native_hours_worksheet_preview.rb:899-912`) | Not persisted |
| `workweek_rate_calculations` | Preview only (`native_hours_worksheet_preview.rb:933-1057`) | Not persisted |

A rebuild from the pinned `DailyTimeRecord` revisions would read live data:
- **Latest correction.** The rate split comes from `Timekeeping::CategorySwitches.day_shares` (`native_hours_worksheet_preview.rb:1442`). That reads the shift's **latest** correction in three places: `segments` (`app/services/timekeeping/category_switches.rb:178`), `unpaid_intervals` (244) and `unplaced_unpaid_seconds` (266), the last called at `native_hours_worksheet_preview.rb:1463`. The projection does pin the correction it used (`contributing_shifts[].correction_id`, `correction_revision`; `app/services/timekeeping/native_day_projection.rb:673-674`).
- **Live category names.** Categories are matched by the current name and code (`native_hours_worksheet_preview.rb:1450-1451`) through the current matcher (1432).

So paid days are priced only from segments persisted at apply time (§4.3, step 2 of §13). A multi-rate correction is only offered for paychecks that carry them.

## 3. Goals and non-goals

Goals:
1. Add, remove or move hours across rate buckets for a non-certified hourly worker with an original item, paying overtime correctly under 29 CFR 778.115 for every workweek the change touches.
2. Second and later corrections for the same original stay correct.
3. Year-end reporting (W-2GU qualified overtime) stays complete.

Non-goals:
- A worker missing from the run (Deferred section).
- Paychecks applied before per-day segments existed: refused, and the operator uses a correction run (Q2).
- Prior-year corrections (§9); contractors (§10); certified payroll (`app/services/certified_payroll/correction_inputs.rb:44-49`, unchanged); nonexempt salaried workers (`issue_corrective_paycheck_service.rb:332-335`, unchanged).
- Settling a neighbor run's overtime (§4.4): refused.
- The correction-run lineage target (§11).

## 4. Design

### 4.1 Input and late-day validation

```json
{ "command_id": "6f1c…", "late_days": [ { "daily_time_record_id": 812, "revision": 3 } ] }
```

- **Client segments are stripped.** Any `segments`, hours, rates, `wage_rate_hours` or bucket cents in the request are removed before validation. They never reach pricing or the review digest. The preview shows the split the service derives itself. Bucket totals in `custom_columns_data["wage_rate_hours"]` stay rejected (`issue_corrective_paycheck_service.rb:341-345`).
- **Each late day must pass all of these, checked at preview and again under the issue locks (§4.7):**
  1. The record belongs to `original_pay_period.company_id` and the item's `employee_id`.
  2. `source == "native_clock"` and `ledger_key == "native_clock"` (`DailyTimeRecord::NATIVE_CLOCK_SOURCE`, `NATIVE_CLOCK_LEDGER_KEY`, `app/models/daily_time_record.rb:4-5`).
  3. It is the current approved revision (`DailyTimeRecord.current`, `daily_time_record.rb:35`), at exactly the named revision (Q1).
  4. `work_date` is inside `original_pay_period.start_date..end_date`, and no date repeats in the list.
  5. The date isn't already paid on another live run. That means no `PayrollTimeAllocation` for the record on any item in a committed or draft run that isn't voided. It also means the date isn't in the `late_days` of another active supplemental for the same original, and isn't on the original's own allocations unless the record supersedes the paid revision.
- **Non-hours corrections** (empty `late_days`) are allowed on a multi-rate original: for example, a tax-setup or deduction change. Every workweek reprices from the persisted segments with no hour changes, and the equality check in §4.3 must reproduce the original to the cent.
- **Holiday and PTO buckets** stay as saved. Their hours and cents keep the rate they were saved at, as `rate_plan` already does (`native_pay_apply.rb:569-570`). They aren't part of the overtime base, and the target carries them unchanged.

### 4.2 Eligibility

The preview refuses, with a reason the operator can act on, unless all of these hold:
1. **Worker type.** The original is hourly, not certified and not salaried.
2. **Persisted segments.** Every paid day of the original carries persisted per-day segments (§4.3). There is no rebuild fallback (Q2).
3. **No other pay in the regular rate when overtime is present.** If any touched workweek has overtime, before or after the change, there must be no bonus (`hourly_payroll_calculator.rb:46`), service charge wages (49, 133), custom earnings (47), taxable payroll adjustments, or payroll field entries that add earnings. The regular rate includes all remuneration (29 CFR 778.108-778.110; bonuses at 778.208-778.211), and this design doesn't price those into the weighted rate.
4. **No mid-week rate-version change.** Within a touched workweek, each `employee_wage_rate_id` has one rate value on every day. `rate_plan` checks segments against the rates on the period end date (`native_pay_apply.rb:575-583`), and `NativeExactPay#unique_rates?` (`native_exact_pay.rb:175-178`) allows one bucket per rate id.
5. **No neighbor run affected** (§4.4).

### 4.3 Per-day segments: the only pricing input

**Step 2 of §13 persists**, on each `NativeTimePayApplication#evidence` line, for each paid day:
- **Day identity:** `daily_time_record_id`, `revision`, `work_date`, `workweek_started_on`.
- **The inputs `Timekeeping::PolicyEvaluator.allocate_workweek_overtime` takes** (`app/services/timekeeping/policy_evaluator.rb:243-268`): `exact_seconds`, `reported_seconds` and `exempt` for the day, plus the workweek's `weekly_threshold_seconds` and `daily_threshold_seconds`.
- **Its day-level outputs:** `regular_seconds`, `overtime_seconds`, `daily_overtime_seconds`, `weekly_overtime_seconds`. These are day-level, as the preview carries them (`native_hours_worksheet_preview.rb:394-398`); they aren't per rate.
- **Each contributing shift:** `shift_id`, the pinned `correction_id` and `correction_revision` (`native_day_projection.rb:673-674`).
- **Per rate for the day:** `employee_wage_rate_id`, `rate`, `label`, `work_category_id`, the category name **and code** used to match it, and `worked_seconds`, `regular_seconds`, `overtime_seconds`. This is the per-rate share computed at `native_hours_worksheet_preview.rb:764-783`, where per-rate overtime is a share of the day's overtime.

It also persists each workweek's `workweek_rate_calculations` row, as evidence for review only.

**Late days** are priced from the named revisions with the same code, but pinned:
- **Correction.** `CategorySwitches.segments`, `unpaid_intervals` and `unplaced_unpaid_seconds` (178, 244, 266) take the correction the revision's `contributing_shifts[].correction_id` names, instead of `shift.corrections.max_by`. Step 1 adds that parameter; the preview keeps calling the current form.
- **Category.** AIRE's mappings match a category by **code** first (`TimeTracking::CategoryRateMatcher#call`, `app/services/time_tracking/category_rate_matcher.rb:26-31`). Switches snapshot only the category name, so a late day resolves the category by the switch's `work_category_id`, and reads its code from that category row. It's only accepted when the row's current name equals the switch's snapshot name. A category renamed since the shift was recorded is refused ("this category changed after the shift was recorded; use a correction run"), never matched by today's name.

**Equality check.** Repricing the original's days from their persisted segments must reproduce the saved buckets to the cent. Otherwise the preview refuses.

### 4.4 Workweeks that span two runs: live neighbor discovery

A workweek can span the original period and a neighbor. `boundary_workweek_revisions` isn't enough to find the neighbor's days:
- It leaves out trailing dates (`date > pay_period.end_date`) unless that workweek is in the preview's trailing context (`native_hours_worksheet_preview.rb:576`).
- It can't see days that were worked, projected or paid after the original was applied.

`Timekeeping::LaterWorkweekDays` (`app/services/timekeeping/later_workweek_days.rb:13-16`) confirms the general rule: later hours change earlier days' pay only through the weighted rate, and only when the earlier days already hold overtime. But a late day **earlier** in the week can move overtime onto **later** days in another run.

**Discovery.** For each touched workweek (`ww_start..ww_end`), the service reads the dates outside `original_pay_period.start_date..end_date` live, under the locks of §4.7, from three sources:
1. `PayrollTimeAllocation` rows for the employee on any item in a committed or draft run that isn't voided, including active supplementals' late days;
2. `DailyTimeRecord.current` native-clock records for the employee;
3. `TimekeepingShift` rows for the employee touching those dates (open, pending review or unprojected).

**Rules.**
1. Reprice the whole workweek with every discovered day.
2. **Refuse** if any day outside the original period would change its overtime seconds, or the premium owed on its overtime. That includes a nonzero change of the kind the preview records as `prior_period_ot_true_up` (`native_hours_worksheet_preview.rb:1039-1044`, reported as `weighted_rate_boundary_true_up` at 1361-1378). The refusal names the neighbor run or the unpaid days.
3. **Refuse** if any discovered day is on a draft run, or is a current record or shift not yet paid anywhere. Pay or settle those first.
4. Otherwise (no neighbor days, or neighbor days whose overtime and premium don't move) the correction proceeds.

**Worked example: overtime moves onto a neighbor that had none at cutoff.** The workweek runs Jan 12–18. Period 1 (Jan 1–15) pays 32 h at $20 on Jan 12–15. At Period 1's cutoff the week had no overtime, and Jan 16–18 weren't worked yet, so Period 1's `boundary_workweek_revisions` holds no Jan 16–18 entries. Period 2 (Jan 16–31) later commits 16 h at $30 on Jan 16–17: the week's 48 h put 8 h of overtime on Period 2's days.

| | Period 1 (Jan 12–15) | Period 2 (Jan 16–17) | Weighted rate | Premium |
|---|---|---|---|---|
| Paid | 32 h reg, $640.00 | 16 h (8 reg, 8 OT): $480.00 + $93.33 = $573.33 | ($640 + $480) ÷ 48 = $23.3333 | 8 × 0.5 × $23.3333 = $93.33 |
| After a late +8 h at $20 on Jan 13 | 40 h reg, $800.00 | 16 h, **all OT**: $480.00 + $182.86 = $662.86 | ($800 + $480) ÷ 56 = $22.8571 | 16 × 0.5 × $22.8571 = $182.86 |

The week now owes $1,462.86 against $1,213.33 paid, so $249.53 more. Only $160.00 of that is on Period 1's days. The other $89.53 is premium on Period 2's days, whose overtime went from 8 h to 16 h.

Revision 2 read only `boundary_workweek_revisions`. It would have seen no neighbor, paid $160.00, and left Period 2 $89.53 short. Revision 3 finds Jan 16–17 through Period 2's `PayrollTimeAllocation` rows, sees their overtime change, and refuses, naming Period 2.

### 4.5 Pricing trust: in-memory only

The temporary items `build_and_calculate_item` creates (`issue_corrective_paycheck_service.rb:705-775`) are `timekeeping_source: "correction_reference"`. `NativeExactPay.honored` refuses changed buckets on them, and with no `financial_correction_origin_item` it can't resolve their lineage (`native_exact_pay.rb:80-110`).

**`Timekeeping::NativeExactPay.with_reprice(item, buckets) { … }`:**
- **Thread-local, with cleanup.** The registry lives in `Thread.current` (fiber-safe through `ActiveSupport::IsolatedExecutionState`), keyed by the item object's identity. An `ensure` clears it, so nothing persists or leaks across requests.
- **`honored(item)`** checks the registry first. For a registered item it asserts that `item.wage_rate_hours` equals the registered buckets exactly, and that every bucket passes `complete?` (`native_exact_pay.rb:185-191`), `unique_rates?` and `priced_at_saved_rate?`. Only then does it return exact cents. A mismatch raises.
- **Coverage.** It wraps **both** temporary items:
  - the corrected target (`corrected_item`, 488-495);
  - `recalculated_original_item` (518-520). That one is reached through `original_reporting_value` (904-909) whenever a reporting field on the original is nil, notably `qualified_overtime_compensation`.
- **Bypasses the single-rate rewrites.** For a multi-rate original, `effective_inputs` (620-624) and `build_and_calculate_item` (748-751) skip `single_rate_columns`, and use the absolute buckets from §4.3 instead.

**Earnings-based deltas.** The supplemental stores no buckets. The target's `payroll_item_earnings` carry one regular and one overtime row per rate label, priced in exact cents. `CorrectivePayrollComponents#earning_rows` stores the signed delta per `[category, label]` (`app/services/corrective_payroll_components.rb:85-100`). Negative earning hours are allowed only when `PayrollItem#signed_correction_components?` holds (`app/models/payroll_item.rb:702-706`; `app/models/payroll_item_earning.rb:23`), and that requires `component_ledger_version == 1`. `CorrectivePayrollComponents` also refuses an active supplemental without it (`corrective_payroll_components.rb:12-17`).

### 4.6 What the supplemental records

`calculation_context_snapshot["corrective_paycheck"]` keeps the version-1 keys this code relies on:
- **`"component_ledger_version" => 1` and `"catch_up_ledger_version" => 1`**, as `create_corrective_item!` writes them today (`issue_corrective_paycheck_service.rb:994-995`);
- `input_adjustments` (630-642).

It adds an evidence-only `multi_rate` block, never read for pricing:
- `command_id`;
- `late_days` (record ids and revisions);
- the derived segments digest;
- per touched workweek: before and after weighted rate, straight time, overtime seconds, FLSA weekly overtime seconds, premium, and the neighbor discovery result.

### 4.7 Idempotency, lock order and re-checks

- **Idempotency.** `issue!` takes a `command_id` (UUID). Under the original period's `FOR UPDATE` lock (224), which already serializes issuers for an original, the service looks for an active supplemental of this original whose `multi_rate.command_id` matches. If it exists with the same request digest, it returns that supplemental. If the digest differs, it refuses. A retry never issues twice, and no column or index is needed.
- **Lock order**, extending today's:
  1. `ModuleSwitch.with_open_locks` (216-220);
  2. the original `PayPeriod` (224);
  3. the original item (235-241);
  4. its earnings, deductions and field entries (244-246);
  5. prior supplemental periods and correction items (249-251);
  6. **new:** the employee's `TimekeepingClockSubject` row `FOR UPDATE`, which serializes against clock writes and shift review for that worker;
  7. **new:** the late-day `DailyTimeRecord` rows and the neighbor `PayrollTimeAllocation` rows, `FOR SHARE`, ordered by id.
- **Re-checks under the locks:**
  - every §4.1 late-day rule;
  - §4.2 eligibility;
  - the §4.4 discovery and refusal;
  - `review_digest` (661-682), which now also covers `late_days`, the segments digest and the workweek summary;
  - `zero_change?` (916, raised at 266).

## 5. Worked example

A staffing worker has two wage rates, $20.00 and $30.00, and the company uses a 40-hour workweek with no daily overtime. All amounts round to cents at the end of each workweek. Each week is inside the original period, with no neighbor days, so §4.4 passes.

### Case A: no overtime on the original

Original: 32 h at $20 + 8 h at $30 = 40 h, paid **$880.00**. Late: +8 h at $20.

| Step | Math | Amount |
|---|---|---|
| Straight time | 40 × $20 + 8 × $30 | $1,040.00 |
| Weighted regular rate | $1,040.00 ÷ 48 | $21.6667 |
| Overtime premium | 8 × 0.5 × $21.6667 | $86.67 |
| Total due | | $1,126.67 |
| **Corrective gross** | $1,126.67 − $880.00 | **$246.67** |

Today's flat fallback ($20 × 1.5 on 8 h = $240.00) is **$6.67 short**.

The earnings deltas depend on where the overtime lands (§4.3):

| Late shift falls | Earnings deltas |
|---|---|
| Last in the week | Overtime @ $20: +8 h, +$246.67 |
| Midweek, with the $30 shift last | Regular @ $20: +8 h, +$160.00. Regular @ $30: −8 h, −$240.00. Overtime @ $30: +8 h, +$326.67. |

### Case B: overtime already paid on the original

The original also had 4 more hours at $20: 36 h at $20 + 8 h at $30 = 44 h. Late: +8 h at $20.

| | Straight time | Weighted rate | Premium | Total |
|---|---|---|---|---|
| Original (44 h) | $960.00 | $21.8182 | 4 × 0.5 × $21.8182 = $43.64 | $1,003.64 |
| Corrected (52 h) | $1,120.00 | $21.5385 | 12 × 0.5 × $21.5385 = $129.23 | $1,249.23 |

**Corrective gross: $245.59.** That's $160.00 of straight time, plus $86.15 of premium on the 8 new overtime hours, plus a **−$0.56** retro change on the 4 overtime hours already paid, because the weighted rate fell. Two shortcuts would get it wrong:
- pricing only the new hours, $246.15, overpays by $0.56;
- $20 × 1.5, $240.00, underpays by $5.59.

### Qualified overtime in the example

The input is always the **absolute corrected lineage target**. Only the supplemental's stored delta differs (§8):

| Case | Original QOC | Input (target) | Supplemental delta | Lineage TT after issue |
|---|---|---|---|---|
| B, original recorded | $43.64 | $129.23 | $85.59 | $129.23 |
| B, original nil | nil ($0 baseline) | $129.23 | $129.23 | $129.23 |
| Second correction: original nil, supplemental 1 = $129.23, new week premium $160.00 | nil | $160.00 | $30.77 | $160.00 |

Case A: input $86.67, delta $86.67, either way.

### When the total can go down

Adding hours never lowers a workweek's total: past 40 h, total due = straight time × (1.5 − 20 ÷ hours). A removal, or a move to a lower rate, can lower it. Then the supplemental is a negative delta, and today's rules apply: a check prints only for positive net (`issue_corrective_paycheck_service.rb:1-55`), and the negative path goes through `verified_source_accounting_target?` (431-435).

## 6. Multiple corrections

`effective_inputs` (591-628) replays the active supplementals. For multi-rate, the replay works on days:
1. Start from the original's persisted segments.
2. Add each earlier supplemental's `late_days`, in id order.
3. Add this correction's days.
4. Reprice every touched workweek from scratch.
5. The delta is the target's earnings minus the original's plus the earlier supplementals' earnings rows (§4.5).

The second correction picks up the first's retro change, and nothing compounds. A voided supplemental drops out of `active_correctives` (`financially_reportable`, `reportable_committed`, 579-580), and its days drop out with it.

## 7. (Removed in revision 3)

Revision 2's §6 is now the Deferred section at the end. This number is kept so earlier review comments still line up.

## 8. Qualified overtime compensation (W-2GU)

Nothing computes `qualified_overtime_compensation` today. It is operator-entered (`CORRECTABLE_INPUT_FIELDS`, `issue_corrective_paycheck_service.rb:66-86`; `ZERO_BASELINE_INPUT_FIELDS`, 88).

**The input is a target.** `corrected_inputs[:qualified_overtime_compensation]` is the **absolute** corrected value (727-730). `delta_hash` stores its difference from the recorded lineage value (886-901; `recorded_value`, 644-650), and the supplemental saves that delta (1036). `YearEnd::Box12Classifications::NativeLineage` then sums the original and the supplementals (`app/services/year_end/box12_classifications/native_lineage.rb:250-251`). When the original is nil and there's no reviewed classification, the lineage TT is the supplementals' sum alone (the branches through 281). So the preview always proposes the **full corrected lineage qualified premium** as the input. The three cases in §5 show the stored deltas.

Rules:
1. **FLSA hours over 40 only.** The premium covers only overtime FLSA section 7 requires: the persisted day-level `weekly_overtime_seconds` (§4.3). A company's daily-overtime premium is excluded (Q4: federal, premium-only).
2. **Proposal.** The preview prefills the target, and the operator can edit it.
3. **Clearing.** Issue is refused when the overtime-hours delta is nonzero and the operator clears the value. A typed zero is allowed.
4. **Reporting after issue:**
   - `NativeLineage` reports `missing_qualified_overtime == false` with `effective_tt` equal to the target.
   - The raw SQL count `missing_qualified_overtime_count` in `W2GuAggregator` (`app/services/w2_gu_aggregator.rb:130`) still counts an original whose own column is nil. Box 12 itself resolves through `NativeLineage` (`resolve_box12_for`, which calls `NativeLineage` at 241-243).
   - If the original carries a reporting-only `YearEndBox12Classification`, `NativeLineage` flags `tt_conflict` and asks for re-review (`native_lineage.rb:260-281`). That is intended.

## 9. Same tax year

`validate_same_tax_year!` (`issue_corrective_paycheck_service.rb:358-364`) stays. Year-end groups by pay date (`app/services/year_end/w2_payroll_items.rb:21`). A workweek spanning Dec 31 may read neighbor days from the other year for discovery and pricing only. The preview warns when a December original's chosen pay date would cross Dec 31.

## 10. Contractors

Contractors stay refused (`issue_corrective_paycheck_service.rb:328-331`). They're paid straight time (`"contractor_straight_time"`, `native_hours_worksheet_preview.rb:1014-1015`; `app/services/contractor_payroll_calculator.rb:70-78`).

## 11. Voids and correction-run lineage

- **Original checks unchanged.** A voided original run is refused by `PayPeriod#can_issue_corrective_paycheck?` (`app/models/pay_period.rb:712-714`), and a voided original item at `issue_corrective_paycheck_service.rb:425-428`.
- **Correction-run target deferred.** The only correction-run target stays the negative source-accounting case (`verified_source_accounting_target?`, 431-435). Once a correction run has been disbursed, multi-rate late time on it has no corrective path. That's a known dead end, and the refusal says to contact payroll support.
- **Voided supplemental.** It drops out of the replay (§6).

### Separate bug on main: void! doesn't block originals with supplementals

`PayPeriodCorrectionService.void!` (`app/services/pay_period_correction_service.rb:44`) calls `PayrollRevisionPaymentPreflight#ensure_eligible!` without `reopen:` (71). The "supplemental paycheck corrections" blocker only runs under `if reopen` (`app/services/payroll_revision_payment_preflight.rb:72-79`); reopen passes `reopen: true` (277). So voiding an original with committed supplementals isn't blocked.

Fix (Q3) in its own small PR: run that blocker for void too, and add a spec that voids an original with a committed supplemental and expects the blocker. `pay_period_correction_service.rb` isn't on the frozen list but is in AIRE's payroll path, so it merges after Jan 2.

## 12. Guards in other services

A multi-rate supplemental needs no new guard elsewhere:
- `ReplaceCheckService` refuses correction entries and supplemental periods (`app/services/replace_check_service.rb:242-245`, 278-281).
- `ReversePaycheckService` refuses correction entries and items with committed supplementals (`app/services/reverse_paycheck_service.rb:44-46`).

## 13. Build plan, files and merge timing

| Step | What | Files | Frozen? | Merge |
|---|---|---|---|---|
| 1a | `Timekeeping::WorkweekRegularRate`: pure 778.115 pricing and per-rate apportionment, with parity specs on the preview's fixtures. Not yet called by the preview. | New `app/services/timekeeping/workweek_regular_rate.rb` | No | After Jan 2 |
| 1b | Pinned-correction parameter on `segments`, `unpaid_intervals`, `unplaced_unpaid_seconds`. Current callers are unchanged. | `app/services/timekeeping/category_switches.rb` (178, 244, 266) | No | After Jan 2 |
| 1c | The preview calls `WorkweekRegularRate`, with no behavior change and parity specs | `native_hours_worksheet_preview.rb` (764-783, 933-1057) | **Yes** | Merge-ready by Jan 16; merges after AIRE's Jan 1–15 payroll commits |
| 2 | Persist per-day segments (§4.3) on application evidence lines | `native_pay_apply.rb` (386-398, 850-855, 914-932) | **Yes** | First frozen-file merge after Jan 16; **must be in before AIRE's native cutover (about Feb 1)** |
| 3 | The multi-rate corrective: §4.1–§4.7, QOC target, specs | `issue_corrective_paycheck_service.rb` (**frozen**); `native_exact_pay.rb` (`with_reprice`; not frozen); `payroll_item.rb` (**frozen**: no change expected, since `signed_correction_components?` at 702-706 already covers it; listed in case specs show otherwise); `corrective_payroll_components.rb` (specs only); frontend corrective dialog | Partly | After step 2 |
| Separate | `void!` supplemental blocker (§11) | `pay_period_correction_service.rb`, `payroll_revision_payment_preflight.rb` | No (AIRE path) | After Jan 2 |

The frozen list is in `docs/design/TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21.md` §7. No step needs a migration.

These are unchanged: `hourly_payroll_calculator.rb`, `w2_gu_aggregator.rb`, `native_lineage.rb`, `replace_check_service.rb`, `reverse_paycheck_service.rb`, `payroll_source_freshness.rb`, and `timekeeping/cutover/first_native_close_verifier.rb`.

## 14. Tests the build must include

**Pricing**
- Case A in both overtime placements, and Case B, to the cent, through preview and issue, including the negative regular earnings row.
- The §4.4 example: refused, naming Period 2. A spanning week whose neighbor's overtime and premium don't move passes.
- Mutation checks: flat × 1.5, skipping the retro piece, `shift.corrections.max_by` instead of the pinned correction, and reading only `boundary_workweek_revisions` each make a spec fail.

**Inputs**
- A later correction, or a renamed category, leaves the original's persisted segments and the correction's pricing unchanged. A late day whose category was renamed is refused.
- An AIRE code-keyed mapping prices a late day correctly.
- Client segments are stripped.
- Late-day validation:
  - refused: wrong company or employee, a non-native source or ledger, a superseded revision, a duplicate date, a date outside the period, a date already allocated on another live run;
  - allowed: a non-hours correction on a multi-rate original, and holiday or PTO buckets carried through.

**Refusals**
- Bonus, service charge, custom earning, taxable adjustment or earning field entry with overtime present.
- A mid-week rate-version change.
- A paycheck applied before step 2.

**Trust**
- `with_reprice` covers `recalculated_original_item` when the original's QOC is nil.
- `honored` refuses a registered item whose buckets differ.
- The registry is empty after the block, including after an exception.

**Concurrency and idempotency**
- A replay with the same `command_id` returns the same supplemental, and a different digest is refused.
- Two concurrent issues for the same original serialize; the second gets a stale review.
- A clock write during issue waits on the clock subject lock.

**Ledger and QOC**
- `component_ledger_version` and `catch_up_ledger_version` stay 1.
- A second correction works through earnings rows.
- QOC: the three §5 cases give lineage TT $129.23, $129.23 and $160.00. After issue, `NativeLineage` reports `missing_qualified_overtime` false and `effective_tt` equal to the target. Daily overtime is excluded.

**Separate PR**
- `void!` on an original with a committed supplemental is blocked.

## 15. Review answers recorded

| # | Question | Answer |
|---|---|---|
| Q1 | Which days can a correction name? | Approved `DailyTimeRecord` revisions only (§4.1) |
| Q2 | Is "reprice must match saved cents" too strict? | Keep it strict, plus persisted per-day segments; no rebuild fallback |
| Q3 | Does void or reopen over an original with supplementals refuse? | Reopen does. Void does not, which is a bug: fix the `void!` guard (§11) |
| Q4 | W-2GU qualified overtime definition | Federal, premium-only, FLSA hours over 40 |
| Q5 | Context dates | Period end date for rates; pay date for W-4 (this applied to the deferred off-cycle run) |

## Deferred: missing-worker late add

Revision 2 proposed paying a worker who has no item on the original run through a single-employee off-cycle run (`cycle: "regular"`, `run_purpose: "adjustment"`). The re-review found it needs at least these, and a future design should start from this list:
- **A native application for adjustment runs.** That means a `NativeTimePayApplication` and `PayrollTimeAllocation` rows (native clock), so exact cents are honored and `PayrollSourceFreshness#verify_applied_payroll_time!` passes at approve and commit. Today `NativePayApply` rejects `run_purpose: "adjustment"`, and without `hours_source_key == "payroll_time"` the calculator falls back to flat × 1.5.
- **One active adjustment run per (origin, employee)**, with later changes routed to a corrective paycheck against that run. This prevents double pay and split overtime.
- **A link-table migration with RLS**: composite tenant foreign keys, an idempotency key, and a unique active (origin, employee) index. `time_tracking_late_hours_runs` can't be reused: it needs a `time_tracking_source_id` and runs `SourceEarningsConservation`.
- **`SupplementalWithholding` behavior.** A back-pay adjustment run aggregates with the worker's regular paycheck when one exists. Otherwise it runs standalone, and the `standalone_may_be_zero` review blocks approval. The design must choose and document which applies.
- **`PayrollSourceFreshness` delivery-target eligibility.** `eligible_target_pay_periods` and `resolve_target!` accept neither an adjustment run, so a late-correction plan couldn't be marked delivered. That file is frozen.
- **`FirstNativeCloseVerifier`'s native check.** It needs to look at native `PayrollTimeAllocation` on adjustment runs spanning the boundary, and `verify_native_exact_pay` needs their application.

Until that design exists, a missing worker keeps using today's paths.

Not verified while writing this: production data. Before step 3, run a read-only query on the local production mirror to see how many committed multi-rate paychecks exist, and how many spanning workweeks would refuse under §4.4.
