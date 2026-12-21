# Corrective paychecks for multi-rate workers

**Status:** Revision 5, after the cross-family re-review of revision 4 (`75b82dc`, NEEDS_CHANGES). Design only: no code or migration in this PR. Frozen files can be built from Jan 2 but merge only after AIRE's Jan 1–15 payroll commits (target Jan 16). Step 2 (per-day segments) is the first frozen-file merge after that, and must be in before AIRE's native cutover (about Feb 1).
**Date:** Dec 21 2026
**Follows:** the follow-up logged on #1500 ("Corrective paychecks don't support multi-rate (non-certified) workers or workers with no original item") and finding P0-1 of the second PR 6 review (`TIMEKEEPING_WF_PR6_CUTOFF_ENFORCEMENT_2026-12-21.md`).

Line references are to `origin/main` at `62b2d42bb`. Paths are relative to `api/` unless they start with `docs/`.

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
| 3 (`b6b0331`) | NEEDS_CHANGES: 1 P0, 5 P1s, 4 P2s, 3 P3s. Verified: scope cut, 778.115 arithmetic, QOC target, year boundary, deadlock safety, freeze calendar. | Scope cut to workers with an original item; off-cycle run deferred; live neighbor discovery |
| 4 (`75b82dc`) | NEEDS_CHANGES: 0 P0s, 3 P1s, 4 P2s, 4 P3s. Verified: step-2 fields outside the manifest are safe for every consumer. | Neighbor runs of every status; late days count as paid in `NativePayApply` and `FinalPayRehearsal`; step 2 adds the preview; narrowed `void!` fix; request digest; pinned `day_shares` |
| 5 (this) | — | Every revision 4 finding is fixed as follows. |

| Revision 4 finding | Fixed in |
|---|---|
| P1-1: double-pay gaps: correction runs (`ensure_native_time_not_paid_elsewhere!`), other originals' supplementals in rule 5, and a supplemental's claim hung on a voided original's lineage | §4.1 rules 5–6, §4.8, §13 step 3 |
| P1-2: `issue!` runs `validate_for_issue!` before the locks (214), so a retry fails before the idempotency lookup | §4.7 |
| P1-3: the `void!` fix missed the void preflight in the controller and `AdminOverrideService` | §11 (no `void:` keyword; all six callers checked) |
| P2: segments on `days_payload`, not `pay_preview`; `recorded_pay?` re-applies pre-step-2 drafts; one entry per rate and category; `with_reprice` before the empty-bucket branch; `request_digest` computed server-side and the 2-tuple on replay | §4.3, §4.5, §4.7, §13 step 2 |
| P3: line references | §2, §4.3, §4.5, §8 |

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
| Per day: regular and overtime hours | `payroll_time_allocations` (`db/schema.rb:7140-7154`; written at `native_pay_apply.rb:901-908`) | No: no rate |
| Per day: record id, revision, hours | Application evidence `lines[].days` (`native_pay_apply.rb:914-932`, stored at 386-398) | No: no rate split |
| Neighbor days in the preview's context | `evidence["boundary_workweek_revisions"]` (`native_pay_apply.rb:396`; built at `native_hours_worksheet_preview.rb:573-585`) | Incomplete (§4.4) |
| `rate_segments`, per workweek per rate | Preview only (`build_rate_segments`, `native_hours_worksheet_preview.rb:899-912`) | Not persisted |
| `workweek_rate_calculations` | Preview only (`native_hours_worksheet_preview.rb:933-1057`) | Not persisted |

A rebuild from the pinned `DailyTimeRecord` revisions would read live data:
- **Latest correction.** The rate split comes from `Timekeeping::CategorySwitches.day_shares` (`native_hours_worksheet_preview.rb:1442`). That reads the shift's **latest** correction in three places: `segments` (`app/services/timekeeping/category_switches.rb:178`), `unpaid_intervals` (244) and `unplaced_unpaid_seconds` (266), the last called at `native_hours_worksheet_preview.rb:1464`. The projection does pin the correction it used (`contributing_shifts[].correction_id`, `correction_revision`; `app/services/timekeeping/native_day_projection.rb:673-674`).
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

- **Client-derived pricing is stripped; scalar overrides are rejected.**
  - Stripped before validation: client `segments`, per-rate cents and derived bucket hours. They never reach pricing or the review digest. The preview shows the split the service derives itself.
  - **Rejected, not stripped:** a changed `hours_worked`, `overtime_hours`, `holiday_hours`, `pto_hours` or `pay_rate`, the same way changed `wage_rate_hours` is rejected today (`issue_corrective_paycheck_service.rb:341-345`). On a multi-rate original, hours change only through `late_days`. Silently dropping a typed hours or rate edit would turn it into a no-op or an unintended non-hours correction. An unchanged value (equal to the effective value) passes.
