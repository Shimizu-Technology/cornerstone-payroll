# Certified Payroll — Calculation Design (CP-1.3a, CP-1.3b)

**Status:** Approved by the GPT and Gemini final reviews at revision 6; non-blocking follow-ups folded in revision 7 (review rounds 1–5 resolved; see the tables at the end, the invariant map in §5.5 and the acceptance checklist in §10). Required by [BUILD_PLAN.md](BUILD_PLAN.md) §7 ("Design notes for deep phases") before slice CP-1.3a starts. No code yet.
**Date:** December 14, 2026
**Base:** `origin/main` at `aa67b464c` (CP-0.1 to CP-0.5 and CP-1.1 merged). Code that landed on main later is cited at the commit named beside it (`0827daea4` for `Timekeeping::NativePayApply`, `9e781bc5b` for files that moved since, such as the correction copy loop, the run update action and the timecard and intake controllers).
**Inputs:** [SPEC.md](SPEC.md) §4.2, §5.1–§5.3; [BUILD_PLAN.md](BUILD_PLAN.md) §2, §3 (CP-1.3a, CP-1.3b, CP-1.4), §4, §6; [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md); [QUESTIONS_FOR_JMC.md](QUESTIONS_FOR_JMC.md).

This note says how CP-1.3a plugs the certified calculation into today's paycheck code: where it runs, what it writes, what it locks, how its output stays frozen, how its cents add up, and which existing screens and filings read the new earning category. CP-1.3b (overtime) is covered only as far as CP-1.3a must leave room for it.

Paths are relative to the repo root. `file:line` references are to `aa67b464c`. Where the build plan cites a line that has moved, this note gives the current one.

---

## 0. Decisions in this note

| # | Decision | Section |
|---|---|---|
| D1 | Delegate only when the switch is open and entitled (re-read under lock), the paycheck is hourly, it has certified entries, and the calculation is not historical. Otherwise today's code runs. Salaried and contractor paychecks with certified entries are blocked at approval, not silently ignored. | 1.3, 5.2 |
| D2 | On a delegated paycheck, certified entries are the only source of hours worked. A durable certified-calculated marker on the paycheck makes its regular and overtime hours read-only and forbids ordinary calculation until an explicit, audited Reset (revision 5, replacing per-field ownership). Native clock time and certified entries can't share a paycheck in CP-1.3a. | 1.4 |
| D3 | The employee base rate for a line is the employee's hourly W-2 rate for that work on that date: from the entry's recorded wage rate, else the single active hourly rate, else the calculation fails until staff choose one. A work date on which the employee wasn't paid hourly fails. | 1.5 |
| D4 | The calculator builds lines in memory. A live calculation always syncs (an empty set deletes old lines); a historical one never syncs. | 1.2, 1.7 |
| D5 | Calculation reads the switch without locking it, as loan schedules do; it is safe because every production `calculate!` caller holds the `Company` row `FOR UPDATE`, which a switch turn-off must wait for. `payroll.certified_payroll` joins `PAYROLL_LIFECYCLE_LOCK_KEYS` in CP-1.3a (accepted in review). | 2 |
| D6 | Lines change freely while the run is draft or calculated and are frozen from approval on. WD revisions, rates and regime layers named by a frozen line can't change or be deleted, except the `ends_on` close and a WD document attach. | 3 |
| D7 | Approve and commit rebuild the lines in memory, compare them with the saved ones, and reconcile every certified entry on the run to exactly one line on an included paycheck. | 3.4 |
| D8 | A historical recalculation reads the frozen lines and never calls the resolver. Corrections that change certified inputs are refused until CP-1.8b; void and replace copies certified entries so the replacement stays certified. | 3.5, 3.6 |
| D9 | Frozen lines map to `regular` and `prevailing_wage_cash_fringe` earning rows, one per project, classification and rate, with labels built from frozen names and a deterministic collision fallback. Paid fringe units never count as worked hours. | 4.1 |
| D10 | No cross-paycheck allocation in CP-1.3a (lead decision, round 2): a covered employee-workweek may be paid on only one financially included paycheck (G6). Rounding runs once per workweek inside that paycheck: round the exact total half up, hand out cents from floored amounts by largest remainder, ties by the full ordering key. A cross-paycheck allocator is a later item. | 5.2, 6 |
| D11 | One final money gate, `CertifiedPayroll::FinalGate` (revision 5; it absorbs the round 1–3 `ApprovalGuard`). It runs inside the locks at approve, commit, void, correction-run creation and correction issue, for every employee on the run with certified evidence, and checks freshness, period rules, G5/G6, native exclusion and G7 lineage. It is the safety net; per-path checks are early refusals only. CP-1.4 extends the same gate. | 5.4, 5.5 |
| D12 | Every path that edits an approved, uncommitted run calls `CertifiedPayroll::Lines.release_frozen_lines!` next to `LoanSchedules.release_frozen_lines!`. | 2.1 |
| D13 | Cash in lieu gets a persisted global `PayComponentTaxRule` row; the snapshot builder and the rules screen show it only to companies that use the module, and company overrides still win. | 4.2 |
| D14 | Per-path checks (PATCH dates, controller rescues, native apply, message wording) are **early, friendly refusals**, not the safety net; the marker and FinalGate are. | 5.6 |

---

## 1. Data flow

### 1.1 What happens today

- `PayPeriodsController#run_payroll` (`api/app/controllers/api/v1/admin/pay_periods_controller.rb:393`) runs inside `with_financial_pay_period_lock` (`:31-34`, `:1277-1282`). For each employee it applies submitted worksheet hours to the item in memory (`:524-543`), prepares buckets (`PayrollWageRateInput.prepare_for_recalculation!`, `PayrollTimeAllocationService.call!`, `:634-637`) and calls `payroll_item.calculate!` (`:639-642`). An exception for one employee is collected as that employee's error (`:660-664`), and a run with any error is invalidated (`:692`).
- `PayrollItem#calculate!` (`api/app/models/payroll_item.rb:836-880`) runs in one transaction: builds the calculator with `PayrollCalculator.for` (`:861-866`), calls `calculator.calculate` (`:868`), `save!` (`:874`), then `LoanSchedules::Lines.sync!(self, calculator.loan_schedule_lines)` (`:875`, not `:890` as BUILD_PLAN §1.1 says), then `TimeTracking::SourceEarningsConservation.validate!` (`:876`).
- `HourlyPayrollCalculator#calculate` (`api/app/services/hourly_payroll_calculator.rb:8-24`) calls `calculate_base_gross_for_payroll_fields` (`:10`), which calls `calculate_gross_pay` once with payroll-field entries excluded (`api/app/services/payroll_calculator.rb:270-278`), then calls `calculate_gross_pay` again (`hourly_payroll_calculator.rb:12`), then `record_earnings_breakdown` (`:14`).
- `calculate_gross_pay` (`hourly_payroll_calculator.rb:28-41`) takes the multi-rate path when `wage_rate_hours` is present (`:111-142`) and the single-rate path otherwise (`:101-109`). Both pay overtime at `rate × 1.5` (`:105`, `:127`). Gross is the sum of regular, overtime, holiday, PTO, tips, bonus, custom earnings and service-charge wages (`:39-40`).
- `record_earnings_breakdown` (`:43-99`) clears and rebuilds the `PayrollItemEarning` rows, reading `@multi_rate_entries` for bucket rows (`:46-55`).
- Loan-schedule lines are the pattern to copy: the calculator fills `@loan_schedule_lines` in `calculate_net_pay` (`payroll_calculator.rb:643`, `:951-960`), exposed by `attr_reader :loan_schedule_lines` (`:23`), and skipped when `historical_calculation?` (`:643`).
- `historical_calculation?` is `@calculation_context.present?` (`payroll_calculator.rb:1284-1286`). Only two callers pass a context: `ReplaceCheckService#recompute_with_ytd_excluding_self` (`api/app/services/replace_check_service.rb:333-338`) and `IssueCorrectivePaycheckService` (`api/app/services/issue_corrective_paycheck_service.rb:725-730`). Both call `.calculate` directly, never `calculate!`.

### 1.2 The new path

```text
PayrollItem#calculate!                                   payroll_item.rb:836
  PayrollCalculator.for → HourlyPayrollCalculator        payroll_calculator.rb:25-35
  calculator.calculate                                   hourly_payroll_calculator.rb:8
    calculate_base_gross_for_payroll_fields
      calculate_gross_pay            (pass 1)
        certified_calculation?  ── no ──▶ marker check: refuse if marked (1.4),
          │ yes                           then today's multi-rate / single-rate code;
          │                               live: @certified_lines = []
        calculate_certified_gross_pay
          check worksheet hours (1.4), memoized
          @certified_week ||= CertifiedPayroll::WeeklyCalculation.new(...).call
              entries for (pay_period_id, employee_id), in_day_order
              base rate per entry (1.5)
              each entry → RateResolver.resolve(..., hours:)       rate_resolver.rb:60
              per workweek of this paycheck: round once, allocate cents   (§6)
              → [CertifiedPayroll::Line] (in memory)
          @certified_lines = @certified_week.lines
          @regular_pay  = Σ line.st_basic_amount
          @certified_cash_fringe_pay = Σ line.cash_fringe_amount
          @overtime_pay = Σ line.ot_premium_amount   (0 in CP-1.3a)
          @multi_rate_entries = holiday/PTO-only bucket entries, or nil (4.1)
          @holiday_pay, @pto_pay from worksheet buckets, as today
          payroll_item.hours_worked   = round2(Σ line.regular_hours)   + set marker (1.4)
          payroll_item.overtime_hours = round2(Σ line.overtime_hours)
    calculate_gross_pay              (pass 2: same certified figures, see 1.6)
    record_earnings_breakdown        → regular + prevailing_wage_cash_fringe rows (§4.1)
    ... taxes, deductions, net, YTD, capture_calculation_context! (adds "certified_payroll", §3.5)
  save!
  LoanSchedules::Lines.sync!(...)                        payroll_item.rb:875
  CertifiedPayroll::Lines.sync!(self, calculator.certified_lines) unless calculator.certified_lines.nil?
  TimeTracking::SourceEarningsConservation.validate!     payroll_item.rb:876
```

`CertifiedPayroll::WeeklyCalculation` is a pure service: no writes, no locks, no switch changes. It takes the company, employee, payroll item (for its pay period), the open switch activation, and (from CP-1.3b) the regular-rate additions per workweek. It never reads another paycheck's cents (§6); the guard reads other paychecks' hours (§5.2). It returns lines plus a per-workweek summary that the guard and CP-1.3b use.

`CertifiedPayroll::Line` is a `Struct` like `LoanSchedules::Line` (`api/app/services/loan_schedules/line.rb:7-12`), with a `COMPARED` list (`:13-17`) and `record_attributes` (`:46-48`), so approve and commit can compare a fresh build with the saved row (§3.4).

Gross on a delegated paycheck:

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
| Hourly calculator | The class is `HourlyPayrollCalculator`. | `SalaryPayrollCalculator` and `ContractorPayrollCalculator` never delegate. If such a paycheck has certified entries, `FinalGate` blocks with a plain message (§5.2 rule G4), so the hours are never silently dropped. |
| Switch open for this company | `ModuleSwitch.key_allowed_for_company?(company, CERTIFIED_PAYROLL_KEY)` (`api/app/services/module_switch.rb:169-174`, which also refuses practice copies and non-demo companies) and the newest open `CompanyModuleSwitch` row for the key, read the way `LoanSchedules.activation_for` reads its own (`api/app/services/loan_schedules.rb:153-157`). The row's id goes on every line. | Today's path, unless the paycheck is marked (§1.4), and subject to the certified-correction refusal below. |
| Paycheck has certified entries | `CertifiedPayrollTimeEntry.where(company_id:, pay_period_id: item.pay_period_id, employee_id: item.employee_id).exists?`. One paycheck per `(pay_period_id, employee_id)` is guaranteed by `index_payroll_items_on_pay_period_id_and_employee_id` (`api/db/schema.rb:5679`). | Today's path, unless the paycheck is marked (§1.4). |

**Entitlement under lock.** BUILD_PLAN §1.1 requires every certified write to re-read entitlement under its locks. Every `calculate!` caller already holds `Company` `FOR UPDATE` (§2.1), so when the switch is open and entries exist, the calculation calls `PlatformEntitlements.require_switch!(company, CERTIFIED_PAYROLL_KEY)` (`api/app/services/platform_entitlements.rb:55`, the same call `Setup.with_open_switch!` makes, `setup.rb:48`) before building lines. Not entitled raises `ModuleNotEntitled` as that employee's error; it never falls back to ordinary pay. The same call runs in `FinalGate` at approve and commit (under the lifecycle locks, §2.2), but only when the switch is open **and** the run has certified entries or saved certified lines, so an ordinary run of a company that has lost the add-on isn't blocked. It also runs in the void and correction-run paths before entries are copied (§3.6). Historical recalculation reads frozen evidence without it.

**Switch off.** Behaviour differs by run:

| Run | Calculation | Approve and commit |
|---|---|---|
| Ordinary run (not a correction run) with entries | Today's path; `certified_lines = []` removes old lines; a marked paycheck is refused until Reset (§1.4). | G1 is skipped. Saved lines or a marked paycheck block (F1(b)). Entries with no lines, no marker and no certified snapshot behind them aren't certified evidence while the switch is off (§5.2), so they don't block; staff can discard them (§1.4 step 8); CP-1.4 adds a reviewable warning (O6). **G5 and G6 still run** whenever the employee-workweek has certified evidence (§5.2): with the switch off, nothing else stops an ordinary paycheck from pushing a delegated week over 40 or splitting a covered week. |
| **Certified correction run**: a correction run whose copy source had frozen certified lines for the employee (lineage, §5.2 G7) | Refused for that employee: "This correction replaces a certified paycheck. Turn certified payroll back on to calculate it." An ordinary replacement would lose the cash fringe. | Blocked by G7. |

Cases that refuse instead of falling back, because falling back would pay the wrong amount:

- **Imported source hours.** If the paycheck carries time-tracking source allocations (`import_source` starting `time_tracking:`) or tracks reviewed hours (`PayrollItem#tracks_reviewed_hours?`, `payroll_item.rb:153`, used by `synchronize_mosa_reviewed_hours!`, `:812-827`), the calculation raises "Certified hours can't be combined with imported source hours on one paycheck." `SourceEarningsConservation` compares `regular` and `overtime` rows to the imported allocations (`api/app/services/time_tracking/source_earnings_conservation.rb:126-129`), so a delegated paycheck would fail there anyway, with a less useful message. CP-1.2 and the external-import bridge (`source_type: external_time_tracking`) lift this.
- **Missing or ambiguous rate, missing rule.** `RateResolver` raises `MissingRate`, `AmbiguousRate` or `MissingRule` (`api/app/services/certified_payroll/rate_resolver.rb:7-11`, `:151`, `:166-172`). WeeklyCalculation lets it propagate with the employee, date and classification in the message. `run_payroll` records it as that employee's error and invalidates the run (`pay_periods_controller.rb:662-663`, `:692`). A missing rate therefore stops calculation, earlier than the approval blocker SPEC §5.3 asks for and with the same effect; CP-1.1 already shows it as a warning at entry.
- **Ambiguous employee base rate** (§1.5).

When the switch is off but the paycheck has entries (the switch was turned off after hours were entered), today's path runs, as the ground rule requires (BUILD_PLAN "Switch off means unchanged payroll"). CP-1.4 should add a reviewable `PayrollWageWarnings` warning for this case (O6).

### 1.4 Hours on a certified paycheck: the certified-calculated marker

A paycheck gets hours worked from worksheet buckets (`PayrollItem#wage_rate_hours`, `payroll_item.rb:882-899`) or the scalar `hours_worked` and `overtime_hours`. CP-1.1 entries also carry hours worked, including private lines (`project_id` NULL), so a delegated paycheck has two sources for the same hours. Rounds 2 and 3 tried to track, writer by writer, which hours the calculator had written. The payroll code has too many writers for that to converge (worksheet, single-item create, update and recalculate, intake, import, timecards, native apply, correction copy). So revision 5 replaces it with **one durable marker per paycheck** (lead decision, round 4). The early per-path refusals in §5.6 make the UX friendlier, but safety doesn't depend on them.

**1. The marker.** `payroll_items.certified_calculated_at` (timestamp, null) and `certified_calculated_switch_id` (bigint, null). `calculate_certified_gross_pay` sets both whenever it writes a paycheck, including bucketed paychecks and paychecks whose only non-certified pay is holiday or PTO. Nothing clears it automatically: removing entries, turning the switch off, changing pay type, recalculating, or copying a correction never clears it.

**2. While the marker is set:**
- **No ordinary calculation.** A non-delegated live calculation of the paycheck (switch off, no entries left, pay type changed, entitlement removed) raises `CertifiedPayroll::CalculationError`: "Joaquin Cruz's pay on this payroll was calculated from certified hours. Reset certified pay for Joaquin Cruz before paying ordinary hours." A delegated calculation is allowed and keeps the marker.
- **Hours are read-only.** A model validation on `PayrollItem` refuses a change to `hours_worked`, `overtime_hours`, or the regular or overtime part of any `wage_rate_hours` bucket, unless it happens inside the calculator's `PayrollItem.writing_certified_hours { }` block. It runs on every save path (`save`, `update`, `assign_attributes` + `save`), so it doesn't depend on which controller or service wrote. An unchanged value isn't a change, so a worksheet echo of the displayed hours passes; a different value is refused: "Regular hours for Joaquin Cruz come from certified hours. Change them on the certified hours grid, or reset certified pay." Holiday and PTO hours stay editable. `update_columns` and `update_all` skip validations, so a DB trigger (step 4) backs this up. Both `apply_wage_rate_hours` helpers (`payroll_items_controller.rb:792-799`, `pay_periods_controller.rb:2051-2059`) set `hours_worked` from the bucket sums. On a marked bucketed paycheck (7.17: `hours_worked` 32 from certified lines, bucket regular 0), a holiday edit or an unchanged echo would zero `hours_worked` and trip the validation. So they leave the scalar hours alone when `certified_calculated_at` is set.
- **Correction copy** carries regular and overtime hours of 0 (scalar and bucket) plus the certified entries, never the scalar hours, and doesn't copy the marker (§3.6).
- **Worksheet:** those fields render read-only, labelled "From certified hours".

**3. Reset certified pay.** `CertifiedPayroll::ResetPay.call!(payroll_item:, actor:, reason:)` is the only way to clear the marker. It is an explicit staff action with a required reason, taken under Organization `FOR SHARE` → `Company` → the run (`PayPeriodWorksheetDrafts.with_lock`), on a draft or calculated run; an approved run is released first (D12). It works **whether the switch is open or closed and whether or not the company is entitled** (round 5): it only removes certified pay, never creates it. In one transaction it:
1. writes the `AuditLog` row (`action: "certified_payroll#reset_pay"`, the before values, the reason);
2. deletes the paycheck's earning rows and certified lines;
3. in a single `UPDATE` of the paycheck: sets `hours_worked`, `overtime_hours` and the regular and overtime parts of every bucket to 0; sets `gross_pay` and the computed totals to 0; removes `calculation_context_snapshot["certified_payroll"]`; clears both marker columns;
4. invalidates the run's calculation.

Certified entries are left alone: if entries still exist and the switch is open, the next calculation delegates again and sets the marker again. Staff who want ordinary pay discard the entries (step 8), reset, then enter fresh hours.

**4. DB backstop (round 5).** A `BEFORE UPDATE` trigger on `payroll_items` enforces M2 and M3 whatever the write path (`save`, `update_columns`, `update_all`, raw SQL). For a row whose `OLD.certified_calculated_at` is set:
- **Protected values.** The scalar `hours_worked` and `overtime_hours`, and the **worked part of the buckets**: from `custom_columns_data->'wage_rate_hours'`, each bucket normalized to its identity (`employee_wage_rate_id`, else `source_bucket_key`, else `label`) with `regular_hours` and `overtime_hours` as numeric. The set is sorted by identity, buckets whose worked hours are both 0 are dropped, and OLD is compared with NEW. Adding a bucket with worked hours, removing one, or changing one is a change; changing only `holiday_hours` or `pto_hours` is not.
- **Calculator permission, scoped to one paycheck.** A change to protected values is allowed only when `current_setting('cornerstone.certified_calculation_item', true) = NEW.id::text`. `PayrollItem.writing_certified_hours(item) { }` sets it with `set_config(..., item.id::text, true)` and restores the previous value in `ensure`, so a calculation inside a larger worksheet transaction authorizes only its own paycheck, and only during its own block. The block wraps both `calculator.calculate` and the `save!` in `PayrollItem#calculate!` (`payroll_item.rb:868`, `:874`). Test: two marked paychecks in one outer transaction; calculating the first doesn't let a later raw `UPDATE` change the second.
- **Reset, one authorized transition.** Clearing the marker (`NEW.certified_calculated_at IS NULL`) is allowed, without the calculator permission, only when **all** of these hold:
  - NEW has zero scalar regular and overtime hours, zero worked bucket hours, and zero `gross_pay`;
  - NEW's `calculation_context_snapshot` has no `certified_payroll` key;
  - no `payroll_item_earnings` row and no `payroll_item_certified_lines` row exists for the paycheck;
  - an `audit_logs` row for this paycheck with `action = 'certified_payroll#reset_pay'` was written by the current transaction. A plain `xmin = pg_current_xact_id()::xid` comparison fails when the row was written inside a savepoint (`requires_new: true`), because a subtransaction has its own xid. So the trigger accepts the row's `xmin` when it equals the top-level xid **or** resolves to an in-progress transaction, using the `pg_xact_status` pattern in `api/db/migrate/support/audit_log_append_only_guards.rb:303-311`. `ResetPay` also writes the audit row and runs the `UPDATE` at the same transaction level, so the common case needs no fallback;
  - the paycheck's pay period is uncommitted: status `draft` or `calculated` and `committed_at` NULL, the same rule as the line freeze trigger (`loan_schedule_guards.rb:188-198`, copied for certified lines in §3.2).

  Anything else that clears the marker is refused. The protected-value rule also applies only while the pay period is uncommitted; on a committed run the existing payroll immutability applies and the marker can't be cleared at all.
- Deleting a draft paycheck removes the marker with it. That paycheck has no pay left to leak, and FinalGate (§5.4) then handles any entries left behind.

**5. Worksheet hours versus certified hours (`W`).** On a delegated calculation of an **unmarked** paycheck (its first certified calculation), `W` is the worksheet's regular plus overtime hours, read in memory (bucket sums when `wage_rate_hours` is present, the scalar fields otherwise). `W` must be 0 or equal the certified total. Otherwise: "Certified hours (46.00) don't match the worksheet hours (40.00) for Joaquin Cruz. Fix the certified hours grid or the worksheet, then calculate again." On a **marked** paycheck the worksheet hours are calculator-written by construction (step 2), so they are replaced without comparison. Holiday and PTO hours always come from the worksheet and are paid as today (BUILD_PLAN decision 6, SR-17); they never become certified lines.

**6. Precision boundary.** Entry hours are `numeric(8,4)` (`schema.rb:589`); `payroll_items.hours_worked` and `overtime_hours` are `numeric(8,2)` (`schema.rb:5611`, `:5622`), and earning hours are `numeric(8,2)` (`:5473`). Lines keep four decimals and all money is computed from them. The item's hour fields and earning-row hours are the four-decimal sums rounded once, half up, to two decimals, for display only. The `W` comparison is `W.round(2) == certified_total.round(2)`, both half up.

**7. Native clock time and certified entries don't mix in CP-1.3a.** Reconciling them belongs to the CP-1.2 bridge (O12).
- The calculation refuses a paycheck that has native-clock payroll time (allocations with `ledger_key` `DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY`, as `NativePayApply` writes them, `0827daea4`: `native_pay_apply.rb:513`) **or native lineage**, and also has certified entries.
- **Native lineage comes from the run plus the employee, not the paycheck** (round 5), exactly as G7 lineage does. Deleting and recreating a copied draft paycheck drops both its origin link and the copied native `timekeeping_context_snapshot`. Yet `NativePayApply#live_correction_holder` (`9e781bc5b`: `native_pay_apply.rb:429-447`) still treats the replacement run as holding the original's native days.
- So for a correction run `R`, walk `R`'s source chain back generation by generation through **both** links `live_correction_holder` follows forward (`9e781bc5b`: `native_pay_apply.rb:433-436`): each run's `source_pay_period_id`, and any run whose `superseded_by_id` points at it. Multi-generation chains (void, correct, void again) are then covered. The employee has native lineage on `R` if any generation's paycheck for that employee carried native-clock allocations, or a native `timekeeping_context_snapshot`.
- The same check runs at calculation and in FinalGate F4.
- `NativePayApply#row_problem` refuses early when the run has certified entries for the employee or the paycheck is marked (§5.6).

