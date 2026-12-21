# Corrective paychecks for multi-rate workers and workers with no original item

**Status:** Revision 2, after the cross-family review of revision 1 (`f286b0c`, NEEDS_CHANGES). Design only: no code or migration in this PR. Build after Jan 2, and only in the order of §13.
**Date:** Dec 21 2026
**Follows:** the follow-up logged on #1500 ("Corrective paychecks don't support multi-rate (non-certified) workers or workers with no original item") and finding P0-1 of the second PR 6 review (`TIMEKEEPING_WF_PR6_CUTOFF_ENFORCEMENT_2026-12-21.md`).

Line references are to `origin/main` at `6bb0f5985`. Paths are relative to `api/` unless they start with `docs/`.

### What changed from revision 1

Revision 2 takes the reviewer's simpler path:
- **Kept, with fixes:** build steps 1 to 3 (shared pricing, per-day evidence, the multi-rate corrective).
- **Replaced:** the zero-item "late-add anchor" in the supplemental becomes a single-employee off-cycle run (§6).
- **Deferred:** step 5, the correction-run lineage target (§11).

| Finding | Where it's fixed |
|---|---|
| P0-1: the rebuild read the latest shift correction and live category mappings, and `rate_segments` are per workweek, not per day | §2, §4.3: persist per-day, per-rate segments with the pinned correction id; no rebuild from live data |
| P0-2: a delta-only QOC drops the original's TT when the original QOC is nil | §8: propose the full corrected premium in that case |
| P0-3: no guard for non-hourly pay that belongs in the regular rate | §4.2: refuse when overtime is present |
| P0-4: spanning workweeks lose cross-period overtime and the true-up | §4.4: read `boundary_workweek_revisions`; refuse when a committed neighbor is affected |
| P0-5: the JSONB trusted kind can be forged, lineage breaks, components strip bucket deltas, and negative buckets fail `complete?` | §4.5: in-memory trust token; earnings-based deltas |
| P0-6: the zero-item anchor breaks invariants | §6: single-employee off-cycle run |
| P1s | §4.1 (strip client segments), §4.2 (mid-week rate change), §8 (FLSA hours over 40 only), §11 and §12 (guards, void, dead end), §13 (file inventory, timing) |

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

## 2. What the original run stores, and why a rebuild isn't safe

| Stored | Where | Enough to reprice a workweek? |
|---|---|---|
| Rate buckets for the period: `rate`, hours, `employee_wage_rate_id`, `label`, `regular_pay`, `overtime_pay`, `exact_rate` | `custom_columns_data["wage_rate_hours"]`, written at `app/services/timekeeping/native_pay_apply.rb:850-855`, assigned at 878 | No. These are period totals per rate. |
| Per day: regular and overtime hours | `payroll_time_allocations` (`db/schema.rb:7132-7146`), written at `native_pay_apply.rb:901-908` | No. There is no rate column. |
| Per day: `daily_time_record_id`, `revision`, `supersedes_id`, `projection_fingerprint`, regular and overtime hours | Application evidence `lines[].days` (`native_pay_apply.rb:914-932`) in `native_time_pay_applications.evidence` (386-398) | No. There is no rate split. |
| Neighboring-run days in the same workweek | `evidence["boundary_workweek_revisions"]` (`native_pay_apply.rb:396`), built at `native_hours_worksheet_preview.rb:573-585` | Record ids and revisions only |
| Per workweek and rate: `rate_segments` | Preview only, grouped **per workweek per rate**, not per day (`build_rate_segments`, `native_hours_worksheet_preview.rb:899-912`); read at `native_pay_apply.rb:574` | **Not persisted** |
| Per workweek: weighted regular rate and premium | `workweek_rate_calculations`, preview only (`native_hours_worksheet_preview.rb:933-1057`) | **Not persisted** |