- **Each late day must pass all of these, checked at preview and again under the issue locks (§4.7):**
  1. The record belongs to `original_pay_period.company_id` and the item's `employee_id`. Under the locks, the row is read with both in the `WHERE` clause (§4.7), so a client-supplied id can't touch another tenant's row.
  2. `source == "native_clock"` and `ledger_key == "native_clock"` (`DailyTimeRecord::NATIVE_CLOCK_SOURCE`, `NATIVE_CLOCK_LEDGER_KEY`, `app/models/daily_time_record.rb:4-5`).
  3. It is the current approved revision (`DailyTimeRecord.current`, `daily_time_record.rb:35`), at exactly the named revision (Q1). A **0-hour cleared** current revision is allowed only when it supersedes a paid day (a removal).
  4. `work_date` is inside `original_pay_period.start_date..end_date`, and no date repeats in the list.
  5. **The date isn't paid on another live run.** Matched by `(company_id, employee_id, work_date)`, the way `NativePayApply#verify_not_on_another_run!` does (`app/services/timekeeping/native_pay_apply.rb:757-786`), never by record id. A revised record (revision 2) for a date whose revision 1 is allocated elsewhere is therefore caught. The query uses that method's live-run rules: any `PayPeriod` status except `retired_history` (draft, calculated, approved or committed; `app/models/pay_period.rb:153`), `payroll_items.payroll_reversed_at IS NULL`, `parallel_run = false`, and for a voided run, only while `live_correction_holder` (801-818) finds a live correction run still holding a paycheck for the worker. It also checks the `multi_rate.late_days` of active supplementals of **other** originals for this employee (active as defined in §4.8), matched the same way by `(employee_id, work_date)`. Only **this** original's own allocations and this original's active supplementals' late days are left to rule 6.
  6. **Superseding is by `work_date`, and only by a newer revision.** A late day may supersede:
     - the original's own allocation for that date, when the named revision is newer than the paid one;
     - an earlier **active** supplemental's late day for that date, when the named revision is newer than that late day's revision.

     In both cases the replay **replaces** that date's day (§6). The same or an older revision is refused as already paid.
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
  - `exact_seconds` is a `Rational`. It's built at `native_day_projection.rb:502` and passed to the allocator at `native_hours_worksheet_preview.rb:335`. It's stored exactly, in the `"numerator/denominator"` form the projection already uses for `exact_worked_seconds_rational` (`native_day_projection.rb:541`), and read back with `Rational(string)`. It is never stored as a float or decimal.
- **Its day-level outputs:** `regular_seconds`, `overtime_seconds`, `daily_overtime_seconds`, `weekly_overtime_seconds`. These are day-level, as the preview carries them (`native_hours_worksheet_preview.rb:370-374`, and in the days payload at 494-498); they aren't per rate.
- **Each contributing shift:** `shift_id`, the pinned `correction_id` and `correction_revision` (`native_day_projection.rb:673-674`). A `correction_id` of nil means the shift had no correction when it was paid, and is stored as nil.
- **Per rate and category for the day:** one entry per `(employee_wage_rate_id, work_category_id)`, with `rate`, `label`, the category name **and code** used to match it, and `worked_seconds`, `regular_seconds`, `overtime_seconds`. Two categories that map to the same rate on one day stay two entries, so neither category is lost. Pricing sums them by rate. The per-rate share is computed at `native_hours_worksheet_preview.rb:764-783`, where per-rate overtime is a share of the day's overtime.

It also persists each workweek's `workweek_rate_calculations` row, as evidence for review only.

**What the frozen preview has to expose (step 2).** `NativeHoursWorksheetPreview#preview` doesn't return these today, so step 2 changes it as well as `native_pay_apply.rb`:
- the per-day, per-rate split (`resolved_by_ww`), which today is dropped after workweek aggregation (769-782, 899);
- the category behind each rate share: `work_category_id`, name and code, kept per `(rate, category)`. `category_rate_shares` collapses by `rate.id` and drops them (1458-1460);
- `exact_seconds` (encoded as above) and `exempt` for each day, which `days_payload` omits (481-498).

**The manifest digest doesn't change.** The new fields go on `days_payload` (the payload's `"days"`, 658), or on a new sibling key of the employee payload, and from there into `NativeTimePayApplication#evidence`. They **never** go inside `pay_preview` or `workweeks`, which are hashed into `manifest_employee_evidence` (639-646). So `manifest_digest` (192-204) and `MANIFEST_VERSION` (5, line 28) stay as they are. An approval taken before step 2 deploys still matches at apply, and the `native_manifest_digest` already on a `PayrollSourceSeal` doesn't churn.

**A draft applied before step 2 is re-applied.** With the digest unchanged, a re-apply to a draft first applied before step 2 deployed would hit the replay early return (`native_pay_apply.rb:369-371`). It would keep the old evidence, with no segments. So `recorded_pay?` (949-956) also requires that the previous line carries step-2 segments whenever the new line does. A previous application without them counts as not recorded, and the apply runs again.

This is safe because the segments are derived in the same preview run from inputs the digest already covers: the revisions and their projection fingerprints, the rates and the pay preview. The equality check below rejects any persisted segments that don't reproduce the saved buckets to the cent.

**Late days** are priced from the named revisions with the same code, but pinned:
- **Correction.** All four `CategorySwitches` entry points take a `correction:` parameter and pass it down: `day_shares` (229), which the preview calls (1442) and which itself calls `unpaid_intervals` (231) and `segments` (232); `segments` (176, max_by at 178), which calls `unpaid_intervals` (204); `unpaid_intervals` (243-244); and `unplaced_unpaid_seconds` (265-266), which calls `unpaid_intervals` (273).
  - **The default is a sentinel, `correction: :latest`,** which keeps today's `shift.corrections.max_by` behavior for the existing preview.
  - **`correction: nil` means "no correction".** It pins a shift that was paid uncorrected, so a later correction isn't read. A pinned id loads that exact correction row and refuses if it's missing.
  - Step 1b adds the parameter. The preview keeps calling the default form.
