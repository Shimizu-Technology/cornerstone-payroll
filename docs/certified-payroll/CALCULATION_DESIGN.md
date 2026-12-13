# Certified Payroll — Calculation Design (CP-1.3a)

**Status:** Draft for review. Required by [BUILD_PLAN.md](BUILD_PLAN.md) §7 ("Design notes for deep phases") before slice CP-1.3a starts. No code yet.
**Date:** December 14, 2026
**Base:** `origin/main` at `aa67b464c` (CP-0.1 to CP-0.5 and CP-1.1 merged).
**Inputs:** [SPEC.md](SPEC.md) §4.2, §5.1–§5.3; [BUILD_PLAN.md](BUILD_PLAN.md) §2, §3 (CP-1.3a, CP-1.3b, CP-1.4), §4, §6; [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md); [QUESTIONS_FOR_JMC.md](QUESTIONS_FOR_JMC.md).

This note says how CP-1.3a plugs the certified calculation into today's paycheck code: where it runs, what it writes, what it locks, how its output stays frozen, how its cents add up, and which existing screens and filings read the new earning category. CP-1.3b (overtime) is covered only as far as CP-1.3a must leave room for it.

Paths are relative to the repo root. `file:line` references are to `aa67b464c`. Where the build plan cites a line that has moved, this note gives the current one.

---

## 0. Decisions in this note

| # | Decision | Section |
|---|---|---|
| D1 | Delegate only when the switch is open, the paycheck is hourly, it has certified entries, and the calculation is not historical. Otherwise today's code runs unchanged. | 1.3 |
| D2 | On a delegated paycheck, certified entries are the only source of hours worked. Worksheet regular and overtime hours must be zero or equal the certified total, or the calculation fails with a plain message. Holiday and PTO hours still come from the worksheet. | 1.4 |
| D3 | The employee base rate for a line is `Employee#default_payroll_rate_on(work_date)`. | 1.5 |
| D4 | The calculator builds lines in memory only; `PayrollItem#calculate!` saves them after `save!`, next to the loan-schedule lines. | 1.2, 1.7 |
| D5 | Calculation reads the switch without locking it, as loan schedules do; it is safe because every `calculate!` caller holds the `Company` row `FOR UPDATE`, which a switch turn-off must wait for. Approve and commit add `payroll.certified_payroll` to `PAYROLL_LIFECYCLE_LOCK_KEYS` in CP-1.3a (the plan has it in CP-1.4). | 2 |
| D6 | Lines change freely while the run is draft or calculated and are frozen from approval on. WD revisions, rates and regime layers named by a line on an approved or committed run can't change, except the one allowed `ends_on` close. | 3 |
| D7 | Approve and commit rebuild the lines in memory and compare them with the saved ones; any difference blocks with "recalculate". | 3.4 |
| D8 | A historical recalculation reads the frozen lines for the paycheck's `(pay_period_id, employee_id)` and never calls the resolver. Corrections that change hours or rates on a certified paycheck are refused until CP-1.8b. | 3.5 |
| D9 | Frozen lines map to `regular` and `prevailing_wage_cash_fringe` earning rows, one row per project, classification and rate. | 4.1 |
| D10 | Rounding: per workweek and per amount type, round the exact total once (half up), then hand out cents from floored line amounts by largest remainder. | 6 |
| D11 | The CP-1.3a interim overtime blocker runs in `approve!` and `commit!` through a first, small `CertifiedPayroll::ApprovalGuard`, which CP-1.4 extends. | 5.2 |

---

## 1. Data flow

### 1.1 What happens today

- `PayPeriodsController#run_payroll` (`api/app/controllers/api/v1/admin/pay_periods_controller.rb:393`) runs inside `with_financial_pay_period_lock` (`:31-34`, `:1277-1282`). For each employee it prepares the worksheet buckets (`PayrollWageRateInput.prepare_for_recalculation!`, `PayrollTimeAllocationService.call!`, `:634-637`) and calls `payroll_item.calculate!` (`:639-642`). An exception for one employee is collected as that employee's error (`:660-664`), and a run with any error is invalidated (`:692`).
- `PayrollItem#calculate!` (`api/app/models/payroll_item.rb:836-880`) runs in one transaction: builds the calculator with `PayrollCalculator.for` (`:861-866`), calls `calculator.calculate` (`:868`), `save!` (`:874`), then `LoanSchedules::Lines.sync!(self, calculator.loan_schedule_lines)` (`:875`, not `:890` as BUILD_PLAN §1.1 says), then `TimeTracking::SourceEarningsConservation.validate!` (`:876`).
- `HourlyPayrollCalculator#calculate` (`api/app/services/hourly_payroll_calculator.rb:8-24`) calls `calculate_base_gross_for_payroll_fields` (`:10`), which calls `calculate_gross_pay` once with payroll-field entries excluded (`api/app/services/payroll_calculator.rb:270-278`), then calls `calculate_gross_pay` again (`hourly_payroll_calculator.rb:12`), then `record_earnings_breakdown` (`:14`).
- `calculate_gross_pay` (`hourly_payroll_calculator.rb:28-41`) takes the multi-rate path when `wage_rate_hours` is present (`:111-142`) and the single-rate path otherwise (`:101-109`). Both pay overtime at `rate × 1.5` (`:105`, `:127`). Gross is the sum of regular, overtime, holiday, PTO, tips, bonus, custom earnings and service-charge wages (`:39-40`).
- `record_earnings_breakdown` (`:43-99`) clears and rebuilds the `PayrollItemEarning` rows.
- Loan-schedule lines are the pattern to copy: the calculator fills `@loan_schedule_lines` in `calculate_net_pay` (`payroll_calculator.rb:643`, `:951-960`), exposed by `attr_reader :loan_schedule_lines` (`:23`), and skipped when `historical_calculation?` (`:643`).
- `historical_calculation?` is `@calculation_context.present?` (`payroll_calculator.rb:1284-1286`). Only two callers pass a context: `ReplaceCheckService#recompute_with_ytd_excluding_self` (`api/app/services/replace_check_service.rb:333-338`) and `IssueCorrectivePaycheckService` (`api/app/services/issue_corrective_paycheck_service.rb:725-730`). Both call `.calculate` directly, never `calculate!`.

### 1.2 The new path

```text
PayrollItem#calculate!                                   payroll_item.rb:836
  PayrollCalculator.for → HourlyPayrollCalculator        payroll_calculator.rb:25-35
  calculator.calculate                                   hourly_payroll_calculator.rb:8
    calculate_base_gross_for_payroll_fields
      calculate_gross_pay            (pass 1)
        certified_calculation?  ── no ──▶ today's multi-rate / single-rate code
          │ yes
        calculate_certified_gross_pay
          @certified_week ||= CertifiedPayroll::WeeklyCalculation.new(...).call
              entries for (pay_period_id, employee_id), in_day_order
              group by workweek_started_on
              each entry → RateResolver.resolve(..., hours:)       rate_resolver.rb:60
              per workweek: round totals once, allocate cents      (§6)
              → [CertifiedPayroll::Line] (in memory, frozen values)
          @certified_lines = @certified_week.lines
          @regular_pay  = Σ line.st_basic_amount
          @certified_cash_fringe_pay = Σ line.cash_fringe_amount
          @overtime_pay = Σ line.ot_premium_amount   (0 in CP-1.3a)
          @holiday_pay, @pto_pay from worksheet buckets, as today
          payroll_item.hours_worked   = Σ line.regular_hours
          payroll_item.overtime_hours = Σ line.overtime_hours
    calculate_gross_pay              (pass 2: same certified figures, see 1.6)
    record_earnings_breakdown        → regular + prevailing_wage_cash_fringe rows (§4.1)
    ... taxes, deductions, net, YTD, capture_calculation_context! (adds a "certified_payroll" digest, §3.5)
  save!
  LoanSchedules::Lines.sync!(...)                        payroll_item.rb:875
  CertifiedPayroll::Lines.sync!(self, calculator.certified_lines) unless calculator.certified_lines.nil?
  TimeTracking::SourceEarningsConservation.validate!     payroll_item.rb:876
```

`CertifiedPayroll::WeeklyCalculation` is a pure service: no writes, no locks, no switch changes. It takes the company, employee, payroll item (for its pay period), the open switch activation, and (from CP-1.3b) the regular-rate additions per workweek. It returns lines plus a per-workweek summary that the interim blocker and CP-1.3b use.

`CertifiedPayroll::Line` is a `Struct` like `LoanSchedules::Line` (`api/app/services/loan_schedules/line.rb:7-12`), with a `COMPARED` list (`:13-17`) and `record_attributes` (`:46-48`), so approve and commit can compare a fresh build with the saved row (§3.4).

The gross formula on a delegated paycheck becomes:

```text
gross = regular (Σ st_basic) + overtime (Σ ot_premium, 0 in 1.3a) + certified cash fringe
      + holiday + PTO + tips + bonus + custom earnings + service-charge wages
```

`hourly_payroll_calculator.rb:39` adds one term, `@certified_cash_fringe_pay`, which is zero on every non-delegated paycheck, so today's gross is unchanged.

### 1.3 When `calculate_gross_pay` delegates

`certified_calculation?` is memoized once per calculator and is true only when every condition holds:

| Condition | How it is read | If false |
|---|---|---|
| Not historical | `!historical_calculation?` (`payroll_calculator.rb:1284`) | Historical path: rebuild from frozen lines, no resolver (§3.5). |
| Hourly calculator | The class is `HourlyPayrollCalculator`. `SalaryPayrollCalculator` and `ContractorPayrollCalculator` never delegate. | Today's path. A salaried worker with covered hours is a CP-1.4 blocker (BUILD_PLAN decision 5); until CP-1.4 merges the entries are ignored on salaried paychecks (risk R6). |
| Switch open for this company | `ModuleSwitch.key_allowed_for_company?(company, CERTIFIED_PAYROLL_KEY)` (`api/app/services/module_switch.rb:169-174`, which also refuses practice copies and non-demo companies) and the newest open `CompanyModuleSwitch` row for the key, read the way `LoanSchedules.activation_for` reads its own (`api/app/services/loan_schedules.rb:153-157`). The row's id goes on every line. | Today's path, byte for byte. |
| Paycheck has certified entries | `CertifiedPayrollTimeEntry.where(company_id:, pay_period_id: item.pay_period_id, employee_id: item.employee_id).exists?`. One paycheck per `(pay_period_id, employee_id)` is guaranteed by `index_payroll_items_on_pay_period_id_and_employee_id` (`api/db/schema.rb:5679`). Entries on a voided run never reach a calculation because the run is not calculable. | Today's path, byte for byte. |

Two more cases refuse instead of falling back, because falling back would silently pay the wrong amount:

- **Imported source hours.** If the paycheck carries time-tracking source allocations (`import_source` starting `time_tracking:`) or tracks reviewed hours (`PayrollItem#tracks_reviewed_hours?`, `payroll_item.rb:153`, used by `synchronize_mosa_reviewed_hours!`, `:812-827`), the calculation raises "Certified hours can't be combined with imported source hours on one paycheck." `SourceEarningsConservation` compares `regular` and `overtime` rows to the imported allocations (`api/app/services/time_tracking/source_earnings_conservation.rb:126-129`), so a delegated paycheck would fail there anyway, with a less useful message. CP-1.2 and the external-import bridge (`source_type: external_time_tracking`) lift this.
- **Missing or ambiguous rate, missing rule.** `RateResolver` raises `MissingRate`, `AmbiguousRate` or `MissingRule` (`api/app/services/certified_payroll/rate_resolver.rb:7-11`, `:151`, `:166-172`). WeeklyCalculation lets it propagate with the employee, date and classification in the message. `run_payroll` records it as that employee's error and invalidates the run (`pay_periods_controller.rb:662-663`, `:692`). A missing rate therefore stops calculation, which is earlier than the approval blocker SPEC §5.3 asks for and has the same effect; CP-1.1 already shows it as a warning at entry.

When the switch is off but the paycheck has entries (the switch was turned off after hours were entered), today's path runs, as the ground rule requires (BUILD_PLAN "Switch off means unchanged payroll"). CP-1.4 should add a reviewable `PayrollWageWarnings` warning for this case (open question O6).

### 1.4 Hours: certified entries versus worksheet buckets

A paycheck gets hours worked from worksheet buckets today (`PayrollItem#wage_rate_hours`, `payroll_item.rb:882-899`, or the scalar `hours_worked` and `overtime_hours`). CP-1.1 entries also carry hours worked, including private lines (`project_id` NULL), so a delegated paycheck has two sources for the same hours.

Rule D2:

1. Certified entries are the only source of hours worked on a delegated paycheck: covered lines and private lines.
2. Let `W` be the worksheet's regular plus overtime hours as saved before this calculation. With `wage_rate_hours` present, `W` is the bucket sum; the calculator never writes buckets. On a single-rate paycheck, `W` is the saved `hours_worked + overtime_hours`, except that when those equal the totals the previous delegated calculation wrote (recorded in `calculation_context_snapshot["certified_payroll"]`, §3.5), the calculator wrote them and `W` counts as zero. If `W` is not zero and not equal to the certified total, the calculation raises: "Certified hours (46.00) don't match the worksheet hours (40.00) for Joaquin Cruz. Fix the certified hours grid or the worksheet, then calculate again." No silent choice between them.
3. Holiday and PTO hours keep coming from the worksheet buckets and are paid at the bucket rate, as today (BUILD_PLAN decision 6, SR-17). They never become certified lines.
4. The calculator then sets `payroll_item.hours_worked` and `overtime_hours` from the lines (`regular_hours` and `overtime_hours` sums), so stubs, registers and readiness checks see the hours that were paid.

This lets a manual-grid company leave worksheet hours at zero, and catches a native-clock company whose worksheet and certified projection disagree (CP-1.2 projects the same shifts into both, so they should match).

### 1.5 Employee base rate per line

The resolver needs `employee_base_rate` (`rate_resolver.rb:64`, `:82`). D3 uses `employee.default_payroll_rate_on(work_date)` (`api/app/models/employee.rb:619-621`): the primary wage rate in effect on the work date for hourly pay, else the compensation pay rate. The value goes on the line (`employee_base_rate`). The resolver accepts at most four decimal places (`rate_resolver.rb:118-123`); a base with more raises `InvalidInput`, which surfaces as the employee's calculation error.

An employee with several `EmployeeWageRate` rows (for example a shop rate and a field rate) gets the primary rate on every certified line. Choosing a different base per line needs an input the entries don't carry yet (open question O3).

### 1.6 Why the double `calculate_gross_pay` call is harmless

`calculate_gross_pay` runs twice per calculation: pass 1 inside `calculate_base_gross_for_payroll_fields` with `@exclude_payroll_field_entry_totals = true` (`payroll_calculator.rb:274-277`), pass 2 at `hourly_payroll_calculator.rb:12`. The certified branch stays correct because:

1. **No writes.** WeeklyCalculation and the resolver never write. Lines are saved only after `save!`, by `calculate!` (D4).
2. **One build.** `@certified_week ||= ...` runs the resolver queries once per calculator; pass 2 reuses the result.
3. **Same inputs both passes.** Certified figures depend on entries, setup rows, the employee base rate and the switch row, none of which change between passes. The only thing pass 1 excludes is payroll-field entry totals (`payroll_calculator.rb:427`, `:432`), which are not certified inputs. The certified part of gross is identical in both passes; only custom earnings differ, exactly as today.
4. **Idempotent assignments.** Setting `hours_worked`, `overtime_hours` and `@certified_lines` twice gives the same values. The D2 hours check reads the saved values (`attribute_in_database`) and is memoized with the build, so pass 2 never compares against the hours pass 1 just assigned.

### 1.7 Saving the lines

`CertifiedPayroll::Lines.sync!(payroll_item, lines)` copies `LoanSchedules::Lines.sync!` (`api/app/services/loan_schedules/lines.rb:18-38`):

- Return early when there are no computed lines and none saved.
- Refuse unless the run is `draft` or `calculated` and never committed (`lines.rb:22-26`), with "Certified lines can't change on an approved or committed payroll. Unapprove this payroll before recalculating it."
- Delete the paycheck's lines and insert the new ones in line order (`lines.rb:28-37`), all inside the `calculate!` transaction.

`PayrollItem` gets `has_many :certified_lines, class_name: "PayrollItemCertifiedLine", dependent: :delete_all`, like `loan_schedule_lines` (`payroll_item.rb:32`). `run_payroll` destroys a paycheck with no activity right after calculating it (`pay_periods_controller.rb:643-650`); a delegated paycheck always has earning rows, so `PayrollItemActivity` (`api/app/services/payroll_item_activity.rb:135`) never classifies it as empty.

---

## 2. Lock order

### 2.1 Calculation

Every path into `calculate!` already holds the `Company` row `FOR UPDATE` before it calculates:

| Caller | Locks before `calculate!` |
|---|---|
| `run_payroll` (`pay_periods_controller.rb:639`) | `PayPeriodWorksheetDrafts.with_lock` → `ModuleSwitch.with_open_locks(company, [payroll.firm_ops], organization_lock: "FOR SHARE", company_lock: true)` → `pay_period.lock!` (`api/app/services/pay_period_worksheet_drafts.rb:57-61`). `company_lock: true` is `FOR UPDATE` (`module_switch.rb:298`). |
| `TimecardsController#apply_to_payroll` (`api/app/controllers/api/v1/admin/timecards_controller.rb:178`, `:232`) | Same `PayPeriodWorksheetDrafts.with_lock`. |
| `PayrollImport::ImportService` (`api/app/services/payroll_import/import_service.rb:154-155`, calculations at `:331`, `:436`) | `Company...with_lock` then `pay_period.with_lock` (both `FOR UPDATE`). |

