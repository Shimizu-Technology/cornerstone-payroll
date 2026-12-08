# Scheduled loan deductions with carry-forward

Status: design, revision 2 (Dec 8, 2026). No app code yet. Requested by the firm's CPA; product
decisions made by Leon. This is a **general feature for any client**: a per-loan "when to deduct"
setting. The per-company switch exists only for a safe rollout. No client is named in code, data,
fixtures, tests, switch checks or labels. This is money code: paycheck deductions, loan ledgers and
pay stubs. All examples use synthetic employees and amounts.

Program: an add-on slice under the existing firm-ops program (M4.5), not a separate `/kickoff`.
The plan and acceptance tests per PR are in §12.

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

Checked on `origin/main` at 227f0080e.

- **Loan record.** `EmployeeLoan` (`api/app/models/employee_loan.rb`) has `tracking_mode` `balance_tracked` or `recurring_no_balance`, `payment_amount` (optional for older balance-tracked loans), `first_deduction_date`, `status` (`active`, `paid_off`, `suspended`, `stopped`) and, when balance-tracked, `current_balance`.
- **Three ways a loan reaches a paycheck**, all in `PayrollCalculator#apply_employee_deductions`:
  1. a legacy `EmployeeDeduction` whose deduction type links to the loan (`loan_for_deduction_type`);
  2. a payroll field assignment linked to the loan (`apply_linked_loan_field_rules!`), mirrored into a `PayrollItemDeduction` by `record_payroll_field_employee_deductions`;
  3. a per-paycheck worksheet override in `payroll_items.named_loan_payments` (`NamedPayrollLoanInput`, built by `apply_named_loan_repayments!`). Only explicit keys are built; an explicit `0` skips the loan on that paycheck.

  Paths 1 and 2 run only when `pay_period.recurring_items_enabled?` is true. Off-cycle and bonus runs usually set `includes_recurring_items` to false, so on those runs only path 3 can build a loan row.
- **Every path asks** `EmployeeLoan#scheduled_payment_for(pay_date:, requested_amount:)`. It returns 0 before `first_deduction_date` or `balance_as_of`, the requested amount for a recurring deduction, and `min(requested, balance)` for a balance-tracked loan. It is also called by `NamedPayrollLoanInput` (validate and options), `PayrollLoanConfigurationGuard`, `record_payment!`, and three import services: `payroll_import/import_service.rb`, `add_back_restore.rb` and `loan_reconciliation.rb`.
- **Separate direct amount.** `payroll_items.loan_deduction` is a one-time worksheet amount with no loan identity. It is out of scope and unchanged.
- **Net-pay floor.** `reconcile_available_pay!` calls `cap_deductions_to_available_pay!` until net pay is at least 0, cutting in this order: custom deductions (last first); payroll-field deductions, pre-tax and post-tax (last first, mirrored rows follow); itemized `PayrollItemDeduction` rows (last built first, so named-loan rows go before employee-deduction rows); then additional withholding, Roth, retirement, the direct loan amount and insurance. Taxes are recalculated after a cut only when the retirement engine runs. Correction entries skip the floor.
- **Ledger.** The ledger moves only at commit. `PayPeriodLifecycleService#apply_ytd_and_loan_effects!` locks the employees' loans in `(employee_id, id)` order. Then, for each item, `PayrollCalculator#apply_loan_payments!` runs `PayrollLoanConfigurationGuard.validate!` and `EmployeeLoan#record_payment!`. `record_payment!` is idempotent per `(loan, payroll_item)` and compares the row's `loan_schedule_snapshot` with the live loan. It also requires `scheduled_payment_for(pay_date:, requested_amount: amount) == amount`. The items the commit iterates are loaded with `includes` before the loan locks.
- **Manual ledger changes.** `mark_paid_off!` writes a manual `payment` for the remaining balance. `record_addition!` adds to the balance and reactivates the loan. `stop!` closes a recurring deduction.
- **Reversal.** A run void (`PayPeriodCorrectionService.void!`), a single paycheck reversal (`ReversePaycheckService`) and an unpaid reopen (void plus correction run) all call `EmployeeLoan#reverse_payroll_payment!`. It appends an `adjustment` linked by `reverses_transaction_id`, restores the balance and reactivates a paid-off loan. A correction run is created with `run_purpose: "correction"`. Its items copy `named_loan_payments` **and every `payroll_item_field_entry`**, including manual overrides and `loan_requested_amount` metadata.
- **Supplemental corrective paychecks** refuse any loan change (`CorrectivePayrollComponents#validate_loans!`).
- **Pay schedule.** `CompanyPayScheduleChangeService` closes the current `CompanyPaySchedule` row and inserts a new one **on every save**, including deadline, cutoff, workweek and notes edits and confirming an inferred schedule. Payday-defining columns: `frequency`, `period_rule`, `period_start_weekday`, `period_anchor_date`, `pay_date_rule`, `pay_date_offset_days`, `payday_exception_ends_on`. Pay dates are at most 7 days after the period end (`MAX_PAY_DATE_OFFSET_DAYS`), up to 31 under an approved exception. The legacy `semimonthly_15th_and_month_end` preset pays 13–16 days after the period end.
- **Paydays.** `PaydayRule` applies the weekend/holiday rule (`keep_in_calendar_year`, `previous_business_day`, `next_business_day`, `no_shift`) from the company's settings. A forward shift stays within the legal limit; a backward shift never lands on or before the period end (the floor). Otherwise the row is `needs_decision`, with a proposal that staff confirm when they create the run. `PaydayRule.year_calendar(schedule, year)` merges recorded runs with projected paydays. Its recorded set is `run_purpose: "regular"` runs only, one per end date (`.uniq(&:end_date)`). So a real correction run is left out and its period is re-projected, and duplicate runs are hidden. It lists only rows whose `pay_on` or `scheduled_on` is in the year, and `previous_on` / `next_on` are set on `shifted` rows as well as `needs_decision` rows.
- **Switches.** Per-company switches are `ModuleSwitch` keys stored as `CompanyModuleSwitch` rows. A new key also needs a `PlatformModuleCatalog::SWITCHES` entry and a change to the `company_module_switches_key_check` constraint (add the key without validating, then validate in a second migration, as for `payroll.firm_ops`). `ModuleSwitch.on?` is a read-only `EXISTS` and must not authorize a write. `turn_off!` locks the activation `FOR UPDATE`; `with_open!` / `with_open_locks` take it `FOR SHARE`. Commit, void and corrective flows lock `PAYROLL_LIFECYCLE_LOCK_KEYS` `FOR SHARE`. Practice copies never see a switch as on, and `TestWorkspace::SetupCloner#copy_loans!` copies loans with all their attributes.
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
- **Balance-tracked loans: `owed ≤ current_balance`.** A due is capped so that it holds (§5.2), and every other write keeps it: a payment lowers both by the same amount, a payment reversal raises both, an addition raises only the balance, a waiver lowers only `owed`, and a manual payment applies at least `owed − new_balance` to the carry (§6.4). So a paid-off loan (balance 0) always has `owed = 0`.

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
      "deduction_schedule = 'every_payday' OR payment_amount > 0",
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
    #   due => due_month, slot_pay_date, pay_period_id present; due_month is a month start;
    #          date_trunc('month', slot_pay_date)::date = due_month                         (N1)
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
      # take_missed_month                         this run takes slot_month's installment (§4.3)
      # collect_carried_on_run                    off-cycle or correction run collects carried amounts
      t.date   :slot_month                        # take_missed_month only
      t.text   :reason, null: false
      t.bigint :decided_by_id, null: false
      t.datetime :revoked_at
      t.bigint :revoked_by_id
      t.text   :revoke_reason
      t.timestamps
    end
    add_index :pay_period_loan_schedule_decisions, :pay_period_id, unique: true,
      where: "revoked_at IS NULL AND decision <> 'take_missed_month'", name: "idx_loan_schedule_one_active_decision"
    add_index :pay_period_loan_schedule_decisions, :pay_period_id, unique: true,
      where: "revoked_at IS NULL AND decision = 'take_missed_month'", name: "idx_loan_schedule_one_missed_month"
    # A run can need both: "not the scheduled payday" (needs_review answer) and then "take last month's".
    # Trigger: after insert, only the revoke columns may change. DELETE is allowed only while
    # the parent pay period is draft or calculated (the run itself is being deleted).  (S3)

    # 4. Calculation output, one row per paycheck and scheduled loan (rebuilt on every
    #    calculation, frozen once the run is approved, like payroll_item_deductions).
    create_table :payroll_item_loan_schedule_lines do |t|
      t.bigint  :company_id, null: false
      t.bigint  :pay_period_id, null: false
      t.bigint  :payroll_item_id, null: false
      t.bigint  :employee_loan_id, null: false
      t.string  :slot_status, null: false    # scheduled | not_scheduled | collect_only | needs_review | blocked
      t.string  :blocked_reason              # already_recorded | later_month_recorded | missed_month | duplicate_period
      t.string  :slot_basis, null: false     # schedule | staff_decision | missed_month_decision | run_override
      t.date    :slot_month, null: false     # the month whose installment this line is about
      t.integer :payday_position             # this run's position among the month's paydays, when known
      t.jsonb   :month_paydays, null: false, default: []  # [{period_end, pay_on, status, pay_period_id}] used
      t.bigint  :company_pay_schedule_id     # the schedule segment used
      t.bigint  :decision_id
      t.bigint  :switch_activation_id, null: false
      t.decimal :scheduled_amount, precision: 10, scale: 2, null: false  # this month's installment; 0 if none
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
- `EmployeeLoan has_many :schedule_entries, dependent: :restrict_with_error`. Loan delete is refused when schedule entries exist.
- `PayrollItem has_many :loan_schedule_lines, dependent: :delete_all` (N4), so the `:verified_empty` cleanup in `run_payroll` can destroy an item.
- `PayPeriod has_many :loan_schedule_decisions, dependent: :delete_all` (S3).

