# Scheduled loan deductions with carry-forward

Status: design, revision 4 (Dec 8, 2026), with the PR 2 API contract (§6.6), one §4.4 correction and the PR 2 review fixes below (three rounds). Requested by the firm's CPA; product
decisions made by Leon. This is a **general feature for any client**: a per-loan "when to deduct"
setting. The per-company switch exists only for a safe rollout. No client is named in code, data,
fixtures, tests, switch checks or labels. This is money code: paycheck deductions, loan ledgers and
pay stubs. All examples use synthetic employees and amounts.

Program: an add-on slice under the existing firm-ops program (M4.5), not a separate `/kickoff`.
The plan and acceptance tests per PR are in §12.

## Changes from the PR 2 review (Dec 8, 2026)

Gemini's adversarial money review of PR 2 (884da95) reproduced 4 blockers, 3 should-fix items and 3
nits with probe specs. Each is fixed in code, covered by `spec/services/loan_schedules/review_regressions_spec.rb`,
and refines the design as follows. PR 1's rules after 391a2d323 (payment kinds, the line freeze, decisions
deleted only with their run, the excluded view stopping at zero) hold in PR 2; recalculating a paycheck on an
approved or committed run is refused with "Unapprove this payroll before recalculating it" instead of the
freeze trigger's error.

| # | Finding | Fix | Section |
|---|---|---|---|
| B1 | A run answered as the month's scheduled payday could also list its own month as missed (another committed run being that month's scheduled payday by today's calendar). Covering it targeted the month twice: $200 for one month crashed commit, and with a carry it committed the wrong split. | When *R*'s line is `scheduled`, *M* itself is never a missed-month candidate: *R* takes *M*'s installment. Commit step 2 writes at most one due per loan and month and refuses a second one, never taking it as a retry. | §4.3, §5.5 |
| B2 | `already_recorded` (which lets staff answer "no scheduled installment") counted any scheduled loan of any employee on the run, so a paid-off loan's due let another loan's month be skipped. | It counts only loans that get a line on *R*: a financially reportable paycheck and `LoanSchedules.eligible?` on it. | §4.3 |
| B3 | A correction of a correction (reopen a correction run) wasn't a stand-in, so its month's scheduled payday was dropped and the month skipped. | Stand-ins, the calendar's recorded runs and the correction notice follow `source_pay_period_id` to the chain's root (bounded, cycle-guarded). | §4.2, §6.3 |
| B4 | A committed pay-date move into another month left the run's frozen lines on the old month: a later run then billed the wrong month, or crashed at commit. | Any cross-month move of a run with a scheduled-loan line is refused (void and redo). The month check also counts stand-ins. | §4.6 |
| S5 | A reversed paycheck still made its month "missed". | Missed-month detection skips lines on reversed paychecks. | §4.3 |
| S6 | The `later_month_recorded` card could name a voided run. | It names the run the line blocks on: committed, not voided. | §6.3 |
| S7 | A carry on a loan whose payroll deduction ended showed no warning. | `carried_not_eligible` whenever the loan isn't eligible today. | §6.3 |
| N8–N10 | Switch off still showed calendar cards; commit let a schedule `ArgumentError` escape; the next scheduled payday ignored a later first deduction date. | Board shows only the calculation error; commit refuses with the message; `NextPayday` starts at the loan's first deduction or balance date and builds each year's calendar once per worksheet. | §6.3, §5.5 |
| PR 1 freeze | PR 1's trigger refuses line writes on an approved run, and these workflows recalculate paychecks on an approved run before invalidating it, or never: `PayrollItemsController#create`/`#update` (auto-calculate) and `#recalculate`, `PayrollIntake::ApplyService#call` and `#apply_reviewed_import!`, `TimecardsController#apply_to_payroll`, and `PayrollImport::ImportService#apply!` / `#restore_without_hours!` (also when called outside `PayrollImportsController`). | Each calls `LoanSchedules.release_frozen_lines!` before it builds or recalculates a paycheck. On an approved, never-committed run it invalidates the approval (as the workflow does anyway afterwards), so the lines are rebuilt and the run is approved again. It acts only when the switch is on or the run already has lines, so a company without scheduled loans keeps today's order (switch-off golden unchanged). | §3.5 |
| PR 1 | A due waived after its run committed: how a recalculation treats it. | Decided in §3.5: a run that has ledger entries is committed and never recalculated; its saved lines are the record. | §3.5 |

## Changes from the PR 2 re-check (Dec 8, 2026, round 2)

Gemini's re-check confirmed the 10 fixes above and reproduced 4 new problems in
`LoanSchedules.release_frozen_lines!` and its callers. Each is fixed and covered by
`spec/requests/api/v1/admin/loan_schedule_release_guards_spec.rb`, which fails on fee737c7f.

| # | Finding | Fix | Section |
|---|---|---|---|
| B1 | Release read the run's status, then invalidated the caller's copy. A commit landing in between was turned back into a draft, and a stale copy (loaded as draft or calculated) either left the run approved or dropped its approval history, which made it deletable. | Release locks and reloads the run, then acts only if it is still approved, never committed and editable (`can_edit?`, so a training baseline is left alone). `PayPeriod#invalidate_calculation!` raises `PayPeriod::FinalizedRunError` for a run committed in memory or in the database; every existing caller already acts only on an editable run. If the caller rolls back, the record is reloaded so it doesn't keep the draft. `ApplyService#apply_reviewed_import!` locks Company, then the pay period, before any row. | §3.5 |
| S2 | `ApplyService#call` released before its checks, outside the savepoint, so a rolled-back or all-skipped intake still unapproved the run. | It releases inside the session savepoint, only for a row that passed validation, exclusion, readiness and the hours choice and is about to be built. | §3.5 |
| S3 | `TimecardsController#apply_to_payroll` released before its exclusion and readiness checks; `return render` inside the lock commits, so a 422 or a "keep saved hours" answer unapproved the run. | It releases after those checks and after the keep-saved-hours answer, just before the paycheck is rebuilt. Keeping saved hours stays a no-op that commits only its audit record; a multi-rate refusal rolls the release back. | §3.5 |
| S4 | `ImportService#apply!` and `#restore_without_hours!` released before any row check, so an all-skipped import or a refused add-back unapproved the run. | `#apply!` releases per row, inside the row's savepoint, once the row clears its skip, overwrite and hours checks. `#restore_without_hours!` checks readiness and an existing row first, then releases and builds inside one transaction. | §3.5 |

## Changes from the PR 2 CodeRabbit review (Dec 9, 2026, round 3)

CodeRabbit's full review of PR 2 (0e347b1c8) left 16 threads. 12 are code findings; each is fixed, and each
fix has an example in `spec/services/loan_schedules/review_round3_regressions_spec.rb`,
`month_paydays_spec.rb` or `payroll_import/loan_schedules_import_spec.rb` that fails before it. The other 4
asked for stronger specs or recording notes, and those are done too.

| # | Finding | Fix | Section |
|---|---|---|---|
| 1 | A manual payment read "no ledger entries" before taking the loan lock. A commit that wrote the loan's first due in between let the plain path lower the balance with no `payment` entry, so owed could exceed the balance. | A manual payment takes `LoanSchedules.with_schedule_locks`, then the loan lock, and checks for entries under it. The carry-aware path now runs inside that held chain. Lock order is unchanged: Organization → Company → activation → loan. | §6.2, §6.4 |
| 2 | `Line#comparable` left out the schedule setting, so a pay-date offset change after calculation wasn't caught at approve or commit. | It compares the payday-defining columns (§2) of the line's schedule row. It doesn't compare the row id, so a deadline-only edit doesn't make the line stale. | §5.5 |
| 3 | An off-grid run returned the answerable `run_off_schedule` before the duplicate check. | The duplicate check runs first. Duplicates give `duplicate_period` with no override. | §4.2 |
| 4 | `NextPayday` projected every month with the schedule in effect after the run. | Each month uses the schedule row in effect for it. When rows with different payday columns touch the month or the 31 days before it, no estimate is shown. | §6.3 |
| 5 | `NextPayday` ignored recorded correction runs. | It uses the same recorded runs as `MonthPaydays` (`MonthPaydays.recorded_runs`). | §4.2, §6.3 |
| 6 | The `needs_review` card blocked runs that had no scheduled-loan line, though approve and commit don't. | `blocking` is true only while a scheduled-loan line on the run is waiting for the answer. Otherwise the question is informational. | §6.6 |
| 7 | One loan's due made "This payroll takes no scheduled installment" valid for the whole run, which could zero another loan's month. | It is valid only when at least one loan on the run has the month's due from a non-voided run and every loan with a line on the run has a due for the month, so no installment is skipped. A due from a voided run is already owed and carries. Decisions, the slot and the `already_recorded` card's actions all use this one check. | §4.3 |
| 8 | In the net-pay floor's protected pass, a child-support field's mirror on a same-name `other` deduction type wasn't protected. | A mirror row is protected by its source field. A standalone row still goes by its deduction type. | §5.3 |
| 9 | A contractor's worksheet amount for a field-linked scheduled loan suppressed the field mirror. Nothing posted instead, because `ContractorPayrollCalculator` never builds named rows, so the paycheck took $0. | On a contractor paycheck, scheduled loans with a worksheet amount post one named row at the validated amount. An explicit $0 still skips, and with no worksheet amount the field posts the target. Every-payday loans are unchanged (see the note below). | §5.3 |
| 10 | Applying a reviewed workbook didn't reconcile its retained loan match again, so a carry waived between preview and apply went unnoticed. | `ImportService#apply!` reconciles the row again under the apply locks for any employee with a scheduled loan. If the target or the match changed, that row errors with "Preview the import again before applying." `AddBackRestore` uses the same check (`LoanReconciliation.change_since_review`). | §5.1 |
| 11 | A collect-only target below the installment was reported as a capped final payment. | For a scheduled loan, the final-payment warning needs the target to equal the remaining balance. Otherwise the amounts are reported as a mismatch. | §5.1 |
| 12 | An explicit $0 in the active linked field's manual amount, next to a direct `loan_deduction`, raised "named deduction … is missing". | The guard reads the same explicit request as the calculator (`LoanSchedules.explicit_request`: the worksheet amount, else the linked field's manual or import amount), so an explicit $0 counts as a skip. | §5.5 |

**Switch-off (live) notes.** The PR keeps switch-off output byte-identical, so these fixes apply to scheduled loans
only. Checked on `origin/main` (805af917e) with every-payday loans:
- **9 happens on main today.** A contractor paycheck with a worksheet amount for a loan linked to a payroll field withholds $0 and commits no loan payment. It needs its own hotfix off main. (On main, recalculating after a default calculation also hits #1134's mirror-identity error first.)
- **12 happens on main today, and fails closed.** Calculation is refused with "named deduction … is missing". No money moves, but staff can't save the skip.
- **8 doesn't happen with the switch off.** The protected pass runs only when a scheduled loan has an amount on the paycheck. Main's documented floor order (§2) is unchanged.

## Changes in revision 4

Revision 3 (216566a) had a targeted cross-family review (Gemini): approved with changes, 1 blocker,
5 should-fix items and 3 nits, and no redesign. Each finding was checked against `origin/main` at
a5e8be0c5. **Every finding held.** One citation in R3-N3 was half right (see that row).

| Review id | What changed | Where | PR 1 |
|---|---|---|---|
| R3-B1 | Held: `employee_loan.rb:25` allows a nil `payment_amount`, and PostgreSQL accepts a row when a `CHECK` evaluates to NULL (`FALSE OR NULL`). The check is now `deduction_schedule = 'every_payday' OR (payment_amount IS NOT NULL AND payment_amount > 0)`, with a PostgreSQL spec that a scheduled loan with a nil amount is rejected. | §3.2, §12 | yes |
| R3-S1 | Held: `MigrationRehearsal::Cloner` calls `TestWorkspace::SetupCloner` for `migration_rehearsal` and `backup_snapshot` companies (`migration_rehearsal/cloner.rb:68, 81`), and `SetupSynchronizer#clear_replaceable_setup!` deletes every target loan (`setup_synchronizer.rb:81-90`). (1) The synchronizer also refuses when any target loan has `deduction_schedule <> 'every_payday'`, so a rehearsal's every-payday copies can never replace live scheduled loans. (2) `copy_loans!` keeps the source schedule and notes unchanged when `target_company.backup_snapshot?`; a snapshot is sealed and never runs payroll. | §8, §12 | yes |
| R3-S2 | Held: under S1 a void after switch-off can leave an every-payday loan with `owed > 0` while `with_open_switch!` raises `Off`. Two helpers now: `LoanSchedules.with_open_switch!` (raises when off) for scheduled-feature writes, and `LoanSchedules.with_schedule_locks` (same lock chain, never raises) for clearing a carry on an every-payday loan: payroll and manual payments (the §3.1 clamp), `mark_paid_off!` and `payment_amount` edits. `stop!` and moving `first_deduction_date` later stay refused while `owed > 0`; with the switch off, the message says to turn it on to waive or collect. | §6.2, §8 | yes (helpers) |
| R3-S3 | Held. Missed-month condition 1 now looks only at *S′* itself: a committed, non-voided run other than *R* that saved a `not_scheduled` or `collect_only` line for the loan. It never falls back to the voided run a correction run replaced. | §4.3 | – |
| R3-S4 | Held. PR 1: the `covers` check requires a non-empty JSON array for `take_missed_month` and `'[]'` otherwise; `line.decision_id` is the slot decision; each covered `missed` element stores the `decision_id` of the `take_missed_month` decision that covers it. PR 2: `target` is positive only for `scheduled`, `collect_only`, or `not_scheduled` with a covered missed month, so `needs_review` and `blocked` lines are always 0; the decision service checks that every `covers` loan belongs to the run's company (RLS doesn't look inside JSONB). PR 3: the worksheet branches on `target > 0`, and the card says "November's scheduled payday was Nov 15". | §3.2, §4.3, §5.2, §6.3 | yes (checks) |
| R3-S5 | Held: `scheduled_payment_for` (`employee_loan.rb:204`) has no `payroll_item:`, and `NamedPayrollLoanInput.options` (`named_payroll_loan_input.rb:51-59`) and the three import callers have no item. The predicate is now `LoanSchedules.eligible?(loan, pay_date:, payroll_item: nil, contractor: nil)`; the contractor branch requires an active field definition, as `repayment_schedule_active_on?` does (`employee_loan.rb:238-239`). Setting `first_deduction_date` from blank to a date while `owed > 0` counts as moving it later. | §3.5, §4.3, §5.1 | – |
| R3-N1 | Held. Step 2's switch-on rule also requires *G* to run through the end of *M*, and checks only recorded runs that overlap `[M.begin − L, g)`. | §4.2 | – |
| R3-N2 | Held. Decided: accept the rare case. A loan switched second payday → every payday → second payday can still match an old `not_scheduled` line and show a missed-month card; staff take it and set $0, or take it. Ignoring those lines would need a "schedule changed at" column and could skip a month silently when the loan is toggled with no payroll in between, which breaks the never-skip rule. | §4.3, §11 Q8 | – |
| R3-N3 | Mostly held. `#deduction_contribution_entries_for_item` is real: it memoizes `#build_deduction_contribution_entries` (`quickbooks_payroll_report_data.rb:207-210`), where lines 321 and 340 sit; §7 now names both. §9's sequence list is renumbered. §4.4: a closed Dec 31 with offset 0 happens whenever Dec 31 is a Friday, Saturday or Sunday on `fed_and_guam` (2027 and 2028 back to back), not "a few years in ten". | §4.4, §7, §9 | – |
| Year end | Revision 3's rule stays: a closed Dec 31 counts as a candidate, so Dec 15 asks before money moves. The `needs_review` card now asks the pay-date question staff know ("Dec 31, 2027 is a bank holiday. Will the Dec 16–31 payroll be paid on Fri Dec 31 (2027 W-2) or Mon Jan 3, 2028 (2028 W-2)?") with a one-click "Create the Dec 16–31 draft payroll with this pay date". The yes/no stays as a fallback. Checked first: creating that draft early sends no early reminder. With `payroll.firm_ops` on, cycle reminders are keyed by the cycle's dates and sent inside `days_before_due` of the files-due and approve-by deadlines whether or not the run exists (`payroll_reminder_service.rb:127-167`). With it off, "Upcoming" replaces "Create payroll" and both fire at `pay_date − days_before_due` (at most 14 days, `payroll_reminder_config.rb:6`), and "Overdue" only after the pay date. The run board lists the draft from creation (every uncommitted regular run, `firm_payroll_run_board_query.rb:168-185`), which is display only. Deferred to v1.1: a confirmed year-end pay date stored on the payday calendar. | §4.3, §4.4, §11, §12 | – |

PR 1 can start: every PR 1 item above is in §3.2, §6.2, §8 and §12.

## Changes in revision 3

Revision 2 (c101f6e) had a cross-family re-review (Gemini, xhigh): 5 blockers, 6 should-fix items
and 4 nits. It found the ledger, the lock order and switch-off safety sound, and asked for no
redesign. Each finding was checked against `origin/main` at af41556f6; the files it cites haven't
changed since 227f0080e, though line numbers can be off by a few. **Every finding held.** Two notes on
how they held: R2-B5's import guard is limited to scheduled loans, so that switch-off output stays
identical (see that row). And R2-S6.1 corrects revision 2: B6 held in full, not in part.

The "PR 1" column marks changes that touch PR 1 (schema, models, switch, cloner). PR 1 can start as
soon as this revision is approved.

