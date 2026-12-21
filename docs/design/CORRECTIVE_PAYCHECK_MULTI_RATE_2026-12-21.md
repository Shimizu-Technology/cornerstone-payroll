# Corrective paychecks for multi-rate workers and workers with no original item

**Status:** Design for review. Build after the AIRE freeze lifts. No code or migration in this PR.
**Date:** Dec 21 2026
**Follows:** the follow-up logged on #1500 ("Corrective paychecks don't support multi-rate (non-certified) workers or workers with no original item") and finding P0-1 of the second PR 6 review (`TIMEKEEPING_WF_PR6_CUTOFF_ENFORCEMENT_2026-12-21.md`).

Line references are to `origin/main` at `6bb0f5985`. Paths are relative to `api/` unless they start with `docs/`.

## 1. The gap today

A late correction to a committed run can be paid in two ways: a corrective paycheck (a supplemental run, `IssueCorrectivePaycheckService`) or a full correction run (`PayPeriodCorrectionService`). For a staffing worker paid at more than one rate, the corrective paycheck is refused, and so is a worker the run never paid.

| Case | Where it stops | What the worker sees |
|---|---|---|
| Non-certified multi-rate correction, any change to `wage_rate_hours` | `app/services/issue_corrective_paycheck_service.rb:341-345` raises `UnsupportedEmployeeError` ("Categorized or multi-rate payroll corrections require a category-level review") | Correction refused |
| Non-certified original with any rate bucket that isn't a single bucket at the item's pay rate | `verified_single_rate_row`, `issue_corrective_paycheck_service.rb:526-562`, called at 346 | Refused even for a non-hours change |
| No `PayrollItem` for the worker on the original run | `validate_for_preview!`, `issue_corrective_paycheck_service.rb:321` (`OriginalNotFoundError`); `issue!` again at 235-241 | Refused |
| Contractor | `issue_corrective_paycheck_service.rb:328-331` | Refused by design |
| Changed buckets on a Payroll time paycheck, even if the guard above were lifted | `Timekeeping::NativeExactPay.honored` raises `CHANGED` at `app/services/timekeeping/native_exact_pay.rb:60-64` for a `correction_reference` item whose buckets differ from its native origin | Refused |

The single-rate path that does work prices overtime flat. Without exact cents, `HourlyPayrollCalculator#calculate_multi_rate_gross_pay` prices each bucket's overtime at its own rate × 1.5 (`app/services/hourly_payroll_calculator.rb:216`). For one rate that equals the weighted regular rate. For two or more rates it doesn't, and the shortfall is a Fair Labor Standards Act underpayment (29 CFR 778.115). The single-rate guard is what keeps the corrective path legal today.

## 2. What the original run already stores

This decides how much the corrective path can rebuild without guessing.

| Stored | Where | Has rate per workweek? |
|---|---|---|
| Rate buckets for the period: `rate`, `regular_hours`, `overtime_hours`, `holiday_hours`, `pto_hours`, `employee_wage_rate_id`, `label`, `regular_pay`, `overtime_pay`, `exact_rate` | `custom_columns_data["wage_rate_hours"]` on the item, written at `app/services/timekeeping/native_pay_apply.rb:850-855` and assigned around 878 | No, period totals only |
| Per day: regular and overtime hours | `payroll_time_allocations` (`db/schema.rb:7132-7146`), written at `native_pay_apply.rb:901-908` | No rate column |
| Per day: `daily_time_record_id`, `revision`, `supersedes_id`, `projection_fingerprint`, regular and overtime hours | Application evidence `lines[].days` (`native_pay_apply.rb:914-932`), stored in `native_time_pay_applications.evidence` (`native_pay_apply.rb:386-398`) | No |
| Per workweek: weighted regular rate, straight time, premium | `workweek_rate_calculations` in the preview (`app/services/timekeeping/native_hours_worksheet_preview.rb:933-1057`); `NativePayApply#rate_plan` reads it at `native_pay_apply.rb:586` | Built at apply time, **not persisted** |
| Per segment: rate and `employee_wage_rate_id` by workweek | `rate_segments` in the preview; read at `native_pay_apply.rb:574` | Built at apply time, **not persisted** |