- **Category.** AIRE's mappings match a category by **code** first (`TimeTracking::CategoryRateMatcher#call`, `app/services/time_tracking/category_rate_matcher.rb:26-31`). Switches snapshot only the category name, so a late day resolves the category by the switch's `work_category_id`, and reads its code from that category row. It's only accepted when the row's current name equals the switch's snapshot name. A category renamed since the shift was recorded is refused ("this category changed after the shift was recorded; use a correction run"), never matched by today's name.

**Equality check.** Repricing the original's days from their persisted segments must reproduce the saved buckets to the cent. Otherwise the preview refuses.

### 4.4 Workweeks that span two runs: live neighbor discovery

A workweek can span the original period and a neighbor. `boundary_workweek_revisions` isn't enough to find the neighbor's days:
- It leaves out trailing dates (`date > pay_period.end_date`) unless that workweek is in the preview's trailing context (`native_hours_worksheet_preview.rb:576`).
- It can't see days that were worked, projected or paid after the original was applied.

`Timekeeping::LaterWorkweekDays` (`app/services/timekeeping/later_workweek_days.rb:13-16`) confirms the general rule: later hours change earlier days' pay only through the weighted rate, and only when the earlier days already hold overtime. But a late day **earlier** in the week can move overtime onto **later** days in another run.

**Discovery.** For each touched workweek (`ww_start..ww_end`), the service reads the dates outside `original_pay_period.start_date..end_date` live, under the locks of §4.7, from four sources. "Live run" below means the rules of §4.1 rule 5: any status but `retired_history`, not reversed, not a parallel run, and a voided run only through `live_correction_holder`.
1. **Allocations.** `PayrollTimeAllocation.native_clock` rows matched by `(company_id, employee_id, work_date)` on items in live runs of **every** status (draft, calculated, approved, committed). Each carries its exact `(daily_time_record_id, revision)`.
2. **Late days on active supplementals** of any original for this employee, read from `multi_rate.late_days` (§4.8). A supplemental can't write allocations (`app/models/payroll_time_allocation.rb:34-40` requires `hours_source_key == "payroll_time"`), so this is the only record of them.
3. **Current records and shifts.**
   - `DailyTimeRecord.current.native_clock` records for the employee on those dates. A **0-hour cleared** record that doesn't supersede a paid allocation is ignored: nothing was paid and nothing is owed.
   - Shifts from `PayrollSourceFreshness.shifts_touching_dates` (`app/services/payroll_source_freshness.rb:144-156`) for the employee's clock subject. Shifts in `TimekeepingShift::UNCOUNTED_STATUSES` (`undone`, `withdrawn`; `app/models/timekeeping_shift.rb:9`) are excluded, and so are completed shifts whose current settled decision is `denied`, as `NativePayApply#denied_only_employee_ids` treats them (`native_pay_apply.rb:457-475`).
4. **Paychecks.** Live `PayrollItem` rows for the employee on any **other** `PayPeriod` whose dates overlap `ww_start..ww_end`: not voided, not reversed (`payroll_reversed_at IS NULL`), not a parallel run, not `retired_history`. This catches pay that sources 1–3 can't see.
   - A void-and-redo correction run doesn't copy `PayrollTimeAllocation` rows (`pay_period_correction_service.rb:339-343`).
   - Manual or imported hours have no native allocation.
   - A single-rate corrective paycheck carries no `multi_rate.late_days`.

**Rules.**
1. **Refuse** if source 4 finds an overlapping neighbor paycheck that is any of these:
   - on an uncommitted run (`draft`, `calculated` or `approved`);
   - on a correction run (`correction_status` present);
   - carrying hours that aren't applied native Payroll time (`hours_source_key != "payroll_time"`, or any manual or imported hours);
   - with a supplemental that has no `multi_rate` block;
   - missing persisted step-2 segments (a run applied before step 2, or legacy AIRE history).

   The refusal names the run and says to use a correction run.
2. **Refuse** if any discovered day sits on an uncommitted run, or is a current record or shift not yet paid anywhere. Pay or settle those first.
3. **Refuse** on a revision mismatch. Each neighbor day is matched by its exact `(daily_time_record_id, revision)` against the live allocation or active late day that paid it. Example: a neighbor date corrected to revision 2 after Period 2 paid revision 1 is refused, because repricing would use time that wasn't paid.
4. **Neighbor pricing reads persisted segments only.** A committed neighbor's days are priced from its step-2 per-day segments, never from `PayrollTimeAllocation`, which has no rates. Rule 1 has already refused any neighbor without them.
5. Reprice the whole workweek with every discovered day.
6. **Refuse if any neighbor day's pay would move.** That covers:
   - its overtime seconds;
   - the premium owed on its overtime, including a nonzero change of the kind the preview records as `prior_period_ot_true_up` (computed at `native_hours_worksheet_preview.rb:981-992`, put in the payload at 1039-1044, reported as `weighted_rate_boundary_true_up` at 1361-1378);
   - **its period gross pay.** The cumulative straight-time rounding at 960 can move a neighbor's straight time by a cent even when its overtime doesn't move.

   The refusal names the neighbor run.