Revision 1 proposed rebuilding the per-day rate split from the pinned `DailyTimeRecord` revisions. The review showed that rebuild reads **live** data, not what was paid:
- **Latest correction.** The rate split comes from `Timekeeping::CategorySwitches.day_shares` (`native_hours_worksheet_preview.rb:1442`). That reads the shift's **latest** correction: `shift.corrections.max_by` at `app/services/timekeeping/category_switches.rb:178` (in `segments`) and at 244 (in `unpaid_intervals`). The projection does pin the correction it used: each `contributing_shifts` ref records `correction_id` and `correction_revision` (`app/services/timekeeping/native_day_projection.rb:671-674`). But the split ignores it, so a later correction to an already-paid shift changes the rebuild.
- **Live category names.** Rates are matched by the category's **current** name and code (`native_hours_worksheet_preview.rb:1450-1451`), through the current matcher (1432). A renamed or remapped category changes the rebuild.

So revision 2 drops the rebuild. The per-day, per-rate split is persisted at apply time (§4.3, step 2 of §13). A multi-rate correction is only offered for paychecks that carry it.

## 3. Goals and non-goals

Goals:
1. A corrective paycheck can add, remove or move hours across rate buckets for a non-certified hourly worker. The overtime it pays is right under 29 CFR 778.115 for every workweek the change touches.
2. A worker with no item on the original run can be paid for late approved time, through a single-employee off-cycle run (§6).
3. Second and later corrections for the same worker and run stay correct.
4. Year-end reporting (W-2GU, qualified overtime) stays complete.

Non-goals:
- **Paychecks applied before per-day segments existed.** Multi-rate corrections to them are refused and go to a correction run (Q2).
- **Prior-year corrections.** The same-tax-year rule stays (§9).
- **Contractors** (§10).
- **Certified payroll.** Its path (`CertifiedPayroll::CorrectionInputs.refuse_changed!`, `app/services/certified_payroll/correction_inputs.rb:44-49`) is unchanged.
- **Nonexempt salaried workers.** The refusal at `issue_corrective_paycheck_service.rb:332-335` stays.
- **Settling a committed neighbor run's overtime** (§4.4). Refused in this design.
- **Corrective paychecks against a correction run** (revision 1's lineage-head target). Deferred (§11).

## 4. Design: the multi-rate corrective paycheck

### 4.1 Input

The request names approved `DailyTimeRecord` revisions and nothing else:

```json
{ "late_days": [ { "daily_time_record_id": 812, "revision": 3 } ] }
```

- **Approved only (Q1).** Each named revision must be the current approved revision for its employee and date. A pending, held or superseded revision is refused.
- **Client segments are stripped.** Any `segments`, hours, rates, `wage_rate_hours` or bucket cents in the request are removed before validation. They never reach pricing or the review digest. The service derives the per-day, per-rate split itself (§4.3), and the preview shows the derived split back to the operator.
- **No bucket totals.** Bucket totals in `custom_columns_data["wage_rate_hours"]` stay rejected as direct input. The guard at `issue_corrective_paycheck_service.rb:341-345` stays, and the day list is a separate input.

### 4.2 Eligibility

The preview refuses, with a reason the operator can act on, unless all of these hold:
1. The original is `employment_type == "hourly"`. It is not certified (`certified_original?`) and not salaried.
2. Every paid day of the original carries persisted per-day segments (§4.3). There is no rebuild fallback (Q2).
3. **No other pay in the regular rate when overtime is present.** If any touched workweek has overtime, before or after the change, the original and the target must carry no remuneration that belongs in the regular rate besides the hourly segments. That means:
   - bonus (`hourly_payroll_calculator.rb:46`);
   - service charge wages (49, 133);
   - custom earnings (47);
   - taxable payroll adjustments;
   - payroll field entries that add earnings.

   Under 29 CFR 778.208-778.211 (bonuses) and 778.109-778.110 (the regular rate includes all remuneration), those change the weighted rate. Neither the native preview nor this design prices them into it. The refusal says which item blocks it.
4. **No mid-week rate-version change.** Within any touched workweek, each `employee_wage_rate_id` has one rate on every day. `NativePayApply#rate_plan` checks segments against the rates on the period end date (`native_pay_apply.rb:575-583`). `NativeExactPay#unique_rates?` (`native_exact_pay.rb:175-178`) needs one bucket per rate id, so two versions of one rate id can't be represented. A workweek where a rate id changed value mid-week is refused and goes to a correction run. Splitting by rate version is left for later if it comes up.
5. The workweek is not affected across a committed neighbor run (§4.4).

### 4.3 Per-day segments: the only pricing input

**Step 2 of §13 persists, on each `NativeTimePayApplication#evidence` line,** for each paid day:
- `daily_time_record_id`, `revision`;
- each contributing shift's `shift_id`, its pinned `correction_id` and `correction_revision` (already on the projection's `contributing_shifts`, `native_day_projection.rb:671-674`);
- for each rate: `employee_wage_rate_id`, `rate`, `label`, `worked_seconds`, `regular_seconds`, `overtime_seconds` and `weekly_overtime_seconds` (the split the preview computes at `native_hours_worksheet_preview.rb:764-783`).