**8. Discard certified entries (round 5).** With the switch off, certified entries can't be removed through the grid, because `TimeEntries.replace!` needs the open switch (`time_entries.rb:59`). A run that holds entries also can't be deleted, because `has_many :certified_payroll_time_entries, dependent: :restrict_with_error` (`api/app/models/pay_period.rb:84`) and the `on_delete: :restrict` foreign key (`schema.rb:10507`) prevent it. So CP-1.3a adds `CertifiedPayroll::TimeEntries.discard!(pay_period:, employee_ids:, actor:, reason:)`:
- It works **regardless of the switch and entitlement**; it only removes input.
- It takes Organization `FOR SHARE` → `Company` → the run `FOR UPDATE`, deletes the named employees' entries, and writes an `AuditLog` row with the removed entries and the reason. A calculated run is invalidated.
- It runs only on runs the entry trigger allows (draft or calculated, not voided, `certified_payroll_guards.rb:387-397`). Lines on those runs cascade away.
- It leaves paychecks alone, so a marked paycheck still needs `ResetPay`.

After a discard, the run can be calculated ordinarily (once Reset if marked) or deleted. Together with §5.2's switch-off rule (entries on an editable run with no lines, no marker and no snapshot aren't certified evidence while the switch is off), this gives a compliant path to pay wages on time with the switch off: no permanent block. Each path:
- **Unmarked paycheck:** calculate ordinarily now, or discard first.
- **Marked paycheck:** Reset, then pay ordinarily.
- **Certified correction run (G7):** the gate requires certified pay for paid lineage employees, so turn the switch back on, or discard the copied entries and pay those employees as the correction's lineage rule allows.

`claimed_fields` and "Take over" (rounds 2–3) are removed: the marker and Reset cover every case they handled.

### 1.5 Employee base rate per line

The resolver needs `employee_base_rate` (`rate_resolver.rb:64`, `:82`). Paying the primary rate on every line underpays a worker who has an agreed higher field rate: with primary 15.00, field 22.00 and a WD of 17.48 + 1.25, the primary rule pays 18.73 an hour instead of 22.00. D3 (revised in review):