| Review id | What changed | Where | PR 1 |
|---|---|---|---|
| R2-B1 | Held: `PayPeriodLifecycleService#commit!` sets `status: "committed"` (`pay_period_lifecycle_service.rb:151`) before `apply_ytd_and_loan_effects!` (`:160`), and `record_payment!` re-runs `scheduled_payment_for` (`employee_loan.rb:84`). For a scheduled loan, commit step 3 now checks `record_payment!` and `PayrollLoanConfigurationGuard` against the line already checked in step 1 (`taken == amount`, `amount ≤ target`), and doesn't run `Due` again after step 2 writes the due. Every committed-run and ledger query during a commit leaves out the run being committed and any entry it wrote. | §5.5, §4.3 | – |
| R2-B2 | Held: `scheduled_payment_for` returns 0 before `first_deduction_date` / `balance_as_of` (`employee_loan.rb:204-207`), and `ContractorPayrollCalculator#calculate` runs only path 2 (`contractor_payroll_calculator.rb:19-34`). There is now one eligibility predicate, `LoanSchedules.eligible?`, covering `active?`, `first_deduction_date`, `balance_as_of`, `repayment_schedule_active_on?` and, for contractors, an active linked payroll field. The line set, `Due`, `Lines.sync!`, the collect path, missed-month detection, commit step 1 and `scheduled_payment_for` all use it. An ineligible loan gets no line and no due. While `owed > 0`, a loan's `first_deduction_date` (or `balance_as_of`) can't move later. | §4.3, §5.1–§5.3, §3.5 | – |
| R2-B3 | Held, and simplified (see "Simplicity" below). A missed month is now worked out per loan, on every eligible regular run whether or not it is the scheduled payday, so a Dec 15 run committed before Dec 1, or an employee away on Dec 1, is still caught. "Take November's installment on this payroll" applies only to the loans listed on its card (the decision stores their `(loan, month)` pairs). The missed installment is an add-on to the line, so it never runs into `later_month_recorded`. | §4.3, §3.2, §5.2, §6.3 | yes (line and decision columns) |
| R2-B4 | Held: `ModuleSwitch.key_allowed_for_company?` is false in practice copies (`module_switch.rb:123`), and `with_open_locks` returns no activations there (`:248`), so a loan in a copy could never be reset. Decided by option (b): `SetupCloner#copy_loans!` copies every loan as every payday and adds a note to the copied loan's notes. The loan detail shows the note (PR 3). | §8, §11 Q7 | yes (cloner) |
| R2-B5 | Held: the three callers pass `loan.payment_amount \|\| 0` (`import_service.rb:655`, `add_back_restore.rb:199`, `loan_reconciliation.rb:203`), and `loan_reconciliation.rb:101` passes when the expected amount is $0. For scheduled loans, those callers now pass `requested_amount: :scheduled`, and the "final payment capped" branch also needs `expected_payment.positive?`. **One difference from the review:** that guard applies only to scheduled loans. An every-payday loan with $0 due has the same latent false pass today, and changing it would break the switch-off guarantee, so it gets its own issue, like the B2 guard edge. | §5.1 | – |
| R2-S1 | Held. (1) Seeded clients start on `pay_date_rule: "manual"` (`20260803121000_seed_production_pay_schedule_foundation.rb:26`, `pay_schedule_settings_controller.rb:163`). In step 2, an earlier schedule segment is now ignored when every period before the new segment that could land in the month is already a recorded run. So confirming an automatic schedule at switch-on causes no `needs_review`. (2) `Decider#keep_in_calendar_year_rule` returns `needs_decision` when the previous business day is before the floor (`payday_rule.rb:349-362`), and with an offset of 0 it always is. Case B now says so: the outcomes match `next_business_day`, but staff confirm each moved date. A proposal that crosses into the next year also counts the scheduled date as a candidate (a closed Dec 31, such as 2027). (3) Mon Mar 1, 2027 is Guam History and CHamoru Heritage Day under the default `fed_and_guam` calendar (`banking_calendar.rb:146`), so Sun Feb 28, 2027 moves to Tue Mar 2. Fixed in §4.4 and §10. | §4.2, §4.4, §4.5, §10 | – |
| R2-S2 | Held. A void after the loan moved to every payday can leave `owed > 0` on a loan that no longer collects it. Now: (1) a carried amount on any loan can be waived (permitted role, switch on), and the loan detail shows the warning and the waive control; (2) `mark_paid_off!` clears `owed` on any loan; (3) any payment on a balance-tracked loan that isn't on a schedule also writes a `payment` entry for `max(0, owed − new_balance)`, so `owed ≤ balance` always holds. A loan switched back to second payday with `owed > 0` collects it on the next scheduled payday. `Due` also caps `carried_in` at the balance as a guard. | §3.1, §3.3, §3.5, §5.2, §6.3, §6.4 | – |
| R2-S3 | Held: `with_open_locks` yields `activations: {}` and never raises (`module_switch.rb:247-262`). A new helper, `LoanSchedules.with_open_switch!(company)`, raises `ModuleSwitch::Off` unless the activation is in `activations`, and every guarded write uses it. `apply_scheduled_loan_collections!` runs before `PayrollLoanConfigurationGuard.validate!` (`payroll_calculator.rb:378`) and uses the shared predicate. | §5.3, §6.2, §8 | yes (helper and turn-off race spec) |
| R2-S4 | Held: `PayrollItemFieldEntry::SOURCES` is `employee_default manual import system` (`payroll_item_field_entry.rb:6`). The over-`target` check now covers every source except `employee_default`. The copy reset also strips `uncapped_amount` (as `payroll_field_input_applier.rb:41` does). `NamedPayrollLoanInput.options` (`named_payroll_loan_input.rb:54-59`) asks for `:scheduled`, and sets `eligible` for scheduled loans from the predicate, not from `target > 0`. | §5.3, §3.5, §6.3 | – |
| R2-S5 | Held: `EmployeeLoansController#destroy` checks only payments and deduction rows (`employee_loans_controller.rb:85`), and `SetupSynchronizer` deletes loans at `setup_synchronizer.rb:90`. Added `EmployeeLoan has_many :loan_schedule_lines, dependent: :restrict_with_error`. `destroy` and the synchronizer guard also check lines. | §3.2, §8 | yes |
| R2-S6 | Held. (1) `HourlyPayrollCalculator` and `SalaryPayrollCalculator` always call `calculate_retirement_contributions` (`hourly_payroll_calculator.rb:16`, `salary_payroll_calculator.rb:31`), which builds `@retirement_engine` (`payroll_calculator.rb:247`). So every W-2 paycheck recalculates taxes after a cut (`:588-598`), and **B6 held in full**; revision 2 said "in part", which was wrong. Contractors have no taxes. §2 is corrected. (2) Statement rows come from `QuickbooksPayrollReportData`, which emits path-2 amounts from field entries and skips their mirrored rows (`quickbooks_payroll_report_data.rb:321, 340`). So `deduction_loan_ids` reads both `deduction.employee_loan_id` and `entry.metadata["employee_loan_id"]`. (3) `PayStubGenerator#employee_payroll_current_facts` includes `loan_notes` only when there are any. | §2, §5.3, §7 | – |
| R2-N1 | The check uses `date_trunc('month', slot_pay_date::timestamp)::date = due_month` (immutable). The month-start check uses `EXTRACT(DAY FROM due_month) = 1`. | §3.2 | yes |
| R2-N2 | `PayPeriod has_many :loan_schedule_decisions` is declared after `has_many :payroll_items, dependent: :destroy` (`pay_period.rb:72`), so lines go first. The delete trigger also requires `committed_at`, `approved_at` and `unapproved_at` to be null, matching `deletable_unapproved_run?` (`pay_period.rb:283-285`). | §3.2 | yes |
| R2-N3 | Step 3 stand-ins are non-voided correction runs only (`correction_status = 'correction'`). §4.6 also refuses to move a committed run with a `scheduled` or `collect_only` line, or one with a missed-month add-on. | §4.2, §4.6 | – |
| R2-N4 | A checked manual payment applies `min(actual_payment, owed)`. The "confirmed automatic schedule" blocker lives in `ModuleSwitch.validate_turn_on_prerequisites!` (so both `turn_on!` and `turn_on_for_demo!` enforce it under the lock), and `CompanyModuleSwitchesController#activation_blocker_for` shows the same message through a shared method. The key does **not** join `NEW_SHAPE_DEMO_ONLY_KEYS`: it's a general client feature, and that list only refuses legacy demo companies. | §6.4, §8 | yes |
| Simplicity | The staff rule is unchanged: "second payday of each month, or the only one if a month has just one; a short or skipped amount carries to the next scheduled payday". `take_missed_month` is simpler than in revision 2. There is no longer a separate slot basis, a run-wide decision, or a "this month or the one before" window. A month is missed for a loan when the payday that is now its scheduled payday was committed with a `not_scheduled` line for that loan, and the month has no due. Any later eligible regular run for that loan finds it. One action, "Take November's installment on this payroll", appears only for those loans, and the line adds the installment on top of its own amount. The never-skip guarantee is kept: detection doesn't depend on run order, attendance on one run, or a two-month window. | §4.3 | yes |
| Own fixes | §4.5's Jan 1, 2027 biweekly row wrongly said `keep_in_calendar_year` and `previous_business_day` shift (the 7-day limit and the floor make it `needs_decision`). §10's bonus run moves off Mar 1, 2027, a Guam bank holiday. `NamedPayrollLoanInput.validate!` uses the "not the scheduled payday" message instead of "repayment is not active". An import with a carry names the split in its error. | §4.5, §5.1, §5.3, §10 | – |

## Changes in revision 2

Revision 1 (ff69aff) had a cross-family review (Gemini, xhigh) that found 7 blockers, 6 should-fix
items and 4 nits. Each finding below was checked against `origin/main` (227f0080e) before changing
the design. Every finding held. Where one held only in part, the row says so.

| Review id | What changed | Where |
|---|---|---|
| B1 | Off-cycle and correction runs with a "collect carried amounts" decision now have their own collect path in `apply_employee_deductions`. Before this, recurring items were off on those runs, so the decision collected $0 unless staff typed an amount for each employee. | §5.3 |
| B2 | For a scheduled loan, `scheduled_payment_for` returns `min(requested, target)` and needs `pay_period:` (without it, it raises). `record_payment!` checks against the line validated at commit, so a lowered or floor-capped amount commits. `PayrollLoanConfigurationGuard` passes `pay_period:` and accepts a scheduled loan whose line shows `taken = 0`. The guard failure also happens today for every-payday loans; that case is unchanged here (switch-off output stays identical) and should get its own issue. | §5.1, §5.5 |
| B3 | A balance-tracked loan's `due` is capped: `min(payment_amount, max(balance_before − owed, 0))`, with no row when that is 0. So `owed ≤ current_balance` always holds, and a payoff leaves nothing carried. The `record_addition!` system-waiver hack is gone. `mark_paid_off!` clears `owed`. `stop!` refuses while `owed > 0`. Approve and commit now compare the full set of expected lines (every active scheduled loan on the run) with the saved lines, reloaded under the locks. | §3.1, §3.3, §5.2, §5.5, §6.4 |
| B4 | Rewrote the payday algorithm. Schedule rows whose payday-defining columns are unchanged collapse into one segment. The lead-in is the schedule's real maximum offset, not 45 days. Real correction runs (`run_purpose: "correction"`) count as paydays. Boundary checks run before the month filter, across the year edge, and only on `needs_decision` / `calendar_unavailable` rows. An ambiguous row only matters if resolving it either way would change the outcome. Rules 7 and 8 are now hard blockers with their own messages and fixes, separate from the calendar question. A new section proves a normal semimonthly client never sees `needs_review`. | §4.2–§4.5 |
| B5 | `intake_setup_fingerprint` leaves out `deduction_schedule` when it is `every_payday`, so deploying the column changes no fingerprint. Writes that create or change a scheduled loan, and every schedule-ledger write, hold the switch activation `FOR SHARE`. `turn_off!` checks for scheduled loans and carried amounts under its own lock. Added the `PlatformModuleCatalog::SWITCHES` entry and the two-step key-constraint migration. Practice copies keep the loan's schedule and fail closed at calculation with a clear message. | §8 |
| B6 | Net-pay floor: while a scheduled loan still has an amount on the paycheck, garnishment, child-support and pre-tax rows in either deduction bucket are cut only after it. On `main`, taxes are recalculated after a cut only when the retirement engine runs. Either way, a catch-up can no longer cut a pre-tax row. | §5.3 |
| B7 | The three `payroll_import/*` callers pass `pay_period:`, with an import spec for the first payday ($0) and the second payday (with a carry). | §5.1, §12 |
| S1 | `reverse_payroll_payment!` writes `payment_reversal` whenever the original loan transaction has a schedule `payment` entry, whatever the loan's schedule is now. The loan detail warns if the loan is back on every payday. Waiver reversal is deferred; when it is built, it reverses the full waiver only (the unique index allows one reversal per waiver). | §3.3, §3.5 |
| S2 | `copy_payroll_items!` also resets copied payroll-field entries for scheduled loans (source back to `employee_default`, `loan_requested_amount` removed). A manual field amount above `target` is rejected, as a worksheet override is. | §3.5, §5.3 |
| S3 | Deleting a draft or calculated run deletes its decisions. The trigger allows `DELETE` only while the parent run is draft or calculated; the audit log keeps the history. | §3.2 |
| S4 | The `OpenRunInputs` hook is deferred (see the scope cuts), so its lock-order problem is gone. Waiver and decision writes take locks in the canonical order (Organization → Company → CompanyModuleSwitch → PayPeriod → EmployeeLoan). | §6.2 |
| S5 | `MonthPaydays` respects the schedule's start date, reports duplicate regular runs for one period instead of hiding them, and stops on an off-grid run that partly overlaps a projected period. `due` is written only when `scheduled_amount > 0`, and the write is idempotent. The committed pay-date correction guard checks both the old and the new month, and refuses any move of a run that recorded schedule entries. | §4.2, §4.6, §5.5 |
| S6 | Paper check stubs show the carry note when it fits and fall back to today's rows when it doesn't, so printing is never refused because of a note. Notes are matched to rows by loan id. AIRE JSON doesn't change. A note shows when a frozen line exists, not when the switch is on, so reprints match. | §7 |
| N1 | Check constraint: a `due` row's `slot_pay_date` is in its `due_month`. | §3.2 |
| N2 | Contractor paychecks: lines and commit effects come from the calculated lines, so Path 2 (payroll fields) works. The collect path doesn't apply to contractors in v1. | §5.3 |
| N3 | `MigrationPromotion::SetupSynchronizer` refuses, with a message, to replace loans that have schedule entries. | §8 |
| N4 | `PayrollItem has_many :loan_schedule_lines, dependent: :delete_all`. | §3.2 |
| Q2 | Decided: never skip a month. The loan deducts on the second payday of the month, or on the only payday when the month has just one. | §4.0 |
| Q4 | Decided: `super_admin`, `org_admin`, `admin`, `accountant`. | §6.1 |
| Scope | v1 cuts: no rule registry, options API or shared rule harness; no `OpenRunInputs` framework; no waiver-reversal endpoint or UI; no Installment Loan Report or XLSX changes; AIRE statement JSON untouched. | §1, §12 |
| Own fixes | §2 said `PaydayRule.year_calendar` replaces a voided run with its correction run. On `main` it doesn't (the spec passed only because it set `correction_status` with `update_columns`). The demo script's control employee (C) was paid off on Jan 15 and couldn't deduct again on Jan 31; C now has a larger balance. A payday projected in one month can later move to another (a pay date overridden at run creation, or a rule change mid-month). New backstops (missed month, already recorded) catch that instead of skipping or double-charging a month. | §2, §4.3, §10 |

## 1. What we are building

**The normal case (Leon):** for a semimonthly client, this is the same recurring loan deduction it
has today, taken only on the second of its two paydays each month. The amount is a fixed number that
staff type in. It is the amount taken on that payday, for example the month's total. The system never
calculates, splits or doubles it. More than that amount comes out only when an earlier scheduled
payday's deduction was skipped or short, and carry-forward exists only for that case. Biweekly clients
(where a month can have three paydays and only the second deducts) use the same rule and the same code.

| # | Decision (already made) | Where |
|---|---|---|
| 1 | A loan can deduct on **the second payday of each month**, by pay date, regular runs only, **or on the only payday when a month has just one**. With three paydays, only the second deducts. Every payday stays the default and is unchanged. Works for semimonthly and biweekly. | §4 |
| 2 | On that payday it takes the loan's amount exactly as staff typed it ("Amount taken each time"). The system never calculates or doubles it. | §5 |
| 3 | If the full amount can't come out (net pay too small, or staff lower or skip it), take what fits, never below $0 net, in the existing deduction order, and carry the rest to the next scheduled payday automatically. An admin, org admin or accountant can waive a carried amount with a required reason (audited). A balance-tracked loan never takes more than its balance. | §3, §5, §6 |
| 4 | Off-cycle, bonus, supplemental and correction runs never take scheduled loan deductions unless an admin, org admin or accountant overrides on that run (audited, with a reason). | §4.1, §6 |
| 5 | Pay stubs say it plainly: "Includes $50.00 carried from Nov 25, 2026". | §7 |
| – | Everything sits behind a new per-company switch, off by default. With it off, nothing changes for any client. | §8 |

**In v1 (before the Dec 24 freeze):** the loan setting, the ledger, calculation and commit, waivers,
run decisions, the worksheet and run board, and carried amounts on stubs (PDF, employee app, draft
preview and paper check stubs).

**Deferred to January:** a rule registry and options API, the worksheet-draft conflict framework
(p2.07 overlap), the waiver-reversal endpoint and UI, Installment Loan Report and XLSX changes, and any
change to AIRE's statement JSON. The loan detail screen shows the month-by-month history in v1.

## 2. How loans work today (the parts this touches)

Checked on `origin/main` at 227f0080e, again at af41556f6 for revision 3, and at a5e8be0c5 for revision 4.

- **Loan record.** `EmployeeLoan` (`api/app/models/employee_loan.rb`) has `tracking_mode` `balance_tracked` or `recurring_no_balance`, `payment_amount` (optional for older balance-tracked loans), `first_deduction_date`, `status` (`active`, `paid_off`, `suspended`, `stopped`) and, when balance-tracked, `current_balance`.
- **Three ways a loan reaches a paycheck**, all in `PayrollCalculator#apply_employee_deductions`:
  1. a legacy `EmployeeDeduction` whose deduction type links to the loan (`loan_for_deduction_type`);
  2. a payroll field assignment linked to the loan (`apply_linked_loan_field_rules!`), mirrored into a `PayrollItemDeduction` by `record_payroll_field_employee_deductions`;
  3. a per-paycheck worksheet override in `payroll_items.named_loan_payments` (`NamedPayrollLoanInput`, built by `apply_named_loan_repayments!`). Only explicit keys are built; an explicit `0` skips the loan on that paycheck.

  Paths 1 and 2 run only when `pay_period.recurring_items_enabled?` is true. Off-cycle and bonus runs usually set `includes_recurring_items` to false, so on those runs only path 3 can build a loan row.