The switch key itself needs two more migrations (§8).

### 3.3 What writes each entry

| Entry | Written by | When | Uniqueness |
|---|---|---|---|
| `due` | `LoanSchedules::CommitEffects` in `apply_ytd_and_loan_effects!` | Commit of a run whose line for the loan is `scheduled` with `scheduled_amount > 0` (§5.5). Amount = `scheduled_amount`, already capped for balance-tracked loans (§5.2). | one per loan per month; the write is idempotent |
| `payment` | `EmployeeLoan#record_payment!` (same lock and transaction as its `LoanTransaction`) | Commit, for each positive row of a scheduled loan, amount = the transaction's actual payment. Also a manual payment applied to the carry (§6.4), and `mark_paid_off!` (§6.4). | one per `loan_transaction_id` |
| `payment_reversal` | `EmployeeLoan#reverse_payroll_payment!` | Run void, paycheck reversal, unpaid reopen: whenever the reversed transaction has a `payment` entry, **whatever the loan's schedule is now** (S1). | one per reversal `loan_transaction_id` |
| `waiver` | `LoanSchedules::Waiver` | Permitted role (§6.1), with a reason, amount ≤ `owed`. | — |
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
| Unapprove | none | editable again; the next calculation rebuilds them | Nothing was written. |
| Delete a draft or calculated run | none | deleted with the items; decisions deleted (S3) | Only committed runs write entries, and committed runs can't be deleted. |
| Commit of the month's scheduled payday | `due` per `scheduled` line with `scheduled_amount > 0`; `payment` per positive row | revalidated under locks (§5.5) | `due` unique per loan and month; `payment` unique per loan transaction; the existing `(loan, payroll_item)` index stops a second payment. |
| Commit of any other run | `payment` only for `collect_only` lines | revalidated | Collect targets are limited to `owed`; no `due`. |
| Void run / reverse paycheck | `payment_reversal` per reversed payment that had a `payment` entry; the `due` stays | — | The money goes back on the books as owed; the month's installment still exists, so it carries to the next scheduled payday. |
| Unpaid reopen (void + correction run) | as void | the correction run rebuilds them | A correction run is not a scheduled payday (decision 4). `copy_payroll_items!` drops copied `named_loan_payments` keys for scheduled loans and resets their copied payroll-field entries to `employee_default` without `loan_requested_amount` (S2), so nothing acts as a hidden override. |
| Commit of a correction run | `payment` only with an active `collect_carried_on_run` decision | — | As for other runs. |
| A fresh regular run for a voided scheduled payday (not a correction run) | `due` already exists from the voided run, so `scheduled_amount = 0`; `payment` for the carry | — | No second due (S5). |
| Committed pay-date correction | none | — | Refused for a run with schedule entries, and for a move that would change either month's scheduled payday (§4.6). |
| Loan paid off by payroll | `payment` | — | With the capped due, `owed` reaches 0 with the balance (§3.1). Nothing carries. A void of the payoff restores both. |
| `mark_paid_off!` | `payment` entry for `owed`, linked to the manual transaction | — | Clears the carry with the balance. |
| `record_addition!` | none | — | `owed ≤ balance` still holds; nothing old revives. |
| Suspend / reactivate | none | — | No dues accrue while suspended (no line, no due). `owed` carries through; the reactivate dialog shows it. |
| `stop!` (recurring loans) | none | — | Refused while `owed > 0`: "Truck loan has $60.00 carried. Collect it on a payroll or waive it before stopping." |
| Loan schedule changed (every ↔ second payday, payment amount, first deduction date) | none | stale | Commit drift check (§5.5). Switching back to every payday needs `owed = 0` (collect or waive first). Past dues keep their amounts. |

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
carried amounts for the next scheduled payday.