So the period's buckets and cents are saved, and each paid day points at an exact, append-only `DailyTimeRecord` revision. The workweek split by rate is not saved. A corrective paycheck can rebuild it from the pinned revisions, but only if the rebuild reproduces the saved cents exactly (§4.3).

## 3. Goals and non-goals

Goals:
1. A corrective paycheck can add, remove or move hours across rate buckets for a non-certified hourly worker, and the overtime it pays is right under 29 CFR 778.115 for every workweek the change touches.
2. A worker with no item on the original run can be paid through a supplemental.
3. Second and later supplementals for the same worker and run stay correct.
4. Year-end reporting (W-2GU, qualified overtime) stays complete.

Non-goals:
- Prior-year corrections. The same-tax-year rule stays (§9).
- Contractors (§10).
- Certified payroll. Its correction path (`CertifiedPayroll::CorrectionInputs.refuse_changed!`, `app/services/certified_payroll/correction_inputs.rb:44-49`) is unchanged.
- Nonexempt salaried workers. The refusal at `issue_corrective_paycheck_service.rb:332-335` stays.
- Holiday and PTO repricing across buckets. Leave hours keep the rate they were saved at, as `native_pay_apply.rb:569-570` says today.

## 4. Design: accept `wage_rate_hours` for non-certified items

### 4.1 Input shape

The operator, or the late-correction tracker on their behalf, sends a corrected **day list** instead of corrected period buckets:

```json
{
  "late_days": [
    { "work_date": "2027-01-09", "daily_time_record_id": 812, "revision": 3,
      "segments": [ { "employee_wage_rate_id": 41, "worked_seconds": 28800 } ] }
  ]
}
```

Each entry names the approved revision that replaces (or adds to) what the original paid for that date. The service derives the corrected buckets itself. Accepting bucket totals from the client would hide which workweek the hours belong to, and the workweek is what decides overtime.

Bucket totals in `custom_columns_data["wage_rate_hours"]` stay rejected as direct input. The guard at `issue_corrective_paycheck_service.rb:341-345` changes to "rejected unless they came from the day list", not to "accepted".

### 4.2 Eligibility

All of these must hold, or the preview refuses with a reason the operator can act on:
- `employment_type == "hourly"`, not certified (`certified_original?`), not salaried.
- Every rate in the corrected day list is one of the worker's wage rates on the work date (`employee.wage_rates_on(date)`), with the same check `rate_plan` uses at `native_pay_apply.rb:575-583`.
- Bucket identities are unique (`NativeExactPay#unique_rates?`, `native_exact_pay.rb:175-178`).
- The original's buckets rebuild exactly (§4.3).

### 4.3 Rebuilding the original's workweeks

For each workweek the corrected days touch:
1. Load the original item's paid days from its application evidence (`lines[].days`) and its `payroll_time_allocations`.
2. Load the paid days in the same workweek from the **neighboring** runs, because a workweek can span two periods. The preview already handles this as `before_entries` and mixed workweeks (`native_hours_worksheet_preview.rb:944-1004`).
3. Re-split each pinned revision by rate with the same code the preview uses (`native_hours_worksheet_preview.rb:764-783`), using rates as of each work date.
4. Price the rebuilt workweeks with the same 778.115 math (`native_hours_worksheet_preview.rb:947-1004`) and apportion to buckets as `rate_plan` does (`native_pay_apply.rb:586-600` and onward).
5. **Equality check:** the rebuilt buckets must match the saved buckets on the original item to the cent: `regular_pay`, `overtime_pay`, hours and `exact_rate`. If they don't (a rate edited after the fact, a lost revision, an imported item), refuse and send the operator to a correction run. Never price against a rebuild that disagrees with what was paid.