- **Every path asks** `EmployeeLoan#scheduled_payment_for(pay_date:, requested_amount:)`. It returns 0 before `first_deduction_date` or `balance_as_of`, the requested amount for a recurring deduction, and `min(requested, balance)` for a balance-tracked loan. It is also called by `NamedPayrollLoanInput` (validate and options), `PayrollLoanConfigurationGuard`, `record_payment!`, and three import services: `payroll_import/import_service.rb`, `add_back_restore.rb` and `loan_reconciliation.rb`.
- **Separate direct amount.** `payroll_items.loan_deduction` is a one-time worksheet amount with no loan identity. It is out of scope and unchanged.
- **Net-pay floor.** `reconcile_available_pay!` calls `cap_deductions_to_available_pay!` until net pay is at least 0, cutting in this order: custom deductions (last first); payroll-field deductions, pre-tax and post-tax (last first, mirrored rows follow); itemized `PayrollItemDeduction` rows (last built first, so named-loan rows go before employee-deduction rows); then additional withholding, Roth, retirement, the direct loan amount and insurance. `HourlyPayrollCalculator` and `SalaryPayrollCalculator` always build the retirement engine, so every W-2 paycheck recalculates taxes after each cut; contractor paychecks have no taxes. Correction entries skip the floor.
- **Ledger.** The ledger moves only at commit. `commit!` sets the run's status to `committed` first, then calls `PayPeriodLifecycleService#apply_ytd_and_loan_effects!`, which locks the employees' loans in `(employee_id, id)` order. Then, for each item, `PayrollCalculator#apply_loan_payments!` runs `PayrollLoanConfigurationGuard.validate!` and `EmployeeLoan#record_payment!`. `record_payment!` is idempotent per `(loan, payroll_item)` and compares the row's `loan_schedule_snapshot` with the live loan. It also requires `scheduled_payment_for(pay_date:, requested_amount: amount) == amount`. The items the commit iterates are loaded with `includes` before the loan locks.
- **Manual ledger changes.** `mark_paid_off!` writes a manual `payment` for the remaining balance. `record_addition!` adds to the balance and reactivates the loan. `stop!` closes a recurring deduction.
- **Reversal.** A run void (`PayPeriodCorrectionService.void!`), a single paycheck reversal (`ReversePaycheckService`) and an unpaid reopen (void plus correction run) all call `EmployeeLoan#reverse_payroll_payment!`. It appends an `adjustment` linked by `reverses_transaction_id`, restores the balance and reactivates a paid-off loan. A correction run is created with `run_purpose: "correction"`. Its items copy `named_loan_payments` **and every `payroll_item_field_entry`**, including manual overrides and `loan_requested_amount` metadata.
- **Supplemental corrective paychecks** refuse any loan change (`CorrectivePayrollComponents#validate_loans!`).
- **Pay schedule.** `CompanyPayScheduleChangeService` closes the current `CompanyPaySchedule` row and inserts a new one **on every save**, including deadline, cutoff, workweek and notes edits and confirming an inferred schedule. Payday-defining columns: `frequency`, `period_rule`, `period_start_weekday`, `period_anchor_date`, `pay_date_rule`, `pay_date_offset_days`, `payday_exception_ends_on`. Pay dates are at most 7 days after the period end (`MAX_PAY_DATE_OFFSET_DAYS`), up to 31 under an approved exception. The legacy `semimonthly_15th_and_month_end` preset pays 13–16 days after the period end.
- **Paydays.** `PaydayRule` applies the weekend/holiday rule (`keep_in_calendar_year`, `previous_business_day`, `next_business_day`, `no_shift`) from the company's settings. A forward shift stays within the legal limit; a backward shift never lands on or before the period end (the floor). Otherwise the row is `needs_decision`, with a proposal that staff confirm when they create the run. `PaydayRule.year_calendar(schedule, year)` merges recorded runs with projected paydays. Its recorded set is `run_purpose: "regular"` runs only, one per end date (`.uniq(&:end_date)`). So a real correction run is left out and its period is re-projected, and duplicate runs are hidden. It lists only rows whose `pay_on` or `scheduled_on` is in the year, and `previous_on` / `next_on` are set on `shifted` rows as well as `needs_decision` rows.
- **Switches.** Per-company switches are `ModuleSwitch` keys stored as `CompanyModuleSwitch` rows. A new key also needs a `PlatformModuleCatalog::SWITCHES` entry and a change to the `company_module_switches_key_check` constraint (add the key without validating, then validate in a second migration, as for `payroll.firm_ops`). `ModuleSwitch.on?` is a read-only `EXISTS` and must not authorize a write. `turn_off!` locks the activation `FOR UPDATE`; `with_open!` / `with_open_locks` take it `FOR SHARE`. `with_open_locks` doesn't raise when a key is off: it yields only the open activations (none in a practice copy), so callers must check. Commit, void and corrective flows lock `PAYROLL_LIFECYCLE_LOCK_KEYS` `FOR SHARE`. Practice copies never see a switch as on, and `TestWorkspace::SetupCloner#copy_loans!` copies loans with all their attributes (`setup_cloner.rb:172-186`).
- **Digests and fingerprints.** `PriorProviderHistory::SourceAdapter.digest` hashes the full attributes of `pay_periods`, `payroll_items`, `payroll_item_deductions` and `payroll_item_field_entries`, so this design adds no columns to them. `PayrollCalculationContext.intake_setup_fingerprint` hashes every `employee_loans` attribute, so a new loan column must be left out of it while it has its default value.

## 3. Data model

### 3.1 Principle: carry-forward is derived, never stored as a running balance

What an employee owes on a scheduled loan is the sum of an append-only ledger:

```
owed(loan) = Σ due + Σ payment_reversal + Σ waiver_reversal − Σ payment − Σ waiver
```

There is no "carried amount" column to keep in sync. Voids, unapprovals, recalculations, deleted runs
and correction runs change the total only by appending rows, and each row is unique to the event that
caused it, so nothing can be counted twice or dropped (§3.5). `waiver_reversal` stays in the schema;
nothing writes it in v1.

Invariants, checked under the loan row lock on every write:

- `owed ≥ 0`.
- **Balance-tracked loans: `owed ≤ current_balance`.** A due is capped so that it holds (§5.2), and every other write keeps it: a payment lowers both by the same amount, a payment reversal raises both, an addition raises only the balance, a waiver lowers only `owed`, and a manual payment applies at least `owed − new_balance` to the carry (§6.4). A payroll payment on a loan that is **not** on a schedule but still has `owed > 0` (a void after it moved to every payday, R2-S2) also appends a `payment` entry for `max(0, owed − new_balance)`. `mark_paid_off!` clears `owed` on any loan. So a paid-off loan (balance 0) always has `owed = 0`.

A loan with no schedule entries skips all of this after one indexed `EXISTS`, so every-payday loans behave exactly as today.

### 3.2 Migration sketch

```ruby
class AddLoanDeductionSchedules < ActiveRecord::Migration[8.1]
  def change
    # 1. Loan setting. The default keeps every existing loan on today's behavior.
    add_column :employee_loans, :deduction_schedule, :string, null: false, default: "every_payday"
    add_check_constraint :employee_loans,
      "deduction_schedule IN ('every_payday', 'second_payday_of_month')",
      name: "employee_loans_deduction_schedule_check"
    add_check_constraint :employee_loans,
      "deduction_schedule = 'every_payday' OR (payment_amount IS NOT NULL AND payment_amount > 0)",  # R3-B1
      name: "employee_loans_scheduled_payment_amount"

    # 2. Append-only schedule ledger.
    create_table :employee_loan_schedule_entries do |t|
      t.bigint  :company_id, null: false
      t.bigint  :employee_loan_id, null: false
      t.string  :entry_type, null: false   # due | payment | payment_reversal | waiver | waiver_reversal
      t.decimal :amount, precision: 10, scale: 2, null: false
      t.date    :due_month                  # due: first day of the month the installment belongs to
      t.date    :slot_pay_date              # due: the pay date of that month's scheduled payday
      t.bigint  :pay_period_id              # due, payment, payment_reversal: the run that wrote it
      t.bigint  :payroll_item_id            # payment, payment_reversal (null for manual payments)
      t.bigint  :loan_transaction_id        # payment, payment_reversal
      t.bigint  :reverses_entry_id          # waiver_reversal (no writer in v1)
      t.text    :reason                     # waiver, waiver_reversal
      t.bigint  :recorded_by_id             # required for waiver, waiver_reversal
      t.datetime :created_at, null: false
    end
    add_index :employee_loan_schedule_entries, [:employee_loan_id, :due_month], unique: true,
      where: "entry_type = 'due'", name: "idx_loan_schedule_one_due_per_month"
    add_index :employee_loan_schedule_entries, :loan_transaction_id, unique: true,
      where: "loan_transaction_id IS NOT NULL"
    add_index :employee_loan_schedule_entries, :reverses_entry_id, unique: true,
      where: "reverses_entry_id IS NOT NULL"
    add_index :employee_loan_schedule_entries, [:company_id, :employee_loan_id]
    add_index :employee_loan_schedule_entries, :pay_period_id
    # checks: amount > 0; entry_type in the list;
    #   due => due_month, slot_pay_date, pay_period_id present;
    #          EXTRACT(DAY FROM due_month) = 1;
    #          date_trunc('month', slot_pay_date::timestamp)::date = due_month   (N1; immutable, R2-N1)
    #   payment/payment_reversal => loan_transaction_id present;
    #   waiver/waiver_reversal => reason and recorded_by_id present;
    #   waiver_reversal => reverses_entry_id present.
    # FK (employee_loan_id, company_id) -> employee_loans (id, company_id);
    # FK (payroll_item_id, company_id) -> payroll_items (id, company_id);
    # plain FKs to pay_periods, loan_transactions, users, self.
    # UPDATE and DELETE rejected by trigger (db/migrate/support/audit_log_append_only_guards.rb).

    # 3. Run-level staff decisions.
    create_table :pay_period_loan_schedule_decisions do |t|
      t.bigint :company_id, null: false
      t.bigint :pay_period_id, null: false
      t.string :decision, null: false
      # scheduled_payday | not_scheduled_payday   answer needs_review on a regular run (§4.3);
      #                                           not_scheduled_payday also clears "already recorded"
      # take_missed_month                         this run adds the listed loans' missed installments (§4.3)
      # collect_carried_on_run                    off-cycle or correction run collects carried amounts
      t.jsonb  :covers, null: false, default: []  # take_missed_month only: [{employee_loan_id, month}] (R2-B3)
      #   PostgreSQL RLS doesn't look inside JSONB: the decision service checks that every
      #   employee_loan_id in covers belongs to the run's company (R3-S4).
      t.text   :reason, null: false
      t.bigint :decided_by_id, null: false
      t.datetime :revoked_at
      t.bigint :revoked_by_id
      t.text   :revoke_reason
      t.timestamps
    end
    add_index :pay_period_loan_schedule_decisions, :pay_period_id, unique: true,
      where: "revoked_at IS NULL AND decision <> 'take_missed_month'", name: "idx_loan_schedule_one_active_decision"
    # take_missed_month: several active rows per run are allowed (a loan can become missed after an
    # earlier decision). The decision service, under the pay period lock, refuses a (loan, month) pair
    # that an active decision on the run already covers, and refuses an empty covers list.
    # checks: decision in the list; reason 5-500 characters;
    #   (decision = 'take_missed_month' AND jsonb_typeof(covers) = 'array' AND jsonb_array_length(covers) > 0)
    #   OR (decision <> 'take_missed_month' AND covers = '[]'::jsonb)   (R3-S4)
    # Trigger: after insert, only the revoke columns may change. DELETE is allowed only while the
    # parent pay period is draft or calculated and its committed_at, approved_at and unapproved_at are
    # null (the run itself is being deleted; matches PayPeriod#deletable_unapproved_run?).  (S3, R2-N2)

    # 4. Calculation output, one row per paycheck and scheduled loan (rebuilt on every
    #    calculation, frozen once the run is approved, like payroll_item_deductions).
    create_table :payroll_item_loan_schedule_lines do |t|
      t.bigint  :company_id, null: false
      t.bigint  :pay_period_id, null: false
      t.bigint  :payroll_item_id, null: false
      t.bigint  :employee_loan_id, null: false
      t.string  :slot_status, null: false    # scheduled | not_scheduled | collect_only | needs_review | blocked
      t.string  :blocked_reason              # already_recorded | later_month_recorded | missed_month | duplicate_period
      t.string  :slot_basis, null: false     # schedule | staff_decision | run_override
      t.date    :slot_month, null: false     # M, the run's own month
      t.integer :payday_position             # this run's position among the month's paydays, when known
      t.jsonb   :month_paydays, null: false, default: []  # [{period_end, pay_on, status, pay_period_id}] used
      t.bigint  :company_pay_schedule_id     # the schedule segment used
      t.bigint  :decision_id                 # the slot decision (scheduled_payday | not_scheduled_payday |
                                             #   collect_carried_on_run); missed-month decisions are per entry in `missed`
      t.bigint  :switch_activation_id, null: false
      t.decimal :scheduled_amount, precision: 10, scale: 2, null: false  # this month's installment; 0 if none
      t.jsonb   :missed, null: false, default: []  # [{month, slot_pay_date, amount, covered, decision_id}] (R2-B3, R3-S4)
      t.decimal :missed_amount, precision: 10, scale: 2, null: false, default: 0  # sum of covered amounts
      t.decimal :carried_in, precision: 10, scale: 2, null: false
      t.jsonb   :carried_from, null: false, default: []  # [{ "pay_date": "2026-11-25", "amount": "50.00" }]
      t.decimal :target, precision: 10, scale: 2, null: false
      t.decimal :requested, precision: 10, scale: 2                      # staff worksheet amount, if any
      t.decimal :taken, precision: 10, scale: 2, null: false             # final row amount after the floor
      t.boolean :balance_capped, null: false, default: false
      t.timestamps
    end
    add_index :payroll_item_loan_schedule_lines, [:payroll_item_id, :employee_loan_id], unique: true
    add_index :payroll_item_loan_schedule_lines, [:employee_loan_id, :slot_month]
  end
end
```

All three tables carry `company_id NOT NULL`, use `CompanyFromParent` / `inherit_company_from`, are
added to `RlsTables::RLS_PROTECTED_TABLES` (`api/lib/rls_tables.rb`), and get RLS enabled and forced
(the migration re-runs `db/rls_policies.sql`, as
`20261201010000_create_federal_deposit_schedule_determinations.rb` does). Add each table to the
company-isolation RLS spec, and to the company organization-move guard if that guard lists tables.

Associations:
- `EmployeeLoan has_many :schedule_entries, dependent: :restrict_with_error` and `has_many :loan_schedule_lines, dependent: :restrict_with_error` (R2-S5). Loan delete is refused when either exists; `EmployeeLoansController#destroy` checks both next to its payment and deduction-row checks and returns its existing 422 message, never a 500 from the foreign key.
- `PayrollItem has_many :loan_schedule_lines, dependent: :delete_all` (N4), so the `:verified_empty` cleanup in `run_payroll` can destroy an item.
- `PayPeriod has_many :loan_schedule_decisions, dependent: :delete_all` (S3), declared **after** `has_many :payroll_items, dependent: :destroy`, so the items' lines (which reference `decision_id`) are deleted before the decisions (R2-N2).

The switch key itself needs two more migrations (§8).

### 3.3 What writes each entry

| Entry | Written by | When | Uniqueness |
|---|---|---|---|
| `due` | `LoanSchedules::CommitEffects` in `apply_ytd_and_loan_effects!` | Commit of a run whose line for the loan is `scheduled` with `scheduled_amount > 0`: the run's month, for `scheduled_amount`. Also one per covered `missed` entry: that month, for its amount, with that month's `slot_pay_date` (§4.3, §5.5). Amounts are already capped for balance-tracked loans (§5.2). | one per loan per month; the write is idempotent |
| `payment` | `EmployeeLoan#record_payment!` (same lock and transaction as its `LoanTransaction`); never more than that transaction's amount (PR 1 trigger) | Commit, for each positive row of a scheduled loan, amount = the transaction's actual payment. A payroll payment on a balance-tracked loan that isn't on a schedule but has `owed > 0`, for `max(0, owed − new_balance)` when positive (R2-S2). A manual payment applied to the carry (§6.4), and `mark_paid_off!` on any loan with `owed > 0` (§6.4). | one per `loan_transaction_id` |
| `payment_reversal` | `EmployeeLoan#reverse_payroll_payment!` | Run void, paycheck reversal, unpaid reopen: whenever the reversed transaction has a `payment` entry, **whatever the loan's schedule is now** (S1). | one per reversal `loan_transaction_id` |
| `waiver` | `LoanSchedules::Waiver` | Permitted role (§6.1), with a reason, amount ≤ `owed`, switch on. Any loan with `owed > 0`, including one now on every payday (R2-S2). | — |
| `waiver_reversal` | nothing in v1 | Deferred. When built: full amount only, permitted role, switch on. | one per waiver |

On a commit, `due` is written before `payment` in the same transaction, so `owed` never dips below
zero in the middle of a commit.

### 3.4 Carried-from dates (for stubs and the loan detail)

Computed, not stored in the ledger: apply total credits
(`payments − payment_reversals + waivers − waiver_reversals`) to `due` rows oldest first. The dues left
uncovered, with their `slot_pay_date`s, are the carried amounts. At calculation that list is frozen
into `payroll_item_loan_schedule_lines.carried_from`, so a posted stub never changes later.

### 3.5 Lifecycle effects