7. Otherwise the correction proceeds: either there are no neighbor days, or none of their pay moves.

**Worked example: overtime moves onto a neighbor that had none at cutoff.** The workweek runs Jan 12–18. Period 1 (Jan 1–15) pays 32 h at $20 on Jan 12–15. At Period 1's cutoff the week had no overtime, and Jan 16–18 weren't worked yet, so Period 1's `boundary_workweek_revisions` holds no Jan 16–18 entries. Period 2 (Jan 16–31) later commits 16 h at $30 on Jan 16–17: the week's 48 h put 8 h of overtime on Period 2's days.

| | Period 1 (Jan 12–15) | Period 2 (Jan 16–17) | Weighted rate | Premium |
|---|---|---|---|---|
| Paid | 32 h reg, $640.00 | 16 h (8 reg, 8 OT): $480.00 + $93.33 = $573.33 | ($640 + $480) ÷ 48 = $23.3333 | 8 × 0.5 × $23.3333 = $93.33 |
| After a late +8 h at $20 on Jan 13 | 40 h reg, $800.00 | 16 h, **all OT**: $480.00 + $182.86 = $662.86 | ($800 + $480) ÷ 56 = $22.8571 | 16 × 0.5 × $22.8571 = $182.86 |

The week now owes $1,462.86 against $1,213.33 paid, so $249.53 more. Only $160.00 of that is on Period 1's days. The other $89.53 is premium on Period 2's days, whose overtime went from 8 h to 16 h.

Revision 2 read only `boundary_workweek_revisions`. It would have seen no neighbor, paid $160.00, and left Period 2 $89.53 short. Revision 4 finds Jan 16–17 through Period 2's `PayrollTimeAllocation` rows (matched by date on a committed run carrying step-2 segments), sees their overtime change, and refuses, naming Period 2.

### 4.5 Pricing trust: in-memory only

The temporary items `build_and_calculate_item` creates (`issue_corrective_paycheck_service.rb:705-775`) are `timekeeping_source: "correction_reference"`. `NativeExactPay.honored` refuses changed buckets on them, and with no `financial_correction_origin_item` it can't resolve their lineage (`native_exact_pay.rb:80-110`).

**`Timekeeping::NativeExactPay.with_reprice(item, buckets) { … }`:**
- **Thread-local, with cleanup.** The registry lives in `Thread.current` (fiber-safe through `ActiveSupport::IsolatedExecutionState`), keyed by the item object's identity. An `ensure` clears it, so nothing persists or leaks across requests.
- **`honored(item)`** checks the registry **first, before the `if entries.empty?` branch** (`native_exact_pay.rb:41-45`). A full removal leaves `wage_rate_hours == []`. On that path the existing branch would call `requires_buckets?` and fail on the temporary item's unresolved lineage, even though `HourlyPayrollCalculator` still calls `honored` (`hourly_payroll_calculator.rb:35-40`). A registered `[]` returns `[]`. For a registered item it asserts that `item.wage_rate_hours` equals the registered buckets exactly, and that every bucket passes `complete?` (`native_exact_pay.rb:185-191`), `unique_rates?` and `priced_at_saved_rate?`. Only then does it return exact cents. A mismatch raises.
- **Call site.** `build_and_calculate_item` constructs `temp` itself (705-775), so the wrap goes **inside** it, around the `PayrollCalculator.for(...).calculate` call (766). It doesn't go around the callers at 488-495 and 518-520, where `temp` doesn't exist yet. The caller passes the buckets in, and each temporary item gets its own:
  - the corrected target (`corrected_item`, 488-495) gets the repriced **target** buckets;
  - `recalculated_original_item` (518-520) gets the **original's** saved buckets, `original_item.wage_rate_hours`. It is never given the target buckets. That item is reached through `original_reporting_value` (904-909) whenever a reporting field on the original is nil, notably `qualified_overtime_compensation`.
- **Bypasses the single-rate rewrites.** For a multi-rate original, `effective_inputs` (620-624) and `build_and_calculate_item` (748-751) skip `single_rate_columns`, and use the absolute buckets from §4.3 instead.

**Earnings-based deltas.** The supplemental stores no buckets. The target's `payroll_item_earnings` carry one regular and one overtime row per rate label, priced in exact cents. `CorrectivePayrollComponents#earning_rows` stores the signed delta per `[category, label]` (`app/services/corrective_payroll_components.rb:85-100`). Negative earning hours are allowed only when `PayrollItem#signed_correction_components?` holds (`app/models/payroll_item.rb:702-706`; `app/models/payroll_item_earning.rb:21`), and that requires `component_ledger_version == 1`. `CorrectivePayrollComponents` also refuses an active supplemental without it (`corrective_payroll_components.rb:12-17`).

### 4.6 What the supplemental records

`calculation_context_snapshot["corrective_paycheck"]` keeps the version-1 keys this code relies on:
- **`"component_ledger_version" => 1` and `"catch_up_ledger_version" => 1`**, as `create_corrective_item!` writes them today (`issue_corrective_paycheck_service.rb:994-995`);
- `input_adjustments` (630-642).