To make step 5 unnecessary for future runs, the build also persists `rate_segments` and `workweek_rate_calculations` on each application evidence line (a change to the frozen `native_pay_apply.rb`, §12). Items applied before that ship use the rebuild-and-compare path.

A non-native multi-rate item (imported hours, MoSa Revel job buckets) has no pinned days. The service refuses it with "this paycheck's rates have no workweek record; issue a correction run". That keeps today's behavior for those items.

### 4.4 Computing the corrected target

1. Replace or add the corrected days in the rebuilt workweeks.
2. Re-run overtime allocation per workweek with `Timekeeping::PolicyEvaluator#allocate_workweek_overtime` (`app/services/timekeeping/policy_evaluator.rb:243`), using the company's policy as of the work date. Overtime lands on whichever hours cross the threshold in time order. The service does not pick which bucket gets overtime.
3. Price each workweek with the weighted regular rate: straight time for every hour, plus 0.5 × (workweek straight time ÷ workweek hours) × overtime hours.
4. Apportion back into buckets: each regular hour at its own rate, and each overtime hour at its rate plus the workweek's half-rate premium (the same rule as the comment at `native_pay_apply.rb:560-570`).
5. Only the part of each workweek that falls in the original period belongs to this correction. Cumulative rounding across a period boundary follows `native_hours_worksheet_preview.rb:956-960`.

### 4.5 How the calculator prices the target

The temporary item in `build_and_calculate_item` (`issue_corrective_paycheck_service.rb:705-775`) is `timekeeping_source: "correction_reference"`. Today `NativeExactPay.honored` refuses changed buckets on such an item (`native_exact_pay.rb:60-64`), and without exact cents the calculator falls back to flat × 1.5 (`hourly_payroll_calculator.rb:215-216`), which is wrong for multi-rate.

Change: `NativeExactPay.trusted_source` (`native_exact_pay.rb:80-110`) gets a third trusted kind, `corrective_workweek_reprice`. It is honored only when:
- the item carries a `calculation_context_snapshot["corrective_paycheck"]["workweek_reprice"]` block written by the service in the same transaction;
- that block's digest matches the buckets on the item; and
- its `origin_payroll_item_id` resolves through the existing lineage walk (`MAX_GENERATIONS`) to a native origin.

Then `calculate_multi_rate_gross_pay` uses the service's exact cents as it does for any native paycheck (`hourly_payroll_calculator.rb:201-247`). No change to the calculator.

### 4.6 What the supplemental stores

`create_corrective_item!` (`issue_corrective_paycheck_service.rb:971-1047`) stores deltas today: `hours_worked`, `overtime_hours`, `holiday_hours` and `pto_hours` are the differences (984-987), and money is the delta of `DELTA_OUTPUT_FIELDS` (95-114). For multi-rate it also stores:
- `wage_rate_hours` deltas per bucket identity: hours and cents, with buckets absent on one side treated as zero.
- In `calculation_context_snapshot["corrective_paycheck"]`, a version-2 block:
  - `input_adjustments` as today (630-642);
  - `late_days`: the replacing revisions;
  - `workweek_reprice`: for each touched workweek, the original's and the corrected weighted rate, straight time, premium and overtime hours;
  - the equality-check digest from §4.3.

Version 1 blocks keep replaying as they do now (`effective_inputs`, 591-628).

## 5. Worked example

A staffing worker has two wage rates, $20.00 and $30.00, and the company uses a 40-hour workweek with no daily overtime. All amounts are rounded to cents at the end of each workweek, as the preview does.

### Case A: no overtime on the original

Original week: 32 h at $20 and 8 h at $30, 40 h in total.

| | Hours | Pay |
|---|---|---|
| Straight time | 32 × $20 + 8 × $30 | $640.00 + $240.00 = **$880.00** |
| Overtime | 0 | $0.00 |
| Paid | 40 h | **$880.00** |

Late correction: one more 8 h shift at $20, approved after commit. Corrected week: 40 h at $20 and 8 h at $30, 48 h in total.