| Event | Ledger | Lines | Why it can't double-count or lose money |
|---|---|---|---|
| Calculate / recalculate | none | rebuilt | Calculation is read-only, as today. |
| Approve | none | revalidated, then frozen (§5.5) | — |
| Paycheck recalculated on an approved run (worksheet auto-calculate or recalculate, payroll intake, reviewed import, timecard, payroll import or add-back) | none | once a paycheck clears the workflow's checks and is about to be rebuilt, the approval is invalidated, then the lines are rebuilt (`LoanSchedules.release_frozen_lines!`, only when the switch is on or the run has lines). Release locks and reloads the run and acts only on one still approved, never committed and editable; a workflow that refuses or skips every paycheck, or rolls back, keeps the approval. `PayPeriod#invalidate_calculation!` refuses a committed run. | The run must be approved again, so approve revalidates the rebuilt lines. A paycheck removed from an approved run (`PayrollItemsController#destroy`, a reviewed no-pay decision in `ImportChanges`) invalidates first too (PR 1). |
| Unapprove | none | editable again; the next calculation rebuilds them | Nothing was written. |
| Delete a draft or calculated run | none | deleted with the items; decisions deleted (S3) | Only committed runs write entries, and committed runs can't be deleted. |
| Commit of the month's scheduled payday | `due` per `scheduled` line with `scheduled_amount > 0`; `payment` per positive row | revalidated under locks (§5.5) | `due` unique per loan and month; `payment` unique per loan transaction; the existing `(loan, payroll_item)` index stops a second payment. |
| Commit of any other run | `payment` only for `collect_only` lines | revalidated | Collect targets are limited to `owed`; no `due`. |
| Commit of a regular run with a covered missed month (R2-B3) | a `due` for that earlier month per covered loan, then `payment` | revalidated | One due per loan and month (unique index); the decision covers only the listed loans; the add-on never counts as the run's own month. |
| Void run / reverse paycheck | `payment_reversal` per reversed payment that had a `payment` entry; the `due` stays | — | The money goes back on the books as owed; the month's installment still exists, so it carries to the next scheduled payday. |
| Unpaid reopen (void + correction run) | as void | the correction run rebuilds them | A correction run is not a scheduled payday (decision 4). `copy_payroll_items!` drops copied `named_loan_payments` keys for scheduled loans and resets their copied payroll-field entries to `employee_default` without `loan_requested_amount` or `uncapped_amount` (S2, R2-S4), so nothing acts as a hidden override. |
| Commit of a correction run | `payment` only with an active `collect_carried_on_run` decision | — | As for other runs. |
| A fresh regular run for a voided scheduled payday (not a correction run) | `due` already exists from the voided run, so `scheduled_amount = 0`; `payment` for the carry | — | No second due (S5). |
| Committed pay-date correction | none | — | Refused for a run with schedule entries, for a move into another month of a run with any scheduled-loan line, and for a move that would change either month's scheduled payday (§4.6). |
| Loan paid off by payroll | `payment` | — | With the capped due, `owed` reaches 0 with the balance (§3.1). Nothing carries. A void of the payoff restores both. |
| `mark_paid_off!` | `payment` entry for `owed`, linked to the manual transaction, on any loan with `owed > 0` (R2-S2) | — | Clears the carry with the balance. |
| Payroll payment on an every-payday loan with `owed > 0` (left by a void, S1) | `payment` for `max(0, owed − new_balance)` when positive (balance-tracked only) | — | Keeps `owed ≤ balance` (R2-S2). The loan detail shows the carry with a warning; it is waived, or collected after switching back to second payday. |
| `record_addition!` | none | — | `owed ≤ balance` still holds; nothing old revives. |
| Waiver recorded after a run committed, covering that run's due (PR 1's open question) | `waiver` | none: the committed run's lines stay as saved | Only a committed run has ledger entries, and a committed run is never recalculated (its lines are frozen, PR 1). Its run board shows its saved lines, never a fresh computation, so a later waiver doesn't make it look stale or change its numbers. A computation that leaves a run out (§4.3, §5.5) applies credits to the remaining dues oldest first; credit left over is dropped, not carried as a negative amount (the excluded `owed` stops at zero), so a waiver never lowers another month's target or the run's own installment. |
| Suspend / reactivate | none | — | No dues accrue while suspended (no line, no due). `owed` carries through; the reactivate dialog shows it. |
| `stop!` (recurring loans) | none | — | Refused while `owed > 0`: "Truck loan has $60.00 carried. Collect it on a payroll or waive it before stopping." |
| Loan schedule changed (every ↔ second payday, payment amount, first deduction date) | none | stale | Commit drift check (§5.5). Switching second payday → every payday needs `owed = 0` (collect or waive first). Switching every payday → second payday is allowed with `owed > 0`: it collects on the next scheduled payday, and `owed ≤ balance` caps it. While `owed > 0`, `first_deduction_date` and `balance_as_of` can't move later, and setting either from blank to a date counts as moving it later: "Truck loan has $60.00 carried. Collect or waive it before moving the first deduction date later." (R2-B2, R3-S5). Past dues keep their amounts. |

## 4. Which payday deducts

### 4.0 The rule

A `second_payday_of_month` loan deducts on **the second payday of the month (by pay date), or on the
only payday when the month has just one**. In a month with three paydays, only the second deducts.
Every month gets exactly one installment, never two and never none.

For a semimonthly client, a month has two paydays, and the later one deducts. A month can have one or
three paydays only when a weekend or holiday moves a month-end payday into the next month. Example:
if November's month-end payday moves to Dec 1, November has one payday (Nov 15) and December has
three (Dec 1, Dec 15, Dec 31). Then:

| Payday | Deducts? | Why |
|---|---|---|
| Nov 15 | yes | November's only payday |
| Dec 1 | no | first of three in December |
| Dec 15 | yes | second of three in December |
| Dec 31 | no | third of three in December |

November is charged once (Nov 15) and December once (Dec 15). No month is charged twice: there is one
`due` per loan per month (unique index), a run takes an installment only when it records that month's
due, and a second run that would also count as the month's scheduled payday is blocked (§4.3). Two
deductions land in the same calendar month only when one of them is a carried amount from an earlier
month, or after an explicit, audited "take missed month" decision (§4.3).

Biweekly adds no code: a third payday in a month is simply not the second.

### 4.1 Which runs can be scheduled paydays

Only a run with `cycle = "regular"`, `run_purpose = "regular"`, `correction_status` null,
`parallel_run = false`, no `test_workspace_role`, status not `retired_history`. Everything else
(off-cycle tips, bonus, commission, final, adjustment, `cycle = "supplemental"`, correction runs,
parallel and practice runs) is **not a scheduled payday**. On those runs, scheduled loans are collected
only with an active `collect_carried_on_run` decision, and that collects only what is already carried
(`owed`), never next month's installment. A regular run that isn't the month's scheduled payday leaves
carried amounts for the next scheduled payday, unless it takes a missed month (§4.3).

Supplemental corrective paychecks can't collect even with a decision, because that flow refuses any
loan change (`CorrectivePayrollComponents#validate_loans!`). A paycheck that is a correction entry
(`correction_entry?`) never collects, because it bypasses the net-pay floor.

### 4.2 Algorithm: `LoanSchedules::MonthPaydays.for(pay_period)`

Computed once per run, independent of any loan. Let *R* be the run, *p* its pay date and *M* the
calendar month of *p*.