Supplemental corrective paychecks can't collect even with a decision, because that flow refuses any
loan change (`CorrectivePayrollComponents#validate_loans!`). A paycheck that is a correction entry
(`correction_entry?`) never collects, because it bypasses the net-pay floor.

### 4.2 Algorithm: `LoanSchedules::MonthPaydays.for(pay_period)`

Computed once per run, independent of any loan. Let *R* be the run, *p* its pay date and *M* the
calendar month of *p*.

1. **Eligibility.** If *R* is not eligible (§4.1), the result is `not_scheduled` (or `collect_only` with an active collect decision). Stop.
2. **Schedule segment.** Lead-in *L* = the most days a payday can fall after its period end on this schedule: `max(pay_date_offset_days, 7)` for `days_after_period_end` (the offset itself under an approved exception), 16 for the legacy 15th/month-end preset. Load the company's `CompanyPaySchedule` rows effective at any time in `[M.begin − L, M.end]`. Merge consecutive rows whose payday-defining columns (§2) are equal into one segment. Deadline, cutoff, workweek and notes edits, and confirming an inferred schedule, produce equal columns and merge away.
   - If one segment covers the whole window, is automatic (not `manual`), and the row in effect on *p* is `confirmed`, use it.
   - If the segment starts inside the window because it is the company's first schedule row, use it and drop projected rows with a period end before its start (S5).
   - Otherwise (a real change of frequency, period or pay-date rule in the window, or a manual or unconfirmed schedule) → `needs_review`.
3. **Rows.** Take `PaydayRule.year_calendar(segment, y, recorded: runs)[:pay_dates]` for `y = M.year`, plus `M.year − 1` when *M* is January and `M.year + 1` when *M* is December. Merge them, keyed by `(period_end, pay_period_id)`. `recorded:` is a new optional argument (default: today's behavior, so other callers don't change). `MonthPaydays` passes eligible regular runs **without** `.uniq`, plus each correction run whose source chain starts at an eligible regular run, standing in for its voided source. A correction run counts as a payday in the calendar but is never itself a scheduled payday (§4.1). Before using the rows:
   - Two non-voided runs (or their stand-ins) for the same period end → **hard blocker** `duplicate_period` on every eligible run in *M*.
   - A recorded run that partly overlaps a projected period without containing its end → `needs_review`.
   - If *R*'s own row is missing → `needs_review`.
4. **Candidate dates per row.** A recorded row has one candidate, its stored pay date. A projected `on_schedule`, `kept` or `shifted` row has one, its `pay_on`; `previous_on` / `next_on` on a shifted row are ignored. A projected `needs_decision` row has its proposal plus each alternative the rule allows (`previous_on` if it's on or after the floor, `next_on` if it's within the legal limit). A `calendar_unavailable` row has every date from its floor to its legal limit. A row can affect *M* only if one of its candidates is in *M*. This step runs on all rows before any month filter, so a row from the month before or after, or across the year edge, is still seen (B4.3).
5. **Outcome.** For each combination of candidate dates (rows with one candidate contribute one), count the other rows with a date in *M*: `before` (before *p*), `tie` (on *p*) and `after` (after *p*). This run is the scheduled payday when `before = 1`, or when `before = 0` and nothing comes after. Result:
   - any combination with a tie → `needs_review`;
   - all combinations agree → that answer (`scheduled` or `not_scheduled`), with `payday_position = before + 1`;
   - they disagree, or there are more than 8 combinations → `needs_review`, naming the rows.

   An ambiguous row therefore matters only when the way it resolves would change the answer.

The result (status, *M*, position, the segment and the dated rows used) is copied to each line and
shown on the run board.

### 4.3 Per loan: amount, decisions and hard blockers

For each **active** scheduled loan of each employee with an item on *R* (a suspended, paid-off or
stopped loan gets no line, and so no due: Q1):

| Run result | Ledger state | Line |
|---|---|---|
| `scheduled` | no `due` for *M* | `scheduled`, `scheduled_amount` per §5.2 |
| `scheduled` | `due` for *M* from a **voided** run | `scheduled`, `scheduled_amount = 0` (the voided month's installment is already in `owed`) |
| `scheduled` | `due` for *M* from a **non-voided** run | **blocked `already_recorded`** |
| `scheduled` | `due` for a later month from a non-voided committed run | **blocked `later_month_recorded`** |
| `not_scheduled` (eligible regular run) | a missed month (below) | **blocked `missed_month`** |
| `not_scheduled` | otherwise | `not_scheduled`, target 0 |
| `needs_review` | — | `needs_review` until a decision |

Hard blockers stop approve and commit. Each has its own card on the run board with a plain message and
the actions that clear it. None of them asks which payday of the month this is.

- **`already_recorded`** (was rule 7). "November's scheduled loan deduction was already recorded on the Nov 15 payroll. This payroll would also be November's scheduled payday." Actions: change this payroll's pay date; void and redo the other payroll; or record "This payroll takes no scheduled installment" (`not_scheduled_payday`, permitted role, reason). The last one is safe: the month already has its installment. This happens when a payday expected in the next month is paid in this one after all (for example, staff confirm a weekend date instead of the proposed Monday).
- **`later_month_recorded`** (was rule 8). "December's scheduled loan deduction was already recorded on the Dec 15 payroll. Commit payrolls in pay-date order: void the Dec 15 payroll and redo it after this one, or correct this payroll's pay date." There is no "skip" action, because skipping would leave November with no installment.
- **`missed_month`** (new). Month *M′* (this month or the one before) is missed when, by today's calendar, *M′*'s scheduled payday is a committed, non-voided run whose line for this loan was `not_scheduled`, and no `due` exists for *M′*. This happens only when a projection was wrong: for example, Nov 15 committed expecting a Nov 30 payday, and that payroll was then dated Dec 1. "November's only payday was Nov 15, which committed before this payday moved to December, so November's installment wasn't taken." Action: "Take November's installment on this payroll" (`take_missed_month`, permitted role, reason). This run then records November's `due` (`slot_pay_date` = Nov 15, so N1 holds) and takes it with any carry (`slot_basis = missed_month_decision`). Staff can still lower or skip it on the worksheet; what isn't taken carries. Without this backstop, the month would be skipped silently.
- **`duplicate_period`.** "Two regular payrolls cover the period ending Nov 30 (#812 and #815). Delete or void one." No override.

**`needs_review`** is the only calendar question. Its card shows the reason and the dated rows, then
asks: "Is this payroll December's scheduled loan payday (the second payday of December, or the only
one)? Yes / No" (permitted role, reason). The answer is a run decision (`scheduled_payday` or
`not_scheduled_payday`) and applies to every scheduled loan on the run. A `scheduled_payday` answer
still goes through the hard blockers above. Decisions are accepted only while the matching condition is
shown; if it goes away, the decision is ignored and the board says so.