It adds a `multi_rate` block:
- `command_id` and `request_digest` (§4.7);
- `late_days`: for each, `daily_time_record_id`, `revision` and `work_date`. These are read by the replay (§6) and the double-pay guards (§4.8);
- the derived segments for the late days, in the §4.3 shape, so a later correction or neighbor discovery prices them without rebuilding;
- the derived segments digest;
- per touched workweek, as evidence only: before and after weighted rate, straight time, overtime seconds, FLSA weekly overtime seconds, premium, and the neighbor discovery result.

### 4.7 Idempotency, lock order and re-checks

- **Idempotency.**
  - **What `issue!` takes.** A `command_id` (UUID) from the client, forwarded by the controller with `late_days`. The service computes `request_digest` **server-side** as a SHA-256 of the canonical request: `original_pay_period_id`, `employee_id`, `pay_date`, `reason`, `notes`, the normalized `corrected_inputs`, the sorted `late_days`, and `expected_review_digest`. It **never** uses `review_digest` (661-682), which changes once an earlier supplemental joins `active_correctives`.
  - **Before the locks, only cheap checks.** Today `issue!` calls `validate_for_issue!` (which calls `validate_for_preview!`, 367) **before** taking any lock (214). A retry would fail there, on its own first issue's late days (rule 6, "already paid"), before reaching the lookup. On the multi-rate path, line 214 runs only input-shape checks: required `reason`, `pay_date` and `command_id`, and well-formed `late_days`. These checks are stateless. The rejected scalar overrides (§4.1) are compared against `effective_inputs`, which a committed supplemental changes, so that check runs under the locks after the lookup, with the full validation. No late-day, state, eligibility or scalar-override check runs before the lookup, and nothing reads `original_item` or `active_correctives` before the locks.
  - **When the lookup runs.** First, right after the original period (224) and item (235-241) are locked, and **before** the full `validate_for_issue!`, `validate_review_digest!`, `zero_change?` (262-266) and the late-day re-validation. Otherwise a retry would hit `StalePreviewError` or "already paid" against its own first issue. If the lookup finds nothing, the full validation runs under the locks.
  - **Where it looks.** **Every** supplemental of this original, voided ones included, for a matching `multi_rate.command_id`:
    - active, with the same `request_digest`: return the same `[supplemental, corrective_item]` pair that `issue!` returns today (the controller destructures it at `pay_periods_controller.rb:1118`), unchanged;
    - active, with a different digest: refuse;
    - voided: refuse ("this request was issued and later voided; start a new correction"), never re-issue under the same id.
  - **Why no index is needed.** The original period's `FOR UPDATE` lock already serializes issuers for an original, so no column or index is needed.
- **Lock order**, extending today's:
  1. `ModuleSwitch.with_open_locks` (216-220);
  2. the original `PayPeriod` (224);
  3. the original item (235-241);
  4. its earnings, deductions and field entries (244-246);
  5. prior supplemental periods and correction items (249-251);
  6. **new:** the employee's `TimekeepingClockSubject` row `FOR UPDATE`. Clock writes already block earlier, on the `Company FOR UPDATE` that `ModuleSwitch.with_open_locks` holds, because they take `Company FOR SHARE` first (`app/services/timekeeping/phone_clock.rb:1494`). The subject lock is kept as defense in depth;
  7. **new:** the late-day `DailyTimeRecord` rows and the neighbor `PayrollTimeAllocation` rows, `FOR SHARE`, ordered by id. Both queries are scoped to `company_id: locked_original.company_id, employee_id: @employee.id` as well as the ids, so a client-supplied `daily_time_record_id` from another tenant or worker matches nothing and is refused before any lock is taken.
- **Re-checks under the locks:**
  - every §4.1 late-day rule;
  - §4.2 eligibility;
  - the §4.4 discovery and refusal;
  - `review_digest` (661-682), which now also covers `late_days`, the segments digest and the workweek summary;
  - `zero_change?` (916, raised at 266).

  The idempotency lookup runs before all of these.

### 4.8 Late days count as paid everywhere

A supplemental can't hold `PayrollTimeAllocation` rows: `payroll_time_allocation.rb:34-40` requires the item's `hours_source_key == "payroll_time"`. Its late days live only in `multi_rate.late_days`. Three existing guards read only allocations, so without a change another run could pay a late day a second time:
- **`NativePayApply#verify_not_on_another_run!`** (`native_pay_apply.rb:757-786`). Applying Payroll time to another run (a later regular run, or a W-F §2.6 cutoff-carry run) checks allocations by `(company, employee, work_date)` only.
- **`Timekeeping::FinalPayRehearsal#paid_record_ids`** (`app/services/timekeeping/final_pay_rehearsal.rb:578-590`). The final-pay rehearsal treats the day as unpaid.
- **`PayPeriodCorrectionService.ensure_native_time_not_paid_elsewhere!`** (`app/services/pay_period_correction_service.rb:346-371`), called by `create_correction_run!`. It checks the voided run's claimed dates only against other runs' allocations (356-365). Example: a voided run's date is also an active supplemental's late day on another original, and the voided run has no live correction holder. The correction run would copy those hours and pay the day again.

**When a late day is claimed.** Whenever the **supplemental itself** is active:
- its `PayPeriod` is committed, not voided, not a parallel run and not `retired_history`;
- its corrective item isn't reversed (`payroll_reversed_at IS NULL`).