1. **Eligibility.** If *R* is not eligible (§4.1), the result is `not_scheduled` (or `collect_only` with an active collect decision). Stop.
2. **Schedule segment.** Let *S* be the `CompanyPaySchedule` row in effect on *p*. If *S* is `manual` or not `confirmed` → `needs_review`. Lead-in *L* = the most days a payday can fall after its period end on *S*: `max(pay_date_offset_days, 7)` for `days_after_period_end` (the offset itself under an approved exception), 16 for the legacy 15th/month-end preset. Load the company's rows effective at any time in the window `[M.begin − L, M.end]`, and merge consecutive rows whose payday-defining columns (§2) are equal into one segment. Deadline, cutoff, workweek and notes edits produce equal columns and merge away. Let *G* be the merged segment that contains *S*, starting on *g*.
   - If *G* covers the whole window, use it.
   - If *G* starts inside the window and runs through the end of *M* (`ends_on` blank or ≥ `M.end`), project *G*'s periods across the whole window anyway. If every projected row with a period end before *g* that could land in *M* (a step 4 candidate in *M*) matches a recorded eligible run, or its stand-in, for the same period end, and no recorded run that overlaps `[M.begin − L, g)` lies off *G*'s grid, use *G* (R3-N1: older runs under an earlier frequency don't count). Those paydays are already fixed by recorded runs, so the earlier segment can't change the answer (R2-S1). This covers confirming an automatic schedule at switch-on over a seeded `manual` row, and a pay-date-rule change whose earlier periods have all been created.
   - If *G* is the company's first schedule row, use it and drop projected rows with a period end before *g* (S5).
   - Otherwise (a period before *g* that could land in *M* hasn't been created, or a run is off the new grid) → `needs_review`.
3. **Rows.** Take `PaydayRule.year_calendar(segment, y, recorded: runs)[:pay_dates]` for `y = M.year`, plus `M.year − 1` when *M* is January and `M.year + 1` when *M* is December. Merge them, keyed by `(period_end, pay_period_id)`. `recorded:` is a new optional argument (default: today's behavior, so other callers don't change). `MonthPaydays` passes eligible regular runs **without** `.uniq`, plus each non-voided correction run (`correction_status = 'correction'`) whose source chain starts at an eligible regular run, standing in for its voided source (R2-N3). The chain is followed through `source_pay_period_id` to its root, the first run with no source (`LoanSchedules::CorrectionChain`), so a correction of a correction stands in for the same regular run. The walk stays in the company, stops at a repeated run and after 25 runs; a chain that doesn't reach a root has no stand-in. A correction run counts as a payday in the calendar but is never itself a scheduled payday (§4.1). Before using the rows:
   - Two non-voided runs (or their stand-ins) for the same period end → **hard blocker** `duplicate_period` on every eligible run in *M*. This check comes before the off-grid check, so an off-grid duplicate is never an answerable `run_off_schedule` question (round 3).
   - A recorded run that partly overlaps a projected period without containing its end → `needs_review`.
   - If *R*'s own row is missing → `needs_review`.
4. **Candidate dates per row.** A recorded row has one candidate, its stored pay date. A projected `on_schedule`, `kept` or `shifted` row has one, its `pay_on`; `previous_on` / `next_on` on a shifted row are ignored. A projected `needs_decision` row has its proposal plus each alternative the rule allows (`previous_on` if it's on or after the floor, `next_on` if it's within the legal limit). When the proposal is in a different year from the scheduled date, the scheduled date is a candidate too: `pay_date_follows_schedule?` always accepts it, and at year end staff often keep wages in the tax year (R2-S1). A `calendar_unavailable` row has every date from its floor to its legal limit. A row can affect *M* only if one of its candidates is in *M*. This step runs on all rows before any month filter, so a row from the month before or after, or across the year edge, is still seen (B4.3).
5. **Outcome.** For each combination of candidate dates (rows with one candidate contribute one), count the other rows with a date in *M*: `before` (before *p*), `tie` (on *p*) and `after` (after *p*). This run is the scheduled payday when `before = 1`, or when `before = 0` and nothing comes after. Result:
   - any combination with a tie → `needs_review`;
   - all combinations agree → that answer (`scheduled` or `not_scheduled`), with `payday_position = before + 1`;
   - they disagree, or there are more than 8 combinations → `needs_review`, naming the rows.

   An ambiguous row therefore matters only when the way it resolves would change the answer.

The result (status, *M*, position, the segment and the dated rows used) is copied to each line and
shown on the run board.

### 4.3 Per loan: eligibility, amount, decisions and hard blockers

**Eligibility (one predicate, R2-B2, R3-S5).** `LoanSchedules.eligible?(loan, pay_date:, payroll_item: nil, contractor: nil)`,
with *p* = `pay_date`, is true only when all of these hold. `contractor` defaults to
`payroll_item ? payroll_item.contractor? : loan.employee.contractor?`, so callers without an item
(`scheduled_payment_for`, `NamedPayrollLoanInput.options` before the employee is on the run, and the
three import services) use the same predicate:
- `loan.active?` (a suspended, paid-off or stopped loan is not eligible: Q1);
- `first_deduction_date` is blank or ≤ *p*, and `balance_as_of` is blank or ≤ *p*;
- `loan.repayment_schedule_active_on?(p)`;
- for a contractor paycheck, an active, effective `EmployeePayrollField` linked to the loan whose field definition is active (`joins(:payroll_field_definition).where(payroll_field_definitions: { active: true })`, as `employee_loan.rb:238-239` does), because `ContractorPayrollCalculator` runs only path 2. A contractor loan linked only through a legacy `EmployeeDeduction` is not eligible.

The same predicate decides the line set (§5.3 step 6), `Due` (§5.2), the collect path (§5.3 step 3),
missed-month detection (below), the expected set at commit (§5.5 step 1) and `scheduled_payment_for`
for scheduled loans (§5.1). An ineligible loan gets **no line and no due**, so nothing is carried for
a month before the loan starts or after its payroll field ends. Any carry from earlier waits until the
loan is eligible again; the loan detail says why it isn't being collected.

For each eligible scheduled loan of each employee with an item on *R*:

| Run result | Ledger state | Line |
|---|---|---|
| `scheduled` | no `due` for *M* | `scheduled`, `scheduled_amount` per §5.2 |
| `scheduled` | `due` for *M* from a **voided** run | `scheduled`, `scheduled_amount = 0` (the voided month's installment is already in `owed`) |
| `scheduled` | `due` for *M* from a **non-voided** run | **blocked `already_recorded`** |
| `scheduled` | `due` for a later month from a non-voided committed run | **blocked `later_month_recorded`** |
| `not_scheduled` | — | `not_scheduled`, target 0 |
| `needs_review` | — | `needs_review` until a decision |
| any of the above, on an eligible regular run | an uncovered missed month (below) | **blocked `missed_month`** until covered |

While *R* is being committed, every one of these queries treats *R* as not yet committed and ignores
entries *R* wrote itself (pay period id = *R*), because `commit!` marks the run committed before the
ledger effects run (R2-B1).

Hard blockers stop approve and commit. Each has its own card on the run board with a plain message and
the actions that clear it. None of them asks which payday of the month this is.

- **`already_recorded`** (was rule 7). It counts only loans that get a line on *R*: a financially reportable paycheck on *R* and `LoanSchedules.eligible?` on it. A paid-off or not-yet-started loan's due never makes "no scheduled installment" an answer for another loan. The answer is offered and applied only when every loan with a line on *R* already has a due for *M* and at least one of those dues comes from a non-voided run. One loan's due never skips another loan's installment (round 3). "November's scheduled loan deduction was already recorded on the Nov 15 payroll. This payroll would also be November's scheduled payday." Actions: change this payroll's pay date; void and redo the other payroll; or record "This payroll takes no scheduled installment" (`not_scheduled_payday`, permitted role, reason). The last one is safe: the month already has its installment. This happens when a payday expected in the next month is paid in this one after all (for example, staff confirm a weekend date instead of the proposed Monday).
- **`later_month_recorded`** (was rule 8). "December's scheduled loan deduction was already recorded on the Dec 15 payroll. Commit payrolls in pay-date order: void the Dec 15 payroll and redo it after this one, or correct this payroll's pay date." There is no "skip" action, because skipping would leave November with no installment. It applies only to the line's own month; a missed-month add-on never triggers it.
- **`missed_month`** (simplified in revision 3, R2-B3). For one loan, month *M′* is **missed** when all of these hold:
  1. the payday that today's calendar (§4.2 for *M′*) makes *M′*'s scheduled payday is a run *S′* other than *R* that is committed and not voided (a regular run, or a committed non-voided correction run standing in for one; never a draft or calculated correction run, whose pay date can still change), and ***S′* itself** saved a `not_scheduled` or `collect_only` line for this loan (R3-S3). It never falls back to the voided run a correction run replaced: an employee paid by mistake on the voided run and removed on the correction run was never paid that month and isn't billed, and an employee added on a correction run that collected only the carry (`collect_only`) is still found. If the voided run's line was `scheduled`, it wrote the month's `due`, so condition 2 already rules the month out;
  2. there is no `due` for this loan and *M′*;
  3. *M′* is before or equal to *M*, and that line belongs to the current switch activation;
  4. *S′*'s paycheck for the employee wasn't reversed (`payroll_reversed_at` blank). A reversed paycheck was never paid that month, so the month isn't billed, as for a voided run.

  When *R*'s own line is `scheduled`, *M* itself is never a candidate: *R* takes *M*'s installment, so the month is never targeted twice. That happens when staff answer an off-schedule run as *M*'s scheduled payday while another committed run is *M*'s scheduled payday by today's calendar.

  Condition 1 already means the loan was eligible on *S′* (it had a line), and it has a line on *R*, so it is eligible now. A loan that was every payday then, that started later, or whose employee wasn't on *S′* (Q1) had no line there and is never "missed". This happens only when a projection was wrong: Nov 15 committed expecting a Nov 30 payday, and that payroll was then dated Dec 1, so November's only payday is Nov 15.

  Detection runs on **every** eligible regular run, scheduled or not, for each loan with a line on it, so run order and attendance don't matter. If Dec 15 is committed before Dec 1, Dec 15 finds the missed November. If the employee isn't on Dec 1, the next run they're on finds it. Candidate months come from the lines index: committed `not_scheduled` lines of this loan in the current activation whose month has no due. In the normal case the only candidate is the current month before its second payday, which condition 1 rules out after one memoized `MonthPaydays` lookup.

  Card: "November's scheduled payday was Nov 15, which was committed before the next payroll moved to December, so November's loan installment wasn't taken for these employees: Employee A (Truck loan $100.00)." ("Scheduled payday", not "only payday": it is also right when *S′* is the second of three, R3-S4.) One action: **"Take November's installment on this payroll"** (`take_missed_month`, permitted role, reason). The decision stores exactly the `(loan, month)` pairs on the card in `covers`; the decision service, under the pay period lock, checks that each loan belongs to the run's company (R3-S4). Each covered loan's line keeps its own status and amount, and adds the month to `missed` with the covering decision's id (amount per §5.2, `slot_pay_date` = *S′*'s pay date, so N1 holds). A line whose own status is `needs_review` or `blocked` lists the covered month but takes nothing until its own condition clears (§5.2); its card stays visible. At commit, the line writes that month's `due` next to its own (§5.5). Other loans on the run are untouched. A loan that becomes missed after the decision shows its own card. Staff can still lower or skip the amount on the worksheet; what isn't taken carries. Without this backstop, the month would be skipped silently.

  Known edge, accepted (R3-N2): a loan switched second payday → every payday after *S′*, paid on every payday for a while, then switched back, still matches *S′*'s old `not_scheduled` line, and its card appears. Staff take the month and set the worksheet amount to $0 (it then carries and can be waived), or take it. Switching the whole company off doesn't have this edge (the line's activation no longer matches). Ignoring old lines would need a "schedule changed at" column and could skip a month silently when a loan is toggled with no payroll in between.
- **`duplicate_period`.** "Two regular payrolls cover the period ending Nov 30 (#812 and #815). Delete or void one." No override.

**`needs_review`** is the only calendar question. Its card shows the reason and the dated rows, then
asks: "Is this payroll December's scheduled loan payday (the second payday of December, or the only
one)? Yes / No" (permitted role, reason). When an uncreated payroll causes the question, the card
first says: "Create the payroll for the period ending Dec 31 with its pay date, and this question goes
away."

**Year end (revision 4).** When the cause is an uncreated period whose projected row is
`needs_decision` with its scheduled date in one year and its proposal in the next (the closed Dec 31,
§4.4), the card leads with the pay-date question staff already know instead:

```
Dec 31, 2027 is a bank holiday. Will the Dec 16–31 payroll be paid on
  ( ) Fri Dec 31, 2027 (2027 W-2)
  ( ) Mon Jan 3, 2028 (2028 W-2)
[ Create the Dec 16–31 draft payroll with this pay date ]
Not ready to create it?  Answer the loan question instead: Yes / No
```

The first line names why the date is in question ("is a bank holiday", "is a Saturday", "is a
Sunday"). The button creates the draft regular run through the same create path and permission as the
Payroll screen (`PayPeriodsController#create`, with `confirm_pay_date` set to the chosen date, so
`PaydayRule::PayPeriodGuard` records the confirmation as it does today). The new run then fixes the
Dec 31 row, `MonthPaydays` has one candidate, and Dec 15 recalculates without a question. Creating the
draft early sends no early reminder: reminders are keyed by the cycle's dates and deadlines, not by when
the run was created (revision 4 table). The yes/no stays as the fallback for staff who can't create
the run yet. Deferred to v1.1: storing a confirmed year-end pay date on the payday calendar, so neither
an early draft nor a card is needed.

The answer is a run decision
(`scheduled_payday` or `not_scheduled_payday`) and applies to every scheduled loan on the run. A
`scheduled_payday` answer still goes through the hard blockers above. Decisions are accepted only while
the matching condition is shown; if it goes away, the decision is ignored and the board says so.

### 4.4 Why a normal semimonthly client never sees `needs_review`

`needs_review` has four sources (§4.2 steps 2, 3 and 5). For a client on a confirmed automatic
semimonthly schedule that creates its regular runs in the usual way, none can occur, with one year-end
exception (item 2):

1. **A schedule change in the window.** Only a change to a payday-defining column counts. Every other edit to the pay schedule screen (client file and approval deadlines, cutoffs, workweek, notes) produces equal columns and merges (step 2). Revision 1 would have blocked about five consecutive runs after any such save. Confirming an automatic schedule at switch-on does change a column when the client was on the seeded `manual` pay-date rule (`20260803121000_seed_production_pay_schedule_foundation.rb`), but the periods before it were all paid as recorded runs, so step 2 uses the new segment (R2-S1).
2. **An ambiguous projected row that changes the answer.** Every allowed payday for a period lies on or after its period end and within the legal limit. For the period ending the 15th, that's the 15th–22nd: inside the month and before the month-end payday. For the period ending on the last day, every allowed date except a `kept` one is in the next month, and a `kept` date has a single candidate. With an offset of *k* ≤ 7 days, the paydays sit near the (15 + *k*)th and the *k*th of the next month, far from any boundary. The legacy preset's scheduled dates (month end, and the next month's 15th) are already past the 7-day limit, so they can only move earlier, and stay on the same side too. So every row's candidates fall on one side of each boundary, and all combinations agree. A `calendar_unavailable` row appears only when the firm's bank calendar for that year isn't loaded, which the pay schedule screen already flags as a setup fix.

   **The exception: a closed Dec 31 with an offset of 0.** The proposal then moves into the next year, so step 4 also counts the scheduled Dec 31 (R2-S1). Example: Fri Dec 31, 2027 is closed under the default `fed_and_guam` calendar (Guam observes Sat Jan 1, 2028 on the Friday; `fed_only` doesn't). Under `next_business_day` or `keep_in_calendar_year` that row is `needs_decision` with a proposal of Mon Jan 3, 2028. The Dec 15, 2027 run shows `needs_review` until the Dec 31 payroll is created with its date, and the card asks the pay-date question and offers to create that draft in one click (§4.3). With an offset of 0 under any rule except `no_shift`, this happens whenever Dec 31 is a Friday, Saturday or Sunday on `fed_and_guam` (Fri Dec 31, 2027 and Sun Dec 31, 2028 are back to back), and on a Saturday or Sunday on `fed_only`. It is one extra click on those years (R3-N3).
3. **A tie.** Semimonthly period ends are 13 to 16 days apart, and a payday moves at most 7 days, always after its own period end. Two paydays can't share a date.
4. **An off-grid run or a missing row.** Only when staff saved a regular run whose dates don't match the schedule's periods.

Worked cases (rule outcomes; ✔ = deducts). Weekdays are for 2026–27, on the default `fed_and_guam`
calendar. Washington's Birthday (Mon Feb 15, 2027) and Guam History and CHamoru Heritage Day (Mon
Mar 1, 2027, `banking_calendar.rb:146`) are bank holidays.

**A. Pays on the period end, `no_shift`.** Paydays stay on the 15th and the last day. Every month: the
15th ✗, the last day ✔.

**B. Pays on the period end, `next_business_day`.** Weekend and holiday paydays move automatically to
the next business day (`shifted`):

| Month | Paydays in the month | Deducts | Note |
|---|---|---|---|
| Nov 2026 | Nov 2 (Oct 31 is a Saturday), Nov 16 (Nov 15 is a Sunday), Nov 30 | Nov 16 | three paydays: only the second (corrected in PR 2; revision 4 missed the Oct 31 shift) |
| Dec 2026 | Dec 15, Dec 31 | Dec 31 | two paydays |
| Jan 2027 | Jan 15 | Jan 15 | Jan 31 is a Sunday → Feb 1, so January has one payday |
| Feb 2027 | Feb 1, Feb 16 (Feb 15 holiday) | Feb 16 | Feb 28 is a Sunday and Mar 1 a Guam holiday → Tue Mar 2 |
| Mar 2027 | Mar 2, Mar 15, Mar 31 | Mar 15 | three paydays: only the second |
| Apr 2027 | Apr 15, Apr 30 | Apr 30 | two paydays |

Each month deducts once, and no run hits `needs_review`. The Jan 15 run is the first payday whose
answer depends on a later payday: the Jan 31 period's projected row has one allowed date (Feb 1), so
January has one payday and Jan 15 deducts. If staff later date that payroll Jan 31 after all (paying on
the Sunday), the Jan 31 run shows `already_recorded`, not a silent second installment. (On `fed_only`,
Feb 28 moves to Mon Mar 1 instead; the outcome is the same.)

**B′. The same schedule under `keep_in_calendar_year`** (`PaydayRule::DEFAULT_RULE`; companies that predate the rule keep `no_shift` until staff change it). With an offset of 0 the
floor is the period end itself, so the previous business day never qualifies, and
`PaydayRule::Decider#keep_in_calendar_year_rule` returns `needs_decision`, not `shifted`, for every
weekend or holiday payday (`payday_rule.rb:349-362`). Its proposal is the next business day, which
staff confirm when they create the run, as they do today. In step 4 that row has one candidate, the
proposal, so the table above is unchanged. If staff keep the scheduled weekend date instead, the
backstops catch it (`already_recorded` or `missed_month`). The year-end exception in item 2 applies.

**C. Pays 5 days after the period end.** Paydays are near the 5th and the 20th; the 20th deducts every
month. Shifts never reach a month boundary.

**D. Runs created out of order.** The month-end run is created and calculated before the 15th run
exists. The 15th row is projected with a single candidate, so the month-end run is still position 2.

**E. Switch turned on, then the schedule's deadlines edited.** Confirming the automatic schedule over
the seeded `manual` row uses the new segment (item 1); the deadline save merges into it. Nothing
changes.

What a semimonthly client can still see, and why each is rare: `already_recorded` or `missed_month`
when a payday is dated in a different month than projected after an earlier payday already committed;
`later_month_recorded` when a month's payroll is committed after the next month's; `duplicate_period`
for two runs of one period; `needs_review` at a closed Dec 31 (item 2), after a real frequency or
pay-date-rule change while a period before it hasn't been created, or for an off-grid period.

### 4.5 Other worked cases

| Case | Result |
|---|---|
| Biweekly Fridays Jan 8, 2027 onward | Apr 2, Apr 16, Apr 30 → only Apr 16 deducts. |
| Biweekly, Sunday–Saturday periods paid 6 days after, Friday Jan 1, 2027 payday (period ends Sat Dec 26) | Under `keep_in_calendar_year`, `previous_business_day` and `next_business_day` alike, the row is `needs_decision`: Mon Jan 4 is past the 7-day limit (Jan 2), and Thu Dec 31, 2026 changes the year. Proposal: Dec 31. Candidates: Dec 31 and the scheduled Jan 1. Kept on Jan 1, January has Jan 1, 15 and 29 → Jan 15 deducts; moved to Dec 31, January has Jan 15 and 29 → Jan 29 deducts. December's answer doesn't change (Dec 18 is second either way). Runs are normally created in order, so the Jan 1 run exists with its confirmed date before Jan 15 is calculated, and nothing is asked; otherwise Jan 15 shows `needs_review` until it does. Under `no_shift` the payday stays Jan 1 (`kept`). |
| The run's pay date changes before commit | Line drift → "Unapprove and recalculate". |
| A scheduled payday voided, then a correction run | The correction run takes the payday's place in the calendar but isn't a scheduled payday; the month's `due` stays from the voided run and its payment is back in `owed`. |
| Pay frequency change | Runs whose lead-in includes a period of the old frequency that hasn't been created → `needs_review`; staff answer once per run. Recorded runs on the old grid that lie off the new one also → `needs_review`. |
| Manual or unconfirmed schedule | `needs_review`. Turning the switch on requires a confirmed automatic schedule (§8). |

### 4.6 Committed pay-date corrections

`PayPeriodPayDateCorrectionService` gains a guard when the company has any scheduled loan or any
schedule entries:
- It refuses to move a run that has schedule entries (`due` or `payment`), or any line that is `scheduled` or `collect_only` or has a `missed` entry, even when it wrote $0 (R2-N3): "This payroll recorded scheduled loan deductions. Void and redo it to change its pay date." (A same-month move would leave `slot_pay_date` and stub text pointing at the old date.)
- It refuses to move a run with **any** scheduled-loan line into another month, `not_scheduled` included: "This payroll has scheduled loan lines for November. Void and redo it to move its pay date to December." The frozen line keeps its month, and missed-month detection would read it against the new pay date (billing the wrong month, or a due whose slot pay date is outside its month).
- For any other committed regular run, it recomputes `MonthPaydays` for the old month and the new month with the moved date, for each committed regular run and stand-in (§4.2 step 3) with lines in those months. It refuses if any of them would change status: "Moving this payroll from Nov 15 to Dec 1 would change which payday is scheduled for loan deductions in November and December."

### 4.7 Adding a schedule later

v1 has two values and a `case` statement. To add one (for example "first payday of each month"):
replace the check constraint with the extra value; add a `when` branch to the outcome test in §4.2
step 5 (first payday: `before = 0`); add the label to the loan form; and rerun the §9 position cases
and one multi-month sequence for the new value. The ledger, carry math, commit, waivers and stubs don't
change, because they work per month. A rule that isn't monthly (for example "every other payday")
would need a new ledger key, and is out of scope. If the run-board answer ever has to serve more than
one rule, the yes/no decision becomes a position ("payday 2 of 3").

## 5. Calculation

### 5.1 Entry point and the `scheduled_payment_for` contract

`LoanSchedules.applies?(loan)` is true only when `loan.deduction_schedule == "second_payday_of_month"`.
For any other loan, every line of today's code runs exactly as now.

`EmployeeLoan#scheduled_payment_for(pay_date:, requested_amount:, pay_period: nil)`:
- **Every-payday loans:** unchanged; `pay_period:` is ignored.
- **Scheduled loans:** `pay_period:` is required, and leaving it out raises `ArgumentError`, so no caller silently falls back to every payday. It returns 0 unless `LoanSchedules.eligible?(self, pay_date: pay_period.pay_date)` holds (§4.3, R2-B2, R3-S5), which includes today's inactive, `first_deduction_date` and `balance_as_of` guards. `requested_amount: :scheduled` returns `target`, and a number returns `min(requested, target)`. At commit it isn't used for scheduled loans; commit checks the saved line (§5.5, R2-B1).

Every caller passes `pay_period:`: the three calculator paths, `NamedPayrollLoanInput.validate!` and
`.options`, `PayrollLoanConfigurationGuard` at calculation, and the three import services (B7).
`LoanReconciliation` gets `pay_period:` in its constructor.

**Import callers (R2-B5).** `ImportService#configured_loan_due?`, `AddBackRestore#scheduled_amount` and
`LoanReconciliation#scheduled_amount` pass `requested_amount: :scheduled` for a scheduled loan (through
one helper, `LoanSchedules.import_request(loan)`, which returns `loan.payment_amount || 0` for every
other loan). A number would be capped at `payment_amount` and drop the carry. On a payday that isn't
scheduled, `target` is 0, so imports treat the loan as not due. On the scheduled payday they expect
`target`, carry included, and a mismatch names the split: "Truck loan is $150.00 this payday ($100.00
scheduled + $50.00 carried), but the workbook says $100.00." `LoanReconciliation#reconcile_installment!`'s
"final payment capped" branch (`loan_reconciliation.rb:101`) also requires `expected_payment.positive?`
for a scheduled loan, so a workbook amount on a first payday is an error, not a "capped to $0.00"
warning. Every-payday loans keep today's branch; their $0 case gets its own issue (switch-off output
must not change).

`NamedPayrollLoanInput` (R2-S4): `.options` asks for `:scheduled` for a scheduled loan, and sets
`eligible` from `LoanSchedules.eligible?`, not from `target > 0`. So a first payday shows "Not deducted
this payday · Next: Dec 31, 2026", not "Loan schedule is not active for this pay date". `.validate!`
rejects a positive amount on a run where `target` is 0 with the §5.3 message.

If a loan is scheduled but the company switch is off (an inconsistent state),
calculation fails closed: "Truck loan deducts on the second payday of each month, but scheduled loan
deductions are off for this client." It never falls back to every payday. Practice copies can't reach
this: the cloner copies every loan as every payday (§8, R2-B4).

### 5.2 `LoanSchedules::Due`

```
no line unless LoanSchedules.eligible?(loan, pay_date: p, payroll_item: item)   # §4.3 (R2-B2, R3-S5)
run      = MonthPaydays.for(pay_period)                      # memoized per run, §4.2
line     = per-loan outcome, §4.3                            # scheduled | not_scheduled | collect_only | needs_review | blocked
owed     = ledger owed(loan) before this run                 # §3.1; during a commit, without entries this run wrote (R2-B1)
room     = balance_tracked ? max(balance_for_calc − owed, 0) : unlimited
missed   = each missed month M′ for this loan, oldest first   # §4.3 (R2-B3)
           amount = min(loan.payment_amount, room); room −= amount   # dropped when 0
missed_amount    = Σ amount of the covered entries           # uncovered ones are shown on the card and block
installment      = line.scheduled? && no due for M ? loan.payment_amount : 0
scheduled_amount = min(installment, room)
carried_in       = balance_tracked ? min(owed, balance_for_calc) : owed   # defensive cap (R2-S2); §3.1 makes it a no-op
target           = scheduled? || (not_scheduled? && missed_amount > 0)   # R3-S4: needs_review and
                     ? scheduled_amount + missed_amount + carried_in      #   blocked lines are always 0
                 : collect_only? ? carried_in
                 : 0
# balance_for_calc = training_replay_balance_before(pay_date), as today.
# For balance-tracked loans target ≤ balance, because each part comes out of the same room.
```

`loan.payment_amount` is used exactly as entered ("Amount taken each time"). Nothing multiplies,
prorates or derives it from the number of paydays. The balance cap only lowers the last installment.
Example: balance $30, amount $100 → that month's due is $30, the loan pays off, and nothing carries.
A missed month takes one more installment of the same amount, oldest month first.

### 5.3 Order in `apply_employee_deductions` (scheduled loans only)

1. **Default amount.** In default mode, paths 1 and 2 ask for `requested_amount: :scheduled` instead of `payment_amount`, the field amount or the employee-deduction amount. A run that isn't the scheduled payday gives 0, so no row is built.
2. **Worksheet override** (`named_loan_payments`) and **manual payroll-field amounts.** Staff may lower an amount or skip it (0). An amount above `target` is rejected: "Truck loan: at most $150.00 can be taken this payday (scheduled $100.00 + carried $50.00)." A positive amount on a run where `target` is 0 is rejected: "Truck loan deducts on the second payday of each month; this payroll isn't one." The same check applies to any payroll-field entry linked to a scheduled loan whose `source` isn't `employee_default` (`manual` or `import`; `PayrollItemFieldEntry::SOURCES` has no `manual_override`, R2-S4). `NamedPayrollLoanInput.validate!` and `PayrollLoanConfigurationGuard` call the same `Due` at calculation, so they agree with the calculator.
3. **Collect path (B1).** When the run's line status is `collect_only` (an active `collect_carried_on_run` decision), `apply_scheduled_loan_collections!` runs after paths 1–3 and **before** `PayrollLoanConfigurationGuard.validate!` (`payroll_calculator.rb:378`), so a paycheck with a direct `loan_deduction` doesn't fail calculation (R2-S3). For each scheduled loan that passes `LoanSchedules.eligible?` (so commit can't reject the row) with `owed > 0` and has no row from paths 1–3 and no explicit `named_loan_payments` key, it builds a `PayrollItemDeduction` exactly as path 3 does, for `target`. This works even when recurring items are off on the run. An explicit key keeps working as an override (lower or 0). Every-payday loans are unchanged on off-cycle runs. On collect runs, `NamedLoanInputs.tsx` shows "Collect carried amount ($30.00)" as the default instead of "No repayment — recurring setup excluded".
4. **Taxes** are untouched: loans are post-tax.
5. **Net-pay floor (B6).** If the paycheck has a positive scheduled-loan amount, `cap_deductions_to_available_pay!` defers **protected rows** (garnishment and child support: `DeductionType#garnishment?` or a payroll field with that category; and every pre-tax row) in both payroll-field and itemized deductions until every scheduled-loan amount is 0. Scheduled-loan field entries and their mirrored rows are cut together. All other rows keep today's order. Every W-2 paycheck recalculates taxes after each cut, because the retirement engine is always built (R2-S6.1). A carried catch-up is the one deduction that never gets lost when cut (it carries again), so it gives way first, and a catch-up can't change taxable wages or reduce a court-ordered withholding. Paychecks without a scheduled-loan amount, and companies with the switch off, run today's code.
6. **Lines (B3.3).** At the end of `calculate_net_pay`, `LoanSchedules::Lines.sync!(payroll_item)` writes one line for **every eligible scheduled loan** of the employee (`LoanSchedules.eligible?`, §4.3), whatever its status (`taken` = final row amount, 0 if none). An ineligible loan gets no line (R2-B2). Historical recalculations (`calculation_context` present) never consult the schedule; they replay saved rows as today.
7. **Contractors (N2).** `ContractorPayrollCalculator` runs path 2 and `calculate_net_pay` but not paths 1 or 3, so a contractor's scheduled loan works through a linked payroll field; the eligibility predicate requires one (a contractor loan linked only through a legacy deduction gets no line, R2-B2). Commit effects come from the lines, so they need nothing extra. The collect path doesn't run for contractors in v1: on a collect run their line is `not_scheduled`, and the carry waits for the next scheduled payday.
8. **Short** = `target − taken`. It isn't stored; it stays in `owed` through the ledger arithmetic.

### 5.4 `loan_schedule_snapshot` on the deduction row

For scheduled loans only, the existing jsonb gains `deduction_schedule`, `slot` (`month`, `status`,
`basis`, `decision_id`), `scheduled_amount`, `missed_amount`, `carried_in`, `target` and
`switch_activation_id`.
Every-payday rows keep exactly today's five keys.

### 5.5 Approve and commit

**Approve** (`validate_loan_schedule_lines!` next to `validate_expected_entries!`) refuses a run with
any `needs_review` or `blocked` line, then runs the comparison in step 1 below without loan locks, and
freezes the lines.

**Commit**, inside the existing locked section (switch activation `FOR SHARE` through
`PAYROLL_LIFECYCLE_LOCK_KEYS`, then the employees' loans in `(employee_id, id)` order). `commit!` has
already set the run's status to `committed` (`pay_period_lifecycle_service.rb:151`) before
`apply_ytd_and_loan_effects!` runs, so every query below treats this run as not yet committed and
ignores ledger entries it wrote itself (a retry), as §4.3 says (R2-B1).

1. **Recompute everything, reloaded under the locks** (not from the item `includes` loaded before the locks). Recompute `MonthPaydays` and the expected line for every eligible scheduled loan (`LoanSchedules.eligible?`) of every employee with a financially reportable item. Then require:
   - the same set of `(payroll_item, loan)` keys as the saved lines. A loan created, reactivated or switched to a schedule after calculation, or a run that has turned into the scheduled payday, raises: "Scheduled loans changed since this payroll was calculated (Truck loan for Employee A). Unapprove and recalculate this payroll before committing.";
   - for each line, the same status, blocked reason, month, basis, decision, `scheduled_amount`, `missed` and `missed_amount`, `carried_in`, `carried_from`, `target`, schedule setting (the payday-defining columns of the line's schedule row, not its id) and switch activation. Otherwise: "Truck loan: repayment schedule changed. Unapprove and recalculate this payroll before committing." This catches a waiver, another run's commit or void, a moved pay date, a schedule edit and a decision change;
   - `taken` equals the deduction row amount (0 when there's no row) and is ≤ `target`.

   This step runs before anything is written (B2). Writing a `due` moves its amount from `scheduled_amount` into `carried_in`, so recomputing afterwards would see a different split. **Nothing after step 1 calls `Due` again**; steps 3 and 4 use the line step 1 checked.
2. **Write dues.** For each `scheduled` line with `scheduled_amount > 0`: `find_or_create_by!(employee_loan_id, due_month: M)`. For each covered `missed` entry: the same for its month, with its `slot_pay_date` and amount. One commit writes at most one due per loan and month: a second one (a line listing its own month as missed, or two lines for one loan) is refused, never taken as a retry. A row already there from before this commit must have the same `pay_period_id` and amount (an idempotent retry); otherwise raise. A schedule `ArgumentError` here (a missing or changed line) is a refusal, as at approve.
3. **`PayrollLoanConfigurationGuard`** (it runs first inside `apply_loan_payments!`, `payroll_calculator.rb:54`) gets the run's checked lines. A scheduled loan is satisfied by its line: a row equal to `taken`, or `taken = 0` (skipped, or cut to $0 by the floor). This fixes the B2 deadlock when the paycheck also has a direct `loan_deduction`. Every-payday loans keep today's check.
4. **`record_payment!`** gets `schedule_line:` for a scheduled loan. It keeps today's snapshot, `active?` and `repayment_schedule_active_on?` checks, and replaces the `scheduled_payment_for(...) == amount` check (`employee_loan.rb:84`) with: the line belongs to this loan and item, `line.taken == amount` and `amount ≤ line.target`. It appends the `payment` entry for the transaction's actual payment (`create_or_find_by` on `loan_transaction_id`). A scheduled loan without a line raises. Every-payday loans run today's check, plus the §3.1 clamp when `owed > 0`.

A scheduled-payday commit therefore writes the due in step 2, and the payment in step 4 is checked
against numbers fixed before step 2. Nothing sees "already recorded" for its own due.

## 6. Permissions, audit and UI

### 6.1 Who

New `StaffRolePolicy` capability `manage_loan_schedule_exceptions: %w[super_admin org_admin admin accountant]`
(Q4), plus the existing company-access checks. It covers waivers and all run decisions. Setting a
loan's schedule uses the Loans screen's existing permission. Lowering or skipping on the worksheet
uses `payroll_operations`, as today.

### 6.2 Audit and locks

Every waiver, decision and decision revoke writes the row itself (actor, reason, timestamps) and an
`AuditLog.record!`:
- `employee_loans#waive_scheduled_carry` (metadata: loan, amount, owed before and after, reason);
- `pay_periods#loan_schedule_decision` and `#revoke_loan_schedule_decision`;
- `employee_loans#update` with `deduction_schedule` before and after.

Reasons: required, 5–500 characters, matching `ModuleSwitch.turn_off!`.

Locks, in the canonical order (S4). Both helpers wrap
`ModuleSwitch.with_open_locks(company, [SCHEDULE_KEY], company_lock: "FOR NO KEY UPDATE")`
(Organization → Company → activation `FOR SHARE` when the switch is on). `with_open_locks` doesn't
raise when the key is off; it yields only the open activations (`module_switch.rb:247-262`).

- `LoanSchedules.with_open_switch!(company)` raises `ModuleSwitch::Off` itself unless `locked.fetch(:activations).key?(SCHEDULE_KEY)` (R2-S3), and yields the locked company and the activation. It guards scheduled-feature writes: creating a loan on a schedule or switching one to a schedule, editing a scheduled loan, waivers, run decisions, and a manual payment with "Apply to carried amount" checked.
- `LoanSchedules.with_schedule_locks(company)` takes the same locks and never raises; it yields the locked company and the activation or nil (R3-S2). It guards writes that clear a carry on an **every-payday** loan with `owed > 0` (left by a void after switch-off, S1): a manual payment (the §3.1 clamp `max(0, owed − new_balance)`), `mark_paid_off!` (clears `owed`) and `payment_amount` edits. When the switch is on, it still holds the activation `FOR SHARE`, so it serializes against `turn_off!`. Staff can always record cash, pay off or edit that loan.
- `stop!` and moving `first_deduction_date` or `balance_as_of` later stay refused while `owed > 0`. With the switch off the message adds: "Turn on scheduled loan deductions to waive or collect it."

Then each locks the pay period (decisions) and then the loan.

### 6.3 Screens (only when the switch is on)

**Loan setup and edit** (`web/src/pages/EmployeeLoans.tsx`; the import flow `InstallmentLoanSetup.tsx`
stays every-payday):

```
When to deduct           (•) Every payday   ( ) Second payday of each month
Amount taken each time   [ 100.00 ]
First deduction on or after   [ 2026-11-01 ]   → first deduction: Nov 30, 2026
```

Two fixed radio options; no options API. With "Second payday of each month" chosen, one helper line
sits under the amount: "Taken once a month: on the second payday, or the only payday if a month has
one." With the switch off, the form is exactly today's.

**Loan detail, "Scheduled deductions" panel:** next scheduled payday (projected), carried now with
origins ("$50.00 from Nov 25, 2026"), and a history table (month · scheduled · taken · short ·
waived). Warnings: the loan is on every payday with `owed > 0` (S1): "Truck loan has $100.00 carried
from a voided payroll, but it now deducts every payday, so the carried amount isn't collected. Waive
it, or switch the loan back to the second payday to collect it."; or the carry is waiting because the
loan isn't eligible (suspended, before its first deduction or balance date, or whenever
`LoanSchedules.eligible?` is false today: its payroll field or deduction ended or is inactive). The panel and
**Waive carried amount** show for any loan with `owed > 0`, whatever its schedule (R2-S2). The waiver
(capability only) asks for an amount (default: all) and a required reason. The copy says plainly that,
for a balance-tracked loan, a waiver drops the catch-up but **does not reduce the loan balance**; later
installments still repay it. For a recurring deduction, the waived amount is never collected.

**Worksheet** (`NamedLoanInputs.tsx`; `NamedPayrollLoanInput.options` adds keys only for scheduled
loans: `deduction_schedule`, `slot_status`, `scheduled_amount`, `carried_amount`, `carried_from`,
`target`, `taken`, `short`, `next_scheduled_payday`):

```
Truck loan · second payday      $100.00   [ default | amount ]                      (normal case: nothing else shown)
  with a carry:                 $100.00 + carried $50.00 (Nov 25) = up to $150.00   [ default | amount ]
  if short after calculation:   Taken $90.00 · Short $60.00 → carries to Dec 31, 2026
Not the scheduled payday:       Not deducted this payday · Next: Dec 31, 2026
Missed month taken:             $100.00 + November $100.00 (not taken Nov 15) = up to $200.00
Missed month on a not-scheduled payday:   November $100.00 (not taken Nov 15) = up to $100.00
```

The options also carry `missed` and `missed_amount` for scheduled loans. `NamedLoanInputs.tsx` picks
the row from `target > 0`, not from `slot_status`, so a `not_scheduled` line with a covered missed
month shows the amount, not "Not deducted this payday" (R3-S4).

**Run board:**
- `needs_review` card: the reason, the dated rows, and the yes/no question (§4.3).
- One card per hard blocker type, with its message and actions (§4.3). The missed-month card lists only the affected employees and loans, with one button: "Take November's installment on this payroll" (capability, reason).
- On off-cycle and correction runs: "Collect carried loan amounts on this run" (capability, reason). Staff can then lower or skip per employee.
- A correction run whose source was a scheduled payday: "The payroll this corrects took scheduled loan deductions. They will carry to Dec 31 unless you collect them on this run." It looks at every run up the correction chain (§4.2 step 3), so a correction of a correction shows it too.
- The `later_month_recorded` card names the run the line blocks on: the earliest later-month due from a committed, non-voided run.
- With the switch off, the board shows no calendar cards: only the calculation error a scheduled loan raises.
- A committed run's board shows its saved lines (§3.5).

Decisions can be made or revoked only while the run is draft or calculated; any change requires
recalculation (§5.5).

### 6.4 Manual payments, paid off, stop

- **Record payment** on a loan with `owed > 0` (any schedule) shows "Apply to carried amount (up to $X)", checked by default (Q3). Checked, it appends a `payment` entry for `min(actual_payment, owed)`, where `actual_payment` is what the transaction really took (`min(amount, current_balance)` for a balance-tracked loan), never the raw amount typed (R2-N4). Unchecked, a balance-tracked loan still applies `max(0, owed − new_balance)`, so `owed ≤ balance` holds; the form says so.
- **Mark paid off** on any loan with `owed > 0` appends a `payment` entry for `owed`, linked to the manual transaction, so the carry clears with the balance (R2-S2).
- **Stop** (recurring loans) is refused while `owed > 0`, with the message in §3.5.

### 6.5 Worksheet drafts (p2.07)

p2.07 (issue #861) isn't on `main` (checked Dec 8). v1 adds nothing to `worksheetDraft.ts` or a
conflict framework. `NamedLoanDraft` keeps its `{mode, amount}` shape: skipping is `override 0` and
lowering is `override` with a smaller amount. Waivers and decisions are immediate audited writes,
never draft fields. The new option keys are read-only server data. Drift is caught at commit (§5.5).

If p2.07 lands before PR 3, the waiver and decision endpoints also bump `worksheet_revision` on the
affected draft and calculated runs (inside the locks in §6.2). Whichever lands second adds that call
and its spec. The overlap check with 409 responses and the restore warning are deferred to January.

### 6.6 Admin API contract (PR 2)

Built in PR 2 so the PR 3 screens can be written against it. All paths are under `/api/v1/admin`
and use the selected client (`current_company`). Money is a string with two decimals unless noted;
dates are ISO `YYYY-MM-DD`. Errors are `422 { "error": "..." }`; a write that needs the switch while
it is off is `422 { "error": "Scheduled loan deductions are off for this client.", "code": "loan_schedules_off" }`;
a role without the capability is `403 { "error": "Admin, organization admin or accountant access required for scheduled loan exceptions" }`.

**Run board.** `GET /pay_periods/:pay_period_id/loan_schedule` (payroll operations).

```json
{ "loan_schedule": {
  "enabled": true, "pay_period_id": 812, "month": "2026-12-01", "payday_run": true,
  "editable": true, "can_manage": true,
  "slot": { "status": "scheduled|not_scheduled|collect_only|needs_review|blocked", "basis": "schedule|staff_decision|run_override",
            "decision_id": null, "blocked_reason": null, "calendar_status": "scheduled", "payday_position": 2,
            "reason": null, "detail": {},
            "rows": [ { "period_end": "2026-11-30", "pay_on": "2026-12-01", "status": "recorded", "pay_period_id": 811,
                        "candidates": ["..."] } ] },
  "cards": [
    { "type": "needs_review", "blocking": true, "answered_by_decision_id": null, "reason": "possible_paydays_disagree",
      "rows": [], "question": "Is this payroll December's scheduled loan payday (the second payday of December, or the only one)?",
      "message": "...", "actions": ["create_draft_payroll", "scheduled_payday", "not_scheduled_payday"],
      "uncreated_period_ends": ["2027-12-31"], "create_first": "Create the payroll for the period ending Dec 31 with its pay date, and this question goes away.",
      "year_end": { "period_start": "2027-12-16", "period_end": "2027-12-31", "scheduled_on": "2027-12-31", "proposed_on": "2028-01-03",
                    "closure": "...", "question": "Dec 31, 2027 is a bank holiday. Will the Dec 16–31 payroll be paid on Fri Dec 31, 2027 (2027 W-2) or Mon Jan 3, 2028 (2028 W-2)?" } },
    { "type": "already_recorded", "blocking": true, "loans": [ { "employee_loan_id": 1, "employee_id": 2, "employee_name": "...", "loan_name": "Truck loan" } ],
      "recorded_pay_period_id": 801, "recorded_pay_date": "2026-11-15", "message": "...",
      "actions": ["change_pay_date", "void_and_redo", "not_scheduled_payday"] },
    { "type": "later_month_recorded", "blocking": true, "loans": [], "recorded_pay_period_id": 815, "recorded_pay_date": "2026-12-15",
      "message": "...", "actions": ["void_and_redo", "change_pay_date"] },
    { "type": "missed_month", "blocking": true, "month": "2026-11-01", "slot_pay_date": "2026-11-15", "message": "...",
      "action_label": "Take November's installment on this payroll",
      "loans": [ { "employee_loan_id": 1, "employee_id": 2, "employee_name": "...", "loan_name": "Truck loan", "amount": "100.00",
                   "covered": false, "decision_id": null } ],
      "covers": [ { "employee_loan_id": 1, "month": "2026-11-01" } ], "actions": ["take_missed_month"] },
    { "type": "duplicate_period", "blocking": true, "message": "...", "duplicates": [ { "period_end": "2026-11-30", "pay_period_ids": [812, 815] } ] },
    { "type": "calculation_error", "blocking": true, "message": "Truck loan deducts on the second payday of each month, but scheduled loan deductions are off for this client." }
  ],
  "collect": { "available": false, "active_decision_id": null, "applied": false,
               "carried": [ { "employee_loan_id": 1, "employee_name": "...", "loan_name": "Truck loan", "amount": "50.00" } ] },
  "correction_notice": "The payroll this corrects took scheduled loan deductions. They will carry to Dec 31, 2026 unless you collect them on this run.",
  "decisions": [ { "id": 9, "decision": "take_missed_month", "covers": [], "reason": "...", "decided_by": "...", "created_at": "...",
                   "revoked_at": null, "revoked_by": null, "revoke_reason": null, "applied": true } ],
  "lines": [ { "payroll_item_id": 1, "employee_id": 2, "employee_name": "...", "employee_loan_id": 3, "loan_name": "Truck loan",
               "slot_status": "scheduled", "blocked_reason": null, "scheduled_amount": "100.00", "missed": [], "missed_amount": "0.00",
               "carried_in": "50.00", "carried_from": [ { "pay_date": "2026-11-25", "amount": "50.00" } ], "target": "150.00",
               "taken": "150.00", "calculated": true, "stale": false } ]
} }
```

`cards` lists only what applies; a card with `blocking: true` stops approve and commit, and its
`message` is the refusal text. A `needs_review` card is blocking only while a scheduled-loan line on the run waits
for the answer; on a run with no such line it is informational (`blocking: false`). The `already_recorded` card lists
`not_scheduled_payday` only when that answer skips no loan's installment (§4.3). With the switch off (`enabled: false`), `cards` holds at most the
`calculation_error` card. Before commit, `lines` is worked out fresh; `taken` is from the last
calculation and `stale: true` means a recalculation would change the line. On a committed run
(`committed_at` set, voided included), `lines` are the saved lines and `stale` is always false (§3.5).

**Run decisions** (`manage_loan_schedule_exceptions`; draft or calculated runs only; a calculated run
goes back to draft, so it must be recalculated):
- `POST /pay_periods/:pay_period_id/loan_schedule/decisions` with
  `{ "decision": "scheduled_payday|not_scheduled_payday|take_missed_month|collect_carried_on_run", "reason": "5–500 chars",
     "covers": [ { "employee_loan_id": 1, "month": "2026-11-01" } ] }` (`covers` only for `take_missed_month`, copied from the
  card) → `201 { "decision": { "id", "pay_period_id", "decision", "covers", "reason", "decided_by", "created_at", "revoked_at",
  "revoked_by", "revoke_reason" }, "loan_schedule": { ...run board... } }`. Refusals: the condition isn't shown, the run
  already has an answer, a loan of another client, a pair not missed or already covered, a collect override on a regular run.
- `POST /pay_periods/:pay_period_id/loan_schedule/decisions/:decision_id/revoke` with `{ "reason": "..." }` → `200`, same shape.
- The off-cycle collect override is `collect_carried_on_run` on an off-cycle or correction run.
- Audited as `pay_periods#loan_schedule_decision` and `pay_periods#revoke_loan_schedule_decision`.

**Loans** (the Loans screen's permission, except waivers):
- `POST /employee_loans` and `PATCH /employee_loans/:id` accept `employee_loan.deduction_schedule`
  (`every_payday` | `second_payday_of_month`). A schedule write with the switch off returns the `loan_schedules_off`
  error. Leaving a schedule with a carry, or moving `first_deduction_date` later with a carry, returns
  `422 { "errors": ["Truck loan has $60.00 carried. ..."] }`. A schedule change is audited as `employee_loans#update`
  with `metadata.deduction_schedule: { before, after }`.
- Every loan payload (index, show, create, update) gains `deduction_schedule` and `carried_amount` ("0.00" when none).
- `POST /employee_loans/:id/record_payment` accepts `apply_to_carried_amount` (boolean; omitted means on when the switch is on).
- `GET /employee_loans/:id/loan_schedule` →
  `{ "loan_schedule": { "deduction_schedule", "switch_on", "carried_amount", "carried_from": [ { "pay_date", "amount" } ],
     "next_scheduled_payday", "warnings": [ { "code": "carried_on_every_payday|carried_not_eligible", "message" } ],
     "months": [ { "month", "slot_pay_date", "pay_period_id", "scheduled", "paid", "waived", "open" } ],
     "entries": [ { "id", "entry_type", "amount", "due_month", "slot_pay_date", "pay_period_id", "pay_date", "loan_transaction_id",
                    "reason", "recorded_by", "created_at" } ] } }`
  `next_scheduled_payday` is the first scheduled payday after today, on or after the loan's first deduction and balance
  dates. `carried_not_eligible` covers a suspended or paid-off loan, a later first deduction or balance date, and a loan
  with no active payroll deduction.
- `POST /employee_loans/:id/waive_scheduled_carry` (`manage_loan_schedule_exceptions`) with `{ "amount": "60.00" (optional; all
  when blank), "reason": "5–500 chars" }` → `200 { "waiver": { "id", "amount", "reason" }, "loan": { ...loan payload... },
  "loan_schedule": { ...as above... } }`. Audited as `employee_loans#waive_scheduled_carry` with amount, owed before and after.

**Worksheet options.** The pay period's `named_loan_options` rows for a scheduled loan add `deduction_schedule`,
`slot_status`, `blocked_reason`, `line_scheduled_amount`, `carried_amount`, `carried_from`, `missed`, `missed_amount`,
`target`, `taken`, `short` and `next_scheduled_payday`; `scheduled_amount` is the target and `eligible` comes from
`LoanSchedules.eligible?`. Every-payday rows are unchanged.

## 7. Pay stubs (v1)

Wording, built by `LoanSchedules::StatementText` from the frozen line:

| Situation | Text under the deduction row |
|---|---|
| Full scheduled amount, nothing carried | none (plain "Truck loan $100.00") |
| Carry included | "Includes $50.00 carried from Nov 25, 2026" |
| Several origins | "Includes $150.00 carried from Oct 23 and Nov 25, 2026" (more than 3 dates: "…from Sep 24, 2026 and 3 earlier paydays") |
| Short | "$90.00 of $150.00 taken; $60.00 carries to your next scheduled payday" |
| Skipped (no row) | Statement note: "Truck loan: $100.00 scheduled for this payday was not taken and carries to your next scheduled payday." |
| Balance cap | "Final payment; loan paid off" |
| Collected on an off-cycle or correction run | "Carried amount from Nov 25, 2026 collected on this payroll" |
| Missed month taken | "Includes $100.00 for November 2026, not taken on Nov 15, 2026" |

The text is a separate detail line, **not part of the label**, because
`PayrollStatementYtdBreakdown` groups YTD rows by label.

**Row identity (S6).** `PayrollStatementYtdBreakdown::Row` has no loan id, and labels can differ from
the loan name or be shared by two loans. The breakdown gains an internal
`deduction_loan_ids(row)` lookup (loan ids of the current paycheck's rows behind each label). Its
rows come from `QuickbooksPayrollReportData#deduction_contribution_entries_for_item` (a memo around
`#build_deduction_contribution_entries`, `quickbooks_payroll_report_data.rb:207-210, 310-360`), which skips the
mirrored `payroll_item_deductions` of payroll-field (path 2) loans and emits them from
`payroll_item_field_entries` instead (`quickbooks_payroll_report_data.rb:321, 340`). So the lookup
reads `deduction.employee_loan_id` for itemized rows and `entry.metadata["employee_loan_id"]` for
field entries (R2-S6.2). `Row`
and its serialized fields don't change. When one row covers two loans, each note starts with the loan
name.

**Where it renders:**
- `PayStubGenerator#render_deductions` (PDF). `#statement` gains a `:loan_notes` key only when lines exist.
- Employee app: `EmployeePayStatements::Presenter#detail(employee_app: true)` adds `loan_notes` in its employee-app branch only.
- **AIRE JSON is untouched.** `Integrations::Aire::WorkerStatementsController#show` uses `detail` without `employee_app`, which doesn't read `:loan_notes`. (AIRE's PDF download serves the same stub PDF everyone gets.)
- `PayrollPreviewPdf` (draft preview).
- **Paper check stubs (`CheckGenerator`): yes, when they fit.** Each note becomes one short extra row in the compact deductions table ("  incl. $50.00 carried", "  $60.00 short, carries", "  not taken, carries", "  final payment"). If the table with notes exceeds the stub's `max_height`, the stub prints exactly today's rows without notes; the PDF and app stubs still have them. A note never makes `draw_readable_deductions` refuse to print.
- Posted stubs (`EmployeeDocuments::PostPayStub`) and reprints read the frozen line. Notes render when a line exists, not when the switch is on, so a stub reprints the same after the switch is turned off.
- **Stub fingerprint (R2-S6.3).** `PayStubGenerator#employee_payroll_current_facts` (`pay_stub_generator.rb:115-130`) appends the paycheck's `loan_notes` **only when there are any**. A paycheck without notes hashes exactly as today, so switch-off fingerprints never change, and a posted stub with notes goes stale if its notes would change.

Stubs batch-load lines for the items they render (one query per run), so switch-off runs add one
empty query and no N+1.

**Deferred:** Installment Loan Report (PDF/XLSX) columns, the "Scheduled loan deductions" XLSX sheet,
and any payroll register change.

## 8. The switch

- **Key** `payroll.loan_deduction_schedules`, label "Scheduled loan deductions", added to `ModuleSwitch::KEYS` and `LABELS`, and to `PlatformModuleCatalog::SWITCHES` as `{ registry: :module_switch, owning_module: "core.payroll" }`.
- **Constraint migrations** (two, as for `payroll.firm_ops`): add the key to `company_module_switches_key_check` without validating, by strictly parsing the live constraint; then validate it. Rollback refuses while any activation history for the key exists.
- **Activation checks** (`CHECKS`): "Confirmed automatic pay schedule reviewed for this client" and "Demo test payroll script passed (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §10)".
- **Activation blocker (R2-N4):** the company's current `CompanyPaySchedule` is `confirmed` and not manual: "Confirm an automatic pay schedule for this client before turning on scheduled loan deductions." It is enforced in `ModuleSwitch.validate_turn_on_prerequisites!`, which both `turn_on!` and `turn_on_for_demo!` call under the company lock (`module_switch.rb:281, 321`). `CompanyModuleSwitchesController#activation_blocker_for` shows the same message from the same method, so the screen and the write can't disagree. The key does not join `NEW_SHAPE_DEMO_ONLY_KEYS`: that list only refuses legacy demo companies, and this is a general client feature.
- **Turn-off blocker, checked under the lock (B5.2).** `turn_off!` already locks the activation `FOR UPDATE` in `transition`. Inside that block, for this key, it refuses while any loan has `deduction_schedule != "every_payday"` or `owed > 0`: "3 loans are still on second payday, and 1 has a carried amount. Switch them to every payday (collect or waive carried amounts first)."
- **Writes hold the activation (B5.2, R3-S2).** Creating a loan with a non-default schedule, changing any loan's `deduction_schedule`, editing a scheduled loan, waivers, decisions, and a manual payment with "Apply to carried amount" checked run inside `LoanSchedules.with_open_switch!` (§6.2), which raises `ModuleSwitch::Off` itself, because `with_open_locks` doesn't (R2-S3). Manual payments, mark paid off and `payment_amount` edits on an **every-payday** loan with `owed > 0` run inside `LoanSchedules.with_schedule_locks`, which takes the same locks and doesn't raise, so a carry left by a void after switch-off can always be paid down. A concurrent `turn_off!` waits for them, then sees the loan. `ModuleSwitch.on?` is used only for display. Ledger entries written by payroll commit and reversal follow the lifecycle bullet below.
- **Lifecycle.** Added to `PAYROLL_LIFECYCLE_LOCK_KEYS`, so commit, void, reopen and correction flows hold the activation `FOR SHARE`. With no activation row, this adds one value to an `IN (…)` list and locks nothing. A void that reverses a schedule payment always writes its `payment_reversal`, even if the switch was turned off since (S1); the carry then shows when the switch is turned back on.
- **Validation:** the model checks the value list. The switch check happens in the loan-settings service, inside the write lock above (a model validation can't see the lock).
- **Practice copies (R2-B4, Q7 decided).** A switch is never on in a practice copy (`module_switch.rb:123, 248`), so a scheduled loan there could never be reset. `SetupCloner#copy_loans!` therefore writes `deduction_schedule: "every_payday"` on every copied loan, and for a loan whose source was on another schedule it appends to the copy's `notes`: "Practice copy: in the live client this loan deducts on the second payday of each month. Scheduled loan deductions don't run in practice copies, so here it deducts every payday." Today the loan detail shows only transaction notes (`EmployeeLoans.tsx:686`), so PR 3 adds a read-only "Notes" line for the loan's own notes, where this one shows. No schedule entries are copied. Practice deductions differ from live for these loans, and the note says so. Calculation still fails closed if a scheduled loan ever reaches a copy (§5.1).
  **Backup snapshots (R3-S1).** `SetupCloner` also builds `migration_rehearsal` and read-only `backup_snapshot` companies (`migration_rehearsal/cloner.rb:68, 81`). When `target_company.backup_snapshot?`, `copy_loans!` copies `deduction_schedule` and `notes` unchanged: a snapshot is sealed and never runs payroll, and it must match the live client. Rehearsals are reset like any practice copy.
- **Promotion (N3, R2-S5, R3-S1).** `MigrationPromotion::SetupSynchronizer` refuses, before its `delete_all` calls (`setup_synchronizer.rb:82-90`), when target loans have schedule entries or schedule lines, or any target loan has `deduction_schedule <> 'every_payday'`: "These loans have scheduled-deduction history and can't be replaced by a setup sync." / "These loans deduct on the second payday of each month and can't be replaced by a setup sync. Switch them to every payday first." Without the second check, a rehearsal's every-payday copies (with their "Practice copy" note) would replace live scheduled loans. `TargetFingerprint` hashes `COUNT(*)` and `MAX(updated_at)`, which the new column doesn't change.
- **Fingerprint (B5.1).** `PayrollCalculationContext.intake_setup_fingerprint` drops `deduction_schedule` from loan rows when it equals `every_payday`, so existing fingerprints, and in-flight intake-exception paychecks, don't go stale on deploy.

### Why switch-off is byte-for-byte today's behavior

1. **Schema.** One new `employee_loans` column whose default is today's behavior, left out of the intake fingerprint at that default, and three new tables. No column on `pay_periods`, `payroll_items`, `payroll_item_deductions`, `payroll_item_field_entries` or `loan_transactions`, so `PriorProviderHistory::SourceAdapter.digest`, evidence checksums and the promotion fingerprint don't change.
2. **Data.** With the switch off, no loan can be set to a schedule (locked write), and the switch can't be turned off while one is, or while anything is carried. So every loan is `every_payday`, `LoanSchedules.applies?` is false, and no line or entry is written.
3. **Code paths still run when the switch is off**, each returning today's result: the extra `PAYROLL_LIFECYCLE_LOCK_KEYS` value (locks no rows); `EmployeeLoan` validations and the `restrict_with_error` check on loan delete; the `applies?` branch in `scheduled_payment_for`, the calculator, `NamedPayrollLoanInput`, the guard, the import services (including the scheduled-only reconciliation guard), `record_payment!`, `reverse_payroll_payment!`, `mark_paid_off!`, `stop!`, `copy_payroll_items!` and the pay-date correction service; the one indexed `EXISTS` on schedule entries before a payment or payoff (§3.1); the cloner's every-payday write (a no-op when the source already is); the floor's check for scheduled-loan amounts; and the stub's single batched line query. `loan_schedule_snapshot`, `named_loan_options` and statement payloads emit no new keys for every-payday loans.
4. **Proof in CI** (PR 1, kept for good): a characterization spec builds a fixture company with every loan path (legacy deduction, payroll field, named override, direct amount, balance cap, net-pay floor with a garnishment and a pre-tax field, off-cycle run, void, reopen, workbook import). It runs calculate → approve → commit → void and compares `PayrollItem`, `PayrollItemDeduction` and `LoanTransaction` attributes, statement hashes, stub PDF text, check stub PDF text, the source digest, the intake fingerprint and `PayStubGenerator#employee_payroll_fingerprint` with golden values recorded on `main` before the migration. Then it repeats with the switch **on** and every loan on every payday, and must match again. The PR 2 and PR 3 hooks are added to this same spec as they land.

## 9. Test plan

Fixtures, factories and spec names are client-neutral (synthetic companies and employees only).
Locally, run only the touched spec files plus lint and typecheck; full RSpec and Playwright run on the
ASUS runner (`asus-test`).

**Ledger and models:** owed arithmetic; `owed ≥ 0` and `owed ≤ balance` under concurrent writes;
capped due on a small balance; FIFO carried-from with reversals and waivers; append-only triggers;
decision trigger (revoke-only updates; delete only for a draft or calculated run never approved or
unapproved, R2-N2); deleting a draft run with a decision and lines (lines go first); N1 constraint
created on PostgreSQL (R2-N1); unique indexes reject a duplicate due, payment or reversal;
`mark_paid_off!` clears owed on a scheduled loan and on an every-payday loan; `stop!` refused with owed;
manual payment checked and unchecked, and checked with an amount above the balance (`min(actual, owed)`,
R2-N4); loan delete refused (422, not 500) for a loan with only a schedule line (R2-S5); RLS isolation
for the three tables.

**`MonthPaydays`:** each worked case in §4.4 and §4.5; schedule rows with equal payday columns merge
(a deadline edit); confirming an automatic schedule over a seeded `manual` row at switch-on, with the
earlier periods recorded → no `needs_review`, and with one missing → `needs_review` (R2-S1); a real
frequency change → `needs_review` only for runs whose lead-in includes an uncreated old-grid period;
the first schedule row starting mid-window; a voided correction run is not a stand-in (R2-N3);
`keep_in_calendar_year` with offset 0 gives the Case B table; the Dec 31, 2027 year-end case under
`fed_and_guam` (and none under `fed_only`); Feb 28, 2027 → Mar 2 under `fed_and_guam`; a real correction run standing
in for its voided source; duplicate regular runs → `duplicate_period`; an off-grid partial overlap; a
`needs_decision` row in the month before or after, and across Dec/Jan; shifted rows never ambiguous;
combinations that agree versus disagree; one-payday and three-payday months.

**Per-loan outcome:** the eligibility predicate: a loan before its `first_deduction_date` or
`balance_as_of`, a loan whose payroll field ended, and a contractor loan linked only through a legacy
deduction get no line and no due, and print no stub note (R2-B2); moving `first_deduction_date` later
with `owed > 0` is refused; `already_recorded`, `later_month_recorded`; `missed_month` for a projection
that moved to the next month, found on a not-scheduled run, on a scheduled run, on a run committed out
of order (Dec 15 before Dec 1) and on the next run after the employee was absent (R2-B3); never
flagged for a loan that was every payday then, started later, or whose employee missed that month's
scheduled payday (Q1); a take decision covers only its listed `(loan, month)` pairs, and a loan that
becomes missed later gets its own card; a voided month's due → `scheduled_amount 0`; decisions
accepted only while their condition shows; `not_scheduled_payday` clears `already_recorded`; the
missed due has an in-month `slot_pay_date`; a `needs_review` or `blocked` line with a covered missed
month has `target = 0` (R3-S4); a `covers` loan from another company is refused (R3-S4);
`eligible?` without an item (options, imports) matches the item form (R3-S5); a schedule change later
in *M* with *G* starting mid-window gives `needs_review`, and an ancient off-grid run doesn't (R3-N1).

**Calculator:** each loan path asks for `target`; override and `manual` or `import` field amount above
`target` rejected (R2-S4); skip; `.options` with a carry shows the full target, and on a first payday
shows "Not deducted" with the next payday, not "not active"; collect path on an off-cycle run with
recurring items off (default collects, override lowers, 0 skips; runs before the guard with a direct
`loan_deduction`, R2-S3; skips an ineligible loan; every-payday loans untouched; contractors excluded); net-pay floor with a payroll-field
garnishment plus a named scheduled loan, and with a pre-tax field plus a catch-up (protected rows
untouched, taxes recalculated); historical recalculation ignores schedules; fails closed when the
switch is off.

**Commit:** a scheduled-payday commit through the real `commit!` writes the due, then the payment, and
doesn't raise (R2-B1), including with a carry, with a missed-month add-on, and on a retry after a
failure following step 2; each drift type raises; set mismatch (a loan scheduled after calculation, a
run that turned into the scheduled payday) raises; floor-capped and lowered amounts commit (B2); the
guard with a direct `loan_deduction` and a floor-cut scheduled loan commits; idempotent re-entry; due
before payment; `needs_review` and `blocked` stop approve and commit.

**Imports (B7, R2-B5):** `ImportService#configured_loan_due?`, `AddBackRestore` and `LoanReconciliation`
on the first payday ($0 expected; a $100 workbook amount is an error, not a "capped" warning) and on
the second payday with a carry ($150 expected, $100 in the workbook is an error naming the split);
every-payday loans keep today's results.

**Switch:** turn-on blocker through `turn_on!`, `turn_on_for_demo!` and the controller payload
(R2-N4); turn-off blocked by a scheduled loan and by a carried amount; a turn-off racing a loan update
(the update wins and turn-off refuses, or turn-off wins and `with_open_switch!` raises `Off`, R2-S3);
catalog completeness spec; key-constraint migration up and down; practice-copy clone resets a scheduled
loan to every payday with the note, and the copy calculates (R2-B4); promotion sync refusal with
entries, with lines only (R2-S5), and with a scheduled loan and no history (R3-S1); a backup snapshot
keeps the loan's schedule and notes (R3-S1); fingerprint unchanged for every-payday loans.

**Permissions:** waivers and each decision type for every role (allowed: super_admin, org_admin,
admin, accountant; denied: manager and client roles); reasons required; AuditLog rows.

**Multi-month sequences** (one spec file: a semimonthly company first, then the same sequences on a
biweekly company, with real `PayPeriodLifecycleService` calls):
1. Miss → catch-up: skip in Jan → Feb takes 2×.
2. Partial: net pay fits $20 of $50 → the next month takes $80.
3. Waive: carry $100, waive $60 → the next scheduled payday takes $140.
4. Three-payday month: only the second deducts.
5. One-payday month (month-end payday moved to the 1st): the only payday deducts; the next month's second payday deducts; no month twice.
6. Off-cycle: a bonus run takes nothing; with a collect decision it takes only the carry; the next scheduled payday takes just the installment.
7. Void after commit → the carry returns; the correction run takes nothing without a decision, or the carry with one; no second due.
8. Unapprove → waiver elsewhere → commit blocked until recalculated.
9. Balance payoff: the due is capped at the balance, the loan pays off, nothing carries; a void of that run brings back the balance and the same owed.
10. Unpaid reopen of the scheduled payday: copied overrides and field entries reset; result as in 7.
11. A projected payday moves month after an earlier payday committed → `missed_month` → `take_missed_month` → one installment for that month. Four employees on that run: only A (missed) gets the card and the due; D (every payday on Nov 15, switched later), B (first deduction Dec 1) and C (absent on Nov 15) don't (R2-B3).
12. Void after the loan moved to every payday (S1, R2-S2): `owed` returns; every-payday payments keep `owed ≤ balance`; `mark_paid_off!` clears it; a waiver on the every-payday loan works; switching back to second payday collects what's left on the next scheduled payday, never above the balance. Then turn the switch off and void one more scheduled payroll: a manual payment, mark paid off and a `payment_amount` edit on the every-payday loan still work (R3-S2).
13. Switch off: golden comparison (§8); turn-off blocked while a loan is scheduled.
14. An every-payday loan beside a scheduled one for the same employee: the every-payday loan is unchanged.
15. A correction run replaces a voided Nov 15: an employee paid by mistake on the voided run and removed on the correction run is never billed for November; an employee added on a `collect_only` correction run is found (R3-S3).

**Frontend (Vitest):** loan form choice hidden when the switch is off; worksheet rows for each status,
including a missed-month add-on; collect-run default copy; waiver dialog validation (also on an
every-payday loan with a carry); needs-review and blocker cards, with the missed-month card listing only
affected loans; the loan detail's Notes line in a practice copy.

**Stubs (R2-S6):** a path-2 (payroll field) scheduled loan's note lands on its row, as does an
itemized one; `employee_payroll_fingerprint` is unchanged for a paycheck without notes and changes
when a note would change. **Playwright**
(Chromium, on the ASUS runner): set up a scheduled loan → calculate the first and second paydays → stub
detail with a carry.

## 10. End-to-end test payroll script (demo company)

Use a new-shape demo company (`ModuleSwitch.turn_on_for_demo!`) with synthetic employees. Expected
values are exact; record each step's result in PR 3.

Setup: a confirmed **semimonthly** schedule with periods 1st–15th and 16th–month end. To keep the
dates easy to read, it pays on the period end with the payday rule set to keep the scheduled date
(`no_shift`), so the paydays are the 15th and the last day of each month. The switch is on. Four
synthetic employees:
- **Employee A**: balance-tracked, $1,000.00, amount taken each time $100.00, second payday.
- **Employee B**: recurring, amount taken each time $50.00, second payday.
- **Employee C**: balance-tracked, $500.00, amount $25.00, every payday (control).
- **Employee D**: balance-tracked, $130.00, amount taken each time $100.00, second payday.

| Step | Run | Expect |
|---|---|---|
| 1 | Jan 15, 2027 regular | A/B/D not deducted ("Next: Jan 31"); C $25. |
| 2 | Jan 31 regular, commit | A $100, B $50, D $100 (balance $30), C $25. Stubs plain, no notes. |
| 3 | Edit the pay schedule's client-file deadline | No `needs_review` on any run (rows merge). |
| 4 | Feb 15 regular | A/B/D none; C $25. |
| 5 | Feb 28 regular: set A to 0; give B hours so only $20 fits | A stub note "not taken… carries"; B "$20.00 of $50.00 taken; $30.00 carries"; D $30 "Final payment; loan paid off" (due capped at $30, nothing carried). |
| 6 | Mar 5 bonus run, recurring items off | No loans. Accountant adds "Collect carried loan amounts" with a reason; the default for B is "Collect carried amount ($30.00)"; set A to 0. B takes $30 only. |
| 7 | Mar 15 regular (none), then Mar 31 regular | A $200 "Includes $100.00 carried from Feb 28, 2027"; B $50; D none (paid off). |
| 8 | Void Mar 31; open its correction run | The correction run shows the carry notice and takes nothing. Owed: A $200, B $50. |
| 9 | Admin waives $100 of A's carry with a reason | A owed $100; the loan detail shows the waiver; balance unchanged at $900. |
| 10 | Apr 15 regular, then Apr 30 regular | Apr 15 none. Apr 30: A $200 "Includes $100.00 carried from Mar 31, 2027"; B $100 "Includes $50.00 carried from Mar 31, 2027". |
| 11 | Create the May 31 run before the May 15 run | May 31 is the second payday. |
| 12 | Print the Apr 30 check stubs | The paper stub shows "incl. $100.00 carried" for A, or today's rows if it doesn't fit. |
| 13 | Try to turn the switch off | Refused: loans still on second payday. |
| 14 | Loan detail for A and B | History matches steps 1–10. |

**One-payday month check (second demo company):** confirmed semimonthly, pays on the period end,
`next_business_day`, the default `fed_and_guam` calendar, one employee with a $50.00 recurring
deduction on second payday. Jan 15, 2027 deducts (Jan 31 is a Sunday, so that payroll pays Feb 1);
Feb 1 doesn't; Feb 16 deducts (Feb 15 is Washington's Birthday); Mar 2 doesn't (Feb 28 is a Sunday and
Mon Mar 1 is Guam History and CHamoru Heritage Day); Mar 15 deducts; Mar 31 doesn't. No
`needs_review`. Then switch the payday rule to `keep_in_calendar_year` (offset 0, so each moved date is
`needs_decision` and staff confirm the proposal when creating the run, as today): May 15, 2027 (a
Saturday) → May 17 deducts, because May 31 (Memorial Day) → Jun 1 leaves May with one payday; then
Jun 1 doesn't, Jun 15 deducts, Jun 30 doesn't. No `needs_review`. Then change the frequency to biweekly
(Sunday–Saturday periods) effective Jul 1: the July runs show `needs_review` until answered, because
the Jun 30 semimonthly run is off the new grid.

**Biweekly check (third demo company):** Friday paydays Apr 2, Apr 16 and Apr 30, 2027, and one
employee with a $50.00 recurring deduction on second payday. Only Apr 16 deducts; Apr 2 and Apr 30 show
"Not deducted this payday".

## 11. Open questions

Resolved:
- **Q1. Employee not on the scheduled payday's run** (unpaid leave, not yet rehired): no due that month (default kept).
- **Q2. A month left with one payday:** decided. The only payday deducts; no month is skipped (§4.0).
- **Q3. Manual (cash) payments:** applied to the carried amount first, checkbox on (default kept); `mark_paid_off!` always clears it.
- **Q4. Company `admin` role:** decided. Included.
- **Q5. Short and skipped amounts on employee stubs:** yes (default kept).

New in revision 2, each with the default the build will use:
- **Q6. Stopping a recurring deduction with a carried amount.** Default: refuse until it's collected or waived (two clicks, both audited). Alternative: stop also waives, with the stop reason. The R2 review approved the default: `stop` is open to managers, so waiving on stop would get around the Q4 role limit.
- **Q7. Practice copies of a client with scheduled loans:** decided in revision 3 (option b, R2-B4). The cloner resets each loan to every payday and adds a visible note saying the live loan deducts on the second payday. Copying the setting would lock the copy, because no switch is ever on there. Backup snapshots keep the setting (R3-S1).

New in revision 4:
- **Q8. A loan toggled off and back on second payday** (R3-N2): decided. Accept the rare missed-month card rather than risk a silent skip (§4.3).
- **Q9. Closed Dec 31 at year end:** decided. Keep counting the scheduled Dec 31 as a candidate; the card asks the pay-date question and creates the draft in one click (§4.3). v1.1 stores a confirmed year-end pay date on the payday calendar.

## 12. Program, size and PR plan

An add-on slice under the existing firm-ops program (M4.5); no separate `/kickoff`. Three PRs,
reviewed cross-family as money code, merged through the queue. Full suites run on the ASUS runner.
File counts include specs and fixtures.

| PR | Dates | Scope | Files (≈) | Behavior change |
|---|---|---|---|---|
| 1. Schema, ledger, switch | Dec 10–11 | Migration (column, 3 tables, checks incl. N1, RLS, triggers); two key-constraint migrations; three models; `EmployeeLoan` / `PayrollItem` / `PayPeriod` associations and validation; `EmployeeLoansController#destroy` line check; `RlsTables`; `ModuleSwitch` key, labels, checks, turn-on prerequisite and controller blocker, locked turn-off blocker; `LoanSchedules.with_open_switch!` and `with_schedule_locks`; `PlatformModuleCatalog`; `StaffRolePolicy`; `LoanSchedules::Ledger`; intake fingerprint exclusion; `SetupCloner` every-payday reset and note (not for backup snapshots); `SetupSynchronizer` guards; switch-off golden spec | 28 | none (nothing can be set yet) |
| 2. Payday, calculator, lifecycle | Dec 12–16 | `MonthPaydays`, `year_calendar(recorded:)`, `LoanSchedules.eligible?`, `Due` (with missed months), `Lines`, `CommitEffects`, `Waiver`, run decisions service; calculator (default target, collect path before the guard, floor rule, lines); `NamedPayrollLoanInput`; the guard; `scheduled_payment_for`, `record_payment!` (line check and clamp), `reverse_payroll_payment!`, `mark_paid_off!`, `stop!`, manual payment, first-deduction-date guard; approve and commit validation; correction copy reset; pay-date correction guard; three import services and the reconciliation guard; multi-month specs | 30 | only for scheduled loans, and loans with a carry |
| 3. API, UI, stubs, E2E | Dec 17–21 | Loan endpoints (schedule, waiver), decision endpoints (including `take_missed_month` covers), run-board payloads; loan form, detail panel (carry warnings, loan Notes line), waiver dialog, worksheet rows, run-board cards; `StatementText`, `PayStubGenerator` (notes and fingerprint), employee-app presenter, `PayrollPreviewPdf`, `CheckGenerator`, breakdown loan-id lookup (itemized and field entries); Vitest; Playwright | 29 | UI and stubs only for scheduled loans |
| Demo + client test payroll | Dec 22–23 | §10 script on demo companies; a reviewed test payroll for the first client; merge buffer | — | — |

PR 2 depends on PR 1, and PR 3 on PR 2. A client's switch is turned on only after PR 3, the §10 script
passing, and a reviewed test payroll for that client. If PR 3 runs late, the paper check stub notes
move to January first (that path already falls back to today's rows); nothing else in v1 is optional.

**Revision 3 changes inside PR 1** (so PR 1 can start once this revision is approved): the line
columns `missed` and `missed_amount` and the slot basis list without `missed_month_decision` (R2-B3);
the decision `covers` column, its check, and the index that leaves `take_missed_month` out (R2-B3);
the immutable N1 check (R2-N1); the decisions association order and the stricter delete trigger
(R2-N2); `EmployeeLoan has_many :loan_schedule_lines`, the `destroy` check and the synchronizer check
(R2-S5); the cloner's every-payday reset and note (R2-B4); the turn-on prerequisite in
`validate_turn_on_prerequisites!` with the shared controller message (R2-N4); and
`LoanSchedules.with_open_switch!` (R2-S3). Everything else in revision 3 lands in PR 2 or PR 3.

**Revision 4 changes inside PR 1:** the nil-safe scheduled-amount check (R3-B1); the backup-snapshot
carve-out in the cloner and the scheduled-loan synchronizer guard (R3-S1); `with_schedule_locks` next
to `with_open_switch!` (R3-S2); the `covers` check, and `decision_id` documented on `missed` elements
and the line (R3-S4).

**Acceptance tests per PR** (revision 3 adds the tests the R2 review listed, marked with their id)

PR 1:
- The switch-off golden spec passes against values recorded on `main` before the migration, with the switch off and with it on (all loans every payday), including `employee_payroll_fingerprint`.
- Intake fingerprints are unchanged for every existing loan after the migration.
- Ledger specs: arithmetic, both invariants under concurrent writes, append-only and decision triggers, N1, unique indexes.
- R2-N1: the migration runs on PostgreSQL and the N1 check rejects a `due` whose `slot_pay_date` is outside its `due_month`.
- R2-N2: deleting a draft run that has a decision and lines succeeds (lines first); the trigger refuses a decision delete on a run that was ever approved, unapproved or committed.
- R2-S5: deleting a loan that has only a schedule line returns the 422 message, not a 500; the setup sync refuses with lines only.
- R3-B1: the database rejects `deduction_schedule: "second_payday_of_month"` with a nil `payment_amount` (and with 0).
- R3-S1: the setup sync refuses when a target loan is on second payday with no history; cloning into a backup snapshot keeps the schedule and notes.
- R3-S2: `with_schedule_locks` yields with the switch off and holds the activation `FOR SHARE` when on; `with_open_switch!` raises `Off` when off.
- R3-S4: the `covers` check rejects `take_missed_month` with `[]` or a non-array, and any other decision with a non-empty `covers`.
- R2-B4: cloning a company with a scheduled loan gives an every-payday loan with the note, and the copy calculates and commits a practice payroll.
- Switch: catalog completeness spec; key constraint up and down; turn-on blocker through `turn_on!`, `turn_on_for_demo!` and the controller payload (R2-N4); turn-off blocked by a scheduled loan or carried amount; turn-off race spec, where the losing writer gets `ModuleSwitch::Off` from `with_open_switch!` (R2-S3).
- RLS isolation spec covers the three tables; promotion sync specs pass.

PR 2:
- Every §4.4 and §4.5 worked case as a `MonthPaydays` spec, including a deadline edit causing no `needs_review`, the 2026–27 Case B table on `fed_and_guam` (Feb 28 → Mar 2) and its `keep_in_calendar_year` twin (Case B′), and the Dec 31, 2027 year-end case.
- R2-S1: switch-on from a seeded `manual` schedule with earlier periods recorded → no `needs_review` for the switch-on month or the next.
- R2-B1: a scheduled-payday commit end to end through `PayPeriodLifecycleService#commit!` (due, then payment, no "schedule changed" error), with a carry, with a missed-month add-on, and an idempotent retry.
- R2-B2: a loan before its `first_deduction_date`, a loan whose payroll field ended, and a contractor loan linked only through a legacy deduction get no line, no due and no carry; moving `first_deduction_date` later with `owed > 0` is refused.
- R2-B3: multi-employee missed-month isolation (only the missed loan gets the card and the due; an every-payday-then loan, a later-start loan and an absent employee don't); Dec 15 committed before Dec 1 finds November without a `later_month_recorded` deadlock; an employee absent on the first catch-up run is caught on the next.
- R2-B5: `LoanReconciliation` errors on a first-payday workbook amount and expects the full target with a carry on the second payday; `configured_loan_due?` and `AddBackRestore` use the full target; every-payday loans unchanged.
- R2-S2: a void after the loan moved to every payday, then every-payday payments and `mark_paid_off!`, keep `owed ≤ balance` and end at `owed = 0`; a waiver on that loan works.
- R2-S3 / R2-S4: a collect run with a direct `loan_deduction` calculates; a `manual` or `import` field entry above `target` is rejected; the copy reset strips `uncapped_amount`; `.options` shows the carried target.
- Multi-month sequences 1–14 on semimonthly and biweekly companies.
- B1 collect path, B2 floor-capped and lowered commits, B3 payoff/mark paid off/stop/set equality, B6 floor with a garnishment and with a pre-tax field (taxes recalculated), B7 import specs.
- The golden spec still passes.

PR 3:
- Request specs: loan schedule edit (locked, audited, refused with the switch off), waiver (including on an every-payday loan with a carry, R2-S2), each decision type (a `take_missed_month` with only the listed pairs; refused for a pair already covered), permissions per role.
- Stub specs: each §7 wording on the PDF and employee-app payloads; R2-S6: a path-2 (payroll field) loan's note lands on its row, and `employee_payroll_fingerprint` is unchanged without notes and stable with them; AIRE `show` JSON identical to `main` for a paycheck with a carry; check stub with notes, and the fallback when they don't fit; a reprint after switch-off matches.
- Vitest for the form, worksheet rows (including a missed-month add-on), waiver dialog, cards and the practice-copy loan note; one Playwright Chromium spec on the ASUS runner.
- The golden spec still passes; the §10 script passes on demo companies, with results recorded in the PR.

**Deferred to January (v1.1):** a confirmed year-end pay date stored on the payday calendar (`PaydayRule`), shared by `MonthPaydays` and run creation (revision 4, Q9); rule registry and options API; the worksheet-draft conflict framework
(409s and restore warning) once p2.07 is on `main`; waiver-reversal endpoint and UI (full amount only);
Installment Loan Report and XLSX sheet; AIRE statement JSON; two every-payday edges, each with its own
issue: the `PayrollLoanConfigurationGuard` edge noted under B2 and the `LoanReconciliation` $0 "capped"
pass noted under R2-B5.