| Step | Math | Amount |
|---|---|---|
| Straight time | 40 × $20 + 8 × $30 | $1,040.00 |
| Weighted regular rate | $1,040.00 ÷ 48 | $21.6667 |
| Overtime premium | 8 × 0.5 × $21.6667 | $86.67 |
| Total due | | $1,126.67 |
| **Corrective gross** | $1,126.67 − $880.00 | **$246.67** = $160.00 straight time + $86.67 premium |

Compare: pricing the 8 h as overtime at $20 × 1.5 (today's flat fallback) gives $240.00, **$6.67 short**.

Which bucket holds the overtime depends on when the late shift fell (§4.4, step 2). The gross is the same either way:

| Late shift falls | $20 bucket | $30 bucket | Bucket deltas |
|---|---|---|---|
| Last in the week | 32 h reg $640.00; 8 h OT $160.00 + $86.67 = $246.67 | 8 h reg $240.00 | $20: +8 h OT, +$246.67 |
| Midweek, and the $30 shift was last | 40 h reg $800.00 | 8 h OT $240.00 + $86.67 = $326.67 | $20: +8 h reg, +$160.00; $30: −8 h reg, +8 h OT, +$86.67 |

The second row is why the service runs the overtime allocation itself: the $30 bucket gains overtime even though the late hours were at $20.

Qualified overtime compensation on the supplemental: **$86.67**, the premium only (§8).

### Case B: overtime already paid on the original

To show the retro piece, the original week in Case B also had 4 more hours at $20: 36 h at $20 and 8 h at $30, 44 h in total. The same 8 h late shift at $20 is added.

Original:

| Step | Math | Amount |
|---|---|---|
| Straight time | 36 × $20 + 8 × $30 | $960.00 |
| Weighted regular rate | $960.00 ÷ 44 | $21.8182 |
| Overtime premium | 4 × 0.5 × $21.8182 | $43.64 |
| Paid | | $1,003.64 |

Corrected (44 h at $20 and 8 h at $30, 52 h):

| Step | Math | Amount |
|---|---|---|
| Straight time | 44 × $20 + 8 × $30 | $1,120.00 |
| Weighted regular rate | $1,120.00 ÷ 52 | $21.5385 |
| Overtime premium | 12 × 0.5 × $21.5385 | $129.23 |
| Total due | | $1,249.23 |
| **Corrective gross** | $1,249.23 − $1,003.64 | **$245.59** |

Where the $245.59 comes from:

| Piece | Math | Amount |
|---|---|---|
| Straight time for the late shift | 8 × $20 | $160.00 |
| Premium on the 8 new overtime hours, at the new rate | 8 × 0.5 × $21.5385 | $86.15 |
| **Retro change** to the 4 overtime hours already paid | 4 × 0.5 × ($21.5385 − $21.8182) | **−$0.56** |
| Total | | $245.59 |

The weighted rate fell because the added hours are at the lower rate, so the premium already paid on the original 4 overtime hours was 56 cents too high. The service nets that inside the same workweek. It is never a separate negative line or a clawback, and the supplemental gross is still positive.

Two shortcuts the service must not take:
- Pricing only the new hours at the new rate ($160.00 + $86.15 = $246.15) overpays by **$0.56**.
- Pricing the new hours at $20 × 1.5 ($240.00) underpays by **$5.59**.

Qualified overtime compensation on the supplemental: $129.23 − $43.64 = **$85.59** (§8).

### When the total can go down

Adding hours can never lower a workweek's total: total due = straight time × (1.5 − 20 ÷ hours) once hours pass 40, and that rises with both straight time and hours. A removal, or a move from a high rate to a low one, can lower it. Then the supplemental is a negative delta, and today's rules apply: only positive net produces a check (the header comment at `issue_corrective_paycheck_service.rb:1-55`), and a negative change needs the source-accounting path (`verified_source_accounting_target?`, 431-435).

## 6. The zero-item case

Today the original run must have an item for the worker (§1). The late-correction tracker can hold a worker whose only hours arrived after commit, for example a new hire whose first shifts were approved late.

### Options

| | A. Late-add item in the supplemental (recommended) | B. Require a correction run | C. Insert a zero item into the committed original |
|---|---|---|---|
| How | The supplemental carries a normal item (no `correction_for_payroll_item_id`) for the worker, priced from zero. | Use `PayPeriodCorrectionService#create_correction_run!` (`app/services/pay_period_correction_service.rb:199`). | Write a zero item into the original, then correct it. |
| Cost | New code in the corrective service | None, but it reopens the whole run for one worker | Breaks the committed run's append-only history |
| Verdict | Build | Keep as the fallback | Rejected |

### Rules for option A

- The baseline is zero for every field. The workweek rebuild (§4.3) has no original buckets to match, so it only checks the neighboring runs' days in the same workweek. Those still count toward overtime.
- **Calculation context.** There is no item snapshot to reuse, and `PayrollCalculationContext.valid_for_correction?` (`app/services/payroll_calculation_context.rb:275-283`) needs one. The service captures a fresh one with `PayrollCalculationContext.capture` (`payroll_calculation_context.rb:57`), using `rates_on:` the original period's end date and the original period for tax rules. The preview shows it, and the operator confirms it, before issue. W-4 and deductions are taken as of the original pay date where history exists. Where it doesn't, the preview says so and uses the current record.
- **Lineage.** `active_correctives` (`issue_corrective_paycheck_service.rb:578-589`) walks `original_item.correction_payroll_items`, so it finds nothing without an original. For late-add items it instead looks up supplementals with `corrects_pay_period_id` = the original and the same `employee_id`. The first late-add item is the anchor, and later corrections point `correction_for_payroll_item_id` at it.
- **No column change is needed.** `correction_for_payroll_item_id` is already nullable (`db/schema.rb:6570`), and `correction_entry?` is false for an anchor (`app/models/payroll_item.rb:141`), so the anchor follows ordinary item validations. A migration is only needed if review wants a database constraint tying an anchor to its supplemental, for example a partial unique index on (pay_period_id, employee_id) for late-adds.
- **Locking.** `issue!` locks the original period, then the original item (`issue_corrective_paycheck_service.rb:224`, 235-241). Without an item, it locks the original period and then every supplemental row for (original, employee), so two late-adds for the same worker can't both issue.
- **Tracker.** The disposition's delivery already points at a `target_pay_period` (`app/models/payroll_late_correction_delivery.rb:10`), so a late-add supplemental is a valid target with no change.

## 7. Multiple supplementals

`effective_inputs` (`issue_corrective_paycheck_service.rb:591-628`) replays each active supplemental's `input_adjustments` on top of the original. For multi-rate, the replay works on **days**, not buckets:
1. Start from the original's pinned days (§4.3).
2. Apply each earlier supplemental's `late_days` in id order.
3. Apply this correction's days.
4. Reprice every touched workweek from scratch.
5. The delta is the new target minus (original + every earlier supplemental's stored delta).

Because each correction reprices the whole workweek against everything already paid, a second late shift in Case B's week picks up the retro change the first one caused. Nothing compounds.

The rules that guard this today stay:
- `review_digest` (661-682) covers the day list and the workweek reprice block, so a preview goes stale if another supplemental lands first.
- `zero_change?` (916, raised at 266) refuses a correction that pays nothing.
- Each supplemental is checked for the same company, employee and original (582-586), and a mismatch raises `MissingHistoricalContextError`.

A voided supplemental drops out of `active_correctives` because the scope is `financially_reportable` and `reportable_committed` (579-580). Its days drop out of the replay with it.

## 8. Qualified overtime compensation (W-2GU)

Nothing computes `qualified_overtime_compensation` today. It is operator-entered (`CORRECTABLE_INPUT_FIELDS`, `issue_corrective_paycheck_service.rb:66-86`; `ZERO_BASELINE_INPUT_FIELDS`, 88) and carried as a reporting delta (`REPORTING_DELTA_FIELDS`, 116-126). The W-2GU aggregator sums it and counts as missing any item with overtime hours and no value (`app/services/w2_gu_aggregator.rb:126` and `:130`).

A multi-rate supplemental will often change `overtime_hours` (Case A: +8 h). If it stores no value, the W-2GU flags it as missing. So:
- The preview proposes a qualified overtime delta equal to the workweek premium delta from §4.4: $86.67 in Case A and $85.59 in Case B. That is the premium only, the "half" of time-and-a-half, not the straight time.
- If the original had a value, the operator can accept or edit the proposal. If the original had none, the preview still proposes one and explains that the original is also flagged.
- Issue is refused when the supplemental's overtime-hours delta is nonzero and the operator clears the value. A zero is allowed when typed explicitly.
- A negative premium delta (a removal) gives a negative qualified overtime delta. That is right, because the yearly sum is what W-2GU reports.

Whether Guam's W-2GU treatment of qualified overtime matches the federal definition goes on the review-later list for the tax reviewer. It does not block the build. The proposal is a prefill the operator controls.

## 9. Same tax year

`validate_same_tax_year!` (`issue_corrective_paycheck_service.rb:358-364`) refuses a supplemental whose pay date falls in a different year from the original's. Year-end reports group by pay date (`app/services/year_end/w2_payroll_items.rb:21`). This design keeps that rule:
- The workweek rebuild may read days from a neighboring run in the previous year (a workweek spanning Dec 31). That only affects the overtime math. The wages are reported in the supplemental's pay-date year, which equals the original's.
- When a late shift is found after year end for a run paid the year before, the correction is refused as today and goes to the prior-year process. That is out of scope.
- The preview warns when the original was paid in December and the chosen pay date would push past Dec 31.

## 10. Contractors

Contractors stay refused (`issue_corrective_paycheck_service.rb:328-331`). A contractor's late hours are straight time with no overtime (`calculation_method` `"contractor_straight_time"`, `native_hours_worksheet_preview.rb:1014-1015`), no withholding and no FICA (`app/services/contractor_payroll_calculator.rb:70-78` builds gross only). The corrective machinery exists to reconcile tax, so it adds nothing for them.

What a contractor needs instead is a recorded, priced payment that the late-correction tracker can link to. That is a small separate change: a supplemental contractor run with straight-time cents from the pinned days, linked through `PayrollLateCorrectionDelivery`. It is listed here so the tracker's "contractor late time" disposition has somewhere to point. It is not designed in this doc.

## 11. Voids and correction-run lineage

- **Voided original run.** `PayPeriod#can_issue_corrective_paycheck?` (`app/models/pay_period.rb:712-714`) requires a regular, committed, non-voided run with no correction status. That stays.
- **Voided original item.** Refused at `issue_corrective_paycheck_service.rb:425-428`. That stays.
- **Original already replaced by a correction run.** The run has a `correction_status`, so the check above fails. The late shift has to be paid against the **head** of the lineage: the newest committed correction run, found through `source_pay_period_id` (`pay_period_correction_service.rb:291`, and the walk at 378). Its items carry `financial_correction_origin_item` (487). Today the only correction-run target allowed is a negative source-accounting adjustment (`verified_source_accounting_target?`, 431-435). The build adds "multi-rate late days on the lineage head" as a second allowed case, under these rules:
  - The workweek baseline is what the head paid.
  - The head's copied items rebuild through the `NativeExactPay` lineage walk (`native_exact_pay.rb:85-110`; generations capped at `MAX_GENERATIONS`).
  - If the head's buckets don't match the rebuild (§4.3), refuse.
- **Voided supplemental.** It drops out of the replay (§7). The late days it covered show up as owed again in the tracker. That is the tracker's existing re-open behavior, not new code here.
- **A correction run created after a supplemental.** `create_correction_run!` copies the items of its source run (`correction_copy_source`, `pay_period_correction_service.rb:475-478` onward). Supplementals are separate pay periods, so their deltas are not among them. A correction run on an original that already has multi-rate supplementals must refuse until the supplementals are folded in. Whether that guard exists today for single-rate supplementals is review question Q3.

## 12. Files this touches

The freeze list is in `docs/design/TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21.md` §7, "Frozen until the AIRE cutover is done".

| File | Change | Frozen? |
|---|---|---|
| `app/services/issue_corrective_paycheck_service.rb` | Day-list input, eligibility, rebuild and compare, workweek reprice, version-2 corrective block, late-add path, lineage-head target, QOC proposal | **Frozen** |
| `app/models/payroll_item.rb` | None planned. `synchronize_mosa_reviewed_hours!` (1111-1126) refuses multi-bucket hour edits only for `tracks_reviewed_hours?` items, which these aren't. If review asks for an anchor scope, it lands here. | **Frozen** |
| `app/services/timekeeping/native_pay_apply.rb` | Persist `rate_segments` and `workweek_rate_calculations` on evidence lines (§4.3) | **Frozen** |
| `app/services/timekeeping/native_hours_worksheet_preview.rb` | Extract the workweek split and 778.115 pricing (764-783, 933-1057) into a shared module, with no behavior change | **Frozen** |
| New: `app/services/timekeeping/workweek_regular_rate.rb` | The extracted pure pricing, used by the preview and the corrective service | New |
| `app/services/timekeeping/native_exact_pay.rb` | `corrective_workweek_reprice` trusted kind (§4.5) | Not listed |
| `app/services/hourly_payroll_calculator.rb` | None | Not listed |
| `app/services/pay_period_correction_service.rb` | Refuse a correction run over unfolded multi-rate supplementals (§11) | Not listed |
| Frontend corrective dialog | Day picker, workweek table, QOC prefill | Not listed |
| Migration | None required. Optional late-add unique index (§6). | — |

Build order after the freeze lifts:
1. Extract `WorkweekRegularRate`, with parity specs against the preview's existing fixtures.
2. Persist the segments and workweek calculations on new applications.
3. Multi-rate corrective for items with an original.
4. Late-add.
5. Lineage-head target.

Each step is its own PR.

## 13. Tests the build must include

- Case A in both overtime placements, and Case B, to the cent, in a request spec through preview and issue.
- A workweek spanning two periods, with the late day in each half.
- Two supplementals in one workweek. The second picks up the first's retro change.
- Rebuild mismatch: edit a wage rate after apply, then expect the refusal.
- An imported multi-rate item, refused with the correction-run message.
- Late-add: first issue, second issue against the anchor, and two concurrent late-adds (one wins, one gets a stale preview).
- QOC: proposal equals the premium delta; issue refused when cleared with a nonzero overtime delta; W-2GU missing count unchanged after issue.
- Same tax year: a December original with a January pay date is refused.
- A voided supplemental drops out of the replay.
- A lineage-head target on a correction run.
- Mutation checks: flat × 1.5 pricing, and skipping the retro piece, each make a spec fail.

## 14. Questions for review

| # | Question | Default if nobody objects |
|---|---|---|
| Q1 | Should the service accept a day list from any operator, or only from the late-correction tracker's owed rows? | Tracker rows first; free entry later |
| Q2 | Is "rebuild must match saved cents" too strict for items applied before rates were locked to cents (`native_pay_apply.rb:575-583`)? | Strict. Mismatches go to a correction run. |
| Q3 | Does a correction run over an original with single-rate supplementals already refuse or fold them in? | Check during step 3; add the guard if missing |
| Q4 | Does Guam's W-2GU qualified overtime follow the federal premium-only definition? | Yes, on the review-later list |
| Q5 | Late-add calculation context: original period end date or original pay date for `rates_on`? | Period end date, as `rate_plan` uses (`native_pay_apply.rb:575`) |

Not verified while writing this: production data. Whether any committed multi-rate item fails the rebuild-and-compare check is a read-only query to run on the local production mirror before step 3.