It doesn't depend on the original's state or on `live_correction_holder`. A supplemental still committed on an original voided before the §11 fix still paid the worker, so its days stay claimed.

Step 3 changes all three to treat those late days as claimed:
- `verify_not_on_another_run!` adds the `(employee, work_date)` pairs to its clash rows, naming the supplemental's run.
- `paid_record_ids` adds their `daily_time_record_id`s.
- `ensure_native_time_not_paid_elsewhere!` adds them to its clashes for the copied workers' claimed dates, naming the supplemental's run. This includes an active supplemental of the voided run itself: `copy_payroll_items!` (473-490) copies only the run's own items, never its supplementals, so a still-committed supplemental is a live payment and its late days clash, as §4.8 and §11 treat it.

A voided supplemental releases its days, as a reversed paycheck does today. All three changes ride in step 3 (§13). `native_pay_apply.rb` is frozen. `final_pay_rehearsal.rb` and `pay_period_correction_service.rb` aren't, but they ship with it so the three guards agree.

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
1. Start from the original's persisted segments, one day per `work_date`.
2. Apply each earlier active supplemental's `late_days`, in id order, priced from that supplemental's stored late-day segments (§4.6).
3. Apply this correction's days, priced from the pinned revisions (§4.3).
4. Reprice every touched workweek from scratch.

**Applying a late day replaces by `work_date`.**
- A new date is added.
- A date the original or an earlier supplemental already paid is **replaced** by the newer revision, never added on top. §4.1 rule 6 allows this only for a newer revision.
- A 0-hour cleared revision replaces the day with zero hours, which is how a removal works.

So a second supplemental may supersede an earlier active supplemental's late day, but only with a newer revision of that date's record. The earlier supplemental stays issued, and the second one's delta reverses its share.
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
   - The raw SQL count `missing_qualified_overtime_count` in `W2GuAggregator` (`app/services/w2_gu_aggregator.rb:130`) still counts an original whose own column is nil. Box 12 itself resolves through `NativeLineage` (`resolve_box12_for`, which calls `NativeLineage.group_and_evaluate` at 243-246).
   - If the original carries a reporting-only `YearEndBox12Classification`, `NativeLineage` flags `tt_conflict` and asks for re-review (`native_lineage.rb:260-281`). That is intended.

## 9. Same tax year

`validate_same_tax_year!` (`issue_corrective_paycheck_service.rb:358-364`) stays. Year-end groups by pay date (`app/services/year_end/w2_payroll_items.rb:21`). A workweek spanning Dec 31 may read neighbor days from the other year for discovery and pricing only. The preview warns when a December original's chosen pay date would cross Dec 31.

## 10. Contractors

Contractors stay refused (`issue_corrective_paycheck_service.rb:328-331`). They're paid straight time (`"contractor_straight_time"`, `native_hours_worksheet_preview.rb:1014-1015`; hourly straight time at `app/services/contractor_payroll_calculator.rb:56-68`, multi-rate recording at 89-99).

## 11. Voids and correction-run lineage

- **Original checks unchanged.** A voided original run is refused by `PayPeriod#can_issue_corrective_paycheck?` (`app/models/pay_period.rb:712-714`), and a voided original item at `issue_corrective_paycheck_service.rb:425-428`.
- **Correction-run target deferred.** The only correction-run target stays the negative source-accounting case (`verified_source_accounting_target?`, 431-435). Once a correction run has been disbursed, multi-rate late time on it has no corrective path. That's a known dead end, and the refusal says to contact payroll support.
- **Voided supplemental.** It drops out of the replay (§6).

### Separate bug on main: void! doesn't block originals with supplementals

`PayPeriodCorrectionService.void!` (`app/services/pay_period_correction_service.rb:44`) calls `PayrollRevisionPaymentPreflight#ensure_eligible!` without `reopen:` (71). The "supplemental paycheck corrections" blocker only runs under `if reopen` (`app/services/payroll_revision_payment_preflight.rb:72-79`); reopen passes `reopen: true` (283). So voiding an original with committed supplementals isn't blocked.

**Fix (Q3), in its own small PR.** Don't reuse the reopen line (79) as it stands. Its two halves would regress voids that work today:
- `employee_items.any?(&:correction_entry?)` would block voiding **a supplemental itself**. Today that's the way to undo a wrong supplemental (`pay_period.rb:707-711`), and specs rely on it (`spec/services/issue_corrective_paycheck_service_spec.rb`).
- `supplemental_pay_periods.exists?` also matches **voided** supplementals, so an original could never be voided again after its supplementals were voided.
- `PayrollRevisionPaymentPreflight` also serves `ReversePaycheckService` for one paycheck (`payroll_item:`, `@single_paycheck`; `reverse_paycheck_service.rb:54`). A period-wide check there would block reversing worker B's paycheck because worker A has a supplemental.

The blocker needs no new keyword. In `PayrollRevisionPaymentPreflight#call`:

```ruby
if !reopen && !@single_paycheck && !pay_period.supplemental? &&
   pay_period.supplemental_pay_periods.reportable_committed.exists?
  blockers << "This payroll has supplemental paycheck corrections; void those first"
end
```

- `reportable_committed` matches what `ReversePaycheckService` checks (`reverse_paycheck_service.rb:44`).
- Reopen keeps its existing line (79) unchanged.