A switch turn-off locks Organization `FOR SHARE`, then `Company` `FOR KEY SHARE`, then the switch row `FOR UPDATE` (`module_switch.rb:516-532`). `FOR KEY SHARE` conflicts with `FOR UPDATE`, so a turn-off waits for any running calculation and a calculation that starts later sees the switch closed. That is why D5 can read the open activation without locking it, the same as `LoanSchedules::RunContext#activation` (`api/app/services/loan_schedules/run_context.rb:34-37`).

Setup writes serialize with calculation the same way: `Setup.with_open_switch!` takes `Company` `FOR NO KEY UPDATE` (`api/app/services/certified_payroll/setup.rb:41-51`), which conflicts with `FOR UPDATE`. That covers project, layer, classification, WD and rate edits and `TimeEntries.replace!` (`api/app/services/certified_payroll/time_entries.rb:58-61`).

**Rule for CP-1.3a and later:** any new path that calls `calculate!` on a paycheck must hold `Company` `FOR UPDATE` first. The concurrency spec in §2.4 pins this for the three callers above.

### 2.2 Approve and commit

`PayPeriodLifecycleService#with_financial_pay_period_lock` (`api/app/services/pay_period_lifecycle_service.rb:323-331`) takes `with_open_locks(company, PAYROLL_LIFECYCLE_LOCK_KEYS, organization_lock: "FOR SHARE")`, then `pay_period.lock!`. `PAYROLL_LIFECYCLE_LOCK_KEYS` is the sorted list of filing corrections, firm ops and loan schedules (`module_switch.rb:51-55`).

D5 adds `CERTIFIED_PAYROLL_KEY` (`module_switch.rb:6`) to that list in CP-1.3a, because CP-1.3a's interim blocker and staleness check (§3.4, §5.2) read the activation at approve and commit. Keys are taken in sorted order (`module_switch.rb:284`, `:309-313`); `payroll.certified_payroll` sorts first. The order becomes Organization `FOR SHARE` → `Company` `FOR UPDATE` → open switch rows `FOR SHARE` (`payroll.certified_payroll`, `payroll.filing_corrections_and_notices`, `payroll.firm_ops`, `payroll.loan_deduction_schedules`) → `PayPeriod` `FOR UPDATE`.

Other users of the list pick up the new row too, which is harmless (they lock it `FOR SHARE` and ignore it): `IssueCorrectivePaycheckService#issue!` (`issue_corrective_paycheck_service.rb:209-213`), `AdminOverrideService` (`api/app/services/admin_override_service.rb:37`), `PayrollSourceFreshness` (`api/app/services/payroll_source_freshness.rb:383`, `:452`), `FulfillmentSteps::Initializer` (`api/app/services/fulfillment_steps/initializer.rb:21`), `PayrollFilingEvidenceRecorder` (`api/app/services/payroll_filing_evidence_recorder.rb:44`), `PayrollFilingRecordsController` (`api/app/controllers/api/v1/admin/payroll_filing_records_controller.rb:79`), `TimeTracking::ExactLineCorrectionService` (`api/app/services/time_tracking/exact_line_correction_service.rb:49`) and `DemoCompany::Seed` (`api/app/services/demo_company/seed.rb:442`). The tests that pin the list (`api/spec/services/module_switch_spec.rb`, `module_switch_lock_order_concurrency_spec.rb`) are updated in the same PR.

### 2.3 Database triggers

- The line freeze trigger locks the line's pay period `FOR SHARE`, as the loan line trigger does (`api/db/migrate/support/loan_schedule_guards.rb:188-198`). Inside `calculate!` the run is already locked `FOR UPDATE` by the same transaction, so this never waits.
- The WD, rate and layer triggers (§3.3) look up referencing lines and lock their pay periods `FOR SHARE`. A rate edit holds `Company` `FOR NO KEY UPDATE` first (`setup.rb:43`), and approve holds `Company` `FOR UPDATE` first, so the two serialize on `Company` before either reaches a pay period. No cycle: every path takes `Company` before `PayPeriod`.

### 2.4 What the concurrency tests must prove

Following `api/spec/services/module_switch_lock_order_concurrency_spec.rb`, with two real connections:

1. **Turn-off during `run_payroll`.** Either the calculation finishes first and its lines carry the activation that was open, or the turn-off commits first and the calculation takes today's path and writes no lines. Never lines carrying an activation closed before the calculation began.
2. **Turn-off during approve and commit.** No deadlock. If the turn-off wins, approve blocks with "certified payroll was turned off after this payroll was calculated; recalculate" (§3.4). No half-written lines either way.
3. **Rate edit during approve.** If the edit commits first, approve's comparison finds the stale line and blocks. If approve commits first, the edit is refused by the DB (§3.3).
4. **`TimeEntries.replace!` during `run_payroll`.** They serialize on `Company`. A replace that lands after the calculation invalidates the run (§3.2), so approval needs a new calculation.
5. **Two `run_payroll` calls on one run.** They serialize on the pay period; the second deletes and rewrites the first's lines, and the final lines equal a single calculation.

---

## 3. Line persistence and immutability

### 3.1 Table

`payroll_item_certified_lines` has the columns in SPEC §4.2 item 7, with three additions for the triggers:

| Column group | Columns |
|---|---|
| Keys | `company_id`, `pay_period_id`, `payroll_item_id`, `employee_id`, `time_entry_id`, `company_module_switch_id` |
| Ordering (copied from the entry) | `work_date`, `workweek_started_on`, `started_at`, `sequence_in_day`, `line_index` (0-based position in the paycheck's line order) |
| Hours | `hours_worked`, `regular_hours`, `overtime_hours` (`numeric(8,4)`) |
| Resolution | `project_id`, `classification_id`, `rule_set_versions` (jsonb), `regime_floors` (jsonb, from `RateResolver::Floor`, `rate_resolver.rb:16-27`), `binding_regime_keys`, `employee_base_rate`, `h2b_ccpwr_floor_rate`, `parity_floor_rate` |
| Rates (`numeric(12,4)`) | `applied_basic_rate`, `actual_plan_fringe_credit`, `applied_wd_fringe_credit`, `applied_cash_fringe_rate`, `ot_basic_rate`, `ot_premium_rate` |
| Amounts (`numeric(12,2)`, after allocation) | `st_basic_amount`, `cash_fringe_amount`, `ot_premium_amount` |
| Settings used | `overtime_method`, `weighted_ot_floor_mode`, `excess_cash_fringe_ot_treatment`, `is_apprentice`, `apprentice_level`, `apprentice_ratio_override_to_journeyworker` |
| Trace | `trace` (jsonb: resolver trace lines, `rate_resolver.rb:174-194`, plus the exact pre-allocation amounts and the cents each line received) |
| **Added for triggers** | `project_regime_ids bigint[]`, `wage_determination_ids bigint[]`, `wd_rate_ids bigint[]`, each with a GIN index |

`regime_floors` stays the readable record SPEC asks for. The arrays exist because JSONB has no foreign key, and the protection triggers need an indexed lookup ("is this rate named by a frozen line?"). A check constraint keeps them equal to the ids inside `regime_floors`.

Foreign keys are composite tenant keys with `on_delete: :restrict`, as in the loan-schedule migration (BUILD_PLAN §1.2), except `time_entry_id`, which is `ON DELETE CASCADE`: `TimeEntries.replace!` deletes and reinserts entries (`time_entries.rb:70-78`), so restrict would make hours uneditable after any calculation. Cascade can only remove lines of a draft or calculated run, because the entry trigger refuses changes on any other run (`api/db/migrate/support/certified_payroll_guards.rb:387-397`) and the line freeze trigger refuses line deletes there too.

The table goes in `RlsTables::RLS_PROTECTED_TABLES` (`api/lib/rls_tables.rb:11-13`); its trigger functions are registered in `api/lib/database_integrity.rb` beside the existing certified guards (`:81-84`, `:193-196`).

### 3.2 Line freeze ("append-only after commit")

Same shape as `protect_payroll_item_loan_schedule_lines` (`loan_schedule_guards.rb:177-215`): a `BEFORE INSERT OR UPDATE OR DELETE` trigger that locks the run `FOR SHARE` and refuses unless the run's status is `draft` or `calculated` and `committed_at` is NULL; plus a `BEFORE TRUNCATE` trigger. That gives:

- Draft or calculated: lines are rebuilt on every calculation (delete and insert).
- Approved: lines are frozen; `unapprove!` reopens them by moving the run back to calculated.
- Committed: lines are permanent. Corrections go through new runs (void and replace) or supplemental paychecks (CP-1.8b).

`TimeEntries.replace!` changes in CP-1.3a: it locks the pay period `FOR UPDATE` instead of `FOR SHARE` (`time_entries.rb:60`) and, when the run is `calculated`, calls `pay_period.invalidate_calculation!(reason: "Certified hours changed after this payroll was calculated.")` (`api/app/models/pay_period.rb:551-563`). Two concurrent replaces holding `FOR SHARE` and both upgrading would deadlock; `FOR UPDATE` from the start avoids that. The staleness check in §3.4 stays as the backstop.

### 3.3 Protecting what frozen lines reference

A line is **frozen** when its run is approved or committed (status not in `draft`/`calculated`, or `committed_at` set). CP-1.3a extends three existing triggers:

| Table | Existing trigger | Added rule |
|---|---|---|
| `certified_payroll_wd_rates` | `protect_certified_payroll_wd_rates` lets deletes through and refuses identity changes (`certified_payroll_guards.rb:267-297`) | Refuse DELETE, and refuse UPDATE of `basic_hourly_rate`, `fringe_hourly_rate`, `is_conformance`, when the rate's id is in `wd_rate_ids` of any frozen line. Conformance status and `conformance_retroactive_from` stay editable for CP-2.5 (open question O7). |
| `certified_payroll_wage_determinations` | `protect_certified_payroll_wage_determinations` refuses deletes and identity changes and keeps a revision inside its layer (`:211-260`) | When the revision is in `wage_determination_ids` of any frozen line, refuse every UPDATE except `ends_on` going from NULL to a date (the close CP-0.4 "As built" requires when a newer revision is added) **and** only when no frozen line on that revision has `work_date` after the new `ends_on`. The extra condition keeps a mid-period revision from silently re-dating paid history; a retroactive change goes through CP-2.5 or CP-1.8b. Same exemption style as the rule-set close (`:53-56`): compare `to_jsonb(NEW) - 'ends_on' - 'updated_at'` with OLD. |
| `certified_payroll_project_regimes` | `keep_certified_payroll_regime_wd_coverage` keeps every WD of a layer inside the layer (`:299-333`) | Also refuse a change to `effective_on` or `ends_on` that would leave a frozen line's `work_date` outside the layer, for layers in `project_regime_ids` of any frozen line. This is the CP-0.4 hand-off ("CP-1.3a extends the same trigger to layers named in a frozen line's `regime_floors`", BUILD_PLAN CP-0.4). |

Lines on draft or calculated runs don't block setup edits: staff can fix a wrong rate before approval, and §3.4 catches the stale line. Rule sets are already append-only (`certified_payroll_guards.rb:44-83`), so lines only store `rule_set_versions`.

### 3.4 Staleness check at approve and commit

`CertifiedPayroll::ApprovalGuard` (D11) runs in `approve!` right after `validate_loan_schedule_lines!` (`pay_period_lifecycle_service.rb:48`) and again in `commit!`. For each paycheck on the run:

1. If the paycheck has certified entries and the switch is open, rebuild the lines with WeeklyCalculation (in memory) and compare each line's `COMPARED` fields with the saved row, as `LoanSchedules::CommitEffects#validate!` does (`api/app/services/loan_schedules/commit_effects.rb:28`). Compared: `time_entry_id`, `work_date`, `sequence_in_day`, hours, every rate and amount, `regime_floors`, `rule_set_versions`, `binding_regime_keys`, the three settings, `company_module_switch_id`.
2. Saved lines but switch closed, or entries but no lines, or a line count mismatch: stale.
3. Stale blocks with "Certified hours, rates or settings changed after this payroll was calculated. Recalculate it, then approve."

This is a hard block, not a `PayrollReadinessPolicy` item, so no readiness override lifts it (SPEC §5.3).

### 3.5 Historical recalculation

`historical_calculation?` is true only for the two correction services (§1.1). Both recalculate a paycheck whose pay period is the original one: `ReplaceCheckService` works on the original item or a copy of it (`replace_check_service.rb:299-307`, `:322-341`), and `IssueCorrectivePaycheckService` builds a temporary item with `temp.pay_period = @original_pay_period` (`issue_corrective_paycheck_service.rb:702`) and the original employee.

So the historical branch finds the frozen lines by `(company_id, pay_period_id, employee_id)` of the item being recalculated, ordered by `line_index`, and:

1. Checks the calculation context it was given. `capture_calculation_context!` (`payroll_calculator.rb:1327-1361`) adds `"certified_payroll" => { "version" => 1, "company_module_switch_id" => ..., "line_count" => n, "lines_sha256" => ..., "hours_worked" => ..., "overtime_hours" => ... }` on a delegated live calculation (the two hour totals serve the D2 check in §1.4). A historical recalculation keeps the context as given (`:1328-1330`).
2. If the context has no `certified_payroll` key, the paycheck was not delegated: run today's historical code unchanged. Pre-module paychecks stay byte-for-byte the same.
3. If it has the key, load the frozen lines and check their count and SHA-256 against the context; a mismatch raises (evidence changed).
4. Build `@regular_pay`, `@certified_cash_fringe_pay`, `@overtime_pay`, `hours_worked`, `overtime_hours` and the earning rows (§4.1) from the frozen amounts. No resolver call, no rounding, no allocation: the saved cents are reused.
5. Leave `certified_lines` nil, so nothing syncs.

Correction inputs that would change certified figures (`hours_worked`, `overtime_hours`, `pay_rate`, or `custom_columns_data.wage_rate_hours`) are refused on a paycheck with frozen lines: "Certified paychecks are corrected by entering the changed hours on a correction run." until CP-1.8b defines the certified correction paths. Corrections to other inputs (for example a withholding adjustment) reuse the frozen lines as above. `IssueCorrectivePaycheckService` already refuses multi-rate targets (`issue_corrective_paycheck_service.rb:322-326`); the new refusal sits beside it, and in `ReplaceCheckService#validate_for_preview!` (`replace_check_service.rb:225`).

Void and replace (`PayPeriodCorrectionService`) is not historical: the replacement run is a new pay period whose paychecks are calculated live from entries entered on that run (`time_entries.rb:19` already tells staff to do that).

---

## 4. Earnings categories

### 4.1 From frozen lines to `PayrollItemEarning` rows

`PayrollItemEarning` rows are unique per `(payroll_item_id, category, label)` (`api/db/schema.rb:5480`; validation at `api/app/models/payroll_item_earning.rb:16`). Hours are stored with two decimals (`schema.rb:5473`), rates with six (`:5476`).

Mapping for CP-1.3a, built by the same method in the live and historical branches:

| Line field | Earning row | Group key | Label | Hours | Rate | Amount |
|---|---|---|---|---|---|---|
| `st_basic_amount` | `regular` | project, classification, `applied_basic_rate` | `"<project code> <classification name>"`; private lines `"Private work"` | Σ `hours_worked` | `applied_basic_rate` | Σ `st_basic_amount` |
| `cash_fringe_amount` (when > 0) | `prevailing_wage_cash_fringe` | project, classification, `applied_cash_fringe_rate` | `"<project code> <classification name> cash fringe"` | Σ `hours_worked` | `applied_cash_fringe_rate` | Σ `cash_fringe_amount` |

- When two groups in one category would share a label (a WD modification mid-week gives one classification two rates), every label in that set gets the rate appended, `" @ 18.03"`. Groups are emitted in the order of their first line, so labels and row order are deterministic.
- Row amounts are sums of already-allocated cents, so they are exact. A row's amount can differ from `hours × rate` rounded to cents by a cent or two, because rounding happens per workweek (§6), not per row. The frozen lines keep the exact working; stubs show the row.
- Holiday, PTO, tips, service charges, bonus, custom earnings, adjustments and payroll-field additions keep their current rows (`hourly_payroll_calculator.rb:51-98`). On a delegated paycheck the multi-rate loop (`:46-55`) emits only the holiday and PTO rows for each bucket, because regular and overtime pay come from the lines.
- `PayrollEarningsRounding.validate!` (`api/app/services/payroll_earnings_rounding.rb:23-35`) then proves `Σ taxable rows = gross_pay` and `gross + non-taxable − deductions = net` on every calculated run, which covers invariant 6.2 #5 for the paycheck.

CP-1.3b adds `overtime` rows for `ot_premium_amount` (§5.3).

### 4.2 New category, tax rule and snapshot builder

1. Add `prevailing_wage_cash_fringe` to `PayrollItemEarning::CATEGORIES` (`payroll_item_earning.rb:6`).
2. Do **not** add it to `PayrollEarningsRounding::NON_TAXABLE_CATEGORIES` (`payroll_earnings_rounding.rb:7`). Taxability in the calculator comes from that list and from gross: anything outside it is in gross and taxable for withholding, Social Security and Medicare. That is the SR-11 default (cash in lieu is taxable wages).
3. **Tax rule.** `PayComponentTaxRule` (`api/app/models/pay_component_tax_rule.rb`) is evidence, not a calculation input: `PayComponentRuleSnapshotBuilder` says so (`api/app/services/pay_component_rule_snapshot_builder.rb:3-6`), and its only caller in payroll is the liability posting, which stores the snapshot (`api/app/services/payroll_liability_posting_service.rb:245`, `:255`). Today `DEFAULT_RULES` holds only withholding, FICA, retirement and insurance components (`pay_component_rule_snapshot_builder.rb:31-133`); no earning has a rule yet. CP-1.3a adds a `prevailing_wage_cash_fringe` default with `component_kind: "earning"` (allowed, `pay_component_tax_rule.rb:4`), `fit_treatment`, `social_security_treatment`, `medicare_treatment`, `additional_medicare_treatment` all `"taxable"`, `swica_treatment: "included"`, `retirement_treatment: "included"` (the retirement engine's default eligible compensation is gross wages, `api/app/services/payroll_retirement_calculation.rb:241-244`), `w2_gu_mapping: { "boxes" => ["1", "3", "5"] }`, `form_941_mapping: { "lines" => ["2", "5a", "5c"] }`, `register_presentation: "separate"`, and `source_name` citing SR-11 with status "open".
4. **Keep other companies' snapshots unchanged.** A new `DEFAULT_RULES` key would appear in every company's posting snapshot (`pay_component_rule_snapshot_builder.rb:158-176`). The builder takes an `include_certified_payroll:` flag, and the posting service passes true only when the run has a `prevailing_wage_cash_fringe` row. Postings without one store exactly what they store today.

### 4.3 Every consumer of earning categories

Swept with `rg "payroll_item_earnings|PayrollItemEarning|earnings_breakdown|earnings_in_entry_order|NON_TAXABLE_CATEGORIES"` over `api/app`, `api/lib` and `web/src`, then each hit read for code that branches on `category`. Files that only preload the association or pass rows through unchanged are grouped at the end.

**Branches on category: need a decision in CP-1.3a**

| Consumer | What it does with category | Effect of `prevailing_wage_cash_fringe` | CP-1.3a action |
|---|---|---|---|
| Pay stub, `api/app/services/pay_stub_generator.rb:328-334` (`statement_earning_kind`), `:18-24` (`UNSTORED_EARNING_LABELS`), `:297`, `:307`, `:357`, `:419-436` | Maps category to the stub's `kind`; reconstructs missing bonus, tips, service charges | Falls to `kind: "other"`; prints as its own line with its own label, hours, rate | Add an explicit `when "prevailing_wage_cash_fringe"` returning `"prevailing_wage_cash_fringe"` so the line isn't lumped with "other". The web reads `kind` as a free string (`web/src/employee/contracts.ts:331`) and does not branch on it. Stub golden in the PR. |
| YTD breakdown, `api/app/services/payroll_earnings_ytd_breakdown.rb:330-345` (`semantic_for`) | Explicit list of known categories, else guesses from the label with regexes (`\bsick\b` → PTO, `\bot\b` → overtime, ...) | Not in the explicit list, so a classification name could be misread by the label regexes | Add the category to the explicit list at `:332`. |
| Quarterly packet / Guam W-2 component taxability, `api/app/services/quarterly_compliance_packet_builder.rb:511-525`, `:886-895` | Treats every category except `non_taxable` and `reimbursement` as withholding, SWICA, SS and Medicare wages; tips separate | Taxable in every column, which is the SR-11 default | None. Test that the row appears with all four flags true. |
| W-2GU boxes 1, 3, 5 and 941, `api/app/services/w2_gu_aggregator.rb:118`, `:301` | Sum `payroll_items` gross and wage columns, not earning rows | Included through gross | None. Covered by the golden paycheck's gross and taxable wages. |
| W-2 Box 12 TT proposal, `api/app/services/year_end/box12_classifications/native_proposal_inputs.rb:7-13` (`ORDINARY_CATEGORIES`), `native_proposal.rb:75-83` | A paycheck with any non-ordinary earning is "nonregular pay"; ordinary hourly paychecks must have one `regular` and one `overtime` row matching `hours × rate × 1.5` | A delegated paycheck with cash fringe counts as nonregular pay and drops out of the automatic qualified-overtime proposal | None in CP-1.3a (no overtime yet; dropping out is the conservative outcome). CP-1.3b must decide how certified OT premium feeds Box 12 TT (open question O5). |
| QuickBooks-style payroll report and summary by employee, `api/app/services/quickbooks_payroll_report_data.rb:129-141`; `api/app/services/payroll_summary_by_employee_pdf_generator.rb:141` | Groups taxable rows by label; prints `/hour` only for `regular overtime holiday pto` | Its own line; rate printed as "saved rate" | Add the category to the `/hour` list at `payroll_summary_by_employee_pdf_generator.rb:141`. |
| CEO payroll register, `api/app/controllers/api/v1/admin/reports_controller.rb:4043-4054` (`ceo_hourly_pay`), row at `:3951-3969` | "Hourly pay" column sums `regular` and `overtime` rows only | Cash fringe is in Gross but not in Hourly pay, like custom earnings today | None required; note in the PR. Open question O8 if a column is wanted. |
| Corrective paycheck, `api/app/services/issue_corrective_paycheck_service.rb:504-514`; `api/app/services/corrective_payroll_components.rb:63`, `:86` | Single-rate verification expects `regular`/`overtime`/`holiday`/`pto` rows at `rate` and `rate × 1.5`; component ledger keys rows by category and label | Not reached for certified figures: D8 refuses hours and rate corrections on certified paychecks | The D8 refusal. |
| Time-tracking history review, `api/app/services/time_tracking/accountant_paid_category_attribution.rb:117-120`, `historical_rounding_review.rb:112-126`, `history_approval.rb:387`; source conservation, `source_earnings_conservation.rb:126-129` | Read `regular` and `overtime` rows of time-tracking-imported paychecks | Not reached: §1.3 refuses delegation on imported-hours paychecks | None. |
| `PayrollItem#overtime_pay`, `api/app/models/payroll_item.rb:675-680` | Sums `overtime` rows on signed correction paychecks | Not affected | None. |
| `SignedCorrectionEarnings`, `api/app/services/signed_correction_earnings.rb:16` | Checks for any non-`non_taxable` row | Counts as a wage row, which is right | None. |

**Pass category through unchanged: no change needed**

- Admin reports and exports: `reports_controller.rb:2934` (serializes `earnings_breakdown` with `category`), `:3244`, `:4352-4360` (earnings breakdown sheet prints the raw category), plus `checks_controller.rb`, `pay_stubs_controller.rb`, `pay_periods_controller.rb:1752`, `api/v1/client/pay_periods_controller.rb:151` (preloads only). The raw key `prevailing_wage_cash_fringe` appears in the breakdown sheet's Category column; acceptable for a staff export.
- Statement and print paths that render through `PayStubGenerator`: `employee_statements.rb`, `employee_statements/presenter.rb`, `employee_pay_statements.rb`, `payroll_preview_pdf.rb`, `check_print_run_generation_service.rb`, `check_print_run_selection_verifier.rb`.
- Activity and eligibility checks on amounts, not categories: `payroll_item_activity.rb:135`, `earnings_statement_eligibility.rb:25`.
- `PayrollTotalsFingerprint` (`api/app/services/payroll_totals_fingerprint.rb:20-38`) fingerprints whole tables; YTD totals don't read the new line table, so it is not added there.
- Importers and history (they create rows from outside data and never produce this category): `historical_imports_controller.rb`, `historical_paycheck_adjustments_controller.rb`, `historical_employee_ytd_balance.rb`, `historical_payroll/ledger.rb`, `historical_payroll_filing_source.rb`, `imported_pay_period_query.rb`, `imported_paycheck_fica_evidence.rb`, `imported_payroll_register.rb`, `prior_provider_history/*`, `quickbooks_history/*`, `unified_payroll_reporting.rb:443`, `:464`, `:545` (label regexes on imported breakdowns), `year_end/box12_source_evidence.rb`.
- Copiers: `test_workspace/cloner.rb`, `training_replay/cloner.rb`, `migration_promotion/apply.rb`, `demo_company/multi_year_history.rb`, `demo_company/verify_shape_migration.rb` copy rows with their category. They do not copy frozen certified lines (risk R7).
- Other calculators: `salary_payroll_calculator.rb`, `contractor_payroll_calculator.rb` build their own categories and never delegate.
- `wage_rate_department_assignment.rb:16` reads `regular` rows by label for department assignment; certified labels won't match a wage-rate label.
- Web: no code in `web/src` branches on an earning category. Prior-provider pages (`web/src/pages/HistoricalPayroll.tsx`, `web/src/pages/prior-provider/historyModel.ts`) read imported breakdowns only.

---

## 5. Bonuses and overtime

### 5.1 Bonuses in CP-1.3a

CP-1.3a computes no overtime, so the regular rate is not used and bonuses change nothing on the lines. Bonus, custom earnings, taxable adjustments, payroll-field additions, tips and service charges keep flowing through today's code into gross (`hourly_payroll_calculator.rb:35-40`, `:65-95`). They appear in All Work gross on the paycheck and never in a certified line or project gross.

To leave room for CP-1.3b, `WeeklyCalculation` takes a `regular_rate_additions:` argument (per workweek, empty in CP-1.3a) and the line trace records it, so CP-1.3b changes the caller, not the line format.

### 5.2 Interim overtime blocker (CP-1.3a only)

Lines in CP-1.3a carry `regular_hours = hours_worked`, `overtime_hours = 0`, `ot_premium_amount = 0`. A week over the threshold is calculated at straight time only, which underpays overtime, so approval must be blocked until CP-1.3b. `ApprovalGuard` (D11) checks, for each paycheck on the run and each workweek its entries touch:

1. `total` = hours of the employee's certified entries with that `workweek_started_on`, on every pay period whose `correction_status` is not `voided` (the current run included).
2. `covered?` = any of those entries resolved to at least one regime layer. An entry with a project but no active layer on its date counts as private (SPEC §5.1 item 1); `CertifiedPayrollTimeEntry#covered?` checks only `project_id` (`api/app/models/certified_payroll_time_entry.rb:33-35`), so the guard reads the line's `regime_floors` instead.
3. `threshold` = the lowest `weekly_ot_threshold_hours` among the rule sets of the regimes on that week's covered lines (40 for every seeded regime, BUILD_PLAN §4).
4. Block when `covered?` and `total > threshold`. Exactly 40 passes.
5. Block, failing closed, when another non-voided pay period overlapping the workweek has a paycheck for this employee with regular or overtime hours but no certified entries: those hours can't be placed in the week, and SPEC counts hours on other paychecks.
6. If any rule set sets `daily_ot_threshold_hours` (all are null today), also block when covered hours on one day exceed it.

Message: "Joaquin Cruz worked 46.00 hours in the week of June 7, 2026, including covered hours. Overtime on certified payroll isn't available yet, so this payroll can't be approved." CP-1.3b deletes this rule.

### 5.3 What CP-1.3b changes, and the room CP-1.3a leaves

| CP-1.3b change | Room left in CP-1.3a |
|---|---|
| Split each line's hours into regular and OT by the order `(work_date, started_at NULLS LAST, sequence_in_day, pay_period_id, id)` across all non-voided pay periods in the workweek | Lines store all five ordering fields and `pay_period_id`; `CertifiedPayrollTimeEntry.in_day_order` already sorts this way (`certified_payroll_time_entry.rb:29-31`). `regular_hours`/`overtime_hours` columns exist. |
| Weighted average versus rate in effect, per employee workweek | `overtime_method` column; WeeklyCalculation groups by workweek already. |
| `weighted_ot_floor_mode`, `excess_cash_fringe_ot_treatment` per line | The resolver already returns both settings from the project (`rate_resolver.rb:110-111`) and `weighted_ot_floor` (`:40-42`); lines store them in CP-1.3a. |
| `ot_basic_rate` under `exclude_up_to_wd_fringe` | `regime_floors` keeps every regime's base, fringe and offset flag, which the formula in SPEC §5.2 step 3 needs. |
| Non-discretionary bonuses and differentials join the regular rate of the workweeks they were earned in | `regular_rate_additions:` argument (§5.1). Today `bonus` is a single amount with no discretionary flag and no workweek (open question O4). |
| OT premium paid as half-time on OT hours; ST basic stays on all hours | Line amounts are already split into `st_basic_amount` and `ot_premium_amount`; the allocation in §6 runs per amount type. |
| Earning rows for the premium | Recommendation: `overtime` rows carrying only the premium (hours = OT hours, rate = premium per OT hour), labelled `"<project code> <classification name> OT premium"`, because ST basic already covers every hour. This differs from today's `overtime` rows, which carry `rate × 1.5` (`hourly_payroll_calculator.rb:52`, `:60`); the consumers that assume 1.5× (`issue_corrective_paycheck_service.rb:511`, `native_proposal.rb:82`) don't run on delegated paychecks. |
| Remove the interim blocker | It lives in one method of `ApprovalGuard`. |

---

## 6. Rounding and penny allocation

SPEC §5.2 step 7, made exact.

**Where it runs.** Inside `WeeklyCalculation`, once per workweek, after every line of that workweek on this paycheck is resolved. Lines from other paychecks in the same workweek are read for hours (OT attribution in CP-1.3b, the blocker in §5.2) but not re-rounded: their cents were fixed when they were calculated.

**Inputs.** Each line's exact amounts with no rounding: `hours × applied_basic_rate` and `hours × applied_cash_fringe_rate` (`RateResolver::Result#unrounded_basic_amount`, `#unrounded_cash_fringe_amount`, `rate_resolver.rb:51-57`), and from CP-1.3b the exact OT premium. All `BigDecimal`; rates have four decimals and hours four, so products have at most eight.

**Algorithm**, run separately for `st_basic`, `cash_fringe` and (CP-1.3b) `ot_premium`:

```text
allocate(lines, exact)                       # exact: line → BigDecimal dollars, all ≥ 0
  total_cents = round_half_up(Σ exact × 100)            # round once, per workweek
  for each line i:
    c_i    = floor(exact_i × 100)                        # floored cents
    r_i    = exact_i × 100 − c_i                         # remainder in [0, 1)
  k = total_cents − Σ c_i                                # cents still to hand out
  candidates = lines with r_i > 0
  sort candidates by r_i descending, then line_index ascending
  give one cent to each of the first k candidates
  amount_i = (c_i + cent_i) / 100
```

Properties, each a unit test:

- `k ≥ 0` and `k ≤` the number of lines with a non-zero remainder. Let `R = Σ r_i`. Then `k = round_half_up(R)`, since `Σ c_i` is a whole number of cents. Each `r_i < 1`, so `R <` (number of non-zero remainders), which keeps `k` within it. A line with a zero remainder never gets a cent.
- `Σ amount_i = total_cents / 100` exactly.
- Deterministic: same lines in the same order give the same cents (invariant 6.2 #6).
- Amounts are never negative: hours are positive (`certified_payroll_time_entries_hours_check`, `schema.rb:603`) and rates are non-negative (`rate_resolver.rb:120`).

**Tie to the paycheck.**

```text
line amounts (cents)  ──Σ per workweek──▶  rounded workweek totals
workweek totals       ──Σ──────────────▶  certified part of gross
earning rows (§4.1)   =  sums of line amounts, so Σ rows = Σ lines exactly
gross_pay             =  Σ certified rows + holiday + PTO + other components (each already in cents)
PayrollEarningsRounding.validate!: Σ taxable rows = gross_pay; gross + non-taxable − deductions = net
```

The existing policy rounds each earning row once (`PayrollEarningsRounding.line_amount`, `payroll_earnings_rounding.rb:11-17`; `wage_earning_amount`, `payroll_calculator.rb:1293-1299`). Certified rows are already whole cents, so `saved_earning_amount` leaves them unchanged and the paycheck records `earnings_rounding: saved_lines_v1` as today (`payroll_calculator.rb:1358-1360`).

**Display.** WH-347 Column 6A shows rates rounded to cents for display only (SPEC §5.2 step 7); that is CP-1.5 and CP-1.6. Lines keep four-decimal rates and allocated cents.

---

## 7. Golden cases for CP-1.3a

Each case below becomes `api/spec/fixtures/certified_payroll/golden/<case>/input.yml` and `expected_paycheck.yml` with an `expected_workings.md`, per BUILD_PLAN §6.3. Figures here are hand-computed. Taxes are not part of these goldens: they come from the existing engine, and the no-change suites cover it.

Shared setup unless a case says otherwise: demo company, weekly pay schedule, workweek Sunday to Saturday in `Pacific/Guam`, one hourly employee "Joaquin Cruz" with `pay_rate` 15.00 and no extra wage rates (as in `api/spec/requests/certified_payroll_hours_spec.rb:42`), `federal_dbra` rule set v1 (`excess_cash_offsets_fringe_allowed: true`, `weekly_ot_threshold_hours: 40`), no fringe plans (`plan_credit` 0), no holiday or PTO hours, worksheet regular and overtime hours 0 (§1.4).

### 7.1 `j2_split_trades_private_ot` (CP-1.3a part)

Setup as in `certified_payroll_hours_spec.rb:26-58`: project `PROJ-A` with one `federal_dbra` layer from 2026-01-01; `GU20260010` Mod 1 effective 2026-05-18; Laborer: Common or General 11.45 + 0.00; Carpenter (Form Work Only) 17.48 + 1.25. Pay period 2026-06-07 to 2026-06-13, pay date 2026-06-19.

Resolution (employee base 15.00):
- Laborer: `B = max(11.45, 15.00) = 15.00`; `C = max(0, 11.45 + 0.00 − 15.00 − 0) = 0`; binding none (no floor equals B, no cash).
- Carpenter: `B = max(17.48, 15.00) = 17.48`; `C = max(0, 17.48 + 1.25 − 17.48 − 0) = 1.25`; binding `federal_dbra`.
- Private: `B = 15.00`, `C = 0`.

| # | Date | Seq | Line | Hours | B | ST basic | C | Cash fringe |
|---|---|---|---|---|---|---|---|---|
| 0 | Mon 06-08 | 1 | Laborer | 8 | 15.00 | 120.00 | 0 | 0.00 |
| 1 | Tue 06-09 | 1 | Laborer | 8 | 15.00 | 120.00 | 0 | 0.00 |
| 2 | Wed 06-10 | 1 (07:00) | Laborer | 4 | 15.00 | 60.00 | 0 | 0.00 |
| 3 | Wed 06-10 | 2 (11:00) | Carpenter | 4 | 17.48 | 69.92 | 1.25 | 5.00 |
| 4 | Thu 06-11 | 1 | Carpenter | 8 | 17.48 | 139.84 | 1.25 | 10.00 |
| 5 | Fri 06-12 | 1 | Carpenter | 4 | 17.48 | 69.92 | 1.25 | 5.00 |
| 6 | Fri 06-12 | 2 | Private | 6 | 15.00 | 90.00 | 0 | 0.00 |
| 7 | Sat 06-13 | 1 | Private | 4 | 15.00 | 60.00 | 0 | 0.00 |
| | | | **Total** | **46** | | **729.68** | | **20.00** |

Every product is exact to the cent, so allocation hands out nothing (`k = 0`).

Earning rows: `regular` "PROJ-A Laborer: Common or General" 20 h @ 15.00 = 300.00; `regular` "PROJ-A Carpenter (Form Work Only)" 16 h @ 17.48 = 279.68; `regular` "Private work" 10 h @ 15.00 = 150.00; `prevailing_wage_cash_fringe` "PROJ-A Carpenter (Form Work Only) cash fringe" 16 h @ 1.25 = 20.00. Gross 749.68. `hours_worked` 46, `overtime_hours` 0.

Approval: **blocked** by the interim rule (46 > 40, covered hours present). CP-1.3b replaces this expectation with the OT figures for each setting combination. The Laborer lines pay the employee's 15.00 base, not the 11.45 WD base, because SPEC §5.1 takes the higher of the two; if JMC pays field work at a different base, see O3.

### 7.2 `cash_fringe_only_no_ot`

Same project and rates. Carpenter 8 h each day Monday 06-08 to Friday 06-12 (5 lines, 40 h).

- Each line: ST `8 × 17.48 = 139.84`; cash `8 × 1.25 = 10.00`.
- Totals: ST `5 × 139.84 = 699.20`; cash `5 × 10.00 = 50.00`; gross 749.20.
- Rows: `regular` "PROJ-A Carpenter (Form Work Only)" 40 h @ 17.48 = 699.20; `prevailing_wage_cash_fringe` "... cash fringe" 40 h @ 1.25 = 50.00.
- Approval: allowed (40 is not over 40). The stub shows the cash fringe as its own line.

### 7.3 `mixed_week_covered_under_40_total_over_40`

Same project. Carpenter 7 h each day Monday to Friday (35 h covered), private 10 h on Saturday 06-13.

- Carpenter: ST `35 × 17.48 = 611.80`; cash `35 × 1.25 = 43.75`.
- Private: `10 × 15.00 = 150.00`.
- Gross `611.80 + 43.75 + 150.00 = 805.55`.
- Approval: **blocked** (45 > 40 and 35 of the hours are covered).

### 7.4 `layered_two_dbra_regimes` (built as DBRA + Ch. 55)

SPEC's check uses two DBRA schedules, `$16 + $0` and `$14 + $3`. One project can't hold two overlapping layers of the same regime (`certified_payroll_project_regimes_no_overlap`, `schema.rb:507`), nor two WD revisions on one layer at once, so the paycheck golden uses a `federal_dbra` layer (16.00 + 0.00) and a `govguam_ch55` layer (14.00 + 3.00). Both rule sets allow excess cash to offset fringe (BUILD_PLAN §4), so the arithmetic is the same. The two-DBRA case stays in the resolver fixture (`api/spec/fixtures/certified_payroll/resolver_cases.yml:2-7`). Rates are synthetic. Employee base 12.00. One line, Monday, 8 h, classification "Electrician".

- `B = max(16.00, 14.00, 12.00) = 16.00`.
- `C = max(0, 16 + 0 − 16 − 0, 14 + 3 − 16 − 0) = max(0, 0, 1) = 1.00`.
- ST `8 × 16.00 = 128.00`; cash `8 × 1.00 = 8.00`; gross 136.00. Binding: `federal_dbra` (sets B) and `govguam_ch55` (sets C).

### 7.5 `j1_layered_regimes`

Project with `federal_dbra` (16.00 + 2.00) and `govguam_5gca_5801` (15.00 + 4.50) layers, as in BUILD_PLAN CP-0.5's acceptance. These are synthetic rates (`GU20260001` has no fringes, RESEARCH §1.7); the case tests the arithmetic. Employee base 18.00. `govguam_5gca_5801` rule set: `excess_cash_offsets_fringe_allowed: false`. One line, 8 h.

- `B = max(16.00, 15.00, 18.00) = 18.00`.
- DBRA (offset allowed): `16 + 2 − 18 − 0 = 0`. 5801 (no offset): `4.50 − 0 = 4.50`. `C = 4.50`.
- ST `8 × 18.00 = 144.00`; cash `8 × 4.50 = 36.00`; gross 180.00. Binding `govguam_5gca_5801`.

### 7.6 `j1_wd_revision_mid_period`

Project `PROJ-B`, `federal_dbra` layer, `GU20260002` Mod 0 effective 2026-01-02 and Mod 1 effective 2026-05-18. Carpenter Mod 1 is 18.03 + 0.00 (RESEARCH §1.7). **The Mod 0 Carpenter rate below (17.50) is a placeholder**, to be replaced with the SAM.gov Mod 0 figure when the fixture is written; the arithmetic shape is what this note fixes. Pay period 2026-05-17 (Sun) to 2026-05-23. Employee base 15.00. Carpenter 8 h on Sunday 05-17 and 8 h each Monday 05-18 to Thursday 05-21 (40 h).

- Sunday resolves Mod 0: `8 × 17.50 = 140.00`.
- Monday to Thursday resolve Mod 1: `32 × 18.03 = 576.96`.
- No fringe, no cash. Gross 716.96.
- Rows: two `regular` rows that would both be "PROJ-B Carpenter", so both get the rate appended: "PROJ-B Carpenter @ 17.50" 8 h = 140.00, then "PROJ-B Carpenter @ 18.03" 32 h = 576.96.
- Lines name different `wage_determination_ids` (Mod 0 on line 0, Mod 1 on lines 1–4). Approval allowed.

### 7.7 `penny_allocation_three_lines` (new)

Synthetic rates chosen to produce remainders: one `federal_dbra` layer, classification rate 15.3333 + 1.1111, employee base 10.00. So `B = 15.3333`, `C = 15.3333 + 1.1111 − 15.3333 − 0 = 1.1111`. Three lines in one workweek: 2.50 h, 3.25 h, 1.75 h (7.50 h).

ST basic:

| Line | Exact | Cents (exact) | Floor | Remainder |
|---|---|---|---|---|
| 0 | 2.50 × 15.3333 = 38.33325 | 3833.325 | 3833 | 0.325 |
| 1 | 3.25 × 15.3333 = 49.833225 | 4983.3225 | 4983 | 0.3225 |
| 2 | 1.75 × 15.3333 = 26.833275 | 2683.3275 | 2683 | 0.3275 |

Exact total 114.99975 → rounded once, half up: 115.00 (11500 cents). Floors sum 11499, so `k = 1`, and the largest remainder (0.3275, line 2) gets it. Result 38.33, 49.83, 26.84 = 115.00. Rounding each line on its own would give 38.33 + 49.83 + 26.83 = 114.99, a cent short of the rounded total; this case pins that difference.

Cash fringe:

| Line | Exact | Cents (exact) | Floor | Remainder |
|---|---|---|---|---|
| 0 | 2.50 × 1.1111 = 2.77775 | 277.775 | 277 | 0.775 |
| 1 | 3.25 × 1.1111 = 3.611075 | 361.1075 | 361 | 0.1075 |
| 2 | 1.75 × 1.1111 = 1.944425 | 194.4425 | 194 | 0.4425 |

Exact total 8.33325 → 8.33 (833 cents). Floors sum 832, `k = 1`, line 0 gets it. Result 2.78, 3.61, 1.94 = 8.33.

Gross 123.33. Rows: `regular` 7.50 h @ 15.3333 = 115.00 and `prevailing_wage_cash_fringe` 7.50 h @ 1.1111 = 8.33. A unit test also runs a tie (three equal remainders) to show ties go to the lowest `line_index`.

### 7.8 Cases from §6.3 that wait for later slices

| Case | Why not in CP-1.3a |
|---|---|
| `two_covered_projects_same_week` (48 h) | Needs OT. In CP-1.3a it only shows the interim block. |
| `nondiscretionary_bonus_in_regular_rate` | Needs the regular rate (CP-1.3b). |
| `j3_no_work_and_final`, `thirty_workers_pagination`, `other_deductions_overflow` | Reports and PDF (CP-1.5, CP-1.6). |
| `corrected_paycheck_void_replace`, `corrected_paycheck_supplemental`, `non_money_revision` | CP-1.8b. CP-1.3a adds a smaller test that a historical recalculation of 7.2 reproduces the same earning rows and leaves the lines untouched. |

---

## 8. Tests CP-1.3a adds

Beyond the goldens above and the concurrency specs in §2.4:

- **No-change guard:** `api/spec/requests/golden_payroll_regression_spec.rb`, `api/spec/parity/*`, `api/spec/services/module_switch_payroll_regression_spec.rb` pass without edits.
- **Delegation table (§1.3):** one example per row, including switch off with entries present (today's output, byte for byte), a salaried employee with entries, and an imported-hours paycheck (refused).
- **Hours rule (§1.4):** worksheet hours zero (passes), equal (passes), different (fails with the message), holiday hours kept, and a single-rate paycheck recalculated after its certified hours changed (passes: the saved hours were the calculator's own).
- **Double pass (§1.6):** the resolver is called once per line per calculation; lines from pass 1 and pass 2 are equal.
- **Recalculating an unchanged paycheck** writes identical lines once (same values and `line_index`; ids may change).
- **Triggers (§3.2, §3.3):** line insert, update and delete refused on approved and committed runs; rate update and delete refused when named by a frozen line and allowed when named only by a calculated run's line; WD `ends_on` close allowed when no frozen line is dated after it and refused otherwise; layer date change refused when it would strand a frozen line; truncate refused.
- **Staleness (§3.4):** rate edited after calculation blocks approval; recalculating clears it; switch turned off after calculation blocks.
- **Historical (§3.5):** context without `certified_payroll` → today's historical code; with it → rows rebuilt from frozen lines, no resolver call, lines unchanged; tampered line → raises; hours correction on a certified paycheck refused.
- **Allocation properties (§6):** generated weeks (seeded) check `Σ line = rounded total`, `0 ≤ k ≤` non-zero remainders, determinism.
- **Interim blocker (§5.2):** 40 h passes, 40.25 h blocks, 45 h with 35 covered blocks, 45 h all private passes, hours split across two non-voided pay periods in one workweek block, a voided run's entries are ignored, another run's non-certified hours in the week block.
- **Consumers (§4.3):** stub line kind, YTD semantic, quarterly packet flags, summary-by-employee unit, liability posting snapshot with and without the new rule.

---

## 9. Open questions and risks

### Open questions

These need a reviewer's or product owner's call. None is a JMC question unless it says so; JMC items point to [QUESTIONS_FOR_JMC.md](QUESTIONS_FOR_JMC.md) and keep the plan's default.

| # | Question | Default in this note | Source |
|---|---|---|---|
| O1 | Does the D2 hours rule (worksheet hours must be zero or equal) fit how JMC will enter hours? | Fail on mismatch. Q12 (how crews record time) and Q8 decide whether manual grid or native clock is the main path. | Q12, Q8 |
| O2 | Should approval-time staleness (D7) also re-check setup that changed and then changed back? | No: it compares values, so a round trip passes. | — |
| O3 | Which base rate applies to a covered line for a worker with several wage rates (for example a shop rate and a lower field rate)? The CP-0.5 fixture uses 11.00 on covered lines and 15.00 on private ones (`resolver_cases.yml:44-66`), which one employee base can't produce. | The primary rate on the work date (D3). A per-line wage-rate choice would be a new entry field. | Q8 (split days) |
| O4 | How are bonuses classified (discretionary or not) and assigned to workweeks for CP-1.3b? | SPEC §5.2 step 4 says non-discretionary joins the regular rate. Proposed CP-1.3b default: every bonus and taxable addition on a covered paycheck is non-discretionary unless staff mark it discretionary with a reason, spread equally over the paycheck's workweeks (29 CFR 778.209). Needs its own review in CP-1.3b. | SR-02 (adjacent) |
| O5 | How does certified OT premium feed W-2 Box 12 TT (qualified overtime)? | Out of CP-1.3a scope; delegated paychecks drop out of the automatic proposal today (§4.3). | CP-1.3b |
| O6 | With the switch off and entries present, warn or stay silent? | Today's path (ground rule) plus a reviewable warning in CP-1.4. | BUILD_PLAN ground rules |
| O7 | Can conformance status change on a rate a frozen line used? | Allowed; CP-2.5 owns the retro process. | CP-2.5 |
| O8 | Should the CEO register get a cash-fringe column? | No change; it is in Gross. | — |
| O9 | Is cash in lieu retirement-eligible compensation for a client's 401(k)? | The rule records `included` because the retirement engine uses gross wages by default; a client plan document may say otherwise. | SR-11 (adjacent) |
| O10 | D5 moves the `PAYROLL_LIFECYCLE_LOCK_KEYS` change from CP-1.4 to CP-1.3a, and D11 creates `ApprovalGuard` in CP-1.3a with two rules. Agree? | Yes; CP-1.4 adds the other blockers to the same guard. | BUILD_PLAN CP-1.4 |

### Risks

| # | Risk | Mitigation |
|---|---|---|
| R1 | A delegated paycheck pays straight time on a week over 40 while CP-1.3b is unmerged. | Interim blocker at approve and commit (§5.2); everything stays demo-only until CP-5.3. |
| R2 | A future `calculate!` caller without the `Company` lock breaks D5. | The rule in §2.1 and a spec over the three known callers; reviewers check new callers. |
| R3 | Rounding per workweek makes a row's amount differ from `hours × rate` by a cent, which a staff member may question on a stub. | Lines keep the working in `trace`; CP-1.6 explains the WH-347 display rule. |
| R4 | The DB triggers read frozen lines by array membership; a bug there would let a used rate change. | GIN indexes, a check constraint tying arrays to `regime_floors`, and trigger specs in §8. |
| R5 | One project can't hold two WD schedules of the same regime at once (`schema.rb:507`, one revision per layer). A contract that incorporates both a Building and a Heavy schedule must be set up as two projects today. | Flag for CP-0.3/0.4 owners; not changed by CP-1.3a. |
| R6 | Until CP-1.4, a salaried employee's certified entries are ignored without a block. | Demo-only; CP-1.4 blocker (BUILD_PLAN decision 5, SR-16). |
| R7 | Test-workspace, training-replay and migration-promotion cloners copy earning rows but not frozen certified lines, so a recalculation in a cloned workspace would rebuild lines from setup that may not exist there. | Certified companies are demo-only; add the line table to those cloners, or refuse delegation in clones, before CP-5.3. |
| R8 | `TimeEntries.replace!` moving to `FOR UPDATE` on the pay period changes CP-1.1's lock mode. | The concurrency specs in §2.4 item 4; the order (Company first) is unchanged. |
| R9 | The new snapshot rule could change liability-posting evidence for companies that never use the module. | The `include_certified_payroll:` flag in §4.2. |

---

## Review

Per BUILD_PLAN §7, this note is reviewed by a GPT reviewer and one reviewer from another family, neither of them Claude (the author's family). A reviewer should recompute every figure in §7 by hand before reading the rest, check each `file:line` citation against `aa67b464c`, and challenge D2, D5, D6 and D8 in particular.