0. **Hourly W-2 on the work date.** `PayrollCalculator.for` picks the calculator from compensation at period end (`payroll_calculator.rb:31`), and `Employee#default_payroll_rate_on` returns the compensation `pay_rate` when the basis isn't hourly (`employee.rb:619-621`), which for a salaried date is the annual salary. A worker moving from a 52,000/yr salary to hourly mid-period, with no wage-rate rows, would have an earlier 8 h entry priced at 52,000 × 8 = 416,000. So before choosing a rate, each entry's work date must have compensation (`Employee#payroll_compensation_on(work_date)`, `employee.rb:611-613`) with `employment_type` `hourly` and an hourly pay basis. Otherwise the calculation raises: "Joaquin Cruz was paid salary on June 8, 2026. Certified hours can only be paid on dates the worker is paid hourly."
1. **Recorded rate for the work.** CP-1.3a adds a nullable `employee_wage_rate_id` to `certified_payroll_time_entries`, with a two-column foreign key `[employee_wage_rate_id, employee_id]` to `employee_wage_rates (id, employee_id)`, which is already unique (`idx_employee_wage_rates_id_employee`, `schema.rb:2939`; the same pattern as `fk_wage_rate_versions_rate_employee`, `:10810`). The rate can't belong to another employee, and the employee's company already matches the entry through the existing tenant keys. When set, the base is that rate's version in effect on the work date (`Employee#wage_rates_on`, `api/app/models/employee.rb:626`). The calculation refuses a selected rate that has no version on the date, is inactive on the date, or has no positive rate ("unpriced").
2. **Unambiguous fallback.** When the entry names none and the employee has exactly one active hourly wage rate on the work date, use it. When the employee has no wage-rate rows, use the hourly compensation pay rate on that date (step 0 already proved it hourly).
3. **Fail closed.** Otherwise the calculation raises: "Choose which pay rate applies to Joaquin Cruz's certified hours on June 8, 2026 (Shop 15.00, Field 22.00)." CP-1.1's entry screen shows the same prompt as a warning.
4. **Every rate is positive, dated and priced (round 3).** Wage-rate versions and compensation rows can hold a zero rate, and the resolver accepts a zero base (`rate_resolver.rb:120` refuses only negatives). So whichever rate steps 1–2 pick (the entry's recorded rate, the single active rate, or the hourly compensation rate) must have a version or row in effect on the work date and a rate above zero. Otherwise: "Joaquin Cruz's pay rate on June 8, 2026 is missing or zero. Set the rate before calculating certified hours." A zero rate is never silently replaced by the WD base.

**Where the new column flows.** The rate choice is an entry field like project and classification, so these change together, and grid and CSV must keep saving identical rows:
- `TimeEntries::Line` (`api/app/services/certified_payroll/time_entries.rb:35-37`), `TimeEntries.grid_lines` (`:117`, the grid's input parser), `Batch#attributes_for_insert` and the audit `summary` (`:106`);
- `HoursImport` headers (`api/app/services/certified_payroll/hours_import.rb:23-26`, a new `pay_rate` header matched by label), for preview and commit;
- `HoursPresenter#entry` (`api/app/services/certified_payroll/hours_presenter.rb:76-84`) for reload, and `HoursPresenter.employees` (`:94`) so the grid can offer each employee's wage rates;
- `HoursPresenter.warnings` (`:120-131`) and the Batch warnings it calls. Today the rate check is cached by project, classification and date and skips private rows. A pay-rate warning is per employee, so its cache key adds the employee and the chosen wage rate, and it runs on private rows too;
- the web grid serializer (`web/src/pages/certified-payroll/hours-grid.ts`) and editor.

Private rows take it too. Tests: grid and CSV parity with the column, reload and save round-trip, audit before and after values.

The base used goes on the line (`employee_base_rate`, plus `employee_wage_rate_id` and how it was chosen in `trace`). The resolver accepts at most four decimal places (`rate_resolver.rb:118-123`); more raises `InvalidInput`, which surfaces as the employee's error. How JMC agrees per-job field rates is Q19 in [QUESTIONS_FOR_JMC.md](QUESTIONS_FOR_JMC.md) (O3).

### 1.6 Why the double `calculate_gross_pay` call is harmless

`calculate_gross_pay` runs twice per calculation: pass 1 inside `calculate_base_gross_for_payroll_fields` with `@exclude_payroll_field_entry_totals = true` (`payroll_calculator.rb:274-277`), pass 2 at `hourly_payroll_calculator.rb:12`. The certified branch stays correct because:

1. **No writes.** WeeklyCalculation and the resolver never write. Lines are saved only after `save!`, by `calculate!` (D4).
2. **One build.** `@certified_week ||= ...` runs the resolver queries once per calculator; pass 2 reuses the result. The §1.4 hours check and the dirty-field reading are memoized with it, so pass 2 never compares against the hours pass 1 just assigned.
3. **Same inputs both passes.** Certified figures depend on entries, setup rows, the base rate and the switch row, none of which change between passes. The only thing pass 1 excludes is payroll-field entry totals (`payroll_calculator.rb:427`, `:432`), which are not certified inputs.
4. **Idempotent assignments.** Setting `hours_worked`, `overtime_hours`, the marker, `@multi_rate_entries` and `@certified_lines` twice gives the same values.

### 1.7 Saving the lines

`CertifiedPayroll::Lines.sync!(payroll_item, lines)` copies `LoanSchedules::Lines.sync!` (`api/app/services/loan_schedules/lines.rb:18-38`):

- Return early when there are no computed lines and none saved.
- Refuse unless the run is `draft` or `calculated` and never committed (`lines.rb:22-26`). D12 makes sure an approved run is released first, so this refusal is a backstop, not a user-facing path.
- Delete the paycheck's lines and insert the new ones in line order (`lines.rb:28-37`), inside the `calculate!` transaction.

`certified_lines` is `[]` on every non-delegated live calculation, so a paycheck that stops being certified loses its old lines; it is `nil` only in a historical recalculation (§3.5).

`PayrollItem` gets `has_many :certified_lines, class_name: "PayrollItemCertifiedLine", dependent: :delete_all`, like `loan_schedule_lines` (`payroll_item.rb:32`). `run_payroll` destroys a paycheck with no activity right after calculating it (`pay_periods_controller.rb:643-650`); a delegated paycheck always has earning rows, so `PayrollItemActivity` (`api/app/services/payroll_item_activity.rb:135`) never classifies it as empty.

---

## 2. Lock order

### 2.1 Every `calculate!` caller

| Caller | Locks held before `calculate!` | Approved-run release (D12) |
|---|---|---|
| `run_payroll`, `pay_periods_controller.rb:639` | `PayPeriodWorksheetDrafts.with_lock` → `ModuleSwitch.with_open_locks(company, [payroll.firm_ops], organization_lock: "FOR SHARE", company_lock: true)` → `pay_period.lock!` (`api/app/services/pay_period_worksheet_drafts.rb:57-61`). `company_lock: true` is `FOR UPDATE` (`module_switch.rb:298`). | Not needed: runs only on draft or calculated runs (`:397-399`). |
| `PayrollItemsController#calculate_with_timekeeping!`, `api/app/controllers/api/v1/admin/payroll_items_controller.rb:448-458` | `with_financial_pay_period_lock` (`:425-426`, the same `PayPeriodWorksheetDrafts.with_lock`); some actions use `PayPeriod#with_financial_lock` (`:436`; `api/app/models/pay_period.rb:487-491`, `Company.lock(true)`). Its rescue lists (`:225`, `:276`) add `CertifiedPayroll::RateResolver::Error` and the new `CertifiedPayroll::CalculationError` (hours, base rate, native-mix and lineage refusals), so they return 422 with the message, not 500. `run_payroll` already collects any `StandardError` per employee (`pay_periods_controller.rb:662-663`). | Beside `LoanSchedules.release_frozen_lines!` at `:449`. |
| `TimecardsController#apply_to_payroll`, `api/app/controllers/api/v1/admin/timecards_controller.rb:178`, `:232` | `PayPeriodWorksheetDrafts.with_lock`. | Beside `:221`. |
| `PayrollImport::ImportService`, `api/app/services/payroll_import/import_service.rb:200`, `:331`, `:436` | `apply!` takes `Company...with_lock` then `pay_period.with_lock` (`:154-155`); `restore_without_hours!` (`:170`) runs under the caller's locks (`:167-168`). | Beside `:183` and inside `release_frozen_lines!` (`:223-225`, called at `:328`, `:395`). |
| `PayrollIntake::ApplyService#apply_values!`, `api/app/services/payroll_intake/apply_service.rb:742` | `PayPeriodWorksheetDrafts.with_lock` (`:61-62`). | Beside `:182` and `:945`. |
| `DemoCompany::Seed#calculate_period!`, `api/app/services/demo_company/seed.rb:473` | `ModuleSwitch.with_open_locks(company, PAYROLL_LIFECYCLE_LOCK_KEYS, organization_lock: "FOR SHARE")` then `period.lock!` (`:439-447`); calculates only draft or calculated runs (`:451`). | Not needed. |
| QA fixtures: `api/lib/payroll_refresh_qa_fixture.rb:70`, `:115`; `api/lib/pay_item_workflow_qa_fixture.rb:125`; spec helpers | No company lock. Dev and test only; they must not target a company with the switch open (R2). | — |

`CertifiedPayroll::Lines.release_frozen_lines!(pay_period, reason:)` copies `LoanSchedules.release_frozen_lines!` (`loan_schedules.rb:132-148`): when the run is approved, uncommitted and editable (`PayPeriod#can_edit?`, `pay_period.rb:509-511`), and the switch is open or the run has certified lines, it invalidates the calculation so lines can be rebuilt. To keep the two from drifting, CP-1.3a wraps both in one `PayrollFrozenLines.release!(pay_period, reason:)` and replaces the six call sites above. Without it, `Lines.sync!` would refuse, and `TimecardsController` would turn that `ArgumentError` into a generic 422.

A switch turn-off locks Organization `FOR SHARE`, then `Company` `FOR KEY SHARE`, then the module-switch family advisory lock (`acquire_family_advisory_locks!`, `module_switch.rb:530`), then the switch row `FOR UPDATE` (`module_switch.rb:516-532`). `FOR KEY SHARE` conflicts with `FOR UPDATE`, so a turn-off waits for any running calculation, and a calculation that starts later sees the switch closed. That is why D5 can read the open activation without locking it, as `LoanSchedules::RunContext#activation` does (`api/app/services/loan_schedules/run_context.rb:34-37`).

Setup writes serialize with calculation the same way: `Setup.with_open_switch!` takes `Company` `FOR NO KEY UPDATE` (`api/app/services/certified_payroll/setup.rb:41-51`), which conflicts with `FOR UPDATE`. That covers project, layer, classification, WD and rate edits and `TimeEntries.replace!` (`api/app/services/certified_payroll/time_entries.rb:58-61`).

**Rule:** any new production path that calls `calculate!` must hold `Company` `FOR UPDATE` first and release frozen lines first if it can touch an approved run. A spec enumerates `calculate!` call sites under `api/app` and fails when a new one appears without being added to the lock spec.

### 2.2 Approve and commit

`PayPeriodLifecycleService#with_financial_pay_period_lock` (`api/app/services/pay_period_lifecycle_service.rb:323-331`) takes `with_open_locks(company, PAYROLL_LIFECYCLE_LOCK_KEYS, organization_lock: "FOR SHARE")`, then `pay_period.lock!`. D5 adds `CERTIFIED_PAYROLL_KEY` (`module_switch.rb:6`) to that list (`module_switch.rb:51-55`) in CP-1.3a. Keys are taken in sorted order (`module_switch.rb:284`, `:309-313`); `payroll.certified_payroll` sorts first. The order becomes Organization `FOR SHARE` → `Company` `FOR UPDATE` → open switch rows `FOR SHARE` (`payroll.certified_payroll`, `payroll.filing_corrections_and_notices`, `payroll.firm_ops`, `payroll.loan_deduction_schedules`) → `PayPeriod` `FOR UPDATE`.

Other users of the list pick up the new row, harmlessly (they lock it `FOR SHARE` and ignore it): `IssueCorrectivePaycheckService#issue!` (`issue_corrective_paycheck_service.rb:209-213`), `AdminOverrideService` (`api/app/services/admin_override_service.rb:37`), `PayrollSourceFreshness` (`api/app/services/payroll_source_freshness.rb:383`, `:452`), `FulfillmentSteps::Initializer` (`api/app/services/fulfillment_steps/initializer.rb:21`), `PayrollFilingEvidenceRecorder` (`api/app/services/payroll_filing_evidence_recorder.rb:44`), `PayrollFilingRecordsController` (`api/app/controllers/api/v1/admin/payroll_filing_records_controller.rb:79`), `TimeTracking::ExactLineCorrectionService` (`api/app/services/time_tracking/exact_line_correction_service.rb:49`) and `DemoCompany::Seed` (`seed.rb:442`).

Specs that pin the list change in the same PR: `api/spec/services/certified_payroll_module_switch_spec.rb:52` (today asserts the key is **not** in the list) and `api/spec/services/fulfillment_steps/generator_spec.rb:145` (exact list), plus `module_switch_spec.rb` and `module_switch_lock_order_concurrency_spec.rb`.

### 2.3 Database triggers

- The line triggers lock the line's pay period `FOR SHARE`, as the loan line trigger does (`api/db/migrate/support/loan_schedule_guards.rb:188-198`). Inside `calculate!` the run is already locked `FOR UPDATE` by the same transaction.
- The setup triggers (§3.3) find referencing frozen lines and lock their pay periods `FOR SHARE ORDER BY id`, so two triggers touching the same runs take them in one order. A setup edit holds `Company` `FOR NO KEY UPDATE` first (`setup.rb:43`) and approve holds `Company` `FOR UPDATE` first, so the two serialize on `Company` before either reaches a pay period. Every path takes `Company` before `PayPeriod`.

### 2.4 What the concurrency tests must prove

Following `api/spec/services/module_switch_lock_order_concurrency_spec.rb`, with two real connections:

1. **Turn-off during each caller in §2.1.** Either the calculation finishes first and its lines carry the activation that was open, or the turn-off commits first and the calculation takes today's path and leaves no lines. Never lines carrying an activation closed before the calculation began.
2. **Turn-off during approve and commit.** No deadlock. If the turn-off wins, approve blocks (§3.4). No half-written lines either way.
3. **Rate edit, rate delete, WD close and layer delete during approve.** If the edit commits first, approve's comparison finds the stale line and blocks. If approve commits first, the DB refuses the edit (§3.3) and the setup service returns 409.
4. **`TimeEntries.replace!` during `run_payroll`.** They serialize on `Company`. A replace that lands after the calculation invalidates the run (§3.2).
5. **Two `run_payroll` calls on one run.** They serialize on the pay period; the final lines equal a single calculation.
6. **Approved-run edit through each D12 path.** The run is released and the lines rebuilt; no `Lines.sync!` refusal reaches the user.
7. **Two paychecks in one covered workweek approved concurrently.** They serialize on `Company`; both are blocked by G6 (§5.2), in either order. No staleness is expected: lines never depend on another paycheck (§6).
8. **A correction service racing an approval** (`ReplaceCheckService#replace!`, `IssueCorrectivePaycheckService#issue!`) in a workweek with certified lines. Both hold `Company` before any pay period, so G5 and G6 see the other's committed result.

---

## 3. Line persistence and immutability

### 3.1 Table

`payroll_item_certified_lines`:

| Column | Type, null | Notes |
|---|---|---|
| `id` | bigint, not null | |
| `company_id`, `pay_period_id`, `payroll_item_id`, `employee_id`, `company_module_switch_id` | bigint, not null | Composite tenant FKs, `on_delete: :restrict` (BUILD_PLAN §1.2). The model deletes lines with their paycheck (`dependent: :delete_all`); the freeze trigger refuses that on approved and committed runs. |
| `time_entry_id` | bigint, not null | `ON DELETE CASCADE` (below). |
| `project_id`, `classification_id`, `employee_wage_rate_id` | bigint, null | Null on private lines without a classification; `employee_wage_rate_id` null when the base came from the compensation pay rate. |
| `project_code`, `classification_code`, `classification_name` | string, null | **Frozen label inputs**, copied at calculation. Project code and classification name stay editable in Setup (`setup.rb:26-33`), so labels and the digest read these columns, never the live rows. |
| `work_date`, `workweek_started_on` | date, not null | |
| `started_at` | datetime, null | |
| `sequence_in_day`, `line_index` | integer, not null | `line_index` is the 0-based position in this paycheck's line order. |
| `hours_worked`, `regular_hours`, `overtime_hours` | numeric(8,4), not null | CHECK `hours_worked > 0`, `regular_hours >= 0`, `overtime_hours >= 0`, `regular_hours + overtime_hours = hours_worked`. |
| `rule_set_versions` | jsonb, not null | regime → version. |
| `regime_floors` | jsonb, not null | Array of `RateResolver::Floor` values (`rate_resolver.rb:16-27`), resolver order. CHECK `jsonb_typeof(regime_floors) = 'array'`. |
| `binding_regime_keys` | text[], not null | |
| `employee_base_rate`, `applied_basic_rate`, `actual_plan_fringe_credit`, `applied_wd_fringe_credit`, `applied_cash_fringe_rate` | numeric(12,4), not null | |
| `h2b_ccpwr_floor_rate`, `parity_floor_rate`, `ot_basic_rate`, `ot_premium_rate` | numeric(12,4), null | Null until CP-4.3 / CP-1.3b. |
| `st_basic_amount`, `cash_fringe_amount`, `ot_premium_amount` | numeric(12,2), not null | After allocation; CHECK `>= 0`. |
| `overtime_method`, `weighted_ot_floor_mode`, `excess_cash_fringe_ot_treatment` | string, null | `overtime_method` null in CP-1.3a. |
| `ccpwr_offsets_fringe` | boolean, not null | Stored now from the resolver result (`rate_resolver.rb:112`), so CP-4.3 needs no backfill. |
| `is_apprentice`, `apprentice_ratio_override_to_journeyworker` | boolean, not null, default false | |
| `apprentice_level` | string, null | |
| `project_regime_ids`, `wage_determination_ids`, `wd_rate_ids` | bigint[], not null | Derived by trigger (below), GIN-indexed. |
| `trace` | jsonb, not null | Resolver trace (`rate_resolver.rb:174-194`), base-rate choice, exact pre-allocation amounts, cents received. |
| `created_at`, `updated_at` | datetime, not null | |

Unique indexes: `(payroll_item_id, line_index)` and `(payroll_item_id, time_entry_id)`.

**Derived id arrays.** PostgreSQL CHECK constraints can't contain subqueries or set-returning functions, so the arrays can't be checked against `regime_floors` by a constraint. Instead a `BEFORE INSERT OR UPDATE` trigger on the line derives them. It first raises `check_violation` when `jsonb_typeof(NEW.regime_floors) IS DISTINCT FROM 'array'` (BEFORE triggers run before CHECK constraints, so `jsonb_array_elements` would otherwise fail with a less useful error on a scalar or object). Then, for each key (`project_regime_id`, `wage_determination_id`, `wd_rate_id`) it collects the non-null values from `jsonb_array_elements(NEW.regime_floors)`, sorts them, removes duplicates and overwrites the column, so the application can't store arrays that disagree with the floors. CCPWR floors carry `nil` WD and rate ids (`rate_resolver.rb:146-161`); those are stripped. A plain CHECK (`array_position(col, NULL) IS NULL` for each array, no subquery) asserts no NULL elements remain.

`time_entry_id` is `ON DELETE CASCADE`: `TimeEntries.replace!` deletes and reinserts entries (`time_entries.rb:70-78`), so restrict would make hours uneditable after any calculation. Cascade can only remove lines of a draft or calculated run, because the entry trigger refuses changes on any other run (`api/db/migrate/support/certified_payroll_guards.rb:387-397`) and the line freeze trigger refuses line deletes there too.

The table goes in `RlsTables::RLS_PROTECTED_TABLES` (`api/lib/rls_tables.rb:11-13`); its trigger functions are registered in `api/lib/database_integrity.rb` beside the existing certified guards (`:81-84`, `:193-196`).

### 3.2 Line freeze

Same shape as `protect_payroll_item_loan_schedule_lines` (`loan_schedule_guards.rb:177-215`): a `BEFORE INSERT OR UPDATE OR DELETE` trigger that locks the run `FOR SHARE` and refuses unless the run is `draft` or `calculated` and `committed_at` is NULL; plus a `BEFORE TRUNCATE` trigger.

- Draft or calculated: lines are rebuilt on every calculation.
- Approved: frozen; `unapprove!` or D12's release moves the run back.
- Committed: permanent. Corrections go through new runs (§3.6) or supplemental paychecks (CP-1.8b).

`TimeEntries.replace!` changes in CP-1.3a: it locks the pay period `FOR UPDATE` instead of `FOR SHARE` (`time_entries.rb:60`) and, when the run is `calculated`, calls `pay_period.invalidate_calculation!(reason: "Certified hours changed after this payroll was calculated.")` (`api/app/models/pay_period.rb:551-563`). Two concurrent replaces holding `FOR SHARE` and both upgrading would deadlock; `FOR UPDATE` from the start avoids that. It doesn't touch paychecks: a marked paycheck whose entries are gone can't be recalculated ordinarily or approved until it is Reset (§1.4, §5.4 F1).

### 3.3 Protecting what frozen lines reference

A line is **frozen** when its run is approved or committed (status not in `draft`/`calculated`, or `committed_at` set). Each rule below looks up frozen lines by GIN array membership and locks their runs `FOR SHARE ORDER BY id`.

| Table | Existing trigger | Added rule |
|---|---|---|
| `certified_payroll_wd_rates` | `protect_certified_payroll_wd_rates` lets deletes through and refuses identity changes (`certified_payroll_guards.rb:267-297`) | Refuse DELETE, and UPDATE of `basic_hourly_rate`, `fringe_hourly_rate`, `is_conformance`, when the id is in a frozen line's `wd_rate_ids`. Conformance status and `conformance_retroactive_from` stay editable for CP-2.5 (O7). |
| `certified_payroll_wage_determinations` | refuses deletes and identity changes and keeps a revision inside its layer (`:211-260`) | When the id is in a frozen line's `wage_determination_ids`, refuse every UPDATE except: (a) `ends_on` NULL → a date, the close CP-0.4 "As built" requires, and only when no frozen line on that revision has `work_date` after the new `ends_on`; (b) the `source_document_*` columns, which `WageDeterminationSetup#attach_document!` sets (`api/app/services/certified_payroll/wage_determination_setup.rb:75-112`; the previous PDF stays in storage per CP-0.4, and CP-1.8a's retention hold covers it). Comparison style as the rule-set close (`:53-56`): `to_jsonb(NEW) - <allowed columns> - 'updated_at'` equals OLD. |
| `certified_payroll_project_regimes` | `protect_certified_payroll_project_regimes` lets DELETE through (`:133-135`); `keep_certified_payroll_regime_wd_coverage` keeps a layer's WDs inside it (`:299-333`) | Refuse DELETE when the id is in any frozen line's `project_regime_ids`. This matters most for `guam_h2b_ccpwr` layers, which have no WD and so no WD foreign key protecting them. Refuse a change to `effective_on` or `ends_on` that would leave a frozen line's `work_date` outside the layer (the CP-0.4 hand-off). |

Lines on draft or calculated runs don't block setup edits: staff can fix a wrong rate before approval, and §3.4 catches the stale line. Rule sets are already append-only (`certified_payroll_guards.rb:44-83`).

**Service handling.** `Setup.persist!` already turns `CheckViolation` into a conflict (`setup.rb:199-206`). `Setup.remove_regime!` rescues only `InvalidForeignKey` (`setup.rb:131-135`); it also rescues `ActiveRecord::CheckViolation` from the new layer DELETE guard and raises `Setup::Conflict` ("This layer was used on an approved payroll, so it can't be removed. Set an end date instead."), returned as 409. `WageDeterminationSetup#destroy_rate!` (`wage_determination_setup.rb:158-169`) calls `destroy!` directly and `import_rates!` (`:180-195`) only rescues `RecordInvalid`; both rescue `ActiveRecord::CheckViolation` and raise `Setup::Conflict` ("This rate was used on an approved payroll and can't be changed. Add a new WD revision instead."), which the controllers already return as 409.

### 3.4 Line checks (inside FinalGate)

The checks below are FinalGate's freshness and reconciliation rules (§5.4 F1). FinalGate defines where they run and in what order; this section defines them.

**Financially included** paycheck, used by G1, G5 and G6: `PayrollItem.financially_reportable` (`api/app/models/payroll_item.rb:180-182`: not reversed, on a pay period that isn't voided) **and** a pay period whose status isn't `retired_history` and that isn't a `parallel_run`. `financially_reportable` alone admits both of those (`api/app/models/pay_period.rb:151`, `:238-239`), and neither pays anyone.

- **G1 Entry reconciliation (switch open).** Every certified entry on the run must match exactly one line with the same `time_entry_id`, `employee_id`, `pay_period_id` and `company_id`, on a financially included paycheck. An entry with no paycheck (employee left off the roster, excluded, or added after the review package) blocks: "Joaquin Cruz has certified hours on this payroll but no paycheck. Add Joaquin Cruz to the payroll and calculate it." Every line must match an entry (the cascade in §3.1 guarantees it on editable runs).
- **G2 Staleness (hourly paychecks only; G4 has already stopped salaried and contractor ones).** With the switch open, for each hourly paycheck with entries, rebuild the lines in memory and compare `COMPARED` fields with the saved rows, as `LoanSchedules::CommitEffects#validate!` does (`api/app/services/loan_schedules/commit_effects.rb:28`). Compared: the canonical payload fields of §3.5. With the switch closed, saved lines are stale (recalculating removes them); entries without lines are not stale (today's path, O6).
- **G3 Message.** "Certified hours, rates or settings changed after this payroll was calculated. Recalculate it, then approve."

Roster: `PayPeriodDefaultRoster` adds employees with certified entries on the run to the default roster of an initial regular run (`api/app/services/pay_period_default_roster.rb:57-61`), and `run_payroll` includes them on recalculation unless staff explicitly removed them (`pay_periods_controller.rb:411-414`); G1 is the backstop (the roster change is an early refusal in the §5.6 sense).

These are hard blocks, not `PayrollReadinessPolicy` items, so no readiness override lifts them (SPEC §5.3).

### 3.5 Historical recalculation

`historical_calculation?` is true only for the two correction services (§1.1). Both recalculate a paycheck on the original pay period: `ReplaceCheckService` works on the original item or a copy (`replace_check_service.rb:299-307`, `:322-341`), and `IssueCorrectivePaycheckService` builds a temporary item with `temp.pay_period = @original_pay_period` (`issue_corrective_paycheck_service.rb:702`) and the original employee.

**Canonical line payload and digest.** `lines_sha256` is the SHA-256 of a JSON array, one object per line in `line_index` order, each object with keys sorted and no whitespace, containing exactly: `line_index`, `time_entry_id`, `employee_id`, `pay_period_id`, `work_date` and `workweek_started_on` (ISO dates), `started_at` (ISO 8601 UTC with microseconds, or null), `sequence_in_day`, `project_id`, `project_code`, `classification_id`, `classification_code`, `classification_name`, `employee_wage_rate_id`, `company_module_switch_id`, the three hour columns (strings, exactly 4 decimals), the rate columns (strings, exactly 4 decimals, null kept as null), the three amounts (strings, exactly 2 decimals), `rule_set_versions` and each element of `regime_floors` (keys sorted, decimals as 4-decimal strings), `binding_regime_keys` (sorted), the three settings, `ccpwr_offsets_fringe`, and the apprentice fields. It never contains the line's own `id`, `created_at`, `updated_at` or `trace`. The same payload is the `COMPARED` set in G2.

**Context.** `capture_calculation_context!` (`payroll_calculator.rb:1327-1361`) adds on a delegated live calculation `"certified_payroll" => { "version" => 1, "company_module_switch_id" => …, "line_count" => n, "lines_sha256" => …, "hours_worked" => "46.00", "overtime_hours" => "0.00" }`. A historical recalculation keeps the context as given (`:1328-1330`).

**Historical branch.** It finds frozen lines by `(company_id, pay_period_id, employee_id)` of the item, ordered by `line_index`, and:

1. Context without `certified_payroll` **and** no lines: today's historical code, unchanged. Pre-module paychecks stay byte-for-byte the same.
2. Context without the key but lines exist, or the key but no lines, or a count or digest mismatch: raise "This paycheck's certified evidence doesn't match its calculation record."
3. Otherwise rebuild `@regular_pay`, `@certified_cash_fringe_pay`, `@overtime_pay`, `hours_worked`, `overtime_hours` and the earning rows (§4.1, frozen labels) from the frozen amounts. No resolver call, no rounding, no allocation.
4. Leave `certified_lines` nil and the marker untouched, so nothing syncs or clears.

**Corrections on a certified paycheck.** Until CP-1.8b defines the certified correction paths, a correction that changes a certified input is refused: "Certified hours and rates are corrected by entering the changed hours on a correction run." Certified inputs are `hours_worked`, `overtime_hours`, `pay_rate` and the regular and overtime parts of `wage_rate_hours`. "Changes" means the submitted value differs from the original, so a full-form submission that echoes unchanged hours (for example a withholding-only edit) passes.

- `ReplaceCheckService` takes `wage_rate_hours` as a top-level corrected input (`REPLACEABLE_INPUT_FIELDS`, `replace_check_service.rb:57-72`), not through `custom_columns_data`. The refusal compares each submitted certified input to the item's value, in `validate_for_preview!` (`:225`) and again in `validate_for_replace!` (`:248`).
- `IssueCorrectivePaycheckService` assumes single-rate evidence in four places, and a certified original (frozen lines present) needs its own branch at each, in both `preview` (`issue_corrective_paycheck_service.rb:180`) and `issue!` (`:206`):
  1. **`:322-326`** refuses any corrected `custom_columns_data` carrying `wage_rate_hours`, even an unchanged echo. Certified branch: allow it when the submitted buckets equal the original's; refuse a change.
  2. **`:327`** calls `verified_single_rate_row` whenever the original has buckets; its checks (`:485-516`) expect plain `regular`/`overtime`/`holiday`/`pto` rows at `rate` and `rate × 1.5`, which a certified paycheck never has. Certified branch: skip it. The frozen lines are the verified evidence, and the historical branch rebuilds from them.
  3. **`:582`** (`effective_inputs`) and **`:709`** (`build_and_calculate_item`) call `single_rate_columns` (`:523-524`), which calls `verified_single_rate_row` again and rewrites the buckets from the scalar inputs. Certified branch: don't call it; the temporary item keeps the original's `custom_columns_data` as copied (`:696`), so verified holiday and PTO buckets survive.
  4. **Holiday and PTO.** On a certified original with buckets, a change to `holiday_hours` or `pto_hours` is refused ("Holiday and PTO hours on this paycheck are in rate buckets; correct them on a correction run"), because rewriting buckets is what step 3 avoids. On a certified original without buckets, the scalar holiday and PTO fields can change; they don't touch lines.

  Prior corrective adjustments carry over as today (`temp.payroll_adjustments`, `:711`). The certified check runs **before** `:322`, so the first message a user sees is the certified one. A withholding-only corrective paycheck on a certified original then works in preview and issue.

### 3.6 Void and replace

`PayPeriodCorrectionService` copies each item of `correction_copy_source(source)` (`pay_period_correction_service.rb:332`, the latest generation in the correction chain, not necessarily the run being voided) into the correction run (`:334-371`). For a copied item whose source item has frozen certified lines:

0. **Preconditions (round 3).** Void and replace are separate operations in the code: `PayPeriodCorrectionService.void!` (`pay_period_correction_service.rb:43`), `create_correction_run!` (`:189`), and `reopen_unpaid!` (`:255-266`), which calls both. Callers include `AdminOverrideService` (`api/app/services/admin_override_service.rb:69`, `:71`) and `PayPeriodsController` (`pay_periods_controller.rb:981`). Each method enforces what it needs, so no route skips a check:
   - **Switch and entitlement.** `void!` of a run with certified evidence, and `create_correction_run!` whose copy source has certified evidence, both refuse unless the switch is open and `PlatformEntitlements.require_switch!` passes: "Turn certified payroll back on to correct this payroll; its certified hours must move to the replacement." `reopen_unpaid!` refuses through them. Voiding is refused too, not only the copy, because a voided certified run with no way to build its replacement would leave the paid wages unreported until someone notices.
   - **Lock order.** All three take Organization `FOR SHARE` before `Company` (today they lock `Company` first, `:48`, `:203`, `:258`). That matches the canonical chain, and `void!` and `create_correction_run!` called inside `reopen_unpaid!` re-take locks the transaction already holds.
   - **Dates.** `create_correction_run!` accepts new start and end dates (`:215-216`). Before creating the run it checks every entry it would copy against the **target** period. If a `work_date` falls outside it, the entry trigger would refuse the insert (`certified_payroll_guards.rb:401-404`), so the service raises `InvalidStateError` first: "Certified hours on June 8, 2026 fall outside the new dates. Keep the original dates or move those hours first."
   - **Weekly pay.** A wider target period can break a covered layer's weekly-pay rule. Example: §7.11 voided with new dates June 7–18 fits the dates but runs 12 days on a `federal_dbra` project. The check that `TimeEntries::Batch#check_weekly_pay` runs (`api/app/services/certified_payroll/time_entries.rb:301-315`) moves into a module function, `TimeEntries.weekly_pay_problems(start_date:, end_date:, project:, work_date:)`, used by both Batch and the copy. A problem raises `InvalidStateError` with Batch's own message before the run is created. The extracted function skips a regime whose `requires_weekly_pay` is in `CertifiedPayrollRuleSet.not_applicable_keys(regime_key)` (`api/app/models/certified_payroll_rule_set.rb:79-81`). `guam_h2b_ccpwr` seeds it as not applicable, because that layer inherits the project's other regimes (BUILD_PLAN §4). Today `Batch#weekly_rule` turns the nil into an error (`time_entries.rb:316-322`), so the extraction fixes entry and F2 alike; copying it verbatim would make F2 reject valid H-2B projects.
   - **G5 and G6 on void.** `void!` evaluates G5 and G6 (§5.2) for every employee with certified evidence in a workweek the voided run overlaps, against the balance **after** the void, under its locks. This catches voiding a negative supplemental, which adds hours back (§5.2).
1. The source item's certified time entries are copied into the correction run as new entries (same employee, work date, ordering fields, project, classification, wage rate, hours, `source_type`, `source_reference_ids`; `entered_by` the correcting user) in the same transaction. The entry trigger allows inserts on the draft correction run.
2. A marked source item's regular and overtime hours (scalar and bucket) are copied as 0, and the marker isn't copied (§1.4). The copy never carries certified scalar hours.
3. The replacement paycheck therefore recalculates through the certified path, with the cash fringe, and staff fix the hours on the correction run's grid. An ordinary replacement that loses the fringe can't happen: G1 also blocks a replacement with entries but no lines.

---

## 4. Earnings categories

### 4.1 From frozen lines to `PayrollItemEarning` rows

`PayrollItemEarning` rows are unique per `(payroll_item_id, category, label)` (`api/db/schema.rb:5480`; validation at `api/app/models/payroll_item_earning.rb:16`). Hours are stored with two decimals (`schema.rb:5473`), rates with six (`:5476`).

| Line field | Earning row | Group key | Base label | Hours | Rate | Amount |
|---|---|---|---|---|---|---|
| `st_basic_amount` | `regular` | project, classification, `applied_basic_rate` | covered: `"<project_code> <classification_name>"`; private: `"Private work"`, or `"Private work – <classification_name>"` when the entry has a classification | round2(Σ `hours_worked`) | `applied_basic_rate` | Σ `st_basic_amount` |
| `cash_fringe_amount` (> 0) | `prevailing_wage_cash_fringe` | project, classification, `applied_cash_fringe_rate` | base label + `" cash fringe"` | round2(Σ `hours_worked`): **paid units, not worked hours** | `applied_cash_fringe_rate` | Σ `cash_fringe_amount` |

**Labels** come from the frozen `project_code` and `classification_name` columns (§3.1). Within one paycheck and category:

1. Use the base label when it is unique.
2. If two groups share a base label, every group in that set gets `" @ <rate>"`, where `<rate>` has at least 2 and at most 4 decimals, with trailing zeros beyond 2 dropped (`17.50`, `17.48`, `15.3333`, `18.00`).
3. If two groups still share a label (same text and rate from different projects or classifications — for example project `A` with classification `B C` and project `A B` with classification `C`, or an archived classification sharing a name with an active one, which `idx_certified_payroll_classifications_active_name` allows, `schema.rb:476`), each gets `" [P<project_id or 0>-C<classification_id or 0>]"` from the frozen ids.

4. Finally, a certified label must not equal **any** other earning row's label on the paycheck, in any category: `QuickbooksPayrollReportData` groups rows by label across categories (`api/app/services/quickbooks_payroll_report_data.rb:131`), so a regular row named like a fringe row (or a custom earning) would merge with it. On a clash the certified row gets the rule 3 suffix.

Groups are emitted in the order of their first line, so labels and row order are deterministic.

**Fringe units versus worked hours.** The fringe row carries the hours it was paid on so the stub reads "40.00 × 1.25". Aggregates of worked hours must skip them: `QuickbooksPayrollReportData#earnings_lines_for` sums earning hours per label (`api/app/services/quickbooks_payroll_report_data.rb:131-140`) and feeds both the QuickBooks-style spreadsheet ("Hours - …" rows, `api/app/controllers/api/v1/admin/reports_controller.rb:4197-4199`) and the summary-by-employee PDF (`api/app/services/payroll_summary_by_employee_pdf_generator.rb:203-210`). The hour sum at `:135` excludes `prevailing_wage_cash_fringe` rows before summing (an `all?` check would still count fringe units in a mixed group), so a 40-hour Carpenter week shows 40 worked hours, not 80. Paycheck totals (`total_hours`) come from item fields and are unaffected.

**`@multi_rate_entries`.** On a delegated paycheck `calculate_certified_gross_pay` sets `@multi_rate_entries` to the worksheet buckets with their regular and overtime parts removed (holiday and PTO only), or `nil` when there are no buckets. The existing loop (`hourly_payroll_calculator.rb:46-55`) then emits only holiday and PTO rows (`build_multi_rate_earning` skips zero amounts, `:155-157`). When `@multi_rate_entries` is `nil` the single-rate branch (`:56-63`) runs with `@regular_pay` and `@overtime_pay` excluded (they are certified), so it emits only holiday and PTO rows. Certified rows are built separately, before tips (`:65`).

Row amounts are sums of allocated cents, so they are exact. A row's amount can differ from `hours × rate` by a cent or two, because rounding is per workweek (§6). `PayrollEarningsRounding.validate!` (`api/app/services/payroll_earnings_rounding.rb:23-35`) then proves `Σ taxable rows = gross_pay` and `gross + non-taxable − deductions = net` on every calculated run, covering invariant 6.2 #5 for the paycheck.

CP-1.3b adds overtime rows (§5.3).

**Note for CP-1.5.** Earning rows group by project, classification and rate only. WH-347 rows must also keep journeyworker versus registered apprentice (and apprentice level) in the grouping key, even when the basic rates coincide; the lines carry `is_apprentice` and `apprentice_level` for that.

### 4.2 New category and tax rule

1. Add `prevailing_wage_cash_fringe` to `PayrollItemEarning::CATEGORIES` (`payroll_item_earning.rb:6`).
2. Do **not** add it to `PayrollEarningsRounding::NON_TAXABLE_CATEGORIES` (`payroll_earnings_rounding.rb:7`). Calculator taxability comes from that list and from gross: anything outside it is in gross, and every tax base starts from gross (§4.3). That is the SR-11 default.
3. **Persisted rule (D13).** SPEC §5.2 step 9 and BUILD_PLAN CP-1.3a require a `PayComponentTaxRule` row, so CP-1.3a seeds a **global** row (`company_id` NULL) by migration: `component_key: "prevailing_wage_cash_fringe"`, `display_name: "Prevailing Wage Cash Fringe"`, `component_kind: "earning"`, `fit_treatment`, `social_security_treatment`, `medicare_treatment`, `additional_medicare_treatment` all `"taxable"`, `swica_treatment: "included"`, `retirement_treatment: "included"` (the retirement engine's default eligible compensation is gross wages, `api/app/services/payroll_retirement_calculation.rb:241-244`; O9), `reimbursement_treatment: "not_applicable"`, `w2_gu_mapping: { "boxes" => ["1", "3", "5"] }`, `form_941_mapping: { "lines" => ["2", "5a", "5c"] }`, `register_presentation: "separate"`, `effective_from: 2026-01-01`, `source_name` citing SR-11 (status open), `version: "2026.1"`. Every presence and inclusion validation in `pay_component_tax_rule.rb:13-24` is met.
4. **Filtering, so other companies see no change.** `PayComponentRuleSnapshotBuilder` merges configured database rules over the defaults (`api/app/services/pay_component_rule_snapshot_builder.rb:158-184`), so a global seed would appear in every company's posting snapshot. The builder gets `include_certified_payroll:`. When false, `configured_rules` drops **global** rows with `component_key = "prevailing_wage_cash_fringe"`; a company's own override row for that key is always kept. The liability posting (`api/app/services/payroll_liability_posting_service.rb:245`) passes true only when the run has a `prevailing_wage_cash_fringe` row. Postings without one store exactly what they store today.
5. **Rules screen.** `PayComponentTaxRulesController#index` (`api/app/controllers/api/v1/admin/pay_component_tax_rules_controller.rb:10-18`) lists `configured` rows and the snapshot. It passes `include_certified_payroll: ModuleSwitch.on?(company, CERTIFIED_PAYROLL_KEY)` (`module_switch.rb:187-189`) to the builder and applies the same global-row filter to `configured`. With the switch on, staff see the rule; with it off, nothing changes.

### 4.3 Every consumer of earning categories

Swept with `rg "payroll_item_earnings|PayrollItemEarning|earnings_breakdown|earnings_in_entry_order|NON_TAXABLE_CATEGORIES"` over `api/app`, `api/lib` and `web/src`, then each hit read for code that branches on `category`. Tax bases were read separately because they start from gross.

**Branches on category, or reads gross for taxes: decision in CP-1.3a**

| Consumer | What it does | Effect of `prevailing_wage_cash_fringe` | CP-1.3a action |
|---|---|---|---|
| Pay stub: `api/app/services/pay_stub_generator.rb:328-334` (`statement_earning_kind`), `:18-24`, `:297`, `:307`, `:357`, `:419-436`. Both rendering paths use it: the PDF stub and `statement_earnings` (`:315-326`), which the employee statement presenter serves. | Maps category to the stub's `kind`; reconstructs missing bonus, tips, service charges | Falls to `kind: "other"`; its own line with its own label | Add `when "prevailing_wage_cash_fringe"` returning that kind. The web reads `kind` as a free string (`web/src/employee/contracts.ts:331`). Stub golden for both paths. |
| YTD breakdown: `api/app/services/payroll_earnings_ytd_breakdown.rb:330-345` (`semantic_for`), `:280-292` (`target_for`) | Known categories, else label regexes (`\bsick\b` → PTO, `\bot\b` → overtime); YTD rows matched by exact label | A classification name could be misread; a `" @ rate"` label starts its own YTD row | Add the category to the explicit list at `:332`. YTD continuity across a mid-week rate change is by label: the suffixed row is a separate YTD line for that year. Accepted and covered by a test. |
| Calculator tax bases: `api/app/services/payroll_calculator.rb:135-146` (`taxable_wages_for_withholding`), `:161-215` (`calculate_taxes`: SS wage-base cap, Additional Medicare threshold) | Start from `gross_pay` | Included in FIT, SS (capped) and Medicare bases | None. Tax integration test (§8). |
| Guam W-2 taxable wages: `api/app/services/w2_gu_taxable_wages.rb:28-40` | FIT, Medicare and SS wages from `gross_pay` less benefits and tips | Included | None. Tested. |
| W-2GU boxes and Form 941-GU: `api/app/services/w2_gu_aggregator.rb:118`, `:301`; `api/app/services/form_941_gu_aggregator.rb:77-109` | Sum payroll-item gross and wage columns | Included through gross | None. Tested through posting and filing. |
| Quarterly packet: `api/app/services/quarterly_compliance_packet_builder.rb:511-525`, `:886-895` | Every category except `non_taxable` and `reimbursement` is withholding, SWICA, SS and Medicare wages | Taxable in every column | None. Tested. |
| W-2 Box 12 TT proposal: `api/app/services/year_end/box12_classifications/native_proposal_inputs.rb:7-13`, `native_proposal.rb:75-83` | Non-ordinary earning → "nonregular pay"; ordinary hourly paychecks need one `regular` and one `overtime` row at `rate × 1.5` | Drops out of the automatic qualified-overtime proposal | None in CP-1.3a (conservative). CP-1.3b decides (O5). |
| QuickBooks report data and summary by employee: `quickbooks_payroll_report_data.rb:129-141`; `payroll_summary_by_employee_pdf_generator.rb:141`, `:203-210`; spreadsheet `reports_controller.rb:4197-4199` | Groups rows by label; sums hours; prints `/hour` for `regular overtime holiday pto` | Own line; fringe hours would inflate worked hours | Hours exclusion in §4.1; add the category to the `/hour` list at `:141`. |
| CEO payroll register: `reports_controller.rb:4043-4054`, row at `:3951-3969` | "Hourly pay" sums `regular` and `overtime` rows | In Gross, not in Hourly pay, like custom earnings | None; noted in the PR (O8). |
| Corrective paycheck: `issue_corrective_paycheck_service.rb:327`, `:485-516`; `api/app/services/corrective_payroll_components.rb:63`, `:86` | Single-rate verification of `regular`/`overtime`/`holiday`/`pto` rows; component ledger keyed by category and label | **Reached** whenever the original has buckets | §3.5: certified check first, skip `verified_single_rate_row` on certified originals. The component ledger copies rows by category and label and needs no change. |
| Time-tracking history review and source conservation: `api/app/services/time_tracking/accountant_paid_category_attribution.rb:117-120`, `historical_rounding_review.rb:112-126`, `history_approval.rb:387`; `source_earnings_conservation.rb:126-129` | Read `regular` and `overtime` rows of time-tracking-imported paychecks | Not reached: §1.3 refuses delegation on imported-hours paychecks | None. |
| `PayrollItem#overtime_pay`, `payroll_item.rb:675-683`; `EmployeeYtdTotal`, `api/app/models/employee_ytd_total.rb:47` | `overtime_hours × pay_rate × 1.5` for hourly items; added to YTD on commit and reversed on void | 0 in CP-1.3a (no certified OT hours) | None in CP-1.3a; CP-1.3b contract in §5.3. |
| `SignedCorrectionEarnings`, `api/app/services/signed_correction_earnings.rb:16` | Any non-`non_taxable` row | Counts as a wage row | None. |
| `PayrollFinalRecordService`, `api/app/services/payroll_final_record_service.rb:89-95` | Item totals (gross, non-taxable, taxes, deductions) | Included through gross | None. |

**Pass category through unchanged: no change needed**

- Admin reports and exports: `reports_controller.rb:2934` (serializes `earnings_breakdown` with `category`), `:3244`, `:4352-4360` (earnings breakdown sheet prints the raw category key), plus `checks_controller.rb`, `pay_stubs_controller.rb`, `pay_periods_controller.rb:1752`, `api/v1/client/pay_periods_controller.rb:151` (preloads).
- Print and statement paths that render through `PayStubGenerator`: `employee_statements.rb`, `employee_statements/presenter.rb`, `employee_pay_statements.rb`, `payroll_preview_pdf.rb`, `check_print_run_generation_service.rb`, `check_print_run_selection_verifier.rb`.
- Amount-only checks: `payroll_item_activity.rb:135`, `earnings_statement_eligibility.rb:25`.
- `PayrollTotalsFingerprint` (`api/app/services/payroll_totals_fingerprint.rb:20-38`): YTD totals don't read the line table.
- Importers and history (they never produce this category): `historical_imports_controller.rb`, `historical_paycheck_adjustments_controller.rb`, `historical_employee_ytd_balance.rb`, `historical_payroll/ledger.rb`, `historical_payroll_filing_source.rb`, `imported_pay_period_query.rb`, `imported_paycheck_fica_evidence.rb`, `imported_payroll_register.rb`, `prior_provider_history/*`, `quickbooks_history/*`, `unified_payroll_reporting.rb:443`, `:464`, `:545`, `year_end/box12_source_evidence.rb`.
- Copiers: `test_workspace/cloner.rb`, `training_replay/cloner.rb`, `migration_promotion/apply.rb`, `demo_company/multi_year_history.rb`, `demo_company/verify_shape_migration.rb` copy rows with their category but not frozen lines (R7).
- Other calculators (`salary_payroll_calculator.rb`, `contractor_payroll_calculator.rb`) build their own categories.
- `wage_rate_department_assignment.rb:16` reads `regular` rows by wage-rate label; certified labels won't match one.
- Web: nothing in `web/src` branches on an earning category.

---

## 5. Bonuses and overtime

### 5.1 Bonuses in CP-1.3a

CP-1.3a computes no overtime premium, so the regular rate is unused and bonuses change nothing on the lines. Bonus, custom earnings, taxable adjustments, payroll-field additions, tips and service charges keep flowing through today's code into gross (`hourly_payroll_calculator.rb:35-40`, `:65-95`), in All Work gross only.

`WeeklyCalculation` takes a `regular_rate_additions:` argument (per workweek, empty in CP-1.3a) and the trace records it, so CP-1.3b changes the caller, not the line format.

### 5.2 Rules FinalGate applies (CP-1.3a)

Lines in CP-1.3a carry `regular_hours = hours_worked`, `overtime_hours = 0`, `ot_premium_amount = 0`. Any week over the threshold is calculated at straight time only, which underpays overtime under FLSA (29 U.S.C. § 207(a)(1)) and Guam law (22 GCA § 3107(a)), **whether or not** any hours are covered. So:

**G4 Pay basis.** A paycheck with certified entries whose calculator isn't hourly (salaried or contractor), or whose entries fall on dates the worker wasn't paid hourly (§1.5 step 0), blocks: "Certified hours are entered for Ana Reyes, who is paid salary. Certified payroll pays hourly workers only for now; remove these hours or change the pay type." (BUILD_PLAN decision 5 and SR-16, applied earlier than CP-1.4.) It runs before G1, so these paychecks never get a "missing line, recalculate" message they can't fix.

**G7 Certified correction lineage (re-specified in round 4).** Lineage comes from the run, not the paycheck. Deleting a draft correction item (`payroll_items_controller.rb:230-254`) and adding the employee back loses `financial_correction_origin_item`, but the copied entries stay. For a correction run `R`, the **lineage set** is recomputed from the run's source link every time. It covers exactly the items the copy took, `correction_copy_source(R.source_pay_period).payroll_items.where(payroll_reversed_at: nil).reportable` (the same scope as the copy loop, `9e781bc5b`: `pay_period_correction_service.rb:393`). `.reportable` drops items with a legacy disposition (`payroll_item.rb:185`). The set is the employees among those items whose item carried frozen certified lines or the marker.
- **Calculation**, switch off or not entitled: refused for every employee in the set (§1.3 table).
- **Approve, commit and correction issue**, switch off or not entitled: every lineage employee who is **paid** on `R` (a financially included paycheck with non-zero gross) must have certified lines. Otherwise block: "Joaquin Cruz's pay on this correction replaces certified pay. Turn certified payroll back on and recalculate Joaquin Cruz."
- Same, switch on: block a lineage employee paid **ordinary worked hours or salary** on `R` without certified lines (round 5: switching a lineage worker to salary must not evade I7). G1 already covers lineage employees whose entries are still on `R`. This check also runs at **correction issue** against the corrected paycheck (§5.4), so a later `ReplaceCheckService` or `IssueCorrectivePaycheckService` can't add ordinary hours to a bonus-only replacement.
- A lineage employee removed from `R` (no paycheck, or zero gross) never blocks the rest of the crew.

**Certified evidence** (one defined term, used in §3.6, §5.2 and §5.4) for an employee on a run, or an employee-workweek `W`, means any of:
- certified entries on a financially included run (not voided, not `retired_history`, not `parallel_run`), calculated or not, **while the switch is open and the company entitled, or on a G7 certified correction run**. With the switch off or unentitled, entries on an editable run that have no lines, no marked paycheck and no certified snapshot behind them are **not** certified evidence (round 5): G4, F2 and F4 skip them, and they count for nothing in G5/G6. That paycheck pays ordinary hours and counts by them. `TimeEntries.discard!` removes such entries (§1.4 step 8);
- frozen certified lines on a financially included paycheck;
- a paycheck carrying the certified-calculated marker (§1.4);
- a `calculation_context_snapshot` with the `certified_payroll` key (§3.5);
- membership in a correction run's lineage set (G7). G5 and G6 run for an employee-workweek **whenever certified evidence exists, whatever the switch state** (round 3): at approve and commit of any run with a paycheck or entries for that employee in `W`, inside `ReplaceCheckService#replace!` (`api/app/services/replace_check_service.rb:135`, which updates the committed item in place) and `IssueCorrectivePaycheckService#commit_supplemental!` (`issue_corrective_paycheck_service.rb:1011-1012`, which commits a supplemental directly), each under the locks it already holds and against the **corrected** balance, and inside `PayPeriodCorrectionService.void!` (§3.6). Switch-off example from review: 35 private delegated hours committed, switch off, then 10 ordinary hours approved in the same week. Without this, the second approval passes at 45 hours.

**Paycheck chains.** A supplemental corrective paycheck (`correction_for_payroll_item_id` set) holds signed deltas: original + supplementals = corrected (BUILD_PLAN §1.4). G5 and G6 add each active supplemental's hours to its original, with their sign, dated by the original's pay period, and count the original and its supplementals as **one** paycheck. A 0-hour, withholding-only supplemental therefore never counts as a second paycheck. **Orphan supplementals (rounds 4–5):** when the original's run has been voided, the original leaves the financially included set, but supplementals on runs that aren't voided stay. Active orphan supplementals of one original are grouped by `correction_for_payroll_item_id`, their hours netted, and the net floored at 0. The group counts as **one** member, dated by the original's pay period. It is never dropped.

**Each paycheck contributes once, by what it actually pays (rounds 4–5).**
- A paycheck that **delegates** (it has certified lines or the marker, or it holds entries on a run where the switch is open and entitled, so F1 forces it to delegate) contributes its certified hours: current entries on editable runs, frozen lines on committed ones. It doesn't also contribute its scalar hours.
- Every other paycheck contributes its **effective ordinary hours** (scalar or bucket regular plus overtime, chain-netted, floored at 0), even if entries sit on its run.
- A run with entries and **no paycheck** contributes the entries only while the switch is open and entitled (they will delegate); otherwise nothing, because nothing is paid.
- **Switch reactivation (final review).** The "entries on a switch-open run" evidence and the "delegates" rule apply only to **uncommitted** runs. A committed run's evidence comes strictly from its frozen lines, its marker or its certified snapshot. An ordinary paycheck committed while the switch was off keeps its retained entries (locked by the entry trigger) but has none of those, so after the switch is turned back on it still counts by its ordinary hours in G5, and its entries don't count as delegated certified hours.

Review example: 35 private delegated hours committed; on another run in that week, 2 certified hours entered, switch turned off before calculating, then 10 ordinary hours calculated. That paycheck counts 10, not 2, so the week is 45 and blocks.

**No negative hours (round 3).** When the employee has certified evidence in a workweek the correction touches, `ReplaceCheckService` and `IssueCorrectivePaycheckService` refuse a correction that leaves a chain's effective regular or overtime hours below zero: "This correction would leave Joaquin Cruz with negative hours on the June 7 payroll. Negative hours can't offset hours worked on another payroll." Negative effective hours elsewhere on the chain are still possible (main reaches −9 in `api/spec/services/issue_corrective_paycheck_service_spec.rb:98-120`). So G5 counts a chain's hours as `max(0, effective)`, and a chain below zero in a week with certified evidence blocks on its own. Negative hours never offset worked hours on another paycheck. Proper support is CP-1.8b's (O13).

**Voiding a supplemental.** Main supports voiding a supplemental run (`issue_corrective_paycheck_service_spec.rb:154-161`). Voiding a −5 supplemental adds 5 hours back to its chain. Review example: 10 ordinary hours corrected to 5, then 35 private delegated hours committed, then the −5 supplemental voided, which would restore 45. `void!` runs G5 and G6 against the post-void balance and refuses with the G5 message.

**G5 Interim overtime blocker.** For each employee-workweek `W` with certified evidence (for an ordinary paycheck, every workweek its pay period overlaps):

1. **Paychecks considered:** chains whose original is a financially included paycheck (§3.4), at any status from draft to committed; orphan supplementals; and financially included runs that hold certified entries for the employee in `W` but have no paycheck yet. Each contributes once (above).
2. **Certified hours in `W`:** current entries on editable runs (draft, calculated, approved, or not yet calculated); frozen line `hours_worked` on committed runs.
3. **Ordinary hours in `W`:** for each chain (or netted orphan-supplemental group) that doesn't delegate (above), including committed paychecks calculated with the switch off and paychecks on runs with switch-off entries, its effective regular plus overtime hours, floored at 0. They can't be placed by date, so the whole amount counts toward every workweek with certified evidence that the chain's pay period overlaps (fail closed).
4. **Threshold:** the lowest `weekly_ot_threshold_hours` among the rule sets of the regimes on the employee's covered lines in `W`, and never above 40, the statutory threshold (29 U.S.C. § 207(a)(1); 22 GCA § 3107(a)). An all-private or no-active-regime week uses 40.
5. **Block** when certified plus ordinary hours in `W` exceed the threshold. Exactly 40 passes. If a rule set ever sets `daily_ot_threshold_hours` (all null today), also block when a day exceeds it.

Message: "Joaquin Cruz worked 46.00 hours in the week of June 7, 2026. Overtime on certified payroll isn't available yet, so this payroll can't be approved."

Because G5 is evaluated from every paycheck in the set and in every correction path, approval order doesn't matter, and a paycheck created after another is committed is still checked.

**G6 One paycheck per covered workweek (lead decision, round 2).** For each employee-workweek `W` with at least one **covered** certified entry (one that resolved to a regime layer) on a financially included run, the **members** are:
- chains (§ above) whose original is a financially included paycheck carrying certified entries for the employee in `W`, or regular or overtime hours on a pay period overlapping `W`;
- orphan supplementals, **grouped by `correction_for_payroll_item_id` and netted** before flooring at 0, each group one member when its net hours are above 0 (round 5);
- financially included runs holding certified entries for the employee in `W` with **no paycheck yet**. `TimeEntries.replace!` saves entries without creating a paycheck, so the sibling may be uncalculated.

There must be exactly one member. Otherwise block, naming the runs: "Joaquin Cruz's week of June 7, 2026 is on two payrolls: June 7–13 (regular) and June 9 (off-cycle). Certified pay can't be split yet; pay the whole week on one payroll. Covered work needs a weekly pay schedule aligned to the workweek." G6 runs wherever G5 runs (approval of any member blocks, first approval included).

- Chains with no hours (bonus-only off-cycle runs, tips-only checks, 0-hour withholding-only supplementals) don't count.
- Void and replace still works: the voided run's paychecks leave the financially included set, so the replacement is the only member. So do reversals (`ReversePaycheckService`, `api/app/services/reverse_paycheck_service.rb:77`, only removes a paycheck, so it needs no G5 or G6 check).
- Private-only delegated weeks are not limited by G6; they are rounded per paycheck and workweek (SPEC §5.2 step 7 exception, §6).

**Where G6 fires in practice**, by pay schedule and its alignment with the company workweek:

| Schedule | Covered weeks | Result |
|---|---|---|
| Weekly, period = workweek (the DBRA and Ch. 55 case: `requires_weekly_pay`) | Each workweek lies inside one period | Never fires, unless an off-cycle or second run adds hours in the same week. |
| Weekly, period offset from the workweek (for example Monday–Sunday periods with a Sunday workweek) | Every workweek straddles two periods | Fires whenever covered hours, or any hours, fall on both sides of the period boundary, which is most weeks. Fix: align the pay period with the workweek. |
| Biweekly aligned to two whole workweeks (allowed for `govguam_5gca_5801`) | Each workweek inside one period | Never fires (§7.12). |
| Semimonthly (1st–15th, 16th–end; allowed for `govguam_5gca_5801`) | Workweeks straddle the 15th and the month end | Fires for any covered week with hours on both sides of a boundary. Covered work on semimonthly pay is effectively unsupported in CP-1.3a. |
| Semimonthly with only private hours | No covered weeks | Never fires; G5 still applies. |

**Computed alignment check (round 3).** The certified `pay_schedule` readiness check is free text today (`module_switch.rb:135-140`, validated as a non-blank string at `:615-625`). CP-1.3a adds a computed check beside it: `CertifiedPayroll::ScheduleAlignment.for(company)` projects the next 6 pay periods from the company's confirmed `CompanyPaySchedule` and reports any period whose start date isn't the company workweek's start day, or whose length isn't a whole number of workweeks.
- **Switch-on dialog:** the result appears as a warning in a new `activation_warnings` list in the switch status payload, beside the existing `required_checks` and `activation_blocker`. The warning lists the misaligned periods and says covered work needs an aligned weekly schedule. It is a warning, not a blocker: a company may run only private-hours weeks for a while.
- **Certified hours page:** the same text shows as a banner.

The cross-paycheck allocator that would lift G6 is open item O11.

### 5.3 What CP-1.3b changes, and the room CP-1.3a leaves

As built: see §11.

| CP-1.3b change | Room left in CP-1.3a |
|---|---|
| Split each line's hours into regular and OT by `(work_date, started_at NULLS LAST, sequence_in_day, pay_period_id, id)` across all non-voided pay periods in the workweek | Lines store all ordering fields; `CertifiedPayrollTimeEntry.in_day_order` already sorts this way (`api/app/models/certified_payroll_time_entry.rb:29-31`). Hour columns and their CHECKs exist. |
| Weighted average versus rate in effect, per employee workweek | `overtime_method` column; WeeklyCalculation already groups by workweek. OT attribution in CP-1.3b reads hours from other paychecks in the week; G6 keeps a covered week's pay on one paycheck until O11. |
| `weighted_ot_floor_mode`, `excess_cash_fringe_ot_treatment` per line | Resolver returns both (`rate_resolver.rb:110-111`) and `weighted_ot_floor` (`:40-42`); lines store them. |
| `ot_basic_rate` under `exclude_up_to_wd_fringe` | `regime_floors` keeps each regime's base, fringe and offset flag (SPEC §5.2 step 3). |
| Regular-rate additions | `regular_rate_additions:` argument. CP-1.3b must record each addition's **earning period** (the workweeks the bonus or differential was earned in) and allocate to those weeks (29 CFR 778.209(a)); equal spreading across weeks or hours is allowed only when the earning period can't be identified (778.209(b)). Today `bonus` is one amount with no discretionary flag and no period (O4). |
| Weighted regular rate | Carried unrounded through premium computation and allocation, rounded only in §6. |
| Premium rows | `overtime` rows carrying only the premium (hours = OT hours, rate = premium per OT hour), labelled `"<label> OT premium"`, because ST basic covers every hour. |
| **OT evidence contract** | `PayrollItem#overtime_pay` computes `overtime_hours × pay_rate × 1.5` for hourly items (`payroll_item.rb:675-683`), and `EmployeeYtdTotal` adds it on commit and reverses it on void (`employee_ytd_total.rb:47`). On a delegated paycheck CP-1.3b makes it return the certified overtime amount from the frozen lines, so add and reverse stay symmetric. CP-1.3a is safe because certified OT hours are 0. |
| Remove the interim blocker | G5 is one method of `FinalGate`. |

### 5.4 `CertifiedPayroll::FinalGate`: the one money gate

Rounds 1–4 kept finding a new write path that skipped a check. The fix is to stop relying on write paths. FinalGate runs at every **money boundary**, the moments pay becomes approved, final, voided or corrected, inside the locks those operations already hold. It checks the state as it is at that moment, however it got there.

**Money boundaries and locks:**

| Boundary | Where | Locks held | Checks |
|---|---|---|---|
| Approve | `PayPeriodLifecycleService#approve!`, after `validate_loan_schedule_lines!` (`pay_period_lifecycle_service.rb:48`) | Lifecycle chain (§2.2) | E, F1–F6 |
| Commit | `PayPeriodLifecycleService#commit!` | Lifecycle chain | E, F1–F6 |
| Void | `PayPeriodCorrectionService.void!` (`pay_period_correction_service.rb:43`), also through `reopen_unpaid!` (`:255`) and `AdminOverrideService` (`admin_override_service.rb:69`, `:71`) | Organization → Company → period (§3.6 step 0) | E (switch rule, §3.6), F3 on the post-void balance |
| Correction run creation | `create_correction_run!` (`:189`), also through `reopen_unpaid!` and `pay_periods_controller.rb:981` | Same | E, F2 against the target dates, F4 on copied lineage |
| Correction issue | `ReplaceCheckService#replace!` (`replace_check_service.rb:135`); `IssueCorrectivePaycheckService#issue!` (`issue_corrective_paycheck_service.rb:206`), before `commit_supplemental!` (`:1011`) | Company → periods, as today, inside the issue transaction | Certified-input refusal (§3.5), F3 on the corrected balance, **F5 and F6 on the corrected paycheck** (round 5) |
| Individual reversal (round 5) | `ReversePaycheckService#call` (`api/app/services/reverse_paycheck_service.rb:24-31`) | Organization `FOR SHARE` (added) → Company → period → item, as §3.6 | E: a paycheck with certified evidence can't be reversed with the switch off or unentitled, the same rule as a whole-run void. Reversal only removes hours, so F3 needs no recheck. |

**Scope.** Every employee on the run (or touched by the correction or reversal) with **certified evidence** (§5.2): entries, lines, the marker, a certified snapshot, or lineage. For F3, that includes every employee with certified evidence in **any workweek the run overlaps**, even when it is on another run (round 5). Employees with none are skipped, so ordinary payroll is unchanged.

**Order** (so each employee gets the most useful message first): E → G4 → F4 → F5 → F2 → F1 → F6 → F3.

- **E Entitlement.** With the switch open and certified evidence on the run, `PlatformEntitlements.require_switch!` under the held locks (§1.3).
- **F1 Freshness and completeness.**
  - (a) **Entries exist and the switch is open and entitled:** rebuild the lines in memory from the current entries, setup, base rates and pay basis (§1.5, G4). They must equal the saved lines on the canonical payload (§3.5); **every** `regular`, `overtime` and `prevailing_wage_cash_fringe` row on the paycheck must be one the rebuilt lines produce, with the same label, hours, rate and amount, and no stray ordinary rows (round 5) (§4.1); and `PayrollEarningsRounding.validate!` must pass (`gross = Σ taxable rows`, net ties). Every entry matches exactly one line on a financially included paycheck (G1). Any difference: "Certified hours, rates or settings changed after this payroll was calculated. Recalculate it, then approve."
  - (b) **Switch off or not entitled:** any paycheck with certified lines or the marker blocks: "Turn certified payroll back on, or reset certified pay for Joaquin Cruz." Entries on an unmarked paycheck with no lines are allowed (today's path, O6).
  - (c) **Marker or certified snapshot but no entries** (entries deleted after calculation): the paycheck must have been Reset (no marker, no certified lines, zero regular and overtime hours). Otherwise: "Joaquin Cruz's certified hours were removed after this paycheck was calculated. Reset certified pay, then enter the hours to pay."
- **F2 Period rules.** Every entry's `work_date` lies within the run's **current** start and end dates. `TimeEntries.weekly_pay_problems` (§3.6) passes for every covered entry, against the run's current dates and the layers in force **now** on the work date. This catches dates edited after entry (PATCH on the run) and a weekly-pay layer added later through `Setup.add_regime!` (`setup.rb:81`). Message: Batch's own weekly-pay text, or "Certified hours on June 8, 2026 fall outside this payroll's dates."
- **F3 G5 and G6** (§5.2) over financially included paycheck chains, orphan supplementals and uncalculated runs with entries. Each paycheck contributes once.
- **F4 Native exclusion.** Refuse when the paycheck has native-clock allocations, or when the employee has **native lineage on the run**, recomputed from the run's source chain plus the employee (§1.4 step 7), never from the paycheck's own links. The correction copy carries scalar hours and the native context without the allocations (`9e781bc5b`: `pay_period_correction_service.rb:393-430`), and deleting and recreating the copied paycheck drops even those, while `NativePayApply` still treats the replacement as holding the original's days (`9e781bc5b`: `native_pay_apply.rb:379-447`). Message: "Joaquin Cruz's paycheck replaces one paid from native clock time. Native and certified hours can't be combined yet." (O12, CP-1.2.)
- **F5 G7 lineage** (§5.2), including the salary rule on switch-on.
- **F6 Minimum wage on resolved lines (round 5).** Every certified line, covered or private, has `applied_basic_rate` at least the effective minimum wage on its work date: the higher of the Guam minimum (`config/guam_minimum_wages.yml`, read by `PayrollWageWarnings.floor_on`, `api/app/services/payroll_wage_warnings.rb:16-17`; 22 GCA § 3105) and the federal minimum (29 U.S.C. § 206(a)(1), 7.25, in a new dated `config/federal_minimum_wages.yml` so it stays data). Certified lines pay hourly laborers and mechanics (G4), whom the white-collar exemptions don't reach (29 CFR 541.3(a)), so CP-1.3a treats every certified line as nonexempt and checks all of them. An unknown Guam **or federal** minimum on the date also blocks (fail closed for both dated sources). Message: "Joaquin Cruz's pay rate 8.00 on June 8, 2026 is below the 9.25 minimum wage. Choose a different pay rate for these hours." The resolver only traces the shortfall (`rate_resolver.rb:177-179`), and `PayrollWageWarnings#rates` (`payroll_wage_warnings.rb:140`) reads the worksheet buckets and the item rate, so neither sees an entry-selected rate today. CP-1.3a also changes `PayrollWageWarnings#minimum_wage_warnings` (`payroll_wage_warnings.rb:87-95`): for a delegated paycheck it reads the line rates (`applied_basic_rate` per line) and checks each against `max(Guam, federal)` **on that line's work date**, instead of the Guam floor at period end (`:89`), so the reviewable warning matches F6 before approval. It keeps excluding copied correction paychecks (`correction_reference` items, `:92`) as today; on those, F6 is the only check and remains the hard blocker.

A block raises `PayPeriodLifecycleService::InvalidTransitionError` (approve, commit) or the service's own error class (`InvalidStateError`, `UnsupportedEmployeeError`), which the existing controllers already return as 422.

### 5.5 Money gate invariants

What FinalGate, the marker and the DB triggers guarantee at every money boundary, whatever path wrote the data:

| # | Invariant | Enforced by |
|---|---|---|
| M1 | A paycheck with the certified-calculated marker is never paid through ordinary calculation. | Calculator refusal (§1.4 step 2); F1(b) at the gate. |
| M2 | A marked paycheck's regular and overtime hours, scalar and bucket, change only through the certified calculator for that paycheck. | Model validation; DB trigger with a per-paycheck permission (§1.4 steps 2 and 4). |
| M3 | Only an audited Reset clears the marker, and only as one transition that leaves zero hours, zero gross, no earning rows, no lines, no certified snapshot, and an audit row in the same transaction. Reset works with the switch off or unentitled. | `ResetPay` + DB trigger (§1.4 steps 3–4). |
| I1 | Approved or final certified pay equals a fresh computation from the current entries, setup, rates and pay basis, and every entry is paid by exactly one line on an included paycheck. | F1(a). |
| I2 | Certified pay never survives the removal of its entries or the switch, except through Reset. | F1(b), F1(c), M1. |
| I3 | Every certified entry lies within its run's current dates, and covered entries meet the weekly-pay rule of every layer now in force. | F2; entry trigger at write time (`certified_payroll_guards.rb:401-404`). |
| I4 | No employee-workweek with certified evidence exceeds the overtime threshold across included paychecks. Each paycheck counts once, by what it actually pays (certified hours only if it delegates). Orphan supplementals are netted per original, and negative hours never offset another paycheck. | F3 (G5) at every boundary, including void and correction issue. |
| I5 | A covered employee-workweek is paid on exactly one included paycheck or uncalculated run. | F3 (G6). |
| I6 | No paycheck mixes native clock time with certified pay, directly or through native lineage on its run (recomputed from the run's source chain). | Calculator refusal (§1.4 step 7); F4. |
| I7 | A correction never pays lineage employees ordinary wages or salary in place of certified pay, at creation, approval, commit or correction issue. | F5; calculation refusal (§1.3). |
| I8 | Lines on approved and committed runs, and the WD revisions, rates and layers they reference, can't change. | DB triggers (§3.2, §3.3). |
| I9 | A historical recalculation reproduces frozen pay without re-resolving, and refuses inconsistent evidence. | Historical branch and digest (§3.5). |
| I10 | Within a paycheck, `Σ lines = round_half_up(exact)` per workweek, `Σ rows = Σ lines`, and gross ties to rows. | §6 allocation; `PayrollEarningsRounding.validate!` inside F1(a). |
| I11 | Cash in lieu is taxable wages everywhere taxes and filings read gross. | Category outside `NON_TAXABLE_CATEGORIES` (§4.2); tax integration test. |
| I12 | Certified money moves only for an entitled company with the switch open; removals (Reset, discard) are always allowed, and voids and reversals of certified pay need the switch. | E, F1(b), §3.6 step 0, §5.4 reversal row. |
| I13 | Every certified line pays at least the effective minimum wage (higher of Guam and federal) on its work date. | F6. |
| I14 | No state leaves wages permanently unpayable: switch-off entries with no certified pay behind them aren't evidence, `TimeEntries.discard!` and `ResetPay` work without the switch, and a run can then be paid ordinarily or deleted. | §5.2 definition, §1.4 steps 3 and 8. |

**Every finding, rounds 1–4, mapped.** "Not money" marks items that change no money boundary (documentation, fixtures, consumers, schema shape); they are resolved where the round tables say.

| Round | Finding | Guaranteed by |
|---|---|---|
| 1 | (a) lifecycle key and first guard | I12, §2.2 (now FinalGate) |
| 1 | (b) two-DBRA golden; (c) Mod 0 rate; (f) Building + Heavy | Not money (fixtures, model constraint R5) |
| 1 | (d) fail on worksheet disagreement | §1.4 step 5 at calculation; I1 |
| 1 | (e) base rate per line | I1 (F1 rebuild re-runs §1.5) |
| 1 | B1 private weeks lose OT | I4 |
| 1 | B2 one-directional cross-paycheck guard | I4, I5 (evaluated for every member at every boundary) |
| 1 | B3 rounding scope | I5, I10 |
| 1 | B4 worksheet-hours provenance | M1–M3 |
| 1 | B5 guard gaps (no paycheck; salaried loop) | I1 (G1), G4 inside F1 |
| 1 | B6 approved-run edits, caller inventory | I8, I1; D12 release as early UX |
| 1 | B7 historical and correction evidence | I9, I8, correction-issue refusal (§3.5) |
| 1 | B8 tax rule and aggregation | I11; aggregation not money |
| 1 | B9 illegal CHECK DDL; N1–N7 | Not money (schema, goldens, consumers, pins) |
| 2 | 1 cross-paycheck rounding | I5, I10 |
| 2 | 2a corrections bypass the over-40 guard | I4 (correction issue boundary) |
| 2 | 2b field-level provenance | M1–M3 |
| 2 | 2c switch-off contradictions | I2, I7 |
| 2 | 2d pay basis by work date | I1 |
| 2 | 2e corrective paycheck single-rate sites | I9, correction-issue refusal |
| 2 | 2f entitlement under lock | I12 |
| 2 | 2g `remove_regime!` | I8 (409 is UX) |
| 2 | Entry pay-rate column; QuickBooks grouping; jsonb guard; plan consistency | I1 (rate), otherwise not money |
| 2 | Correction run dates and copy source | I3, I7 |
| 3 | 1 voiding a negative supplemental | I4 (void boundary) |
| 3 | 2 switch-off bypass of G5 | I4 (switch-independent) |
| 3 | 3 uncalculated sibling | I5 |
| 3 | 4 G7 lineage | I7 |
| 3 | 5 echo rule | M2 (unchanged values pass, changes refused) |
| 3 | 6 native vs certified | I6 |
| 3 | 7 zero fallback rate | I1 |
| 3 | 8 weekly pay on copy | I3 |
| 3 | Alignment warning; private-week exception; entry-rate wiring; entitlement scope and lock order; controller rescues; CP-1.5 apprentice key | §5.6 UX; I10 exception (SPEC); I12; not money |
| 4 | GPT 1 deleting the last entry leaves payable gross | M1, I2 (F1(c)) |
| 4 | GPT 2 / Gemini B1 bucketed ghost hours | M1, M2 (marker set on bucketed paychecks) |
| 4 | GPT 3 stale worksheet echo after entries cleared | M1, M2, I2 |
| 4 | GPT 4 orphan supplementals | I4, I5 |
| 4 | GPT 5 native lineage through a correction | I6 (F4) |
| 4 | GPT 6 / Gemini B3 PATCH dates; regime added later | I3 (F2) |
| 4 | GPT 7 `create` rescue | Not money (§5.6) |
| 4 | Gemini B2 G7 re-specification | I7 |
| 4 | Legacy-disposition scope; double count on uncalculated paychecks | I7; I4 (each paycheck once) |
| 4 | Gemini N1 `claimed_fields` order | Moot: `claimed_fields` removed |
| 4 | Gemini N2 native apply with no item; N3 term; refusal messages | §5.6 UX; §5.2 definition |
| 5 | GPT B1 switch-off entries counted instead of paid hours | I4 (count by what is paid) |
| 5 | Gemini B1 switch-off deadlock (entries undeletable, run undeletable) | I14 |
| 5 | GPT B2 / B3, Gemini N3 bucket hours, transaction-wide permission, Reset transition, `save!` wrap, snapshot | M2, M3 |
| 5 | GPT B4 / Gemini B2 F5 at correction issue; salary evasion | I7 |
| 5 | GPT B5 / Gemini N5a native lineage through delete and recreate | I6 |
| 5 | GPT B6 individual reversal | I12 |
| 5 | GPT B7 minimum wage on resolved lines | I13 |
| 5 | Non-blocking: §7.10 Reset; `apply_wage_rate_hours`; H-2B weekly-pay skip; orphan grouping; F3 scope and F1(a) all rows | M2 (helper), I3 (skip), I4, I1; §7.10 not money |

### 5.6 Early refusals (defence in depth, not the safety net)

These catch common mistakes where they happen, with a clear message. Removing any of them would make the UX worse, never pay wrong money, because FinalGate and the marker hold.

- **Run date edits.** `PayPeriodsController#update` (`9e781bc5b`: `pay_periods_controller.rb:225-262`) refuses a date change that would leave an entry outside the run or break weekly pay for a covered entry, with 422 and the F2 message.
- **Controller rescues.** `PayrollItemsController#create` (`payroll_items_controller.rb:72-118`, rescue at `:118`), `update` (`:123-225`, rescue at `:225`) and `recalculate` (`:262-276`, rescue at `:276`) add `CertifiedPayroll::RateResolver::Error` and `CertifiedPayroll::CalculationError` to their rescue lists and return 422 with the message. `run_payroll` doesn't return 422 per employee: it returns its normal results payload with each employee's message in `results.errors`, and invalidates the run (`pay_periods_controller.rb:660-664`, `:692`). The note no longer promises 422 there.
- **Messages in source applies.** `TimecardsController#apply_to_payroll` (`9e781bc5b`: `timecards_controller.rb:249-251`) and `PayrollIntakeImportsController` (`9e781bc5b`: `payroll_intake_imports_controller.rb:130-132`) rescue `CertifiedPayroll::CalculationError` (and the resolver errors) **before** their generic `StandardError` branch, and show its message instead of "Failed to apply timecard" or "We couldn't apply this payroll import".
- **Native apply.** `NativePayApply#row_problem` (`0827daea4`: `native_pay_apply.rb:328`) looks up `CertifiedPayrollTimeEntry` by `(pay_period_id, employee_id)` even when the item is nil, and refuses when entries exist or the paycheck is marked.
- **Roster.** Employees with certified entries join the default roster (§3.4).
- **Approved-run release** (D12) so a recalculation never meets the line freeze.
- **Schedule alignment warning** at switch-on and on the hours page (§5.2).
- **Worksheet read-only fields** for marked paychecks (§1.4 step 2), and both `apply_wage_rate_hours` helpers leave scalar hours alone on marked paychecks.
- **Minimum-wage warning**: `PayrollWageWarnings#rates` reads delegated line rates (F6).
- **Discard certified entries** (§1.4 step 8) and **Reset certified pay** are offered on the hours page and the paycheck when the switch is off, so staff see the way out.


---

## 6. Rounding and penny allocation

SPEC §5.2 step 7 rounds once **per workweek**. Revision 2 tried to do that across paychecks by keeping the cents on frozen sibling lines fixed and allocating the rest. Review round 2 showed it fails: the proof assumed the surviving fixed lines had been rounded as a set, and voiding or unapproving a sibling breaks that. One case is a void-and-replace that needs `k = −1`; another needs `k = +1` with no line left to receive it (in 10,000 remainder pairs, 1,225 needed a negative `k` and 1,275 a positive `k` with no recipient). It also let approval order, not SPEC's largest-remainder rule, decide which paycheck got a shared cent. Clamping `k` would overpay.

**CP-1.3a rule (D10, lead decision).** There is no cross-paycheck allocation. G6 (§5.2) guarantees that every covered workweek is paid on exactly one financially included paycheck, so "per workweek" and "per workweek inside this paycheck" are the same thing. Lines never depend on another paycheck's cents, and committed lines are never revisited.

**Approved exception: private-only split weeks.** A private-only delegated workweek split across paychecks (G6 doesn't apply) is rounded per paycheck and workweek, as today's payroll rounds; it appears on no certified report. Example: 1 h at 10.005 on each of two paychecks pays 10.01 + 10.01 = 20.02, where one weekly rounding would pay 20.01. SPEC §5.2 step 7 records this exception.

**Where it runs.** Inside `WeeklyCalculation`, once per workweek of the paycheck, after every line of that workweek is resolved.

**Inputs.** Each line's exact amounts with no rounding: `hours × applied_basic_rate` and `hours × applied_cash_fringe_rate` (`RateResolver::Result#unrounded_basic_amount`, `#unrounded_cash_fringe_amount`, `rate_resolver.rb:51-57`), and from CP-1.3b the exact OT premium. All `BigDecimal`; four-decimal rates times four-decimal hours give at most eight decimals.

**Algorithm**, run per workweek and separately for `st_basic`, `cash_fringe` and (CP-1.3b) `ot_premium`:

```text
allocate(lines, exact)                       # exact: line → BigDecimal dollars, all ≥ 0
  total_cents = round_half_up(Σ exact × 100)            # round once, per workweek
  for each line i:
    c_i = floor(exact_i × 100)                           # floored cents
    r_i = exact_i × 100 − c_i                            # remainder in [0, 1)
  k = total_cents − Σ c_i
  candidates = lines with r_i > 0
  sort by r_i descending, then the full ordering key ascending:
       (work_date, started_at NULLS LAST, sequence_in_day, pay_period_id, time_entry_id)
  give one cent to each of the first k candidates
  amount_i = (c_i + cent_i) / 100
```

This is SPEC §5.2 step 7 as written: floored cents, then the largest remainders, ties by line order (the ordering key), never a cent to a zero remainder.

**Properties** (each a unit test). Let `R = Σ r_i` and `n` the number of lines with `r_i > 0`.

- `k = round_half_up(R)`, because `Σ c_i` is a whole number of cents. Each `r_i < 1`, so `R < n`, and therefore `0 ≤ k ≤ n`. When `n = 0`, `R = 0` and `k = 0`.
- `Σ amount_i = total_cents / 100` exactly.
- Deterministic: the same lines give the same cents (invariant 6.2 #6), whatever order the paychecks around it are approved in.
- Never negative: hours are positive (`schema.rb:603`) and rates are non-negative (`rate_resolver.rb:120`).

**Tie to the paycheck.**

```text
line amounts (cents) ──Σ per workweek──▶ rounded workweek totals
earning rows (§4.1)  = sums of line amounts, so Σ rows = Σ lines exactly
gross_pay            = Σ certified rows + holiday + PTO + other components (each in cents)
PayrollEarningsRounding.validate!: Σ taxable rows = gross_pay; gross + non-taxable − deductions = net
```

The existing policy rounds each earning row once (`PayrollEarningsRounding.line_amount`, `payroll_earnings_rounding.rb:11-17`; `wage_earning_amount`, `payroll_calculator.rb:1293-1299`). Certified rows are already whole cents, so `saved_earning_amount` leaves them unchanged and the paycheck records `earnings_rounding: saved_lines_v1` as today (`payroll_calculator.rb:1358-1360`).

**Display.** WH-347 Column 6A shows rates rounded to cents for display only (SPEC §5.2 step 7); that is CP-1.5 and CP-1.6.

---

## 7. Golden cases for CP-1.3a

Each case becomes `api/spec/fixtures/certified_payroll/golden/<case>/input.yml` and `expected_paycheck.yml` with an `expected_workings.md` (BUILD_PLAN §6.3). Figures are hand-computed. Round 1: both reviewers recomputed the seven original cases and matched (7.7 corrected since). Round 2: both recomputed all thirteen and matched; 7.10 is replaced and 7.11 is new in revision 3. Rounds 3 and 4: both matched all fourteen. Revision 5 adds 7.16–7.20 for the marker and FinalGate. Revision 6 adds 7.21 (minimum wage). Taxes are not part of these goldens (the existing engine and the §8 tax integration test cover them).

Shared setup unless a case says otherwise: demo company, weekly pay schedule, workweek Sunday to Saturday in `Pacific/Guam`, one hourly employee "Joaquin Cruz" with `pay_rate` 15.00 and a single wage rate (so §1.5 step 2 applies; as in `api/spec/requests/certified_payroll_hours_spec.rb:42`), `federal_dbra` rule set v1 (`excess_cash_offsets_fringe_allowed: true`, `weekly_ot_threshold_hours: 40`), no fringe plans, no holiday or PTO hours, worksheet regular and overtime hours 0.

### 7.1 `j2_split_trades_private_ot` (CP-1.3a part)

Setup as in `certified_payroll_hours_spec.rb:26-58`: project `PROJ-A` with one `federal_dbra` layer from 2026-01-01; `GU20260010` Mod 1 effective 2026-05-18; Laborer: Common or General 11.45 + 0.00; Carpenter (Form Work Only) 17.48 + 1.25. Pay period 2026-06-07 to 2026-06-13, pay date 2026-06-19.

Resolution (employee base 15.00):
- Laborer: `B = max(11.45, 15.00) = 15.00`; `C = max(0, 11.45 + 0.00 − 15.00 − 0) = 0`; binding none.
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

Every product is exact to the cent (`k = 0`). Rows: `regular` "PROJ-A Laborer: Common or General" 20 h @ 15.00 = 300.00; `regular` "PROJ-A Carpenter (Form Work Only)" 16 h @ 17.48 = 279.68; `regular` "Private work" 10 h @ 15.00 = 150.00; `prevailing_wage_cash_fringe` "PROJ-A Carpenter (Form Work Only) cash fringe" 16 units @ 1.25 = 20.00. Gross 749.68. `hours_worked` 46.00, `overtime_hours` 0.00. Worked-hour aggregates show 46, not 62.

Approval: **blocked** by G5 (46 > 40). CP-1.3b replaces this expectation with the OT figures for each setting combination.

### 7.2 `cash_fringe_only_no_ot`

Same project and rates. Carpenter 8 h each day Monday 06-08 to Friday 06-12 (5 lines, 40 h).

- Each line: ST `8 × 17.48 = 139.84`; cash `8 × 1.25 = 10.00`.
- Totals: ST `5 × 139.84 = 699.20`; cash `5 × 10.00 = 50.00`; gross 749.20.
- Rows: `regular` "PROJ-A Carpenter (Form Work Only)" 40 h @ 17.48 = 699.20; `prevailing_wage_cash_fringe` "… cash fringe" 40 units @ 1.25 = 50.00. The QuickBooks-style "Hours" rows show 40.
- Approval: allowed (40 is not over 40). The stub shows the cash fringe as its own line.

### 7.3 `mixed_week_covered_under_40_total_over_40`

Same project. Carpenter 7 h each day Monday to Friday (35 h covered), private 10 h on Saturday 06-13.

- Carpenter: ST `35 × 17.48 = 611.80`; cash `35 × 1.25 = 43.75`. Private: `10 × 15.00 = 150.00`. Gross `805.55`.
- Approval: **blocked** (45 > 40).

### 7.4 `private_week_over_40` (replaces "45 h all private passes")

No project. Private 9 h Monday to Friday (45 h). `B = 15.00`, `C = 0`.

- ST `45 × 15.00 = 675.00`; gross 675.00. Lawful pay with overtime would be `40 × 15.00 + 5 × 22.50 = 712.50`, which is why it must not be approved.
- Approval: **blocked** by G5 with threshold 40 (no covered regime).

### 7.5 `layered_dbra_and_ch55_offset` (was `layered_two_dbra_regimes`)

Named for what it builds. One project can't hold two overlapping layers of the same regime (`certified_payroll_project_regimes_no_overlap`, `schema.rb:507`), nor two WD revisions on one layer at once, so it uses a `federal_dbra` layer (16.00 + 0.00) and a `govguam_ch55` layer (14.00 + 3.00); both allow offset (BUILD_PLAN §4), so the arithmetic matches SPEC's two-DBRA check. The two-DBRA resolver test stays as is (`api/spec/fixtures/certified_payroll/resolver_cases.yml:2-7`). Synthetic rates. Employee base 12.00. One line, Monday, 8 h, classification "Electrician".

- `B = max(16.00, 14.00, 12.00) = 16.00`; `C = max(0, 16 + 0 − 16, 14 + 3 − 16) = 1.00`.
- ST `128.00`; cash `8.00`; gross 136.00. Binding `federal_dbra` (sets B) and `govguam_ch55` (sets C).

### 7.6 `j1_layered_regimes`

`federal_dbra` (16.00 + 2.00) and `govguam_5gca_5801` (15.00 + 4.50) layers, as in BUILD_PLAN CP-0.5's acceptance; synthetic rates (`GU20260001` lists no fringes, RESEARCH §1.7). Employee base 18.00. `govguam_5gca_5801` rule set: no offset. One line, 8 h.

- `B = 18.00`. DBRA: `16 + 2 − 18 = 0`. 5801: `4.50`. `C = 4.50`.
- ST `144.00`; cash `36.00`; gross 180.00. Binding `govguam_5gca_5801`.

### 7.7 `j1_wd_revision_mid_period`

Project `PROJ-B`, `federal_dbra` layer, `GU20260002` Mod 0 effective 2026-01-02 and Mod 1 effective 2026-05-18. Both modifications list Carpenter at 18.03 + 0.00 (SAM.gov, confirmed in review). Pay period 2026-05-17 (Sun) to 2026-05-23. Employee base 15.00. Carpenter 8 h on Sunday 05-17 and 8 h each Monday 05-18 to Thursday 05-21 (40 h).

- Sunday: `8 × 18.03 = 144.24`. Monday to Thursday: `32 × 18.03 = 576.96`. Gross **721.20**.
- One `regular` row "PROJ-B Carpenter" 40 h @ 18.03 = 721.20, because both modifications give the same rate.
- **Revision attribution is asserted on the lines, not the rows:** line 0 has `wage_determination_ids = [Mod 0 id]` and `regime_floors[0].modification_number = "0"`; lines 1–4 carry Mod 1. Approval allowed.

### 7.8 `synthetic_wd_rate_change_mid_week` (two-rate grouping)

Same as 7.7 but with a **synthetic** Mod 0 Carpenter rate of 17.50 (the real one is 18.03), to exercise grouping and labels.

- Sunday `8 × 17.50 = 140.00`; Monday to Thursday `32 × 18.03 = 576.96`; gross 716.96.
- Two groups share the base label, so both get the rate (label rule 2): "PROJ-B Carpenter @ 17.50" 8 h = 140.00 and "PROJ-B Carpenter @ 18.03" 32 h = 576.96.

### 7.9 `penny_allocation_three_lines`

Synthetic rates chosen to produce remainders: one `federal_dbra` layer, classification rate 15.3333 + 1.1111, employee base 10.00. `B = 15.3333`, `C = 15.3333 + 1.1111 − 15.3333 = 1.1111`. Three lines in one workweek: 2.50 h, 3.25 h, 1.75 h.

| Line | ST exact | Cents | Floor | Rem. | Cash exact | Cents | Floor | Rem. |
|---|---|---|---|---|---|---|---|---|
| 0 | 38.33325 | 3833.325 | 3833 | 0.325 | 2.77775 | 277.775 | 277 | 0.775 |
| 1 | 49.833225 | 4983.3225 | 4983 | 0.3225 | 3.611075 | 361.1075 | 361 | 0.1075 |
| 2 | 26.833275 | 2683.3275 | 2683 | 0.3275 | 1.944425 | 194.4425 | 194 | 0.4425 |

- ST: exact 114.99975 → 115.00; floors 114.99; `k = 1` → line 2. Result 38.33, 49.83, 26.84 = 115.00 (per-line rounding would give 114.99).
- Cash: exact 8.33325 → 8.33; floors 8.32; `k = 1` → line 0. Result 2.78, 3.61, 1.94 = 8.33.
- Gross 123.33. A unit test also runs three equal remainders to show ties go by the ordering key.

### 7.10 `split_covered_week_blocked` (replaces `two_paychecks_same_workweek_rounding`)

Same project and rates as 7.1. Run A, the regular weekly run (2026-06-07 to 06-13): Carpenter 8 h Monday 06-08. Run B, an off-cycle run with dates covering 06-09: Carpenter 8 h Tuesday 06-09.

- Each paycheck alone calculates: ST `8 × 17.48 = 139.84`, cash `8 × 1.25 = 10.00`, gross 149.84.
- Approval: **both blocked by G6**, in either order, whether the other run is draft, calculated or committed: the week of June 7 has covered entries on two financially included paychecks.
- Fix: delete Tuesday's entry from B and enter it on A. B's paycheck was calculated, so it is marked: **Reset certified pay** on B's paycheck (or delete that draft paycheck), otherwise F1(c) still blocks B. A then has two lines, ST 279.68, cash 20.00, gross 299.68, and approves; B approves with no certified evidence left.
- **Uncalculated sibling (round 3):** Tuesday's entry saved on run B through the grid, B never calculated, so there is no paycheck on B. Approving A **blocks**, because B counts as a member through its entries.
- Variants (tests): B with no certified entries but 4 ordinary regular hours blocks; B with a bonus and no hours passes; B reversed (`payroll_reversed_at`) passes; a 0-hour withholding-only supplemental on A doesn't count as a second paycheck.

### 7.11 `void_and_replace_single_paycheck`

Commit 7.2 on run A (40 h Carpenter: ST 699.20, cash 50.00, gross 749.20). Void A with `PayPeriodCorrectionService` keeping the original dates.

- The correction run A′ gets the five copied entries; A′'s paycheck has `hours_worked` 0 and no marker (§1.4, §3.6 step 2).
- Recalculating A′ delegates and produces the same five lines and amounts: ST 699.20, cash 50.00, gross 749.20, with `hours_worked` 40.00 written by the calculator.
- G6: A's paycheck is on a voided run, so it leaves the financially included set; A′ is the only member, and approval passes.
- Variant: new dates 2026-06-09 to 06-13 are refused by `create_correction_run!` before the run is created, because the Monday 06-08 entry falls outside them (§3.6 step 0).
- Variant: new dates 2026-06-07 to 06-18 contain every entry but run 12 days on a `federal_dbra` project, so `create_correction_run!` refuses with the weekly-pay message (§3.6 step 0).
- Variant: with the switch off, `void!` is refused, and so are `create_correction_run!` and `reopen_unpaid!` (§3.6 step 0). If the switch is turned off after the correction run exists, calculation is refused (§1.3) and approval is blocked by G7.
- Variant: on A′, delete Joaquin Cruz's paycheck and add him back. Calculating with the switch on rebuilds the lines; with it off, calculation is refused; approving without a certified paycheck for him is blocked by G7 lineage.

### 7.12 `govguam_5801_biweekly_two_workweeks`

Project with a `govguam_5gca_5801` layer (`requires_weekly_pay: false`, no offset), biweekly pay period 2026-06-07 to 2026-06-20. Classification rate 15.3333 + 1.1111, employee base 10.00. `B = 15.3333`; `C = 1.1111 − 0 = 1.1111`. One line of 2.5 h in each workweek (Monday 06-08 and Monday 06-15).

- Week 1: ST 38.33325 → 38.33; cash 2.77775 → 2.78. Week 2: the same.
- Paycheck: ST 76.66, cash 5.56, gross 82.22. Rounding the paycheck as one total would give ST 76.67; each week is rounded on its own.

### 7.13 `holiday_on_covered_week`

Same project and rates as 7.1. Carpenter 8 h Monday to Thursday (32 h), private 8 h Friday, worksheet holiday hours 8 (single-rate paycheck, `holiday_hours` 8, `pay_rate` 15.00).

- Carpenter ST `32 × 17.48 = 559.36`; cash `32 × 1.25 = 40.00`. Private `8 × 15.00 = 120.00`. Holiday `8 × 15.00 = 120.00` through today's holiday branch, with no fringe.
- Gross `559.36 + 40.00 + 120.00 + 120.00 = 839.36`. Hours worked 40 (holiday hours are not hours worked, SR-17), so approval is allowed.
- Rows: the two certified `regular` rows, the fringe row, and `holiday` "Holiday Pay" 8 h @ 15.00 = 120.00.

### 7.14 `partial_excess_cash_offset`

Same project, Carpenter 17.48 + 1.25, employee base **18.00**. One line, 8 h.

- `B = max(17.48, 18.00) = 18.00`. 29 CFR 5.31 offset: `C = max(0, 17.48 + 1.25 − 18.00 − 0) = 0.73`.
- ST `8 × 18.00 = 144.00`; cash `8 × 0.73 = 5.84`; gross 149.84. Binding `federal_dbra` (sets C).

### 7.15 Cases that wait for later slices

| Case | Why not in CP-1.3a |
|---|---|
| `two_covered_projects_same_week` (48 h) | Needs OT; in CP-1.3a it only shows the G5 block. |
| A covered workweek paid across two paychecks | Needs the cross-paycheck allocator (O11); in CP-1.3a G6 blocks it (7.10). |
| `nondiscretionary_bonus_in_regular_rate` | Needs the regular rate (CP-1.3b). |
| `j3_no_work_and_final`, `thirty_workers_pagination`, `other_deductions_overflow` | Reports and PDF (CP-1.5, CP-1.6). A covered week with zero hours has no entries and no lines; it reaches CP-1.5 as a No Work report. |
| `corrected_paycheck_void_replace`, `corrected_paycheck_supplemental`, `non_money_revision` | CP-1.8b. CP-1.3a tests that a historical recalculation of 7.2 reproduces the same rows without touching lines; void and replace is golden 7.11. |

### 7.16 `delete_last_entry_blocked_until_reset` (marker)

Calculate 7.2 (40 h Carpenter: ST 699.20, cash 50.00, gross 749.20). The paycheck is marked; `hours_worked` 40.00 is calculator-written.

- Delete all five entries on the grid. `TimeEntries.replace!` invalidates the run's calculation and leaves the paycheck's hours and marker alone.
- Recalculating: no entries, so the paycheck isn't delegated, and it is marked, so the ordinary calculation is refused ("Reset certified pay for Joaquin Cruz…"). The 40 calculator-written hours are never paid at 15.00 (which would have been 600.00).
- Approving the run as last calculated is blocked by F1(c), and F1(a) can't pass either.
- A worksheet save that changes `hours_worked` to 38 is refused by the model validation; one that echoes 40 unchanged passes and changes nothing.
- **Reset certified pay** with a reason: hours, earning rows, gross and lines go to 0 and the marker clears, with an `AuditLog` row. Staff enter 40 worksheet hours; the ordinary calculation pays `40 × 15.00 = 600.00`; approval passes (no certified evidence left except the Reset paycheck, which F1(c) accepts).

### 7.17 `bucketed_holiday_only_certified` (marker on a bucketed paycheck)

Same project and rates as 7.1. The paycheck has one worksheet bucket, "Field" at 15.00, with regular 0, overtime 0 and holiday 8. Certified entries: Carpenter 8 h Monday to Thursday (32 h).

- Lines: ST `32 × 17.48 = 559.36`; cash `32 × 1.25 = 40.00`. Holiday from the bucket: `8 × 15.00 = 120.00`. Gross `559.36 + 40.00 + 120.00 = 719.36`. `hours_worked` 32.00. The paycheck is **marked** even though its only other pay comes from a bucket.
- Turn the switch off and recalculate: refused by the marker. The bucket's regular hours stay 0; changing them to 32 is refused by the validation, so no ghost hours can be paid through the multi-rate path.
- Approve with the switch off: blocked by F1(b).

### 7.18 `patch_dates_blocked_at_gate` (F2)

Calculate 7.2 on run 2026-06-07 to 06-13.
- Change the run's dates to 06-09 to 06-15. The early refusal (§5.6) returns 422. If the change lands by another path, approval is blocked by F2 because the 06-08 entry is outside the run.
- Change the dates to 06-07 to 06-20 instead: every entry is inside, but the run is 14 days on a `federal_dbra` project, so approval is blocked by F2 with the weekly-pay message.
- Regime added later: take 7.12's project (only a `govguam_5gca_5801` layer, which allows the biweekly run) and calculate it. Then add a `govguam_ch55` layer from 2026-06-01 through `Setup.add_regime!`. Ch. 55 requires weekly pay, so F2 now finds the 14-day run invalid for those entries and blocks approval. The entries were valid when entered; the gate checks the layers in force now.

### 7.19 `orphan_supplemental_counted` (F3)

- **Run R1** (regular, week of June 7): ordinary paycheck, 2 h. A supplemental corrective paycheck S adds +8 h (corrected total 10), committed on its own run. Then R1 is voided, so the original leaves the financially included set and S remains.
- **Run R2** (same workweek, certified): 35 h private delegated.
- G5 at R2's approval counts S as its own member with 8 h, giving `35 + 8 = 43 > 40`: **blocked**. Dropping S would have shown 35 and passed.

### 7.20 `native_lineage_correction_refused` (F4)

Run R1 paid Joaquin Cruz 40 h from native clock time (`NativePayApply`, allocations with the native ledger key). Void R1 and create the correction run R1′; the copy carries scalar hours and the native `timekeeping_context_snapshot`, without allocations.
- Entering certified hours for Joaquin Cruz on R1′ and calculating: the calculation refuses the native lineage (§1.4 step 7). Approving R1′ with those entries is blocked by F4: "Joaquin Cruz's paycheck replaces one paid from native clock time. Native and certified hours can't be combined yet."
- Without certified entries, R1′ is an ordinary correction and approves as today.
- **Delete and recreate (round 5):** delete Joaquin Cruz's copied draft paycheck on R1′ and add him back, so there is no origin link and no copied snapshot. Native lineage is recomputed from R1′'s source chain, so calculation with certified entries is still refused, and F4 still blocks.

### 7.21 `entry_rate_below_minimum_wage` (F6)

Employee with a primary wage rate of 15.00 and a recorded secondary rate "Helper" of 8.00. Forty private hours (no project), Monday to Friday 8 h, each entry naming "Helper".

- §1.5 accepts the rate (recorded, dated, positive). Lines: `B = 8.00`, ST `40 × 8.00 = 320.00`, gross 320.00.
- Approval: **blocked** by F6: 8.00 is below the 9.25 Guam minimum (higher than the federal 7.25) on every work date. Lawful minimum pay would be `40 × 9.25 = 370.00`, 50.00 more.
- `PayrollWageWarnings` lists the same shortfall before approval.
- Covered variant: the same 8.00 rate on PROJ-A Laborer (WD 11.45) resolves `B = 11.45`, which passes.

---

## 8. Tests CP-1.3a adds

Beyond the goldens and the concurrency specs in §2.4. §10 is the acceptance checklist; every row there must map to one of these specs.

- **No-change guard:** `api/spec/requests/golden_payroll_regression_spec.rb`, `api/spec/parity/*` and `api/spec/services/module_switch_payroll_regression_spec.rb` pass without edits.
- **Delegation and entitlement (§1.3):**
  - one example per row of the delegation table, including switch off with entries (today's output) and an imported-hours paycheck (refused);
  - switch open but entitlement removed: refused at calculation, approve, commit and void-and-replace, while a historical recalculation still reads frozen lines;
  - a certified correction run with the switch off: calculation and approval refused (G7).
- **Marker (§1.4):**
  - first certified calculation: worksheet hours zero, equal, different (fails), with a pending in-memory edit counting;
  - the marker is set on single-rate, bucketed (7.17) and holiday-only paychecks;
  - a marked paycheck: ordinary calculation refused after entries are deleted (7.16), after switch-off, after a pay-type change and after entitlement removal;
  - the hours validation refuses a changed regular or overtime value on every save path (`run_payroll`, `PayrollItemsController#create`, `#update`, intake, import, timecard) and accepts an unchanged echo; holiday and PTO stay editable;
  - the DB trigger refuses `update_columns` changes to marked hours and refuses clearing the marker outside `ResetPay`;
  - `ResetPay`: zeros hours, rows, gross and lines, clears the marker, writes `AuditLog`, invalidates the run, requires a reason, refuses a committed run;
  - correction copy of a marked paycheck carries 0 hours and the entries, never the marker;
  - native time: a paycheck with native-clock allocations and certified entries can't be calculated (§1.4 step 7);
  - 4-decimal hours (7.1234 h → item 7.12, line exact, comparison at 2 decimals).
- **Base rate (§1.5):**
  - recorded wage rate on the entry; single active rate;
  - two rates and no choice (fails with the prompt);
  - primary 15.00, field 22.00, WD 17.48 + 1.25 with the field rate chosen pays 22.00;
  - a selected rate that is inactive, has no version on the date, or is zero (each refused); another employee's rate (refused by the two-column FK); a zero sole active rate and a zero hourly compensation rate (each refused, never replaced by the WD base);
  - salary-to-hourly mid-period with no wage-rate rows: the salaried-date entry fails instead of being priced at 416,000;
  - entry pay-rate column: grid and CSV parity, preview and commit, reload round-trip, audit before and after values, private rows.
- **Double pass (§1.6):** resolver called once per line; pass 1 and pass 2 lines equal.
- **Recalculating an unchanged paycheck** writes identical lines once (same canonical payload).
- **Schema and triggers (§3.1–§3.3):**
  - derived arrays overwrite application values and strip CCPWR nulls; a non-array `regime_floors` is refused by the trigger and by the CHECK; NULL-element CHECK; hour CHECKs; unique indexes;
  - line freeze on approved and committed runs;
  - rate update and delete refused when frozen, allowed when only calculated;
  - WD close allowed when no frozen line is later, refused otherwise; WD document attach allowed after approval;
  - layer delete refused when frozen (including an H-2B layer with no WD); layer date change refused when it would strand a frozen line;
  - `destroy_rate!`, `import_rates!` and `remove_regime!` return 409, not 500;
  - truncate refused.
- **D12 release (§2.1):** each of the six call sites on an approved run releases the run and rebuilds lines; a lint spec catches a new `calculate!` caller.
- **FinalGate (§3.4, §5.2):**
  - check order: a salaried paycheck with entries gets the G4 message, not a missing-line one;
  - G1: entries but no paycheck (blocked), excluded employee with entries (blocked), roster includes certified employees, and G1 skipped with the switch off;
  - G2: rate edited after calculation (blocked; recalculating clears it); switch off after calculation (blocked); switch off with entries and no lines (not stale);
  - G5: 40 h passes, 40.25 h blocks, 45 h with 35 covered blocks, **45 h all private blocks**; private-only week split across two runs both ways; entries on an uncalculated run count; a voided run's and a reversed paycheck's hours ignored; a `retired_history` and a `parallel_run` run ignored; a supplemental delta added with its sign;
  - **G5 with the switch off**: 35 private delegated hours committed, switch off, a 10-hour ordinary paycheck in the same week (blocked at approve and commit);
  - **G5 in corrections**: 35 certified committed plus a 5-hour ordinary paycheck, then `ReplaceCheckService` to 10 (refused), and `IssueCorrectivePaycheckService` adding a +5 delta (refused), each under its own locks;
  - **negative hours**: a correction leaving a chain below zero in a week with certified evidence (refused); 10 ordinary hours corrected to 5, 35 private delegated hours committed, then `void!` of the −5 supplemental (refused with the G5 message);
  - G6: the 7.10 cases and variants, including the uncalculated sibling, in both approval orders and with the other run committed; a correction that would add hours to an ordinary paycheck in a covered week (refused); void and replace (7.11, passes); G6 with the switch off;
  - G7: the 7.11 lineage variants; entitlement re-read skipped on an ordinary run of an unentitled company (approves) and applied on a run with certified entries (blocks);
  - `PayrollItemsController` returns 422 for resolver and calculation refusals.
- **FinalGate (§5.4):**
  - each boundary in the table runs its checks, under its locks;
  - employees with no certified evidence are skipped, so ordinary runs are unchanged (no-change suites);
  - F1(a) blocks after a rate, entry, setup, base-rate or pay-basis change;
  - F1(b) blocks with the switch off or unentitled;
  - F1(c) is golden 7.16;
  - F2 is golden 7.18 (both date cases and the regime added later);
  - F3 with orphan supplementals (7.19) and each paycheck counted once (an uncalculated paycheck with entries and stale scalar hours counts the entries only);
  - F4 is golden 7.20, plus a native-paid original with a supplemental;
  - F5 with the switch off, on and unentitled; a removed lineage employee doesn't block; legacy-disposition items are outside lineage;
  - order of checks and messages;
  - errors map to 422 in each controller.
- **Early refusals (§5.6):** PATCH dates 422; `PayrollItemsController#create`, `#update` and `#recalculate` 422 for resolver and calculation errors; timecard and intake messages; `NativePayApply` with no paycheck but entries; `run_payroll` reports per-employee errors in `results.errors`.
- **Rounding (§6):** generated weeks (seeded) check `Σ lines = round_half_up(exact total)` per workweek, `0 ≤ k ≤ n`, ties by the ordering key, determinism; a biweekly paycheck rounds each workweek on its own (7.12).
- **Historical and corrections (§3.5, §3.6):**
  - context without key and no lines → today's code; lines without key, key without lines, or a tampered line → raise;
  - frozen labels used after the project code and classification name are renamed;
  - `ReplaceCheckService` withholding-only correction on a certified paycheck succeeds, and a full-form echo of unchanged hours passes;
  - `IssueCorrectivePaycheckService` on a certified paycheck **with buckets**, in preview and in issue: withholding-only succeeds; an unchanged `wage_rate_hours` echo passes; a changed bucket, changed hours, or a holiday change on a bucketed original is refused; holiday and PTO buckets survive into the temporary item;
  - changed hours refused in both services;
  - void and replace copies from `correction_copy_source`; `void!`, `create_correction_run!` and `reopen_unpaid!` (including through `AdminOverrideService`) refuse with the switch off or unentitled; new dates outside an entry and new dates breaking weekly pay are both refused before the run exists; all three take Organization before Company.
- **Schedule alignment (§5.2):** weekly aligned (no warning), weekly offset (warning naming periods), biweekly aligned, semimonthly (warning); the warning appears in `activation_warnings` and on the hours page, and switch-on still succeeds.
- **Consumers and tax (§4):**
  - stub kind on both rendering paths; YTD semantic and suffixed-label YTD row; summary `/hour`;
  - fringe units excluded from worked-hour sums even when a fringe row shares a label group (7.2 shows 40); certified labels never equal another row's label;
  - rules screen and posting snapshot with and without the switch, and with a company override;
  - **tax integration**: commit 7.2, post liabilities, build the 941-GU and W-2GU figures and the quarterly packet, and assert the 50.00 cash fringe is in FIT, SS and Medicare wages and in boxes 1, 3 and 5.
- **Pinned lists:** `certified_payroll_module_switch_spec.rb:52` and `fulfillment_steps/generator_spec.rb:145` updated for the new lifecycle key.

---

## 9. Open questions and risks

### Open questions

JMC items point to [QUESTIONS_FOR_JMC.md](QUESTIONS_FOR_JMC.md) and keep the plan's defaults.

| # | Question | Default in this note | Source |
|---|---|---|---|
| O1 | Does the D2 hours rule fit how JMC will enter hours? | Fail on disagreement (accepted in review). | Q12, Q8 |
| O2 | Should staleness also flag setup that changed and changed back? | No: values are compared. | — |
| O3 | How does JMC agree and record per-job field rates that differ from a worker's shop rate? | D3: recorded per entry, single active rate otherwise, fail closed when ambiguous. | **Q19 (new)** |
| O4 | How are bonuses classified (discretionary or not) and tied to the weeks they were earned in, for CP-1.3b? | Proposed CP-1.3b default: every bonus and taxable addition on a covered paycheck is non-discretionary unless staff mark it discretionary with a reason; allocated to its recorded earning period; equal spreading only when that period can't be identified (29 CFR 778.209). | SR-02 (adjacent). **CP-1.3b as built:** no discretionary mark or earning period exists yet, so every counted addition is non-discretionary and taken as earned in the paycheck's one workweek; a multi-week paycheck with overtime and an addition blocks (§11.3, issue #1404). |
| O5 | How does certified OT premium feed W-2 Box 12 TT (qualified overtime)? | Out of CP-1.3a scope; delegated paychecks drop out of the automatic proposal. **Still open after CP-1.3b** (§11.9). | CP-1.3b |
| O6 | With the switch off and entries present, warn or stay silent? | Today's path plus a reviewable warning in CP-1.4. | BUILD_PLAN ground rules |
| O7 | Can conformance status change on a rate a frozen line used? | Allowed; CP-2.5 owns the retro process. | CP-2.5 |
| O8 | Should the CEO register get a cash-fringe column? | No change; it is in Gross. | — |
| O9 | Is cash in lieu retirement-eligible compensation for a client's 401(k)? | `included`, matching the engine's gross-wages default; a plan document may say otherwise. | SR-11 (adjacent) |
| O10 | Should a contract with Building and Heavy schedules be grouped at contract level later? | Two projects for now (R5). | — |
| O11 | **Cross-paycheck allocation of a covered workweek's cents**, so a week can be paid on more than one paycheck (off-cycle runs, offset or semimonthly periods, supplementals). It must handle siblings that are voided, reversed or unapproved after the fact without a negative or orphan cent, and follow SPEC's largest-remainder rule rather than approval order. | Not in CP-1.3a: G6 blocks split covered weeks. Proposed home: a new slice after CP-1.3b, or CP-1.8b with the supplemental correction path, which also needs it. | Review round 2 |
| O12 | **Native clock and certified hours on one paycheck**: reconcile native-owned hours with certified entries (projection, hour ownership, keep-or-replace). | Refused both ways in CP-1.3a (§1.4 step 7). Belongs to the CP-1.2 bridge. | Review round 3 |
| O13 | **Negative hours in certified weeks**: corrections that take a chain below zero, and voids of negative supplementals. | Refused in CP-1.3a (§5.2). Belongs to CP-1.8b. | Review round 3 |

### Risks

| # | Risk | Mitigation |
|---|---|---|
| R1 | A delegated paycheck pays straight time on a week over 40 while CP-1.3b is unmerged. | G5 on every delegated workweek, both directions; demo-only until CP-5.3. |
| R2 | A future `calculate!` caller without the `Company` lock or the D12 release breaks D5 or D6. | §2.1 rule and the call-site lint spec. QA fixtures in `api/lib` don't lock and must not target a company with the switch open. |
| R3 | Rounding per workweek makes a row differ from `hours × rate` by a cent. | Lines keep the working in `trace`; CP-1.6 explains the WH-347 display rule. Approval order no longer affects cents (§6). |
| R4 | The setup triggers read frozen lines by array membership; a bug would let a used rate change. | Arrays derived by trigger, GIN indexes, trigger specs. |
| R5 | One project can't hold two WD schedules of one regime at once (`schema.rb:507`), so a contract with Building and Heavy schedules is two projects. Consequences: `idx_certified_payroll_projects_active_site` (`schema.rb:540`) allows only one active project per `timekeeping_site_id`, so CP-1.2 can map a site to only one of them; and the contract gets two WH-347 payroll-number sequences until contract-level grouping exists. | Accepted as a temporary model constraint in review round 1; O10. |
| R6 | Salaried workers' certified entries ignored. | Resolved by G4. |
| R7 | Test-workspace, training-replay and migration-promotion cloners copy earning rows but not frozen lines or entries. | Certified companies are demo-only; add both tables to those cloners, or refuse delegation in clones, before CP-5.3. |
| R8 | `TimeEntries.replace!` moving to `FOR UPDATE` changes CP-1.1's lock mode. | §2.4 item 4; the order (Company first) is unchanged. |
| R9 | The new global tax rule could leak into other companies' evidence. | D13 filter on global rows only; tests with and without the switch and with a company override. |
| R10 | A company's own lower weekly OT threshold (a timekeeping policy setting) isn't read by G5. | G5 never uses more than 40; CP-1.3b reads the company policy when it computes OT. **Closed by CP-1.3b** (§11.2). |
| R11 | G6 blocks most covered weeks on pay schedules not aligned to the workweek (offset weekly, semimonthly). | Switch-on warning in the `pay_schedule` check (§5.2); O11 lifts it. Weekly DBRA runs aligned to the workweek and aligned 5801 biweekly runs are unaffected. |
| R12 | A write path the note doesn't list could still change hours or pay. | The marker validation and DB trigger (§1.4), FinalGate at every money boundary (§5.4), and the line and setup triggers (§3.2, §3.3) hold whatever the path; per-path checks are UX only (§5.6). |
| R13 | Fail-closed refusals added in round 3 (native plus certified on one paycheck, negative chains, switch-off voids, split covered weeks) will stop some real workflows. | Each message names the fix; the deferred support is recorded as O11, O12 and O13; certified payroll stays demo-only until CP-5.3. |

---

## 10. CP-1.3a acceptance test checklist

Every money-boundary scenario raised in review rounds 1–5, as a must-have spec with its expected outcome. CP-1.3a's PR is accepted only when each row has a passing spec, cited in the PR. **Further edge cases of the same kind found in review are added here, not treated as design blockers.** Golden numbers refer to §7.

**A. Delegation and calculation**

| ID | Scenario | Expected |
|---|---|---|
| A1 | Switch off or no entries | Paycheck byte-for-byte as today (golden and parity suites pass unedited). |
| A2 | Switch open, hourly, entries (7.2) | Delegates; lines saved; marker set; gross 749.20. |
| A3 | Historical recalculation of a certified paycheck | Same rows from frozen lines; no resolver call; lines and marker untouched. |
| A4 | Historical evidence inconsistent (lines without context key, key without lines, tampered line) | Raises. |
| A5 | Switch open, entitlement removed | Calculation refused; approve and commit blocked for runs with certified evidence; an ordinary run of the same company approves. |
| A6 | Imported time-tracking hours plus entries | Calculation refused with the message. |
| A7 | Missing or ambiguous WD rate or rule | Employee error; run invalidated. |
| A8 | First certified calculation with worksheet hours 0, equal, different | 0 and equal pass; different refused. |
| A9 | Salaried or contractor paycheck with entries | G4 blocks with the pay-type message; no recalculation loop. |
| A10 | Entry on a date the worker was salaried | Refused; never priced at the salary amount. |
| A11 | Base rate: recorded, single active, ambiguous, inactive, undated, zero, another employee's | Recorded and single active used; the rest refused. |
| A12 | Field rate 22.00 chosen, WD 17.48 + 1.25 | Pays 22.00 basic, 0 cash fringe. |
| A13 | Entry rate below minimum wage (7.21) | F6 blocks **independently at approve and at commit** (a rate edited between them is caught at commit); `minimum_wage_warnings` flags each line by work date against `max(Guam, federal)`; an unknown federal or Guam minimum on a work date blocks; a copied correction paycheck is excluded from the warning, and F6 still blocks it; covered variant passes. |
| A14 | Native allocations plus entries; `NativePayApply` on a marked paycheck or on entries with no paycheck | Calculation refused; native apply refused. |

**B. Marker and Reset**

| ID | Scenario | Expected |
|---|---|---|
| B1 | Delete the last entry (7.16) | Ordinary calculation refused; approval blocked; after Reset, ordinary pay 600.00 approves. |
| B2 | Bucketed holiday-only paycheck (7.17) | Marked; switch-off calculation refused; bucket regular change refused. |
| B3 | Change marked hours through `run_payroll`, item create, update, intake, import, timecard | Refused; unchanged echo passes; holiday and PTO edits pass; `apply_wage_rate_hours` leaves scalar hours alone. |
| B4 | `update_columns` or raw SQL on marked scalar hours, or adding, removing or changing a bucket's worked hours | DB refuses. |
| B5 | Two marked paychecks in one outer transaction | Calculating one doesn't authorize writes to the other. |
| B6 | Clear the marker outside `ResetPay`; Reset leaving rows, lines, snapshot, or no audit row; clearing the marker or changing marked hours on a committed run | DB refuses. |
| B6a | `ResetPay` whose audit row and `UPDATE` both run inside a `requires_new` savepoint, and one where the audit row is in the savepoint and the `UPDATE` outside | Both accepted (`pg_xact_status` path); an audit row from another, committed transaction is refused. |
| B7 | `ResetPay` with the switch off or unentitled; `ResetPay` on a committed run | Works with an audit row and invalidates the run; refused on a committed run. |
| B8 | Correction copy of a marked paycheck | Hours 0 and entries copied; no marker. |

**C. Freshness and completeness (F1)**

| ID | Scenario | Expected |
|---|---|---|
| C1 | Rate, entry, setup, base-rate or pay-basis change after calculation | Approval blocked until recalculated. |
| C2 | Stray ordinary `regular` row added to a delegated paycheck; a `prevailing_wage_cash_fringe` row deleted with gross and net reduced to match (so `PayrollEarningsRounding.validate!` alone would pass) | Both blocked: the expected and saved earning-row sets must be equal both ways (every expected row present, no extra row). |
| C3 | Switch turned off after calculation; marked paycheck | Blocked (F1(b)); Reset path available. |
| C4 | Entries with no paycheck (left off roster, excluded, added late) | G1 blocks; default roster includes certified employees. |

**D. Period rules (F2)**

| ID | Scenario | Expected |
|---|---|---|
| D1 | Run dates edited to strand an entry (7.18) | 422 at the edit; gate blocks if the edit lands another way. |
| D2 | Run widened to 14 days on a DBRA project | Blocked (weekly pay). |
| D3 | Ch. 55 layer added to a biweekly 5801 project after calculation | Blocked. |
| D4 | Biweekly run on a project with a `govguam_5gca_5801` layer and a `guam_h2b_ccpwr` layer (weekly pay not applicable) | No weekly-pay block from the H-2B layer, at entry or at the gate. |
| D5 | Correction run with new dates outside an entry, or breaking weekly pay | Refused before the run is created (7.11). |

**E. Overtime and split weeks (F3)**

| ID | Scenario | Expected |
|---|---|---|
| E1 | 40 h; 40.25 h; 35 covered + 10 private; 45 all private (7.3, 7.4) | Pass; block; block; block. |
| E2 | Certified run A and ordinary run B in one week, both approval orders, and B created after A committed | Blocked when over 40 or split. |
| E3 | 35 delegated committed; switch off; 2 entries plus 10 ordinary hours on another run; then the switch turned back on with that ordinary run committed | Counts 10, total 45, blocked; after reactivation the committed ordinary run still counts 10 by its ordinary hours, not its 2 retained entries. |
| E4 | Uncalculated sibling run holding a covered entry (7.10) | G6 blocks A. |
| E5 | Orphan supplementals, one and several per original (7.19) | Counted as one netted member; blocks at 43. |
| E6 | 0-hour withholding-only supplemental | Not a second member. |
| E7 | `ReplaceCheckService` to 10 h; `IssueCorrectivePaycheckService` +5 h; a negative chain; voiding a −5 supplemental | Each refused. |
| E8 | Voided, reversed, `retired_history`, `parallel_run` paychecks | Excluded. |
| E9 | Split covered week fixed by moving the entry (7.10) | B needs Reset or deletion; then both approve. |
| E10 | Offset weekly or semimonthly schedule | Alignment warning at switch-on and on the hours page; split covered weeks blocked. |

**F. Corrections, lineage and reversal (F4, F5, F6)**

| ID | Scenario | Expected |
|---|---|---|
| F1 | Void and replace with the switch on (7.11) | Entries copied; recalculation gives 749.20; approves. |
| F2 | `void!`, `create_correction_run!`, `reopen_unpaid!`, `AdminOverrideService` with the switch off or unentitled | Refused. |
| F3 | Lineage employee deleted and re-added, switch off | Calculation refused; approval blocked while that employee is paid. |
| F4 | Lineage employee removed (no paycheck or zero gross) | Doesn't block the rest of the crew. |
| F5 | Switch on: lineage employee paid ordinary hours or salary without lines; bonus-only replacement later given 40 ordinary hours by a correction service | Blocked at approve, commit and correction issue. |
| F6 | Native-paid original voided; certified entries on the correction, including after delete and recreate, and on a third-generation correction (void, correct, void again) | Calculation refused; F4 blocks; lineage found through both `source_pay_period_id` and `superseded_by_id`. |
| F7 | Individual reversal of a certified paycheck, switch off and on | Off: refused. On: allowed. |
| F8 | `IssueCorrectivePaycheckService` on a bucketed certified original: withholding-only, unchanged bucket echo, changed hours, changed bucket, holiday change; preview and issue | First two pass; the rest refused. |
| F9 | `ReplaceCheckService`: withholding-only, full-form echo, changed hours | Pass, pass, refused. |

**G. Switch-off cleanup**

| ID | Scenario | Expected |
|---|---|---|
| G1 | Switch off, draft entries, unmarked paycheck | Not certified evidence; ordinary calculation and approval proceed. |
| G2 | `TimeEntries.discard!` with the switch off | Entries removed; audit row; the run can then be deleted. |
| G3 | Fresh ordinary run in the same week while switch-off entries sit on a draft run | Not blocked by those entries. |

**H. Database and concurrency**

| ID | Scenario | Expected |
|---|---|---|
| H1 | Line freeze; rate, WD and layer protections; WD close and document attach; `destroy_rate!`, `import_rates!`, `remove_regime!` | As §3.2–§3.3; refusals return 409. |
| H2 | Every §2.4 concurrency case | No deadlock; no half-written lines; the documented winner. |

**I. Rounding and tax**

| ID | Scenario | Expected |
|---|---|---|
| I1 | 7.9 penny allocation; 7.12 biweekly; private split-week exception | Exact cents as worked. |
| I2 | Tax integration through posting and filing (7.2) | Cash fringe 50.00 in FIT, SS and Medicare wages and W-2GU boxes 1, 3 and 5. |

---


## 11. CP-1.3b as built: CWHSSA/FLSA overtime

CP-1.3b pays overtime on a delegated paycheck. It replaces CP-1.3a's interim G5 blocker only where the calculation covers the week; every other FinalGate rule is unchanged. The module is still demo-only (no switch, entitlement or demo-list change), and nothing here runs for a paycheck without certified entries.

### 11.1 Data flow

`WeeklyCalculation` still groups a paycheck's certified entries by workweek. Per workweek it now:

1. sorts the week's rows by the SPEC §4.2 key `(work_date, started_at NULLS LAST, sequence_in_day, pay_period_id, id)`;
2. stops if any rule set in force that week sets an `ot_multiplier` other than 1.5 (all four regimes set 1.5 today; a different multiplier raises `CalculationError` naming the worker and the week and saying to contact Cornerstone support, instead of paying 1.5);
3. reads the thresholds (§11.2) and builds the line inputs; the method is always the weighted average (§11.4);
4. hands one `OvertimeAllocation::Input` per line (hours, applied basic and cash rates, plan credit, the line's WD-backed regime floors, its project's two OT settings) to `CertifiedPayroll::OvertimeAllocation`, which returns per line the regular and overtime hours, the OT-eligible basic rate, and the premium rate and premium as exact Rationals;
5. rounds the week's premium once (half up) and allocates its cents with `CentAllocation` (floored cents, largest remainder, ties by ordering key; SPEC §5.2 step 7). `CentAllocation` now also takes exact Rationals; its BigDecimal path is unchanged.

Each frozen line stores `regular_hours`, `overtime_hours`, `ot_basic_rate`, `ot_premium_rate` (rounded to 4 dp for display, nil without overtime), `ot_premium_amount` and `overtime_method` (`weighted_average`). All of these columns already exist from CP-1.3a, so CP-1.3b has **no migration** and `EXPECT_RLS` stays 316. The line `trace` keeps the exact premium, the cents added, the week's additions and an `overtime` block: method, thresholds, week hours, week overtime hours, regular rate and premium rate, each as a decimal and an exact fraction. Straight time and cash in lieu are still paid on every hour (§1.2), so overtime adds only the premium.

### 11.2 Hours and thresholds

The weekly threshold is the lowest of the statutory 40 (29 U.S.C. § 207(a)(1); 40 U.S.C. § 3702(a); 22 GCA § 3107(a)), the company workweek policy in effect on the week's first day (`CompanyWorkweek#weekly_overtime_threshold_hours`, which can't exceed 40; this closes R10), and the weekly threshold of each rule set on the week's covered lines. The daily threshold is the lowest of the company's `daily_overtime_threshold_hours` and any rule set's `daily_ot_threshold_hours`; none of the four rule sets sets one today.

Hours past the daily threshold on a day are overtime (the day's last hours in order). The remaining hours count toward the weekly threshold in order, and every hour past it is overtime. A daily overtime hour never counts toward the weekly threshold, so overtime = max(total − weekly, daily excess) and nothing is counted twice.

**Scope.** Overtime is computed only when one delegating paycheck holds every hour the employee worked in the workweek (§11.6). Attribution across paychecks waits for O11.

### 11.3 Regular rate and premium

OT-eligible basic rate per line (SPEC §5.2 step 3; fringe and cash in lieu never enter it, 29 CFR 5.32):

- `include_full_cash_rate`: the applied basic rate B.
- `exclude_up_to_wd_fringe` (40 U.S.C. § 3142(e); 29 CFR 5.32(c)): offset = the largest, over the line's regimes that allow offset, of min(max(B − base, 0), max(fringe − P − C, 0)); OT-eligible basic = max(B − offset, every WD base on the line).

Weighted average (29 CFR 778.115): RR = (Σ OT-eligible basic × hours + regular-rate additions for the week) / hours worked in the week, kept as an exact fraction. Premium per OT hour: 0.5 × max(RR, the line's highest WD base) when the line's project uses `per_classification_wd_floor`, else 0.5 × RR; private lines (no WD) 0.5 × RR.

**Excess cash default.** New projects default to `include_full_cash_rate` (model and database default), which keeps excess cash in the regular rate and can't underpay. `exclude_up_to_wd_fringe` is right only when the excess cash was designated as fringe in advance (40 U.S.C. § 3142(e); 29 CFR 5.32(c)); it stays an explicit project setting. The per-classification floor setting is unchanged.

**Regular-rate additions (O4 default, `CertifiedPayroll::RegularRateAdditions`).** Counted: the paycheck's bonus, custom earnings, taxable payroll adjustments and service-charge wages, each rounded to cents, negative amounts ignored. A custom earning is read with `PayrollEarningsRounding.line_amount`, as the paycheck pays it, so stored text such as `"500abc"` counts as the 500.00 it pays (validating that input is issue #1407). They are treated as non-discretionary (29 CFR 778.208–778.210), because nothing yet lets staff mark one discretionary (778.211), and, because no earning week is recorded yet, **assumed to be earned in the paycheck's one workweek**: a paycheck whose certified hours fall in a single workweek puts the whole addition in that week's regular rate (778.209(a)). A paycheck whose certified hours fall in more than one workweek, with overtime in any of them and any counted addition, is blocked at approval (§11.6), because even spreading is allowed only when the earning week truly can't be identified (778.209(b)). Recording the earning week is issue #1404. Without overtime the spread changes nothing, since no premium is paid. Left out: tips (531.60), non-taxable additions such as reimbursements (778.217), holiday and PTO pay (778.218–778.219). Recurring payroll fields are not counted: their amount can depend on gross pay, which depends on the premium, so FinalGate blocks a certified overtime paycheck that carries one (§11.6).

### 11.4 Method: weighted average only

Certified overtime always uses the weighted average (29 CFR 778.115), so every line's `overtime_method` is `weighted_average`. The rate in effect under an advance agreement (29 U.S.C. § 207(g)(2); 29 CFR 778.419) is out of CP-1.3b. It needs recorded evidence that the work is of different kinds (a night or shift differential on the same work isn't, 29 CFR 778.207(b)), agreements made before the week, one lock order for changing an agreement and finalizing a payroll that used it, immutable evidence once used, and a versioned line digest. That is a later slice gated on Q8: issue #1405.

**Line digest.** `Line#canonical`, `Line::COMPARED` and `Line.digest` are unchanged from main, so a check committed before CP-1.3b keeps a matching calculation record. Its saved lines have `ot_basic_rate` and `overtime_method` empty; they are digested as saved, and `PaycheckCalculation#historical_lines` still accepts them. `overtime_money_review_round_two_spec.rb` pins main's digest for a sample line and shows a withholding-only replacement and a PTO supplemental on such a check still work.

### 11.5 Rows, `overtime_pay` and YTD

`EarningRows` adds one `overtime` row per project and classification label with overtime, labelled `"<label> OT premium"`, hours = OT hours, rate = `ot_premium_rate`, amount = Σ `ot_premium_amount`; regular rows keep straight time on all hours, and cash fringe rows are unchanged. The row order is regular, overtime, cash fringe. `HourlyPayrollCalculator` needed no change: its certified branch already sums `ot_premium_amount`.

The premium row's hours are units, like the cash fringe row's: the regular rows already count every hour worked. The stub shows them; worked-hour breakdowns leave them out through `PayrollItemEarning.units_only?` (a cash fringe row, or an overtime row on a paycheck with the certified marker). The QuickBooks payroll summary (`QuickbooksPayrollReportData#earnings_lines_for`, also used by the summary-by-employee PDF and the QuickBooks matrix export) is the only report that sums earning-row hours by label; it now shows a 45-hour certified week as 45 hours, not 50. Ordinary paychecks never carry the marker, so their reports are unchanged. The time-tracking history reviews that compare REG and OT hours by earning row read native-time paychecks only; native time and certified hours on one paycheck are refused (O12).

`PayrollItem#overtime_pay` returns the sum of the frozen lines' `ot_premium_amount` when `certified_calculated_at` is set, so `EmployeeYtdTotal` adds the premium on commit and reverses the same amount on void. Ordinary paychecks never carry the marker, so their `overtime_pay` is computed as before.

### 11.6 FinalGate G5 after CP-1.3b

`OvertimeWeek` keeps G6 and its member list (delegating chains, ordinary paychecks, supplementals, no-paycheck runs). G5 now blocks only when:

- the week has overtime (total hours past the weekly threshold, or a day past the daily threshold; unplaceable ordinary hours that could reach the daily threshold fail closed) and the hours are not all certified hours on one delegating paycheck: "X worked N hours in the week of DATE. Overtime on certified payroll is paid only when all of the week's hours are certified hours on one payroll, so this payroll can't be approved." (or the daily variant naming the day and threshold);
- the one certified paycheck has overtime and an active recurring payroll field with an amount;
- another paycheck or supplemental overlapping the overtime week carries a regular-rate addition, because the calculation counts additions only from the paycheck that holds the hours;
- the certified paycheck's hours fall in more than one workweek, it has overtime, and it carries a counted addition (§11.3, issue #1404). On a regular or off-cycle run the message says to pay each workweek on its own payroll with the addition on the week it was earned in (proven end to end: discard the draft's hours, delete it, pay two weekly runs, 807.50 and 525.00). On a correction run, which must hold the whole original pay period, it says to take the addition off and contact Cornerstone support.

The "addition on another payroll" message also says to move the addition to the payroll with the hours, or, when that paycheck covers more than one workweek, to take it off and contact Cornerstone support.

Two more blocks don't depend on overtime:

- **Workweek change.** A week that holds certified hours (live entries or frozen lines with hours) blocks when the company's workweek definition (start day or time zone) differs anywhere from six days before the week to its last day. Such a week overlaps an old and a new workweek, and 29 CFR 778.301–778.302 then requires overtime computed under both and the greater paid, which isn't calculated. Weeks without certified hours aren't checked, so a change after the hours doesn't block a longer pay period. Each date is read by the workweek row in effect that day, or TimeEntries' Sunday default when no row is; this check doesn't use the run's pinned definition, and `TimeEntries.workweek_for` (used by the entry grid and ordinary payroll) is unchanged. A certified date the calculation grouped by a definition that didn't govern it (the pinned fallback on a date no row covers) blocks too. The messages name the worker, the week or date and the change date, and say to move the change outside weeks with certified hours or take the hours off certified payroll.
- **Corrections.** `CorrectionInputs.refuse_changed!`, which ReplaceCheckService and IssueCorrectivePaycheckService already call for certified paychecks only, also refuses a change to the regular-rate additions (bonus, custom earnings and the other `RegularRateAdditions` sources) of a certified paycheck with overtime, because both reuse the frozen premium. For a paycheck with one workweek the message points staff to void and a correction run, which recalculates the premium. For a paycheck with more than one workweek there's no route yet (the correction run holds the whole pay period and the multi-week rule blocks it), so the message says not to void and to contact Cornerstone support (issue #1404). Other correction paths recalculate (void and correction run, reopen unpaid) or block at the gate (corrective paychecks were already caught by the "addition on another payroll" rule; they now get the clearer message first).

FinalGate's rebuild runs the same calculation, so F1 staleness covers the overtime columns. Every other rule (E, G4, F1–F6, negative chains) is unchanged.

### 11.7 Golden cases

Each case's hand computation, with citations, is in its fixture's `expected_workings.md`; `certified_payroll_golden_spec.rb` checks every figure and every combination in `expected_matrix.yml` (each combination must match exactly one outcome).

#### 11.7.1 `j2_split_trades_private_ot`

Was blocked by the interim rule. Weighted average: 46 h, 6 OT hours on the private lines (Fri 2, Sat 4), premium 6 × 7.9313 = 47.59 (15.86 + 31.73 after cent allocation), gross 797.27, approval allowed, for every combination of the project's two OT settings.

#### 11.7.2 `mixed_week_covered_under_40_total_over_40`

Covered hours under 40, total 45: the 5 private Saturday hours are overtime at 0.5 × RR = 8.4644, premium 42.32, gross 847.87.

#### 11.7.3 `private_week_over_40`

45 private hours at 15.00: 5 OT at 7.50 = 37.50, gross 712.50, the same as today's ordinary hourly pay for that week.

#### 11.7.4 `two_covered_projects_same_week` (BUILD_PLAN §6.3)

Two covered projects with different settings in one 48-hour week. RR = 1139.52 / 48 = 23.74; the Carpenter line (weekly weighted only) gets 2 × 11.87 = 23.74 and the Operator line (per-classification floor) 6 × 15.00 = 90.00; gross 1403.26. Swapping Saturday's sequence moves the overtime (gross 1390.74), and the same entries always give the same split. The 16 setting combinations give four outcomes: 1403.26, 1384.48, 1403.52 and 1385.52.

#### 11.7.5 `nondiscretionary_bonus_in_regular_rate`

A 90.00 bonus on a 45-hour week joins the regular rate (29 CFR 778.209). Private at 15.00: RR = (675.00 + 90.00) / 45 = 17.00, premium 5 × 8.50 = 42.50, gross 807.50. Carpenter: RR = (45 × 17.48 + 90.00) / 45 = 19.48, premium 5 × 9.74 = 48.70, gross 981.55.

#### 11.7.6 `two_rates_one_week_weighted`

Two runs, each with 36 hours at 20.00 and 9 hours at 15.00. Run A: one Laborer classification at a night and a day rate. Run B: 36 Carpenter hours and 9 Laborer hours. Both use the weighted average: RR = 855.00 / 45 = 19.00, premium 5 × 9.50 = 47.50, gross 902.50. Relabelling the same work as two classifications doesn't change pay.

### 11.8 Tests

- `overtime_allocation_spec.rb`: hours splits (weekly, daily, same-day), both floor modes, both excess-cash treatments, exact RR, thresholds with a company workweek, weighted average always, the multiplier refusal, and §6.2 invariants 2, 3, 4 and 6 over 500 seeded weeks.
- `overtime_spec.rb`: §6.2 invariants 1–6 through the real calculator over seeded weeks; an ordinary hourly worker in the same pay period keeps identical gross, rows, taxes, net and `overtime_pay`; the three G5 blocks; a lower company threshold; YTD add and reverse; historical recalculation from frozen lines.
- `final_gate_spec.rb` E1 and `money_review_round_one_spec.rb` GPT 4 now show overtime paid on one paycheck and blocked when split across payrolls.
- No migration; the RLS count specs stay at 316, unchanged from main.
- `golden_payroll_regression_spec.rb` and `api/spec/parity/*` pass with no edits.
- `overtime_money_review_spec.rb`: each finding in §11.10 reproduced through the real services, plus proof that ordinary replacements and ordinary QuickBooks breakdowns are unchanged.
- `overtime_money_review_round_two_spec.rb`: each finding in §11.11 reproduced through the real services, and the line digest for checks committed before CP-1.3b.

### 11.9 Defaults and open items

- O4: all additions non-discretionary and attributed to the paycheck's one workweek; multi-week paychecks with overtime and an addition block (§11.3). A discretionary flag and the earning week come with issue #1404.
- O5: delegated paychecks still drop out of the automatic Box 12 TT proposal; certified premium doesn't feed it yet.
- O11: overtime across more than one paycheck in a week stays blocked.
- A multiplier other than 1.5 stops the calculation.
- Weighted average only; rate in effect is issue #1405 (§11.4).
- The stub's OT premium rate is shown at two decimals and can differ from amount ÷ hours by a cent after cent allocation (for example 4.26 shown, 4.25 by division): issue #1406.
- **Rollback.** CP-1.3b has no migration, so an older build can run against its data. Certified overtime runs must not be reversed (voided, rolled back or corrected) or reported from a build older than this one: an older build doesn't read the premium from the lines, so it would take the wrong overtime out of year-to-date totals and count premium units as hours worked in reports. Roll back the code only while no certified overtime run exists (certified payroll is demo-only).
- Runs calculated before CP-1.3b read as stale at F1 and need recalculating before approval (demo-only data).
- Excess cash default `include_full_cash_rate` (§11.3).
- Thresholds come from the company workweek row in effect on the week's first day. A threshold-only change in the middle of a week isn't treated as a workweek change.

### 11.10 Independent money review (round 1)

Each finding was reproduced as a failing example in `spec/services/certified_payroll/overtime_money_review_spec.rb` before the fix.

| Finding | Reproduction | Fix |
|---|---|---|
| P1-1 Replace check reuses the frozen premium: a missed 90.00 bonus pays 976.55, not 981.55 | `P1-1 ... refuses a missed bonus through ReplaceCheckService`; `... refuses the same bonus as a corrective paycheck` | `CorrectionInputs.refuse_changed!` (certified paychecks only) refuses any change to regular-rate additions on a paycheck with overtime and points to void and a correction run (§11.6). Ordinary replacement proven unchanged. |
| P1-2 Workweek moved Sunday → Friday on June 12: 675.00 approved, 712.50 owed | `P1-2 ... blocks certified hours in a week touched by the change` | G5 blocks a week with certified hours whose workweek definition changes within six days before it through its end (29 CFR 778.301–778.302). |
| P1-3 Two-week paycheck, 45 h + 35 h, 90.00 earned in week one: 1,330.31, not 1,332.50 | `P1-3 ... blocks when the paycheck has overtime and an addition` | Block multi-week paychecks with overtime and any counted addition; single-week paychecks keep the addition in their week (§11.3). Earning-week entry: issue #1404. |
| P1-4 One Laborer classification at 20.00 night and 15.00 day with an agreement: 892.50, not 902.50 | `P1-4 ... uses the weighted average for one classification`; golden `two_rates_one_week_weighted` | Round 2: rate in effect removed; the weighted average always applies (§11.4, issue #1405). |
| P2-1 Agreement replaced after calculation still approves | (removed with agreements) | Round 2: agreements, their table, guards and line columns removed; no agreement affects pay (§11.4). |
| P2-2 Premium rows make a 45-hour week read 50 hours | `P2-2 ... keeps a 45-hour certified week at 45 hours`; `... ordinary paychecks' reports are unchanged` | `PayrollItemEarning.units_only?` keeps premium units out of the QuickBooks breakdown; the stub keeps them (§11.5). |
| Same-day agreement accepted | (removed with agreements) | Round 2: no agreements; requirement listed in issue #1405. |
| Excess cash default | — | Already `include_full_cash_rate`, the setting that can't underpay; stated in §11.3. |

### 11.11 Independent money review (round 2)

Scope decision: rate in effect and overtime agreements are out (§11.4, issue #1405). The PR has no migration, `EXPECT_RLS` stays 316, and `line.rb`, `schema.rb`, `rls_tables.rb`, `database_integrity.rb` and the RLS count specs match main. Each finding below was reproduced as a failing example in `spec/services/certified_payroll/overtime_money_review_round_two_spec.rb` before the fix.

| Finding | Reproduction | Fix |
|---|---|---|
| Line digest: round 1 added agreement facts to the canonical payload, so checks committed before the PR would read as tampered | `the line digest ... is byte-identical to main's` (fails on round 1's `line.rb`: 38dcfe1e… instead of main's f9dd3e17…); `... still allows a withholding-only replacement`; `... still allows a PTO supplemental` | `line.rb` restored to main; no field added to the canonical payload (§11.4). |
| 1. June 7–20 paycheck, 45 certified hours on June 8–12, workweek change on June 19: pays 712.50 but blocks, naming the week of June 14 | `fix 1 ... approves a June 7-20 paycheck` | The workweek-change check runs only for weeks holding certified hours (§11.6). |
| 2. No workweek row before June 12, Friday from June 12: earlier dates read the run's pinned Friday, so the change isn't seen | `fix 2 ... treats dates before the first workweek row as the Sunday default`; `... blocks hours the calculation grouped by the pinned definition` | The certified check reads each date by the row in effect or the Sunday default, and blocks a certified date the calculation grouped by another definition. `TimeEntries.workweek_for` unchanged (§11.6). |
| 3. Custom earning `"500abc"` pays 500.00 but counted 0 in the regular rate: 1,212.50, not 1,240.28 | `fix 3 ... puts what the paycheck pays for "500abc" in the regular rate` | `RegularRateAdditions` reads custom earnings with `PayrollEarningsRounding.line_amount`, as the paycheck pays them. Ordinary payroll accepts the same text (1,100.00 for 40 h plus `"500abc"`), so input validation is issue #1407; shared code unchanged. |
| 4. Committed two-week check with overtime and a missed bonus: told to void and redo, but the redone run blocks | `fix 4 ... says there's no route yet before anyone voids`; `... blocks the correction run with advice that works there`; `fix 4: the draft route ...` | The refusal says not to void and to contact Cornerstone support; a correction run that hits the multi-week block says to take the addition off and contact support; the draft route (one payroll per workweek) is proven end to end. Case added to issue #1404. |
| 5. Messages | `fix 5 ... names the worker and says to contact support`; `... says to move an addition on another payroll` | The multiplier error names the worker and week and says to contact Cornerstone support; the other-payroll message says to move the addition to the payroll with the hours. |
| 6. Rollback with no migration | — | Documented in §11.9: certified overtime runs must not be reversed or reported from an older build. |
| Display rounding (4.26 shown, 4.25 by division) | — | Follow-up: issue #1406. |


## Review

Per BUILD_PLAN §7, this note is reviewed by a GPT reviewer and one reviewer from another family, neither of them Claude (the author's family). A reviewer should recompute every figure in §7 by hand before reading the rest and check each `file:line` citation against `aa67b464c`.

## Review round 1 resolution

Reviews of `ba14b5a`: GPT (8 blocking, 4 non-blocking) and Gemini (7 blocking, 8 non-blocking), merged by the lead.

| Item | Resolution | Where |
|---|---|---|
| (a) Lifecycle key and first `FinalGate` in CP-1.3a | Accepted; spec pins named. | D5, D11, §2.2 |
| (b) Two-DBRA golden as DBRA + Ch. 55 | Accepted; fixture renamed `layered_dbra_and_ch55_offset`; resolver test kept. | §7.5 |
| (c) Mod 0 placeholder | Both mods are 18.03; total 721.20; revision attribution asserted on lines; separate synthetic rate-change case. | §7.7, §7.8 |
| (d) Fail on worksheet disagreement | Accepted; mechanism rebuilt (B4). | §1.4 |
| (e) Primary rate on every line | Replaced: recorded wage rate per entry, single active rate, else fail closed. Q19 added. | D3, §1.5, O3, QUESTIONS_FOR_JMC.md Q19 |
| (f) Building + Heavy as two projects | Accepted as temporary; site index and two WH-347 sequences documented. | R5, O10 |
| B1 Private weeks lose overtime | G5 blocks every delegated workweek over the threshold (40 when no covered regime); new golden; "45 h all private passes" test replaced. | §5.2, §7.4, §8 |
| B2 One-directional cross-paycheck guard | G5 runs from either run, counts ordinary paychecks without entries, uses current entries on editable runs and frozen lines on committed ones, over `reportable_periods`; tests for both orders, later-created checks, uncalculated entries, voids, corrections. | §5.2, §8 |
| B3 Rounding scope | Per employee workweek across paychecks; fixed cents on approved and committed lines; full ordering-key ties; staleness converges; committed lines never rewritten; goldens for split week and 5801 biweekly. | Superseded in round 2 (§6, G6); 5801 biweekly golden is now §7.12 |
| B4 Worksheet-hours provenance | In-memory reads with dirty tracking; separate marker; precision boundary; clearing on non-delegated recalc, emptied entries, void and replace; live sync of `[]` versus historical `nil`; switch-off staleness corrected; tests listed. | §1.4, §1.7, §3.4 G2, §3.6, §8 |
| B5 `FinalGate` gaps | G1 reconciles every entry to one line on an included paycheck; roster includes certified employees; G4 blocks salaried and contractor instead of looping. | §3.4, §5.2 |
| B6 Approved-run edits and caller inventory | Full `calculate!` caller table with locks; `release_frozen_lines!` beside all six loan call sites through one wrapper; turn-off advisory lock noted; concurrency suite extended. | D12, §2.1, §2.4 |
| B7 Historical and correction evidence | Frozen label columns; canonical digest payload; inconsistent evidence raises; `IssueCorrectivePaycheckService` certified check before `verified_single_rate_row`; `ReplaceCheckService` top-level `wage_rate_hours` and value comparison; void and replace copies entries; layer DELETE protected. | §3.1, §3.3, §3.5, §3.6 |
| B8 Tax rule and aggregation | Persisted global rule with all required fields; filter on global rows only, overrides kept; rules screen behaviour; fringe units excluded from worked hours; tax integration test. | D13, §4.1, §4.2, §8 |
| B9 Illegal CHECK DDL | Arrays derived in a BEFORE trigger, CCPWR nulls stripped, NULL-element CHECK without subqueries. | §3.1 |
| N1 Extra goldens | Holiday on a covered week; partial 5.31 offset; zero-hour weeks go to CP-1.5. | §7.13, §7.14, §7.15 |
| N2 CP-1.3b OT evidence contract | `overtime_pay` and `EmployeeYtdTotal` symmetry, earning-period allocation, conditional equal spreading, unrounded weighted rate. | §5.3, O4 |
| N3 Label collisions | Exact rate format, frozen-id fallback, private labels by classification; `@multi_rate_entries` behaviour stated. | §4.1 |
| N4 Consumer additions | `W2GuTaxableWages`, `Form941GuAggregator`, calculator tax bases, both stub paths, `PayrollFinalRecordService`, YTD label continuity. | §4.3 |
| N5 Schema detail | Column types and nullability, `text[]` for binding keys, `ccpwr_offsets_fringe` now, unique indexes, hour CHECKs. | §3.1 |
| N6 Trigger effects | Document attach allowed; `destroy_rate!` and `import_rates!` map `CheckViolation` to 409; runs locked `FOR SHARE ORDER BY id`. | §2.3, §3.3 |
| N7 Spec pins | `certified_payroll_module_switch_spec.rb:52`, `fulfillment_steps/generator_spec.rb:145`. | §2.2, §8 |

## Review round 2 resolution

Re-reviews of `17850b1`: GPT (7 blocking, 4 non-blocking; goldens 13/13 match) and Gemini (3 blocking, 5 non-blocking; goldens match), merged by the lead. Resolved in round 2 by both reviewers and unchanged here: B1 private-week block, the derived-array trigger, the tax-rule row and filtering, the caller and release inventory, label freezing and the digest.

| Item | Resolution | Where |
|---|---|---|
| 1 Cross-paycheck rounding | Replaced, not patched (lead decision). No cross-paycheck allocation: G6 allows a covered employee-workweek on only one financially included paycheck, checked at approve, commit and inside correction services, first approval included. Rounding is per workweek inside that paycheck, largest remainder then full ordering key, as SPEC §5.2 step 7. Alignment by schedule stated. The old §7.10 is replaced by a block golden, and a void-and-replace golden is added. §2.4 test 7 corrected. The allocator becomes open item O11. | D10, §5.2 (G6 and alignment table), §6, §7.10, §7.11, §2.4, O11, R11 |
| 2a Corrections bypass the over-40 guard | G5 reads financially included paychecks (not reversed, not voided, not `retired_history`, not `parallel_run`) and adds supplemental deltas with their sign. G5 and G6 run inside `ReplaceCheckService#replace!` and `IssueCorrectivePaycheckService#commit_supplemental!` under their locks, against the corrected balance. `ReversePaycheckService` only removes, so it needs no check. | §3.4 (definition), §5.2, §8 |
| 2b Field-level provenance | (Mechanism superseded in rounds 3 and 4; now the marker, §1.4.) Ownership per field. Dropped by the `hours_worked=` and `overtime_hours=` writers on any write, same value included. Worksheet echoes are explicitly not claims. `NativePayApply` claims explicitly, including on its `unchanged?` path. A non-delegated calculation with a non-zero calculator-owned field fails closed instead of paying it. Lint on `update_columns`. Tests for partial edit, same-value source replacement, saved before calculation, pay-basis change. | D2, §1.4 steps 1–6, §8, R12 |
| 2c Switch-off contradictions | Separate behaviour for ordinary runs and certified correction runs (G7). G1 applies only with the switch open. Check order puts G4 before G1. | §1.3, §3.4, §5.2 |
| 2d Pay basis by work date | Hourly W-2 compensation required on every work date before a rate is chosen. Selected rates must belong to the employee (two-column FK) and be active, dated and priced. | D3, §1.5 step 0–1, §8 |
| 2e `IssueCorrectivePaycheckService` | Certified branch at `:322-326` (unchanged echo allowed), `:327`, and `single_rate_columns` at `:582` and `:709`. Holiday and PTO buckets preserved; holiday and PTO changes on bucketed originals refused; prior adjustments kept. Preview and issue both covered. | §3.5, §8 |
| 2f Entitlement re-read under lock | `PlatformEntitlements.require_switch!` under existing locks for live delegation, approve, commit and the entry copy; historical reads exempt. | §1.3, §3.6, §8 |
| 2g `Setup.remove_regime!` | Rescues `CheckViolation` → `Setup::Conflict` (409). | §3.3, §8 |
| N Entry pay-rate column | Flows through `TimeEntries::Line`, audit summary, `HoursImport`, `HoursPresenter`, web grid, with grid and CSV parity. Two-column FK to the existing unique `(id, employee_id)`. | §1.5, §8 |
| N QuickBooks grouping | Fringe units excluded before summing hours; certified labels never equal another row's label in any category. | §4.1 |
| N Correction run dates and copy source | Entries are copied from `correction_copy_source`; a new date range that would strand an entry is refused with `InvalidStateError` before the run is created. | §3.6 step 0, §7.11 |
| N Non-array `regime_floors` | Trigger raises first; CHECK `jsonb_typeof = 'array'`. | §3.1 |
| N BUILD_PLAN consistency | §1.1 lifecycle key now CP-1.3a; §6.3 fixture names updated; CP-1.5 and §6.3 say the real Mod 0/1 case tests revision attribution (one row, both mods in the header) and the synthetic case tests two-row grouping; CP-1.3a interim blocker and G6 restated. | BUILD_PLAN.md §1.1, §3 (CP-1.3a, CP-1.5), §6.3 |

## Review round 3 resolution

Re-reviews of `ef60a51`: GPT (8 blocking, 3 non-blocking; goldens 14/14) and Gemini (2 blocking, 5 non-blocking; goldens match). Both verified as sound and unchanged here: G6 and per-paycheck rounding (`k ∈ [0, n]`, SPEC tie-break), the G6 schedule analysis, the same-rate WD-modification single row, pay basis by work date, the four `IssueCorrectivePaycheckService` branches, entitlement re-reads, the QuickBooks fringe-hour fix, `remove_regime!` 409, the jsonb guard, the two-column FK. Lead direction for this round: prefer fail-closed refusals over full support, and record deferred support as open items.

| Item | Resolution | Where |
|---|---|---|
| 1 Voiding a negative supplemental | `void!` runs G5 and G6 against the post-void balance. Corrections that leave a chain below zero in a week with certified evidence are refused. G5 floors a chain at 0, so negative hours never offset another paycheck. Support deferred to CP-1.8b. | §3.6 step 0, §5.2 (No negative hours, Voiding a supplemental), O13, §8 |
| 2 Switch-off bypass of G5 | G5 and G6 run whenever the employee-workweek has certified evidence, whatever the switch state. Committed paychecks without certified lines count as ordinary hours. | D11, §1.3 table, §5.2 (Certified evidence, G5 step 3), §8 |
| 3 G6 misses an uncalculated sibling | G6 members include financially included runs holding entries with no paycheck yet. Supplementals are aggregated onto their original as one chain, so a 0-hour withholding supplemental never counts. Tested in §7.10. | §5.2 (Paycheck chains, G6), §7.10, §8 |
| 4 G7 lineage | Lineage is recomputed from the correction run's copy source, not the item. Calculation is refused for lineage employees with the switch off. Approve and commit block until every lineage employee has a certified paycheck (chosen over restricting deletion, because it catches every removal route). `void!`, `create_correction_run!` and `reopen_unpaid!` each refuse with the switch off or unentitled; void is refused too, so a certified run is never left voided with no buildable replacement. §3.6 and §7.11 wording fixed. | §1.3, §3.6 step 0, §5.2 G7, §7.11, §8 |
| 5 Echo rule | (Superseded in round 4 by the marker, §1.4.) Explicit per-field intent: calculator-owned fields are read-only with "Take over", and the request carries `claimed_fields`. An untouched echo never claims, a take-over claims even at the same value, and a changed unclaimed value is refused (422). The rule applies before both controller assignments. Ownership is single-rate only, because bucket-derived scalars never carry it. | D2, §1.4 steps 1–2, §8 |
| 6 Native time vs certified | Fail closed both ways: a paycheck with native-clock allocations and certified entries can't be calculated; `NativePayApply` refuses rows with calculator-owned fields or entries, checked in `row_problem` before `unchanged?`. No claim logic in `NativePayApply`. Reconciliation deferred to CP-1.2. | D2, §1.4 step 7, O12, §8 |
| 7 Zero fallback rate | Positive, dated and priced required for the recorded, sole active and compensation rates alike; zero is never replaced by the WD base. | §1.5 step 4, §8 |
| 8 Weekly pay on copy | `TimeEntries.weekly_pay_problems` is extracted from `Batch#check_weekly_pay` and reused by `create_correction_run!` against the target period before the run is created. June 7–18 example refused. | §3.6 step 0, §7.11, §8 |
| N Misaligned-schedule warning | Computed `CertifiedPayroll::ScheduleAlignment` over the next 6 periods, shown in a new `activation_warnings` list and on the hours page. The G6 message names the conflicting payrolls and says covered work needs an aligned weekly schedule. | §5.2, §8 |
| N Private-week rounding exception | Recorded in SPEC §5.2 step 7 with the $10.005 × 2 example. | §6, SPEC.md §5.2 |
| N Entry-rate wiring | `TimeEntries.grid_lines`, `HoursPresenter.employees` and `HoursPresenter.warnings` added. Rate warnings are keyed by employee and wage rate and run on private rows. | §1.5 |
| N Entitlement re-read scope and lock order | `FinalGate` re-reads only when the switch is open and the run has certified entries or lines. `void!`, `create_correction_run!` and `reopen_unpaid!` take Organization `FOR SHARE` before `Company`. | §1.3, §3.6 step 0 |
| N `PayrollItemsController` rescues | `RateResolver::Error` and the new `CalculationError` return 422 at `:225` and `:276`. | §2.1 |
| N CP-1.5 apprentice grouping | Journeyworker or apprentice status stays in the WH-347 row key. | §4.1 note, BUILD_PLAN.md CP-1.5 |

## Review round 4 resolution

Re-reviews of `cbf0bf7`: GPT (7 blocking, 3 non-blocking; goldens 14/14) and Gemini (3 blocking, 3 non-blocking; goldens match). Both verified: switch-independent G5/G6, uncalculated siblings, positive dated rates, the SPEC private-week exception, schedule alignment, entitlement and lock order.

**Strategy change (lead decision).** Listing write paths one at a time didn't converge. Revision 5 rests safety on two mechanisms that don't depend on the path that wrote the data:
- **(A)** a durable certified-calculated marker per paycheck, with an audited Reset (§1.4);
- **(B)** one money gate, `CertifiedPayroll::FinalGate`, at approve, commit, void, correction-run creation and correction issue (§5.4).

Per-path checks are now early refusals only (§5.6). §5.5 lists the invariants and maps every finding from rounds 1–4 to the one that guarantees it.

| Item | Resolution | Where |
|---|---|---|
| (A) Marker | Set by every certified calculation, including bucketed and holiday-only paychecks; never cleared automatically. While set: ordinary calculation refused, regular and overtime hours read-only (model validation plus DB trigger), correction copy carries 0 hours plus entries. Only `ResetPay` clears it, and Reset zeros hours, rows, gross and lines with an `AuditLog`. `claimed_fields` and Take over removed. | D2, §1.4, §3.6 step 2, M1–M3 |
| (B) FinalGate | Runs at every money boundary inside the held locks, for every employee with certified evidence. Checks: E entitlement; F1 freshness and completeness (rebuild equals saved lines, rows and gross; switch-off and entries-removed cases); F2 period rules on current dates and layers; F3 G5/G6 with orphan supplementals and once-per-paycheck counting; F4 native exclusion through correction references; F5 G7 lineage. | D11, §5.4, I1–I12 |
| GPT 1 Deleting the last entry leaves payable gross | Marker refuses ordinary calculation; F1(c) blocks until Reset. Golden 7.16. | §1.4, §5.4, §7.16 |
| GPT 2 / Gemini B1 Bucketed ghost hours | Marker set on bucketed paychecks; bucket regular and overtime hours read-only. Golden 7.17. | §1.4, §7.17 |
| GPT 3 Stale echo after entries cleared | Unchanged echoes are harmless; changes refused; marker blocks ordinary pay. | §1.4 step 2 |
| GPT 4 Orphan supplementals | Counted as their own member, never dropped. Golden 7.19. | §5.2 (Paycheck chains), §7.19 |
| GPT 5 Native lineage through correction | F4 checks the correction reference and the copied native context. Golden 7.20. O12. | §5.4 F4, §7.20 |
| GPT 6 / Gemini B3 PATCH dates; regime added later | F2 at the gate on current dates and layers; PATCH 422 as early refusal. Golden 7.18. | §5.4 F2, §5.6, §7.18 |
| GPT 7 `PayrollItemsController#create` rescue | Added with `update` and `recalculate`. | §5.6 |
| Gemini B2 G7 | Scoped to the copied items (`where(payroll_reversed_at: nil).reportable`, legacy dispositions excluded). Switch off: paid lineage employees need certified lines. Switch on: block only ordinary worked hours without lines. Removed workers never block. The phantom "record why" wording is removed. | §5.2 G7 |
| GPT non-blocking: legacy dispositions, double count, messages, `run_payroll` 422 | Lineage uses `.reportable`; each paycheck contributes once; timecard and intake messages; `run_payroll` reports per-employee errors in `results.errors` (no 422 promised). | §5.2, §5.6 |
| Gemini N1 `claimed_fields` order | Moot: removed. | §1.4 |
| Gemini N2 `NativePayApply` with no item | Looks up entries by `(pay_period_id, employee_id)`. | §5.6 |
| Gemini N3 "certified evidence" | One defined term (entries, lines, marker, snapshot, lineage), used in §3.6, §5.2 and §5.4. | §5.2 |
| Goldens | All 14 kept; 7.16–7.20 added for the marker and gate cases. | §7 |

## Review round 5 resolution

Re-reviews of `8fea520`: GPT (7 blocking, 2 non-blocking; goldens 19/19) and Gemini (2 blocking, 6 non-blocking; goldens verified). Both confirmed the marker plus FinalGate structure: no stale-line bypass in F1; F2 complete for period edits, layer adds, layer date changes and WD revisions; orphan-supplemental counting correct under FLSA, CWHSSA and 22 GCA § 3107; copy-source scope and the crew rule fixed. The lead designated this the final design round; further edge cases of the same kind go into the §10 checklist.

| Item | Resolution | Where |
|---|---|---|
| 1 Switch-off counting and deadlock | (a) A paycheck counts by what it pays: certified hours only if it delegates, otherwise effective ordinary hours. (b) With the switch off, outside G7 correction runs, entries without lines, marker or snapshot aren't certified evidence; G4, F2 and F4 skip them. (c) `TimeEntries.discard!` removes entries with the switch off, audited, so the run can be paid or deleted. (d) `ResetPay` works with the switch off or unentitled. | §5.2 (definition, Each paycheck contributes once), §1.4 steps 3 and 8, I4, I14, §10 E3, G1–G3 |
| 2 Marker DB enforcement | Trigger guards bucket worked hours by normalized identity (additions, removals, changes). The calculator permission is scoped to one paycheck id and restored in `ensure`. Reset is one authorized transition: full zeroed state, no rows or lines or snapshot, and an audit row from the same transaction, without the calculator permission. `writing_certified_hours` wraps `save!` at `payroll_item.rb:874` too. Reset clears `calculation_context_snapshot["certified_payroll"]`. | §1.4 steps 3–4, M2, M3, §10 B4–B6 |
| 3 F5 at correction issue | F5 (and F6) run on the corrected paycheck inside the issue transaction; switch-on G7 counts salary as well as ordinary hours. | §5.4 table, §5.2 G7, I7, §10 F5 |
| 4 Native lineage through delete and recreate | Native lineage is recomputed from the run's source chain plus the employee, at calculation and in F4. §7.20 has the delete-and-recreate variant. | §1.4 step 7, §5.4 F4, I6, §7.20, §10 F6 |
| 5 Individual reversal | `ReversePaycheckService` applies the same switch and entitlement rule as a void, under Organization → Company → period → item. | §5.4 table, I12, §10 F7 |
| 6 Minimum wage on resolved lines | F6 checks every certified line against the higher of the Guam and federal minimum on its work date (federal kept as dated config). `PayrollWageWarnings#rates` reads delegated line rates. Golden 7.21. | §5.4 F6, §5.6, I13, §7.21, §10 A13 |
| N §7.10 recovery | Mentions Reset (or deleting B's draft paycheck). | §7.10, §10 E9 |
| N `apply_wage_rate_hours` | Leaves scalar hours alone on marked paychecks. | §1.4 step 2, §5.6 |
| N Weekly pay for H-2B | `weekly_pay_problems` skips regimes where `requires_weekly_pay` is not applicable; fixes Batch too. | §3.6 step 0, §10 D4 |
| N Orphan grouping in G6 | Orphan supplementals grouped by original, netted, then floored; listed as G6 members. | §5.2, §10 E5 |
| N F3 scope and F1(a) rows | F3 covers employees with certified evidence in any workweek the run overlaps; F1(a) checks every `regular`, `overtime` and cash-fringe row, with no stray rows. | §5.4, §10 C2 |
| Final round | New §10 acceptance checklist covering every money-boundary scenario from rounds 1–5. | §10 |

## Final review follow-ups

Both final reviews approved `a6ac0f8`: GPT (0 blocking, 6 non-blocking; goldens 20/20) and Gemini (0 blocking, 5 non-blocking). Gemini also confirmed that `TimeEntries.discard!` and `ResetPay` keep records as 29 CFR 5.5(a)(3), 3.4(b) and the Guam 6-year rule require, and that F6's dated sources are correct. The non-blocking follow-ups are folded in below; no further review round.

| Follow-up | Change | Where |
|---|---|---|
| F6 at approve and commit | Boundary table rows now list F1–F6; F6 tested independently at both. | §5.4, §10 A13 |
| SPEC §5.3 alignment | `ApprovalGuard` → `FinalGate` (all boundaries); the interim OT rule applies to all-private weeks too, counts each paycheck once, and G6 and F6 are listed. | SPEC.md §3, §5.3 |
| Reset audit inside a savepoint; committed-run guard | Audit-row check accepts subtransaction xids through the `pg_xact_status` pattern; `ResetPay` keeps the audit row and the `UPDATE` at one level. The marker trigger requires an uncommitted pay period, matching the line freeze. | §1.4 step 4, §10 B6, B6a, B7 |
| Switch reactivation | "Entries on a switch-open run" evidence and the delegation rule apply only to uncommitted runs; a committed ordinary run keeps counting its ordinary hours. | §5.2, §10 E3 |
| C2 deleted fringe row | Expected and saved earning-row sets must match both ways, including a deleted cash-fringe row with reduced gross and net. | §10 C2 |
| Minimum-wage warning and federal date | `minimum_wage_warnings` checks delegated lines per work date against `max(Guam, federal)`; copied correction paychecks stay excluded from the warning with F6 as the hard blocker; an unknown federal minimum fails closed like Guam. | §5.4 F6, §10 A13 |
| Native lineage across generations | Walks both `source_pay_period_id` and `superseded_by_id`, as `live_correction_holder` does. | §1.4 step 7, §10 F6 |