It also persists each workweek's `workweek_rate_calculations` row as evidence for review (not as pricing input).

For the late days in a correction, the service computes the same per-day split from the named revisions, using:
- the correction each revision pinned (`contributing_shifts[].correction_id`), never `shift.corrections.max_by`;
- the category snapshot name the switch recorded, never the current category name.

This needs a variant of `CategorySwitches.day_shares` that takes the correction to use. Step 1 adds it, and the preview keeps calling the current form.

The equality check from revision 1 stays as a guard. Repricing the **original** days from their persisted segments must reproduce the saved buckets to the cent. If it doesn't, refuse.

### 4.4 Workweeks that span two runs

A workweek can span the original run and a neighbor. The preview already handles part of it: it prices `before_entries` (`native_hours_worksheet_preview.rb:944-1004`) and computes a `prior_period_ot_true_up` for the earlier part. That true-up is recorded but never paid (`prior_period_ot_true_up_applied_to_gross` is `false`, 1039-1044). The comparator reports it only as a `weighted_rate_boundary_true_up` difference (1360-1366).

Rules:
1. Read the original application's `boundary_workweek_revisions` (`native_pay_apply.rb:396`) to find each neighbor day in a touched workweek. Each neighbor day's persisted segments come from that neighbor's application evidence.
2. Reprice the whole workweek, neighbor days included.
3. **Refuse when a committed neighbor is affected.** A neighbor counts as affected when the correction changes:
   - its overtime seconds (for example, a late day earlier in the week pushes the neighbor's hours over 40); or
   - the premium owed on its overtime (a weighted-rate change, including a nonzero `prior_period_ot_true_up`).

   The refusal names the neighbor run. Settling a neighbor (a second supplemental against it, or a true-up line) is out of scope here.
4. A neighbor day that isn't committed yet (a draft run) also refuses. The operator applies Payroll time on that draft after the correction.

In the common case, the late day falls in a workweek inside the period, or the neighbor's overtime and rate don't move. That case passes.

### 4.5 Pricing without a persisted trust flag

Revision 1 proposed a `corrective_workweek_reprice` trusted kind, read from `calculation_context_snapshot`. The review found four problems with it:
- **It could be forged.** The JSONB block is not signed, so anything that can write the column could claim exact cents.
- **Lineage breaks for a worker with no original item.** There's no native origin for the existing walk to reach.
- **The bucket deltas don't survive.** `CorrectivePayrollComponents#apply!` overwrites the supplemental's `custom_columns_data` with three flag keys only (`app/services/corrective_payroll_components.rb:30-35`), so signed `wage_rate_hours` deltas never get there.
- **Negative buckets fail `complete?`.** It refuses negative values (`native_exact_pay.rb:185-191`), so a removal can't be expressed as buckets.

Revision 2 instead uses:
- **An in-memory trust token, for the absolute target only.** `build_and_calculate_item` (`issue_corrective_paycheck_service.rb:705-775`) builds an unsaved target item with the corrected **absolute** buckets. It prices them in exact cents through `Timekeeping::NativeExactPay.with_reprice(item, buckets) { calculator.calculate }`. That registry is held in memory, keyed by the item object's identity, and set only inside that block. `honored` returns exact cents for that object, and only while the block runs. Nothing persisted is trusted, so nothing persisted can be forged. The absolute buckets are never negative.
- **Earnings-based deltas on the supplemental.** The supplemental stores no buckets. The target's `payroll_item_earnings` rows carry one regular and one overtime row per rate label, with amounts in exact cents. `CorrectivePayrollComponents#earning_rows` already stores the signed delta per `[category, label]` against the original plus active supplementals (`corrective_payroll_components.rb:85-100`). The columns are `amount`, `hours` and `rate` (`db/schema.rb:6444-6450`). Scalar hours stay deltas as today (`issue_corrective_paycheck_service.rb:984-987`).

A later correction (§7) reads earnings rows, not buckets, so it never meets a negative bucket.

### 4.6 What the supplemental records

`calculation_context_snapshot["corrective_paycheck"]` gets a version-2 block, evidence only and never read for pricing:
- `input_adjustments` as today (630-642);
- `late_days` (record ids and revisions);
- the derived per-day segments digest;
- for each touched workweek: before and after weighted rate, straight time, overtime seconds and premium, the FLSA weekly overtime seconds, and the boundary decision.

Version-1 blocks keep replaying as now (`effective_inputs`, 591-628).

## 5. Worked example

A staffing worker has two wage rates, $20.00 and $30.00, and the company uses a 40-hour workweek with no daily overtime. All amounts round to cents at the end of each workweek, as the preview does. The whole week is inside the original period, so §4.4 doesn't apply.

### Case A: no overtime on the original

Original week: 32 h at $20 and 8 h at $30, 40 h in total, paid **$880.00** ($640.00 + $240.00), with no overtime.

Late correction: one more approved 8 h shift at $20. Corrected week: 40 h at $20 and 8 h at $30, 48 h in total.

| Step | Math | Amount |
|---|---|---|
| Straight time | 40 × $20 + 8 × $30 | $1,040.00 |
| Weighted regular rate | $1,040.00 ÷ 48 | $21.6667 |
| Overtime premium | 8 × 0.5 × $21.6667 | $86.67 |
| Total due | | $1,126.67 |
| **Corrective gross** | $1,126.67 − $880.00 | **$246.67** = $160.00 straight time + $86.67 premium |

Pricing the 8 h as overtime at $20 × 1.5 (today's flat fallback) gives $240.00, **$6.67 short**.

Which rate row holds the overtime depends on when the late shift fell. The gross is the same either way. These are the supplemental's earnings deltas (§4.5):

| Late shift falls | Earnings deltas |
|---|---|
| Last in the week | Overtime @ $20: +8 h, +$246.67 |
| Midweek, and the $30 shift was last | Regular @ $20: +8 h, +$160.00. Regular @ $30: −8 h, −$240.00. Overtime @ $30: +8 h, +$326.67 ($240.00 + $86.67). |

The second row has a negative regular row, which is why the deltas live in earnings, not buckets.

### Case B: overtime already paid on the original

To show the retro piece, the original week in Case B also had 4 more hours at $20: 36 h at $20 and 8 h at $30, 44 h in total. The same 8 h late shift at $20 is added.

| | Straight time | Weighted rate | Premium | Total |
|---|---|---|---|---|
| Original (44 h) | 36 × $20 + 8 × $30 = $960.00 | $960.00 ÷ 44 = $21.8182 | 4 × 0.5 × $21.8182 = $43.64 | $1,003.64 |
| Corrected (52 h) | 44 × $20 + 8 × $30 = $1,120.00 | $1,120.00 ÷ 52 = $21.5385 | 12 × 0.5 × $21.5385 = $129.23 | $1,249.23 |

**Corrective gross: $1,249.23 − $1,003.64 = $245.59.**

| Piece | Math | Amount |
|---|---|---|
| Straight time for the late shift | 8 × $20 | $160.00 |
| Premium on the 8 new overtime hours, at the new rate | 8 × 0.5 × $21.5385 | $86.15 |
| **Retro change** to the 4 overtime hours already paid | 4 × 0.5 × ($21.5385 − $21.8182) | **−$0.56** |
| Total | | $245.59 |

The weighted rate fell because the added hours are at the lower rate. So the premium already paid on the original 4 overtime hours was 56 cents too high, and the service nets that inside the same workweek. Two shortcuts the service must not take:
- Pricing only the new hours at the new rate ($246.15) overpays by $0.56.
- Pricing the new hours at $20 × 1.5 ($240.00) underpays by $5.59.

Qualified overtime on the supplemental (§8):

| Original QOC | Proposed on the supplemental |
|---|---|
| Recorded ($43.64) | The delta, **$85.59** ($129.23 − $43.64) |
| Nil | The full corrected premium, **$129.23** |

In Case A both rows give $86.67, because the original paid no premium.

### When the total can go down

Adding hours never lowers a workweek's total. Past 40 hours, total due = straight time × (1.5 − 20 ÷ hours), which rises with both straight time and hours. A removal, or a move from a high rate to a low one, can lower it. Then the supplemental is a negative delta, and today's rules apply: only positive net produces a check (the header comment at `issue_corrective_paycheck_service.rb:1-55`), and a negative change needs the source-accounting path (`verified_source_accounting_target?`, 431-435).

## 6. A worker with no item on the original run: a single-employee off-cycle run

Revision 1 put a "late-add anchor" item in the supplemental. That broke the supplemental invariants: a supplemental item with no `correction_for_payroll_item_id`, and lineage walks that start from an original. Revision 2 pays the worker on an **ordinary off-cycle run** instead.

The codebase already makes one for late hours. `TimeTracking::LateHoursRunService#create_intent!` creates a draft `PayPeriod` with:
- the origin's start and end dates;
- an operator-chosen pay date;
- `run_purpose: "adjustment"`, `run_purpose_source: "operator_selected"`;
- `includes_base_salary: false`, `includes_recurring_items: false`.

See `app/services/time_tracking/late_hours_run_service.rb:206-210`. It also links the run to the origin through `TimeTrackingLateHoursRun` (`app/models/time_tracking_late_hours_run.rb:8-9`). `cycle` stays `"regular"`, and `adjustment` is in `PayPeriod::RUN_PURPOSES` (`app/models/pay_period.rb:36`).

The native version:
1. **One employee, one run.** The run holds exactly one item, for the worker with no item on the origin. It uses the origin's dates and workweek, so the run's pay date sets the tax year (§9).
2. **Pricing.** Pricing comes from the named approved revisions only (§4.1), with the per-day segments of §4.3 and the workweek rules of §4.4. Neighbor days in the same workweek count toward overtime. A committed neighbor that would be affected refuses.
3. **Calculation context.** It is captured fresh with `PayrollCalculationContext.capture` (`app/services/payroll_calculation_context.rb:57`):
   - rates as of the origin's **period end date** (Q5, as `rate_plan` does at `native_pay_apply.rb:575`);
   - W-4 and deductions as of the run's **pay date** (Q5).
4. **Lifecycle.** The run commits through the normal lifecycle, so its item is an ordinary item. It is not a correction entry and has no anchor. A later change to it uses an ordinary corrective paycheck against this run, which `can_issue_corrective_paycheck?` already allows (`pay_period.rb:712-714`).
5. **Link back.** It links to the origin through a link row like `TimeTrackingLateHoursRun`. The late-correction tracker's delivery already points at a `target_pay_period` (`app/models/payroll_late_correction_delivery.rb:10`).

Guards this run needs:
- **`ReplaceCheckService`** refuses correction entries and supplemental periods only (`app/services/replace_check_service.rb:242-245`, 278-281). It must also refuse an in-place replace of an adjustment-run item whose pricing depends on the origin's workweek. Otherwise a replace could reprice its overtime without the origin's hours. It must also refuse an origin item whose workweek feeds an adjustment run.
- **`ReversePaycheckService`** blocks reversal only for correction entries and items with committed supplementals (`app/services/reverse_paycheck_service.rb:44-46`). It must also block reversing an origin item whose workweek an adjustment run priced against, and say to use the reviewed correction workflow.
- **`Timekeeping::Cutover::FirstNativeCloseVerifier`** counts only `cycle: "regular", run_purpose: "regular"` runs as spanning-workweek evidence (`app/services/timekeeping/cutover/first_native_close_verifier.rb:1165`, 1188). An adjustment run inside a spanning workweek must either count or block the verifier. It must never be silently left out.

## 7. Multiple corrections

`effective_inputs` (`issue_corrective_paycheck_service.rb:591-628`) replays each active supplemental's `input_adjustments`. For multi-rate, the replay works on **days**:
1. Start from the original's persisted per-day segments.
2. Apply each earlier supplemental's `late_days`, in id order.
3. Apply this correction's days.
4. Reprice every touched workweek from scratch.
5. The delta is the new target's earnings minus the original's plus every earlier supplemental's earnings rows (§4.5).

A second late shift in Case B's week picks up the retro change the first one caused, and nothing compounds.

These existing rules stay:
- `review_digest` (661-682) covers the day list, the derived segments digest and the workweek summary.
- `zero_change?` (916, raised at 266) refuses a correction that pays nothing.
- The ownership check (582-586) stays.

A voided supplemental drops out of `active_correctives` (`financially_reportable`, `reportable_committed`, 579-580), and its days drop out of the replay.

## 8. Qualified overtime compensation (W-2GU)

Nothing computes `qualified_overtime_compensation` today. It is operator-entered (`CORRECTABLE_INPUT_FIELDS`, `issue_corrective_paycheck_service.rb:66-86`; `ZERO_BASELINE_INPUT_FIELDS`, 88) and carried as a reporting delta (`REPORTING_DELTA_FIELDS`, 116-126). The W-2GU aggregator counts any item with overtime hours and no value as missing (`app/services/w2_gu_aggregator.rb:130`).

Box 12 TT reconciles the original with its supplementals in `YearEnd::Box12Classifications::NativeLineage`. When the original's QOC is nil and there's no reviewed classification, the lineage's TT is the sum of the supplementals' values alone (`app/services/year_end/box12_classifications/native_lineage.rb:250-251` and the branches after it; the class comment at 11-16 describes the $0 baseline). A delta-only proposal would drop the premium the original paid.

Rules:
1. **Only FLSA hours over 40.** The proposal covers only the premium on overtime required by FLSA section 7: weekly hours over 40, the persisted `weekly_overtime_seconds`. A company's daily overtime premium is not qualified overtime and is never included (federal, premium-only: Q4).
2. **Original QOC recorded:** propose the delta of the qualified premium ($85.59 in Case B).
3. **Original QOC nil:** propose the **full corrected qualified premium** for the lineage ($129.23 in Case B). The preview explains why it is larger than the change.
4. **Off-cycle run (§6):** its item's QOC is the qualified premium on its own hours.
5. **Clearing it:** issue is refused when the overtime-hours delta is nonzero and the operator clears the value. A typed zero is allowed.
6. **Negative values:** a negative qualified-premium delta (a removal) is allowed when the original is recorded.

## 9. Same tax year

`validate_same_tax_year!` (`issue_corrective_paycheck_service.rb:358-364`) refuses a supplemental whose pay date falls in a different year from the original's. Year-end groups by pay date (`app/services/year_end/w2_payroll_items.rb:21`). Unchanged:
- A workweek spanning Dec 31 may read neighbor days from the other year for the overtime math only.
- A correction found after year end for a run paid the year before is refused, as today.
- The off-cycle run's pay date must be in the origin's pay-date year.
- The preview warns when the original was paid in December and the chosen pay date would cross Dec 31.

## 10. Contractors

Contractors stay refused (`issue_corrective_paycheck_service.rb:328-331`). Their late hours are straight time with no overtime (`"contractor_straight_time"`, `native_hours_worksheet_preview.rb:1014-1015`), and gross only (`app/services/contractor_payroll_calculator.rb:70-78`). A contractor's late time can use the off-cycle run of §6, with straight-time cents from the per-day segments. That is not designed here.

## 11. Voids and correction-run lineage

- **Voided original run.** `PayPeriod#can_issue_corrective_paycheck?` (`app/models/pay_period.rb:712-714`) requires a regular, committed, non-voided run with no correction status. That stays.
- **Voided original item.** Refused at `issue_corrective_paycheck_service.rb:425-428`. That stays.
- **Original replaced by a correction run.** This is deferred (revision 1's step 5). The only correction-run target allowed stays the negative source-accounting case (`verified_source_accounting_target?`, 431-435). After a correction run has been disbursed, multi-rate late time on it has no corrective path. That's a known dead end, and the refusal says to contact payroll support. Late time for a worker with no item can still use §6 against the correction run's dates once that is reviewed.
- **Voided supplemental.** It drops out of the replay (§7).

### Separate bug on main: void! doesn't block originals with supplementals

`PayPeriodCorrectionService.void!` (`app/services/pay_period_correction_service.rb:44`) calls `PayrollRevisionPaymentPreflight#ensure_eligible!` **without** `reopen:` (line 71). The reopen path passes `reopen: true` (277). But the "This payroll has supplemental paycheck corrections" blocker only runs under `if reopen` (`app/services/payroll_revision_payment_preflight.rb:72-79`). So voiding an original run that has committed supplementals isn't blocked, and the supplementals' deltas are left pointing at a voided original.

Fix (Q3), its own small PR, independent of this design:
- Run the supplemental blocker for void too, either by lifting that one line out of `if reopen` or by passing a `void: true` flag.
- Add a spec that voids an original with a committed supplemental and expects the blocker.

`pay_period_correction_service.rb` is in the AIRE payroll path, so this waits until after Jan 2 like everything else here.

## 12. Guards in other services

The off-cycle-run guards of §6 change `replace_check_service.rb`, `reverse_paycheck_service.rb` and `first_native_close_verifier.rb`. A multi-rate supplemental needs no new guard there: both services already refuse correction entries and items with committed supplementals (`replace_check_service.rb:242-245`; `reverse_paycheck_service.rb:44-46`).

## 13. Build plan and files

Build after Jan 2. The W-F hold-rule doc (`docs/design/TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21.md` §7, "Frozen until the AIRE cutover is done") lists the frozen files as not to merge before Jan 16. Where that list applies, it decides when each step can merge.

| Step | What | Files | Frozen? |
|---|---|---|---|
| 1 | Extract the workweek split and 778.115 pricing into `Timekeeping::WorkweekRegularRate`, with no behavior change and parity specs on the preview's fixtures. Add the `day_shares` variant that takes a pinned correction id and snapshot names. | New `app/services/timekeeping/workweek_regular_rate.rb`; `native_hours_worksheet_preview.rb` (764-783, 933-1057); `category_switches.rb` | Preview: **frozen** |
| 2 | Persist per-day, per-rate segments and pinned correction ids, plus `workweek_rate_calculations`, on each application evidence line (§4.3). **Must land before AIRE's native cutover (about Feb 1)**, or AIRE's first native paychecks can never take a multi-rate correction. | `native_pay_apply.rb` (lines 386-398, 850-855, 914-932) | **Frozen** |
| 3 | The multi-rate corrective paycheck for paychecks with an original and persisted segments: day-list input, eligibility (§4.2), boundary rule (§4.4), in-memory reprice token, earnings-based deltas, version-2 block, QOC proposal. | `issue_corrective_paycheck_service.rb`; `native_exact_pay.rb` (`with_reprice`); `corrective_payroll_components.rb` (no change expected; specs only); `payroll_item.rb` (only if the earnings-row validation for signed correction amounts needs it; `synchronize_mosa_reviewed_hours!` at 1111-1126 is not involved) | Corrective service and item: **frozen** |
| 4 | Single-employee off-cycle run for a worker with no original item (§6), plus the guards in §6. | New service beside `late_hours_run_service.rb`; `replace_check_service.rb`; `reverse_paycheck_service.rb`; `timekeeping/cutover/first_native_close_verifier.rb` | Verifier (`timekeeping/cutover/*`): **frozen** |
| 5 | Correction-run lineage target | — | **Deferred** |
| Separate | `void!` supplemental blocker (§11) | `pay_period_correction_service.rb`, `payroll_revision_payment_preflight.rb` | AIRE path; after Jan 2 |

No step needs a migration, and the frontend changes ride with steps 3 and 4. Unchanged files: `hourly_payroll_calculator.rb`, `w2_gu_aggregator.rb`, `native_lineage.rb`.

## 14. Tests the build must include

**Pricing**
- Case A in both overtime placements, and Case B, to the cent, through preview and issue. Include the negative regular earnings row.
- Mutation checks: flat × 1.5 pricing, skipping the retro piece, and using `shift.corrections.max_by` instead of the pinned correction each make a spec fail.

**Inputs and segments**
- A later correction to an already-paid shift, and a renamed category, leave the original's persisted segments, and the correction's pricing, unchanged.
- Client-supplied segments, hours or rates in the request are stripped. A spec sends conflicting ones and expects the derived values.
- A paycheck applied before step 2 (no persisted segments) is refused with the correction-run message.

**Refusals**
- A bonus, service charge, custom earning, taxable adjustment or earning field entry with overtime present.
- A mid-week rate-version change.
- A boundary workweek whose committed neighbor's overtime or premium would change. A boundary workweek where they don't passes.

**Lineage and reporting**
- Two supplementals in one workweek: the second picks up the first's retro change, using earnings rows only.
- QOC: a recorded original gives the delta, a nil original gives the full premium, and daily overtime is excluded. The W-2GU missing count and NativeLineage TT both equal the corrected premium after issue.
- The off-cycle run: one employee, run purpose `adjustment`, correct tax year. Replace and reverse are refused as in §6, and the cutover verifier counts or blocks it.

**Separate PR**
- `void!` on an original with a committed supplemental is blocked.

## 15. Review answers recorded

| # | Question | Answer |
|---|---|---|
| Q1 | Which days can a correction name? | Approved `DailyTimeRecord` revisions only |
| Q2 | Is "reprice must match saved cents" too strict? | Keep it strict, and add persisted per-day segments. No rebuild fallback. |
| Q3 | Does a correction or void over an original with supplementals refuse? | Reopen does. Void does not, which is a bug: fix the `void!` guard (§11). |
| Q4 | W-2GU qualified overtime definition | Federal, premium-only, FLSA hours over 40 |
| Q5 | Off-cycle run context dates | Period end date for rates; pay date for W-4 |

Not verified while writing this: production data. Before step 3, run a read-only query on the local production mirror to see how many committed multi-rate paychecks exist and whether any boundary workweek would refuse.