**Every caller, checked.** There are six callers, seven call sites:

| Caller | Call | Effect |
|---|---|---|
| `PayPeriodCorrectionService.void!` | `pay_period_correction_service.rb:71`, no `reopen:` | **Blocked**, as intended |
| `PayPeriodCorrectionService.reopen_unpaid!` | 283, `reopen: true` | Unchanged: skipped; the existing reopen line still applies |
| `AdminOverrideService` rollback | `admin_override_service.rb:50`, `reopen: reopen` | Void rollback (`reopen: false`) is **blocked** at preflight, before `record!` and before anything is cancelled. Reopen is unchanged. |
| `PayPeriodsController#correction_preflight` | `pay_periods_controller.rb:138-140` | `void_preflight: preview.call` now shows the blocker, so the UI stops offering a void. `correction_preflight` (`reopen: true`) is unchanged. |
| `ReversePaycheckService` | `reverse_paycheck_service.rb:54`, `payroll_item:` | Skipped (`@single_paycheck`). Its own check at 44 already refuses an item with committed supplementals. |
| `TimeTracking::FinancialCorrectionService#financial_proof` | `app/services/time_tracking/financial_correction_service.rb:273` | Runs on `previous`, which line 270 already requires to be voided. After this fix, a voided original can't have reportable committed supplementals. Before it (an original voided while a supplemental stayed committed), the new blocker refuses connecting a successor. That's the safe answer: the still-committed supplemental paid the worker. |
| `Timekeeping::Retirement::CheckCorrectionDetachmentVerifier` | `check_correction_detachment_verifier.rb:356` | Unaffected: it only looks for one specific check-cleared blocker string (360), and extra blockers are ignored |

Specs:
- `void!` on an original with a committed supplemental is blocked;
- `AdminOverrideService` void rollback on that original is blocked before any record is written;
- the controller's `void_preflight` shows the blocker, and its `correction_preflight` doesn't change;
- voiding a supplemental itself still works;
- voiding an original whose only supplementals are voided still works;
- reopen behaves as today;
- reversing one paycheck in a period where another worker has a supplemental still works;
- `FinancialCorrectionService` refuses a predecessor whose voided original still has a committed supplemental;
- the detachment verifier's cleared-then-voided probe still passes.

`payroll_revision_payment_preflight.rb` isn't on the frozen list but is in AIRE's payroll path, so this merges after Jan 2.

## 12. Guards in other services

A multi-rate supplemental needs no new guard elsewhere:
- `ReplaceCheckService` refuses correction entries and supplemental periods (`app/services/replace_check_service.rb:242-245`, 278-281).
- `ReversePaycheckService` refuses correction entries and items with committed supplementals (`app/services/reverse_paycheck_service.rb:44-46`).

## 13. Build plan, files and merge timing

| Step | What | Files | Frozen? | Merge |
|---|---|---|---|---|
| 1a | `Timekeeping::WorkweekRegularRate`: pure 778.115 pricing and per-rate apportionment, with parity specs on the preview's fixtures. Not yet called by the preview. | New `app/services/timekeeping/workweek_regular_rate.rb` | No | After Jan 2 |
| 1b | `correction:` parameter, default `:latest`, on `day_shares`, `segments`, `unpaid_intervals` and `unplaced_unpaid_seconds`, threaded through their internal calls (§4.3). Current callers are unchanged. | `app/services/timekeeping/category_switches.rb` (176-178, 204, 229-232, 243-244, 265-273) | No | After Jan 2 |
| 1c | The preview calls `WorkweekRegularRate`, with no behavior change and parity specs | `native_hours_worksheet_preview.rb` (764-783, 933-1057) | **Yes** | Merge-ready by Jan 16; merges after AIRE's Jan 1–15 payroll commits |
| 2 | Persist per-day segments (§4.3) on application evidence lines. The preview exposes the per-day per-rate split, category id, name and code, and exact `exact_seconds` and `exempt`, outside `manifest_employee_evidence` (digest and `MANIFEST_VERSION` unchanged). | `native_hours_worksheet_preview.rb` (**frozen**: 335, 481-498, 658, 769-782, 1458-1460; new fields on `days_payload` or a sibling key, never in `pay_preview`); `native_pay_apply.rb` (**frozen**: 386-398, 850-855, 914-932, and `recorded_pay?` 949-956) | **Yes** | First frozen-file merge after Jan 16; **must be in before AIRE's native cutover (about Feb 1)** |
| 3 | The multi-rate corrective: §4.1–§4.8, QOC target, specs | `issue_corrective_paycheck_service.rb` (**frozen**); `native_pay_apply.rb` (**frozen**: `verify_not_on_another_run!` reads active late days, §4.8); `timekeeping/final_pay_rehearsal.rb` (`paid_record_ids`, §4.8; not frozen); `pay_period_correction_service.rb` (`ensure_native_time_not_paid_elsewhere!`, 346-371, §4.8; not frozen); `native_exact_pay.rb` (`with_reprice`; not frozen); `api/v1/admin/pay_periods_controller.rb` (permit and forward `late_days` and `command_id` in the corrective preview and issue actions, 1085-1138; not frozen); `payroll_item.rb` (**frozen**: no change expected, since `signed_correction_components?` at 702-706 already covers it; listed in case specs show otherwise); `corrective_payroll_components.rb` (specs only); frontend corrective dialog | Partly | After step 2 |
| Separate | `void!` supplemental blocker (§11): runs when not reopening, skipped for a supplemental itself and for a single paycheck, counting only `reportable_committed` supplementals. It covers `void!`, the `AdminOverrideService` rollback and the controller's void preflight. | `payroll_revision_payment_preflight.rb` (the check); specs across `pay_period_correction_service.rb`, `admin_override_service.rb`, `pay_periods_controller.rb`, `financial_correction_service.rb` | No (AIRE path) | After Jan 2 |