### 4.4 Why a normal semimonthly client never sees `needs_review`

`needs_review` has four sources (§4.2 steps 2, 3 and 5). For a client on a confirmed automatic
semimonthly schedule that creates its regular runs in the usual way, none can occur:

1. **A schedule change in the window.** Only a change to a payday-defining column counts. Every other edit to the pay schedule screen (client file and approval deadlines, cutoffs, workweek, notes) and confirming the inferred schedule at switch-on all produce equal columns and merge (step 2). Revision 1 would have blocked about five consecutive runs after any such save.
2. **An ambiguous projected row that changes the answer.** Every allowed payday for a period lies on or after its period end and within the legal limit. For the period ending the 15th, that's the 15th–22nd: inside the month and before the month-end payday. For the period ending on the last day, every allowed date except a `kept` one is in the next month, and a `kept` date has a single candidate. With an offset of *k* ≤ 7 days, the paydays sit near the (15 + *k*)th and the *k*th of the next month, far from any boundary. The legacy preset's scheduled dates (month end, and the next month's 15th) are already past the 7-day limit, so they can only move earlier, and stay on the same side too. So every row's candidates fall on one side of each boundary, and all combinations agree. A `calendar_unavailable` row appears only when the firm's bank calendar for that year isn't loaded, which the pay schedule screen already flags as a setup fix.
3. **A tie.** Semimonthly period ends are 13 to 16 days apart, and a payday moves at most 7 days, always after its own period end. Two paydays can't share a date.
4. **An off-grid run or a missing row.** Only when staff saved a regular run whose dates don't match the schedule's periods.

Worked cases (rule outcomes; ✔ = deducts). Weekdays are for 2026–27. Washington's Birthday
(Feb 15, 2027) is a bank holiday in `BankingCalendar`.

**A. Pays on the period end, `no_shift`.** Paydays stay on the 15th and the last day. Every month: the
15th ✗, the last day ✔.

**B. Pays on the period end, `next_business_day` or `keep_in_calendar_year`** (for an offset of 0 both
give the same date, because the previous business day falls before the period end). Weekend and
holiday paydays move to the next business day:

| Month | Paydays in the month | Deducts | Note |
|---|---|---|---|
| Nov 2026 | Nov 16 (Nov 15 is a Sunday), Nov 30 | Nov 30 | two paydays |
| Dec 2026 | Dec 15, Dec 31 | Dec 31 | two paydays |
| Jan 2027 | Jan 15 | Jan 15 | Jan 31 is a Sunday → Feb 1, so January has one payday |
| Feb 2027 | Feb 1, Feb 16 (Feb 15 holiday) | Feb 16 | Feb 28 is a Sunday → Mar 1 |
| Mar 2027 | Mar 1, Mar 15, Mar 31 | Mar 15 | three paydays: only the second |
| Apr 2027 | Apr 15, Apr 30 | Apr 30 | two paydays |

Each month deducts once, and no run hits `needs_review`. The Jan 15 run is the first payday whose
answer depends on a later payday: the Jan 31 period's projected row has one allowed date (Feb 1), so
January has one payday and Jan 15 deducts. If staff later date that payroll Jan 31 after all (paying on
the Sunday), the Jan 31 run shows `already_recorded`, not a silent second installment.

**C. Pays 5 days after the period end.** Paydays are near the 5th and the 20th; the 20th deducts every
month. Shifts never reach a month boundary.

**D. Runs created out of order.** The month-end run is created and calculated before the 15th run
exists. The 15th row is projected with a single candidate, so the month-end run is still position 2.

**E. Switch turned on, then the schedule's deadlines edited.** Both saves merge into one segment;
nothing changes.

What a semimonthly client can still see, and why each is rare: `already_recorded` or `missed_month`
when a payday is dated in a different month than projected after an earlier payday already committed;
`later_month_recorded` when a month's payroll is committed after the next month's; `duplicate_period`
for two runs of one period; `needs_review` after a real frequency or pay-date-rule change (only for runs
whose lead-in overlaps the change) or an off-grid period.

### 4.5 Other worked cases

| Case | Result |
|---|---|
| Biweekly Fridays Jan 8, 2027 onward | Apr 2, Apr 16, Apr 30 → only Apr 16 deducts. |
| Biweekly, Friday Jan 1, 2027 payday under `keep_in_calendar_year` | Moves to Jan 4 and stays in January: Jan 4, 15, 29 → Jan 15 deducts. Under `previous_business_day` it moves to Dec 31, 2026: January has Jan 15 and Jan 29 → Jan 29 deducts, and December 2026 gains a payday. |
| The run's pay date changes before commit | Line drift → "Unapprove and recalculate". |
| A scheduled payday voided, then a correction run | The correction run takes the payday's place in the calendar but isn't a scheduled payday; the month's `due` stays from the voided run and its payment is back in `owed`. |
| Pay frequency change | Runs whose lead-in overlaps two segments → `needs_review`; staff answer once per run. |
| Manual or unconfirmed schedule | `needs_review`. Turning the switch on requires a confirmed automatic schedule (§8). |

### 4.6 Committed pay-date corrections

`PayPeriodPayDateCorrectionService` gains a guard when the company has any scheduled loan or any
schedule entries:
- It refuses to move a run that has schedule entries (`due` or `payment`): "This payroll recorded scheduled loan deductions. Void and redo it to change its pay date." (A same-month move would leave `slot_pay_date` and stub text pointing at the old date.)
- For any other committed regular run, it recomputes `MonthPaydays` for the old month and the new month with the moved date. It refuses if any committed run's line would change status in either month: "Moving this payroll from Nov 15 to Dec 1 would change which payday is scheduled for loan deductions in November and December."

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
- **Scheduled loans:** `pay_period:` is required, and leaving it out raises `ArgumentError`, so no caller silently falls back to every payday. The existing guards still apply (inactive, or before `first_deduction_date` / `balance_as_of` → 0). `requested_amount: :scheduled` returns `target`, and a number returns `min(requested, target)`.

Every caller passes `pay_period:`: the three calculator paths, `NamedPayrollLoanInput.validate!` and
`.options`, `PayrollLoanConfigurationGuard`, `record_payment!` (§5.5), and the three import services
(B7). `LoanReconciliation` gets `pay_period:` in its constructor. On a payday that isn't scheduled,
`target` is 0, so imports treat the loan as not due (a workbook amount there gets today's
"not due" handling). On the scheduled payday they expect `target`, carry included.

If a loan is scheduled but the company switch is off (a practice copy, or an inconsistent state),
calculation fails closed. In a practice copy the message is: "Truck loan deducts on the second payday
of each month. Scheduled loan deductions don't run in practice copies yet. Set it to every payday in
this practice copy to continue." Otherwise: "…scheduled loan deductions are off for this client." It
never falls back to every payday.

### 5.2 `LoanSchedules::Due`

```
run      = MonthPaydays.for(pay_period)                      # memoized per run, §4.2
line     = per-loan outcome, §4.3                            # scheduled | not_scheduled | collect_only | needs_review | blocked
month    = line.slot_month                                   # M, or M′ for take_missed_month
owed     = ledger owed(loan) before this run                 # §3.1
installment = line.scheduled? && no due for month ? loan.payment_amount : 0
scheduled_amount = balance_tracked ? min(installment, max(balance_for_calc − owed, 0)) : installment
carried_in       = owed
target           = scheduled? ? scheduled_amount + carried_in
                 : collect_only? ? carried_in
                 : 0
# balance_for_calc = training_replay_balance_before(pay_date), as today.
# For balance-tracked loans target ≤ balance automatically, because owed ≤ balance (§3.1).
```

`loan.payment_amount` is used exactly as entered ("Amount taken each time"). Nothing multiplies,
prorates or derives it from the number of paydays. The balance cap only lowers the last installment.
Example: balance $30, amount $100 → that month's due is $30, the loan pays off, and nothing carries.

### 5.3 Order in `apply_employee_deductions` (scheduled loans only)

1. **Default amount.** In default mode, paths 1 and 2 ask for `requested_amount: :scheduled` instead of `payment_amount`, the field amount or the employee-deduction amount. A run that isn't the scheduled payday gives 0, so no row is built.
2. **Worksheet override** (`named_loan_payments`) and **manual payroll-field amounts.** Staff may lower an amount or skip it (0). An amount above `target` is rejected: "Truck loan: at most $150.00 can be taken this payday (scheduled $100.00 + carried $50.00)." A positive amount on a run where `target` is 0 is rejected: "Truck loan deducts on the second payday of each month; this payroll isn't one." The same check applies to a payroll-field entry with `source: "manual_override"` linked to a scheduled loan (S2). `NamedPayrollLoanInput.validate!` and `PayrollLoanConfigurationGuard` call the same `Due`, so they agree with the calculator.
3. **Collect path (B1).** When the run's line status is `collect_only` (an active `collect_carried_on_run` decision), `apply_scheduled_loan_collections!` runs after paths 1–3. For each active scheduled loan with `owed > 0` that has no row from paths 1–3 and no explicit `named_loan_payments` key, it builds a `PayrollItemDeduction` exactly as path 3 does, for `target`. This works even when recurring items are off on the run. An explicit key keeps working as an override (lower or 0). Every-payday loans are unchanged on off-cycle runs. On collect runs, `NamedLoanInputs.tsx` shows "Collect carried amount ($30.00)" as the default instead of "No repayment — recurring setup excluded".
4. **Taxes** are untouched: loans are post-tax.
5. **Net-pay floor (B6).** If the paycheck has a positive scheduled-loan amount, `cap_deductions_to_available_pay!` defers **protected rows** (garnishment and child support: `DeductionType#garnishment?` or a payroll field with that category; and every pre-tax row) in both payroll-field and itemized deductions until every scheduled-loan amount is 0. Scheduled-loan field entries and their mirrored rows are cut together. All other rows keep today's order. A carried catch-up is the one deduction that never gets lost when cut (it carries again), so it gives way first, and a catch-up can't change taxable wages or reduce a court-ordered withholding. Paychecks without a scheduled-loan amount, and companies with the switch off, run today's code.
6. **Lines (B3.3).** At the end of `calculate_net_pay`, `LoanSchedules::Lines.sync!(payroll_item)` writes one line for **every active scheduled loan** of the employee, whatever its status (`taken` = final row amount, 0 if none). Historical recalculations (`calculation_context` present) never consult the schedule; they replay saved rows as today.
7. **Contractors (N2).** `ContractorPayrollCalculator` runs path 2 and `calculate_net_pay` but not paths 1 or 3, so a contractor's scheduled loan works through a linked payroll field. Commit effects come from the lines, so they need nothing extra. The collect path doesn't run for contractors in v1: on a collect run their line is `not_scheduled`, and the carry waits for the next scheduled payday.
8. **Short** = `target − taken`. It isn't stored; it stays in `owed` through the ledger arithmetic.

### 5.4 `loan_schedule_snapshot` on the deduction row

For scheduled loans only, the existing jsonb gains `deduction_schedule`, `slot` (`month`, `status`,
`basis`, `decision_id`), `scheduled_amount`, `carried_in`, `target` and `switch_activation_id`.
Every-payday rows keep exactly today's five keys.

### 5.5 Approve and commit

**Approve** (`validate_loan_schedule_lines!` next to `validate_expected_entries!`) refuses a run with
any `needs_review` or `blocked` line, then runs the comparison in step 1 below without loan locks, and
freezes the lines.

**Commit**, inside the existing locked section (switch activation `FOR SHARE` through
`PAYROLL_LIFECYCLE_LOCK_KEYS`, then the employees' loans in `(employee_id, id)` order):

1. **Recompute everything, reloaded under the locks** (not from the item `includes` loaded before the locks). Recompute `MonthPaydays` and the expected line for every active scheduled loan of every employee with a financially reportable item. Then require:
   - the same set of `(payroll_item, loan)` keys as the saved lines. A loan created, reactivated or switched to a schedule after calculation, or a run that has turned into the scheduled payday, raises: "Scheduled loans changed since this payroll was calculated (Truck loan for Employee A). Unapprove and recalculate this payroll before committing.";
   - for each line, the same status, blocked reason, month, basis, decision, `scheduled_amount`, `carried_in`, `carried_from`, `target`, schedule setting and switch activation. Otherwise: "Truck loan: repayment schedule changed. Unapprove and recalculate this payroll before committing." This catches a waiver, another run's commit or void, a moved pay date, a schedule edit and a decision change;
   - `taken` equals the deduction row amount (0 when there's no row) and is ≤ `target`.

   This step runs before anything is written (B2). Writing a `due` moves its amount from `scheduled_amount` into `carried_in`, so recomputing afterwards would see a different split.
2. **Write dues.** For each `scheduled` line with `scheduled_amount > 0`: `find_or_create_by!(employee_loan_id, due_month)`. An existing row must have the same `pay_period_id` and amount (an idempotent retry); otherwise raise.
3. **`record_payment!`** as today. For a scheduled loan, it checks the amount against the line validated in step 1, through `scheduled_payment_for(pay_date:, pay_period:, requested_amount: amount) == amount`, which holds for any `amount ≤ target`. It appends the `payment` entry for the transaction's actual payment (`create_or_find_by` on `loan_transaction_id`).
4. **`PayrollLoanConfigurationGuard`** passes `pay_period:`. A scheduled loan is satisfied by its line: a row equal to `taken`, or `taken = 0` (skipped, or cut to $0 by the floor). This fixes the B2 deadlock when the paycheck also has a direct `loan_deduction`.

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

Locks, in the canonical order (S4): `ModuleSwitch.with_open_locks(company, [SCHEDULE_KEY], company_lock: "FOR NO KEY UPDATE")`
(Organization → Company → activation `FOR SHARE`), then the pay period (decisions) and then the loan
(waivers, loan edits, manual payments, mark paid off).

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
waived). A warning shows if the loan is on every payday with `owed > 0` (S1). **Waive carried amount**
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
```

**Run board:**
- `needs_review` card: the reason, the dated rows, and the yes/no question (§4.3).
- One card per hard blocker type, with its message and actions (§4.3).
- On off-cycle and correction runs: "Collect carried loan amounts on this run" (capability, reason). Staff can then lower or skip per employee.
- A correction run whose source was a scheduled payday: "The payroll this corrects took scheduled loan deductions. They will carry to Dec 31 unless you collect them on this run."

Decisions can be made or revoked only while the run is draft or calculated; any change requires
recalculation (§5.5).

### 6.4 Manual payments, paid off, stop

- **Record payment** on a scheduled loan with `owed > 0` shows "Apply to carried amount (up to $X)", checked by default (Q3). Checked, it appends a `payment` entry for `min(amount, owed)`. Unchecked, a balance-tracked loan still applies `max(0, owed − new_balance)`, so `owed ≤ balance` holds; the form says so.
- **Mark paid off** appends a `payment` entry for `owed` (when positive), linked to the manual transaction, so the carry clears with the balance.
- **Stop** (recurring loans) is refused while `owed > 0`, with the message in §3.5.

### 6.5 Worksheet drafts (p2.07)

p2.07 (issue #861) isn't on `main` (checked Dec 8). v1 adds nothing to `worksheetDraft.ts` or a
conflict framework. `NamedLoanDraft` keeps its `{mode, amount}` shape: skipping is `override 0` and
lowering is `override` with a smaller amount. Waivers and decisions are immediate audited writes,
never draft fields. The new option keys are read-only server data. Drift is caught at commit (§5.5).

If p2.07 lands before PR 3, the waiver and decision endpoints also bump `worksheet_revision` on the
affected draft and calculated runs (inside the locks in §6.2). Whichever lands second adds that call
and its spec. The overlap check with 409 responses and the restore warning are deferred to January.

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
`deduction_loan_ids(row)` lookup (loan ids of the current paycheck's rows behind each label). `Row`
and its serialized fields don't change. When one row covers two loans, each note starts with the loan
name.

**Where it renders:**
- `PayStubGenerator#render_deductions` (PDF). `#statement` gains a `:loan_notes` key only when lines exist.
- Employee app: `EmployeePayStatements::Presenter#detail(employee_app: true)` adds `loan_notes` in its employee-app branch only.
- **AIRE JSON is untouched.** `Integrations::Aire::WorkerStatementsController#show` uses `detail` without `employee_app`, which doesn't read `:loan_notes`. (AIRE's PDF download serves the same stub PDF everyone gets.)
- `PayrollPreviewPdf` (draft preview).
- **Paper check stubs (`CheckGenerator`): yes, when they fit.** Each note becomes one short extra row in the compact deductions table ("  incl. $50.00 carried", "  $60.00 short, carries", "  not taken, carries", "  final payment"). If the table with notes exceeds the stub's `max_height`, the stub prints exactly today's rows without notes; the PDF and app stubs still have them. A note never makes `draw_readable_deductions` refuse to print.
- Posted stubs (`EmployeeDocuments::PostPayStub`) and reprints read the frozen line. Notes render when a line exists, not when the switch is on, so a stub reprints the same after the switch is turned off.

Stubs batch-load lines for the items they render (one query per run), so switch-off runs add one
empty query and no N+1.

**Deferred:** Installment Loan Report (PDF/XLSX) columns, the "Scheduled loan deductions" XLSX sheet,
and any payroll register change.

## 8. The switch

- **Key** `payroll.loan_deduction_schedules`, label "Scheduled loan deductions", added to `ModuleSwitch::KEYS` and `LABELS`, and to `PlatformModuleCatalog::SWITCHES` as `{ registry: :module_switch, owning_module: "core.payroll" }`.
- **Constraint migrations** (two, as for `payroll.firm_ops`): add the key to `company_module_switches_key_check` without validating, by strictly parsing the live constraint; then validate it. Rollback refuses while any activation history for the key exists.
- **Activation checks** (`CHECKS`): "Confirmed automatic pay schedule reviewed for this client" and "Demo test payroll script passed (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §10)".
- **Activation blocker:** the company's current `CompanyPaySchedule` is `confirmed` and not manual.
- **Turn-off blocker, checked under the lock (B5.2).** `turn_off!` already locks the activation `FOR UPDATE` in `transition`. Inside that block, for this key, it refuses while any loan has `deduction_schedule != "every_payday"` or `owed > 0`: "3 loans are still on second payday, and 1 has a carried amount. Switch them to every payday (collect or waive carried amounts first)."
- **Writes hold the activation (B5.2).** Creating a loan with a non-default schedule, changing any loan's `deduction_schedule`, or changing `payment_amount` / `first_deduction_date` on a scheduled loan, plus waivers, decisions, manual payments and mark paid off on scheduled loans, all run inside `with_open_locks(…, [SCHEDULE_KEY])` (§6.2), which raises if the switch is off. A concurrent `turn_off!` waits for them, then sees the loan. `ModuleSwitch.on?` is used only for display.
- **Lifecycle.** Added to `PAYROLL_LIFECYCLE_LOCK_KEYS`, so commit, void, reopen and correction flows hold the activation `FOR SHARE`. With no activation row, this adds one value to an `IN (…)` list and locks nothing. A void that reverses a schedule payment always writes its `payment_reversal`, even if the switch was turned off since (S1); the carry then shows when the switch is turned back on.
- **Validation:** the model checks the value list. The switch check happens in the loan-settings service, inside the write lock above (a model validation can't see the lock), and is skipped for practice copies.
- **Practice copies (B5.4).** `SetupCloner#copy_loans!` copies `deduction_schedule` as is (no schedule entries are copied, so `owed` is 0 there). Validation skips the switch check when `company.practice_copy?`, and calculation fails closed with the practice-copy message (§5.1). Staff can set the loan to every payday in the copy to practise.
- **Promotion (N3).** `MigrationPromotion::SetupSynchronizer` refuses, before its `delete_all` calls, when target loans have schedule entries: "These loans have scheduled-deduction history and can't be replaced by a setup sync." `TargetFingerprint` hashes `COUNT(*)` and `MAX(updated_at)`, which the new column doesn't change.
- **Fingerprint (B5.1).** `PayrollCalculationContext.intake_setup_fingerprint` drops `deduction_schedule` from loan rows when it equals `every_payday`, so existing fingerprints, and in-flight intake-exception paychecks, don't go stale on deploy.

### Why switch-off is byte-for-byte today's behavior

1. **Schema.** One new `employee_loans` column whose default is today's behavior, left out of the intake fingerprint at that default, and three new tables. No column on `pay_periods`, `payroll_items`, `payroll_item_deductions`, `payroll_item_field_entries` or `loan_transactions`, so `PriorProviderHistory::SourceAdapter.digest`, evidence checksums and the promotion fingerprint don't change.
2. **Data.** With the switch off, no loan can be set to a schedule (locked write), and the switch can't be turned off while one is, or while anything is carried. So every loan is `every_payday`, `LoanSchedules.applies?` is false, and no line or entry is written.
3. **Code paths still run when the switch is off**, each returning today's result: the extra `PAYROLL_LIFECYCLE_LOCK_KEYS` value (locks no rows); `EmployeeLoan` validations and the `restrict_with_error` check on loan delete; the `applies?` branch in `scheduled_payment_for`, the calculator, `NamedPayrollLoanInput`, the guard, the import services, `record_payment!`, `reverse_payroll_payment!`, `mark_paid_off!`, `stop!`, `copy_payroll_items!` and the pay-date correction service; the floor's check for scheduled-loan amounts; and the stub's single batched line query. `loan_schedule_snapshot`, `named_loan_options` and statement payloads emit no new keys for every-payday loans.
4. **Proof in CI** (PR 1, kept for good): a characterization spec builds a fixture company with every loan path (legacy deduction, payroll field, named override, direct amount, balance cap, net-pay floor with a garnishment and a pre-tax field, off-cycle run, void, reopen, workbook import). It runs calculate → approve → commit → void and compares `PayrollItem`, `PayrollItemDeduction` and `LoanTransaction` attributes, statement hashes, stub PDF text, check stub PDF text, the source digest and the intake fingerprint with golden values recorded on `main` before the migration. Then it repeats with the switch **on** and every loan on every payday, and must match again. The PR 2 and PR 3 hooks are added to this same spec as they land.

## 9. Test plan

Fixtures, factories and spec names are client-neutral (synthetic companies and employees only).
Locally, run only the touched spec files plus lint and typecheck; full RSpec and Playwright run on the
ASUS runner (`asus-test`).

**Ledger and models:** owed arithmetic; `owed ≥ 0` and `owed ≤ balance` under concurrent writes;
capped due on a small balance; FIFO carried-from with reversals and waivers; append-only triggers;
decision trigger (revoke-only updates; delete only for a draft or calculated run); N1 constraint; unique
indexes reject a duplicate due, payment or reversal; `mark_paid_off!` clears owed; `stop!` refused with
owed; manual payment checked and unchecked; RLS isolation for the three tables.

**`MonthPaydays`:** each worked case in §4.4 and §4.5; schedule rows with equal payday columns merge
(a deadline edit and a confirm-at-switch-on); a real frequency change → `needs_review` only for runs
whose lead-in overlaps it; the first schedule row starting mid-window; a real correction run standing
in for its voided source; duplicate regular runs → `duplicate_period`; an off-grid partial overlap; a
`needs_decision` row in the month before or after, and across Dec/Jan; shifted rows never ambiguous;
combinations that agree versus disagree; one-payday and three-payday months.

**Per-loan outcome:** `already_recorded`, `later_month_recorded`, `missed_month` (both the projection
moving to the next month and a backdated earlier payday); a voided month's due → `scheduled_amount 0`;
decisions accepted only while their condition shows; `not_scheduled_payday` clears `already_recorded`;
`take_missed_month` writes the earlier month's due with an in-month `slot_pay_date`.

**Calculator:** each loan path asks for `target`; override and manual field amount above `target`
rejected; skip; collect path on an off-cycle run with recurring items off (default collects, override
lowers, 0 skips; every-payday loans untouched; contractors excluded); net-pay floor with a payroll-field
garnishment plus a named scheduled loan, and with a pre-tax field plus a catch-up (protected rows
untouched, taxes unchanged); historical recalculation ignores schedules; fails closed when the switch is
off and in practice copies.

**Commit:** each drift type raises; set mismatch (a loan scheduled after calculation, a run that turned
into the scheduled payday) raises; floor-capped and lowered amounts commit (B2); the guard with a
direct `loan_deduction` and a floor-cut scheduled loan commits; idempotent re-entry; due before payment;
`needs_review` and `blocked` stop approve and commit.

**Imports (B7):** `ImportService#configured_loan_due?`, `AddBackRestore` and `LoanReconciliation` on
the first payday ($0 expected) and the second payday with a carry.

**Switch:** turn-on blocker; turn-off blocked by a scheduled loan and by a carried amount; a turn-off
racing a loan update (the update wins and turn-off refuses, or turn-off wins and the update raises
`Off`); catalog completeness spec; key-constraint migration up and down; practice-copy clone and its
calculation message; promotion sync refusal; fingerprint unchanged for every-payday loans.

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
11. A projected payday moves month after an earlier payday committed → `missed_month` → `take_missed_month` → one installment for that month.
12. Switch off: golden comparison (§8); turn-off blocked while a loan is scheduled.
13. An every-payday loan beside a scheduled one for the same employee: the every-payday loan is unchanged.

**Frontend (Vitest):** loan form choice hidden when the switch is off; worksheet rows for each status;
collect-run default copy; waiver dialog validation; needs-review and blocker cards. **Playwright**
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
| 6 | Mar 1 bonus run, recurring items off | No loans. Accountant adds "Collect carried loan amounts" with a reason; the default for B is "Collect carried amount ($30.00)"; set A to 0. B takes $30 only. |
| 7 | Mar 15 regular (none), then Mar 31 regular | A $200 "Includes $100.00 carried from Feb 28, 2027"; B $50; D none (paid off). |
| 8 | Void Mar 31; open its correction run | The correction run shows the carry notice and takes nothing. Owed: A $200, B $50. |
| 9 | Admin waives $100 of A's carry with a reason | A owed $100; the loan detail shows the waiver; balance unchanged at $900. |
| 10 | Apr 15 regular, then Apr 30 regular | Apr 15 none. Apr 30: A $200 "Includes $100.00 carried from Mar 31, 2027"; B $100 "Includes $50.00 carried from Mar 31, 2027". |
| 11 | Create the May 31 run before the May 15 run | May 31 is the second payday. |
| 12 | Print the Apr 30 check stubs | The paper stub shows "incl. $100.00 carried" for A, or today's rows if it doesn't fit. |
| 13 | Try to turn the switch off | Refused: loans still on second payday. |
| 14 | Loan detail for A and B | History matches steps 1–10. |

**One-payday month check (second demo company):** confirmed semimonthly, pays on the period end,
`next_business_day`, one employee with a $50.00 recurring deduction on second payday. Jan 15, 2027
deducts (Jan 31 is a Sunday, so that payroll pays Feb 1); Feb 1 doesn't; Feb 16 deducts; Mar 1
doesn't; Mar 15 deducts; Mar 31 doesn't. No `needs_review`. Then change the frequency to biweekly
effective Apr 1: the April runs show `needs_review` until answered.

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
- **Q6. Stopping a recurring deduction with a carried amount.** Default: refuse until it's collected or waived (two clicks, both audited). Alternative: stop also waives, with the stop reason.
- **Q7. Practice copies of a client with scheduled loans.** Default: copy the setting, and calculation stops with a message in the copy. Alternative: reset to every payday in the copy, which would make practice deductions differ from production without saying so.

## 12. Program, size and PR plan

An add-on slice under the existing firm-ops program (M4.5); no separate `/kickoff`. Three PRs,
reviewed cross-family as money code, merged through the queue. Full suites run on the ASUS runner.
File counts include specs and fixtures.

| PR | Dates | Scope | Files (≈) | Behavior change |
|---|---|---|---|---|
| 1. Schema, ledger, switch | Dec 10–11 | Migration (column, 3 tables, checks incl. N1, RLS, triggers); two key-constraint migrations; three models; `EmployeeLoan` / `PayrollItem` / `PayPeriod` associations and validation; `RlsTables`; `ModuleSwitch` key, labels, checks, activation blocker, locked turn-off blocker; `PlatformModuleCatalog`; `StaffRolePolicy`; `LoanSchedules::Ledger`; intake fingerprint exclusion; `SetupCloner`; `SetupSynchronizer` guard; switch-off golden spec | 25 | none (nothing can be set yet) |
| 2. Payday, calculator, lifecycle | Dec 12–16 | `MonthPaydays`, `year_calendar(recorded:)`, `Due`, `Lines`, `CommitEffects`, `Waiver`, run decisions service; calculator (default target, collect path, floor rule, lines); `NamedPayrollLoanInput`; the guard; `scheduled_payment_for`, `record_payment!`, `reverse_payroll_payment!`, `mark_paid_off!`, `stop!`, manual payment; approve and commit validation; correction copy reset; pay-date correction guard; three import services; multi-month specs | 27 | only for scheduled loans |
| 3. API, UI, stubs, E2E | Dec 17–21 | Loan endpoints (schedule, waiver), decision endpoints, run-board payloads; loan form, detail panel, waiver dialog, worksheet rows, run-board cards; `StatementText`, `PayStubGenerator`, employee-app presenter, `PayrollPreviewPdf`, `CheckGenerator`, breakdown loan-id lookup; Vitest; Playwright | 28 | UI and stubs only for scheduled loans |
| Demo + client test payroll | Dec 22–23 | §10 script on demo companies; a reviewed test payroll for the first client; merge buffer | — | — |

PR 2 depends on PR 1, and PR 3 on PR 2. A client's switch is turned on only after PR 3, the §10 script
passing, and a reviewed test payroll for that client. If PR 3 runs late, the paper check stub notes
move to January first (that path already falls back to today's rows); nothing else in v1 is optional.

**Acceptance tests per PR**

PR 1:
- The switch-off golden spec passes against values recorded on `main` before the migration, with the switch off and with it on (all loans every payday).
- Intake fingerprints are unchanged for every existing loan after the migration.
- Ledger specs: arithmetic, both invariants under concurrent writes, append-only and decision triggers, N1, unique indexes.
- Switch: catalog completeness spec; key constraint up and down; turn-on blocker; turn-off blocked by a scheduled loan or carried amount; turn-off race spec.
- RLS isolation spec covers the three tables; practice-copy clone and promotion sync specs pass.

PR 2:
- Every §4.4 and §4.5 worked case as a `MonthPaydays` spec, including "a deadline edit and a confirm-at-switch-on cause no `needs_review`" and the 2026–27 case B table.
- Multi-month sequences 1–13 on semimonthly and biweekly companies.
- B1 collect path, B2 floor-capped and lowered commits, B3 payoff/mark paid off/stop/set equality, B6 floor with a garnishment and with a pre-tax field, B7 import specs.
- The golden spec still passes.

PR 3:
- Request specs: loan schedule edit (locked, audited, refused with the switch off), waiver, each decision type, permissions per role.
- Stub specs: each §7 wording on the PDF and employee-app payloads; AIRE `show` JSON identical to `main` for a paycheck with a carry; check stub with notes, and the fallback when they don't fit; a reprint after switch-off matches.
- Vitest for the form, worksheet rows, waiver dialog and cards; one Playwright Chromium spec on the ASUS runner.
- The golden spec still passes; the §10 script passes on demo companies, with results recorded in the PR.

**Deferred to January (v1.1):** rule registry and options API; the worksheet-draft conflict framework
(409s and restore warning) once p2.07 is on `main`; waiver-reversal endpoint and UI (full amount only);
Installment Loan Report and XLSX sheet; AIRE statement JSON; the every-payday `PayrollLoanConfigurationGuard`
edge noted under B2.