The frozen list is in `docs/design/TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21.md` §7. No step needs a migration.

These are unchanged: `hourly_payroll_calculator.rb`, `w2_gu_aggregator.rb`, `native_lineage.rb`, `replace_check_service.rb`, `reverse_paycheck_service.rb`, `payroll_source_freshness.rb`, and `timekeeping/cutover/first_native_close_verifier.rb`.

## 14. Tests the build must include

**Pricing**
- Case A in both overtime placements, and Case B, to the cent, through preview and issue, including the negative regular earnings row.
- The §4.4 example: refused, naming Period 2. A spanning week whose neighbor's overtime, premium and period gross don't move passes.
- Neighbor discovery refuses each of these:
  - a neighbor on a `calculated` or `approved` run;
  - a neighbor on a correction run with no allocations;
  - a neighbor with manual or imported hours;
  - a neighbor with a single-rate supplemental;
  - a neighbor applied before step 2;
  - a neighbor date at revision 2 when revision 1 was paid;
  - a one-cent neighbor straight-time shift.
- Neighbor discovery ignores a 0-hour cleared record that supersedes nothing, an `undone` or `withdrawn` shift, and a settled denied shift.
- Mutation checks: flat × 1.5, skipping the retro piece, `shift.corrections.max_by` instead of the pinned correction, `correction: nil` reading the latest correction, reading only `boundary_workweek_revisions`, and matching allocations by record id instead of date each make a spec fail.

**Inputs**
- A later correction, or a renamed category, leaves the original's persisted segments and the correction's pricing unchanged. A late day whose category was renamed is refused.
- An AIRE code-keyed mapping prices a late day correctly.
- Client segments are stripped. A changed `hours_worked`, `overtime_hours`, `holiday_hours`, `pto_hours` or `pay_rate` is refused.
- `exact_seconds` round-trips exactly through the stored `"num/den"` string, and the preview's `manifest_digest` is the same before and after step 2.
- Two categories mapped to one rate on the same day are stored as two entries and priced once by rate.
- Re-applying Payroll time to a draft applied before step 2 writes step-2 segments, rather than replaying.
- Late-day validation:
  - refused:
    - wrong company or employee, with no row locked;
    - a non-native source or ledger;
    - a superseded revision;
    - a duplicate date or a date outside the period;
    - a date allocated on another live run of any status (draft, calculated, approved, committed), matched by date for a revised record;
    - the same or an older revision of an already-paid date;
  - allowed:
    - a newer revision superseding the original's day or an earlier supplemental's late day, replaced by `work_date` in the replay;
    - a 0-hour cleared revision as a removal;
    - a non-hours correction on a multi-rate original;
    - holiday or PTO buckets carried through.

**Refusals**
- Bonus, service charge, custom earning, taxable adjustment or earning field entry with overtime present.
- A mid-week rate-version change.
- A paycheck applied before step 2.

**Trust**
- `with_reprice` covers `recalculated_original_item` when the original's QOC is nil, using the original's buckets, and `corrected_item` using the target buckets.
- `honored` refuses a registered item whose buckets differ.
- A full removal (registered `[]`) prices through `honored` without hitting the unresolved-lineage error.
- The registry is empty after the block, including after an exception.

**Concurrency and idempotency**
- A retry with the same `command_id` and the same request returns the same `[supplemental, corrective_item]` pair, even though its own late days now count as paid and the review digest changed. This holds when the request echoes the baseline scalar hours unchanged (as `CorrectivePaycheckModal` does), after the first issue moved `effective_inputs`. A request that differs under the same `command_id` is refused, and so is a `command_id` from a voided supplemental.
- Before the locks, `issue!` runs only input-shape checks on the multi-rate path.
- Two concurrent issues for the same original serialize; the second gets a stale review.
- A clock write and an issue for the same worker serialize. The test asserts the order of commits, not which lock the wait happens on.

**Double pay (§4.8)**
- `NativePayApply` refuses to apply Payroll time for a date that is an active supplemental's late day, and allows it once that supplemental is voided.
- `FinalPayRehearsal#paid_record_ids` includes an active supplemental's late-day records.
- `create_correction_run!` refuses to copy a voided run's day that is an active supplemental's late day on another original.
- A late day on a still-committed supplemental stays claimed after its original is voided.
- §4.1 rule 5 refuses a date that is a late day on another original's active supplemental.

**Ledger and QOC**
- `component_ledger_version` and `catch_up_ledger_version` stay 1.
- A second correction works through earnings rows.
- QOC: the three §5 cases give lineage TT $129.23, $129.23 and $160.00. After issue, `NativeLineage` reports `missing_qualified_overtime` false and `effective_tt` equal to the target. Daily overtime is excluded.

**Separate PR**
- The nine §11 specs.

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
