# Scheduled loan deductions with carry-forward

Status: design for review (no app code yet). Requested by the firm's CPA; product
decisions made by Leon. This is a **general feature for any client**: a per-loan
"when to deduct" setting. The per-company switch exists only for a safe rollout.
No client is named in code, data, fixtures, tests, switch checks or labels. This is
money code: paycheck deductions, loan ledgers, pay stubs. All examples use synthetic
employees and amounts.

## 1. What we are building

**The normal case (Leon):** for a semimonthly client, this is the same recurring loan deduction it has today, taken only on the second of its two paydays each month. The amount is a fixed number that staff type in. It is the amount taken on that payday, for example the month's total. The system never calculates, splits or doubles it. More than that amount comes out only when an earlier scheduled payday's deduction was skipped or short, and carry-forward exists only for that case. Biweekly clients (where a month can have three paydays and only the second deducts) use the same rule and the same code. Nothing in this design adds steps or screens to the semimonthly path for their sake.

| # | Decision (already made) | Where this doc covers it |
|---|---|---|
| 1 | A loan can deduct on **the second payday of each month**, by pay date, regular runs only. "Every payday" stays the default and is unchanged. A month with three paydays deducts only on the second. Works for semimonthly and biweekly. The setting is an extensible value (`deduction_schedule`), so a later "first payday of each month" is one more value, its rule and tests (§4.5). | §4 |
| 2 | On that payday it takes the loan's amount exactly as staff typed it ("Amount taken each time", e.g. the month's total). The system never calculates or doubles it. | §5 |
| 3 | If the full amount can't come out (net pay too small, or staff lower or skip it), take what fits, never below $0 net, in the existing deduction order, and carry the rest to the next scheduled payday automatically. An org admin or accountant can waive a carried amount with a required reason (audited). A balance-tracked loan never takes more than its balance. | §3, §5, §6 |
| 4 | Off-cycle, bonus, supplemental and correction runs never take scheduled loan deductions unless an org admin or accountant overrides on that run (audited, reason). | §4.1, §6 |
| 5 | Stubs and loan reports say it plainly: "Loan repayment $100.00 (includes $50.00 carried from Nov 25, 2026)". | §7 |
| – | Everything sits behind a new per-company switch, off by default. With it off nothing changes for any client. | §8 |

## 2. How loans work today (the parts this touches)

- **Loan record.** `EmployeeLoan` (`api/app/models/employee_loan.rb`) has `tracking_mode` `balance_tracked` or `recurring_no_balance`, `payment_amount` (optional for older balance-tracked loans), `first_deduction_date`, `status` (`active`, `paid_off`, `suspended`, `stopped`) and, when balance-tracked, `current_balance`.
- **Three ways a loan reaches a paycheck**, all inside `PayrollCalculator#apply_employee_deductions` (`api/app/services/payroll_calculator.rb:315`):
  1. a legacy `EmployeeDeduction` whose deduction type links to the loan (`loan_for_deduction_type`);
  2. a payroll field assignment linked to the loan (`apply_linked_loan_field_rules!`, line 822), mirrored into a `PayrollItemDeduction` by `record_payroll_field_employee_deductions`;
  3. a per-paycheck worksheet override in `payroll_items.named_loan_payments` (`NamedPayrollLoanInput`, built by `apply_named_loan_repayments!`). An explicit `0` skips the loan on that paycheck.

  Every path asks `EmployeeLoan#scheduled_payment_for(pay_date:, requested_amount:)`, which returns 0 before `first_deduction_date`/`balance_as_of`, the requested amount for a recurring deduction, or `min(requested, balance)` for a balance-tracked loan.
- **Separate direct amount.** `payroll_items.loan_deduction` is a one-time worksheet amount with no loan identity. Out of scope; unchanged.
- **Net-pay floor.** After totals, `reconcile_available_pay!` → `cap_deductions_to_available_pay!` (line 882) cuts deductions until net ≥ 0, in this order: custom deductions (last first), payroll-field deductions (last first, mirrored rows follow), itemized `PayrollItemDeduction` rows (last built first, so named-loan rows go before employee-deduction rows), then additional withholding, Roth, retirement, the direct loan amount, insurance. Taxes are never cut; if they alone exceed pay, calculation raises. Correction entries (`payroll_item.correction_entry?`) skip the floor.
- **Ledger.** The ledger moves only at commit. `PayPeriodLifecycleService#apply_ytd_and_loan_effects!` locks the employees' loans in `(employee_id, id)` order, then for each item `PayrollCalculator#apply_loan_payments!` → `PayrollLoanConfigurationGuard.validate!` → `EmployeeLoan#record_payment!`. `record_payment!` is idempotent per `(loan, payroll_item)` (partial unique index `idx_loan_txns_unique_payroll_payment`) and compares the row's `loan_schedule_snapshot` (`default`, `tracking_mode`, `payment_amount`, `first_deduction_date`, `scheduled_request`) with the live loan; any drift raises "Unapprove and recalculate this payroll before committing".
- **Reversal.** A run void (`PayPeriodCorrectionService.void!`), a single paycheck reversal (`ReversePaycheckService`) and unpaid reopen (`PayPeriodCorrectionService.reopen_unpaid!` = void + correction run) all call `EmployeeLoan#reverse_payroll_payment!`, which appends an `adjustment` transaction linked by `reverses_transaction_id` and restores the balance. Reversed payments can't be reapplied; correction runs get fresh item IDs and copy `named_loan_payments` from the source item (`copy_payroll_items!`).
- **Supplemental corrective paychecks** refuse any loan change (`CorrectivePayrollComponents#validate_loans!`).
- **Pay dates.** `CompanyPaySchedule` (effective-dated, one current row per company) gives frequency, period rule and pay-date rule. `PaydayRule` (`api/app/services/payday_rule.rb`) applies the company's weekend/holiday rule and `PaydayRule.year_calendar(schedule, year)` already merges **recorded regular runs** (stored pay dates, voided runs replaced by their correction run, one per period end) with **projected paydays** for period ends that have no run yet. That merge is the source of truth this design uses for "which paydays fall in a month".
- **Switches.** Per-company switches are `ModuleSwitch` keys stored as `CompanyModuleSwitch` activations (`api/app/services/module_switch.rb`), e.g. `payroll.firm_ops`. Commit, void and corrective flows lock the keys in `ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS` `FOR SHARE`. Practice copies never see a switch as on.
- **Digests.** `PriorProviderHistory::SourceAdapter.digest` hashes the full attributes of `pay_periods`, `payroll_items`, `payroll_item_deductions` and `payroll_item_field_entries`. **Adding a column to any of those tables changes digests for every existing run**, so this design adds no columns to them.

## 3. Data model

### 3.1 Principle: carry-forward is derived, never stored as a running balance

What an employee owes on a scheduled loan is the sum of an append-only ledger:

```
owed(loan) = Σ due + Σ payment_reversal + Σ waiver_reversal − Σ payment − Σ waiver
```

There is no "carried amount" column to keep in sync. Voids, unapprovals, recalculations, deleted runs and correction runs change the total only by appending rows, and each row is unique to the event that caused it, so nothing can be counted twice or dropped (§3.5).

Invariant, checked under the loan row lock on every write: `owed ≥ 0`.

### 3.2 Migration sketch

```ruby
class AddLoanDeductionSchedules < ActiveRecord::Migration[8.0]
  def change
    # 1. Loan setting. Default keeps every existing loan on today's behavior.
    add_column :employee_loans, :deduction_schedule, :string, null: false, default: "every_payday"
    # The allowed values mirror LoanSchedules::RULES (§4.5); adding a schedule replaces this one constraint.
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
      t.date    :due_month                  # due: first day of the pay-date month (rules are monthly, §4.5)
      t.date    :slot_pay_date              # due: the scheduled payday's pay date
      t.bigint  :pay_period_id              # due, payment, payment_reversal
      t.bigint  :payroll_item_id            # payment, payment_reversal (null for manual payments)
      t.bigint  :loan_transaction_id        # payment, payment_reversal
      t.bigint  :reverses_entry_id          # waiver_reversal
      t.text    :reason                     # waiver, waiver_reversal
      t.bigint  :recorded_by_id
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
    # checks: amount > 0; entry_type in list;
    #   due => due_month, slot_pay_date, pay_period_id present and due_month is a month start;
    #   payment/payment_reversal => loan_transaction_id present;
    #   waiver/waiver_reversal => reason and recorded_by_id present;
    #   waiver_reversal => reverses_entry_id present.
    # FK (employee_loan_id, company_id) -> employee_loans (id, company_id) (unique index exists);
    # FK (payroll_item_id, company_id) -> payroll_items (id, company_id) (unique index exists);
    # plain FKs to pay_periods, loan_transactions, users, self.
    # UPDATE/DELETE rejected by trigger (follow db/migrate/support/audit_log_append_only_guards.rb).

    # 3. Run-level staff decisions (override on off-cycle/correction runs; resolve "needs review").
    create_table :pay_period_loan_schedule_decisions do |t|
      t.bigint :company_id, null: false
      t.bigint :pay_period_id, null: false
      t.string :decision, null: false  # confirm_payday_position | collect_carried_on_run
      t.integer :payday_position       # confirm_payday_position: this run is payday N of its month (1, 2, 3)
      t.boolean :last_payday_of_month  # confirm_payday_position: optional, for rules that need it
      t.text   :reason, null: false
      t.bigint :decided_by_id, null: false
      t.datetime :revoked_at
      t.bigint :revoked_by_id
      t.text   :revoke_reason
      t.timestamps
    end
    add_index :pay_period_loan_schedule_decisions, :pay_period_id, unique: true,
      where: "revoked_at IS NULL", name: "idx_loan_schedule_one_active_decision"
    # Only the revoke columns may change after insert (trigger).

    # 4. Calculation output per paycheck and scheduled loan (like payroll_item_deductions:
    #    rebuilt on every calculation, frozen once the run is approved).
    create_table :payroll_item_loan_schedule_lines do |t|
      t.bigint  :company_id, null: false
      t.bigint  :pay_period_id, null: false
      t.bigint  :payroll_item_id, null: false
      t.bigint  :employee_loan_id, null: false
      t.string  :deduction_schedule, null: false  # the loan's rule when calculated
      t.integer :payday_position                  # this run's position in its month, when known
      t.string  :slot_status, null: false   # scheduled | collect_only | needs_review
      t.string  :slot_basis, null: false    # schedule | staff_decision | run_override
      t.date    :slot_month, null: false
      t.bigint  :decision_id
      t.bigint  :switch_activation_id, null: false
      t.decimal :scheduled_amount, precision: 10, scale: 2, null: false  # 0 for collect_only
      t.decimal :carried_in, precision: 10, scale: 2, null: false
      t.jsonb   :carried_from, null: false, default: []  # [{ "pay_date": "2026-11-25", "amount": "50.00" }]
      t.decimal :target, precision: 10, scale: 2, null: false            # after the balance cap
      t.decimal :requested, precision: 10, scale: 2                      # staff worksheet amount, if any
      t.decimal :taken, precision: 10, scale: 2, null: false             # final row amount after the net-pay floor
      t.boolean :balance_capped, null: false, default: false
      t.timestamps
    end
    add_index :payroll_item_loan_schedule_lines, [:payroll_item_id, :employee_loan_id], unique: true
  end
end
```

All three tables carry `company_id NOT NULL`, use `CompanyFromParent`/`inherit_company_from` (loan or payroll item), are added to `RlsTables::RLS_PROTECTED_TABLES` (`api/lib/rls_tables.rb`), and the migration re-runs `db/rls_policies.sql` and enables + forces RLS, as `20261201010000_create_federal_deposit_schedule_determinations.rb` does. Add each table to the company-isolation RLS spec, and to the company organization-move guard if that guard enumerates company tables.

`EmployeeLoan` gains `has_many :schedule_entries, dependent: :restrict_with_error`. Loan delete (`EmployeeLoansController#destroy`) is also refused when schedule entries exist.

### 3.3 What writes each entry

| Entry | Written by | When | Uniqueness |
|---|---|---|---|
| `due` | `LoanSchedules::CommitEffects` inside `apply_ytd_and_loan_effects!` | Commit of the month's scheduled payday run, for each scheduled loan of each employee with a financially reportable item on that run, if the loan is active and its schedule is active on the pay date (including when staff skipped it or nothing fit) | one per loan per month |
| `payment` | `EmployeeLoan#record_payment!` (same `with_lock`, same transaction as the `LoanTransaction`) | Commit, when a scheduled loan's row has a positive amount; or a manual payment applied to the carried amount (§6.4) | one per `loan_transaction_id` |
| `payment_reversal` | `EmployeeLoan#reverse_payroll_payment!` | Run void, paycheck reversal, unpaid reopen | one per reversal `loan_transaction_id` |
| `waiver` | `LoanSchedules::Waiver` | Org admin / accountant action with reason | — |
| `waiver_reversal` | `LoanSchedules::Waiver#reverse!` | Same roles, with reason, if a waiver was a mistake | one per waiver |

`due` is written before `payment` in the same transaction, so `owed` never dips below zero mid-commit.

### 3.4 Carried-from dates (for stubs and reports)

Computed, not stored in the ledger: apply total credits (`payments − payment_reversals + waivers − waiver_reversals`) to `due` rows oldest first; the dues left uncovered, with their `slot_pay_date`s, are the carried amounts. At calculation that list is frozen into `payroll_item_loan_schedule_lines.carried_from`, so a posted stub never changes later.

### 3.5 Lifecycle effects

| Event | Ledger | Lines | Why it can't double-count or lose money |
|---|---|---|---|
| Calculate / recalculate | none | rebuilt | Calculation is read-only, as today. |
| Approve | none | frozen | — |
| Unapprove | none | editable again; next calculation rebuilds | Nothing was written. |
| Delete draft/calculated run | none | deleted with the item | Only committed runs write entries; committed runs can't be deleted. |
| Commit of the scheduled payday run | `due` per eligible loan; `payment` per positive row | revalidated (§5.4) | `due` unique per loan and month; `payment` unique per loan transaction, and the existing `(loan, payroll_item)` index stops a second payment. |
| Commit of any other run | `payment` only if a `collect_carried_on_run` decision is active | revalidated | Collect-only targets are limited to `owed`; no `due` is created. |
| Void run / reverse paycheck | `payment_reversal` per reversed payment; the `due` stays | — | The payment's money goes back on the books as owed; the month's obligation still exists, so it carries to the next scheduled payday. |
| Unpaid reopen (void + correction run) | as void | correction run rebuilds | The correction run is not a scheduled payday (decision 4). Copied `named_loan_payments` keys for scheduled loans are dropped in `copy_payroll_items!` so they can't act as a hidden override. |
| Commit of a correction run | none unless an active `collect_carried_on_run` decision | — | Same as other runs. |
| Committed pay-date correction | none | — | Blocked when it would move a run with a `due` into another month, or change which run is the month's second payday (§4.4). |
| Loan paid off (balance reaches 0) | none | — | Collection stops because the loan is inactive. A `record_addition!` on a paid-off loan with `owed > 0` writes a system `waiver` ("closed at payoff on <date>") so an old catch-up is not revived by a new advance. A void of the payoff payment reactivates the loan and `owed` is correct again. |
| Suspend / reactivate | none | — | No dues accrue while suspended (the loan isn't active at commit). Owed carries through; the reactivate dialog shows it. |
| Loan schedule changed (every ↔ second payday, payment amount) | none | stale | Snapshot drift blocks commit (§5.4). Switching back to every payday requires `owed = 0` (collect or waive first). Past dues keep their recorded amounts. |

## 4. "Second payday of the month"

### 4.0 Semimonthly: the normal case

A semimonthly schedule has two paydays in every month, so "second payday" just means the later of the month's two pay dates. That's month end when paydays are the 15th and the last day. When the client pays some days after the period ends, it's the later of the two pay dates that fall in the month. The algorithm below needs no semimonthly-specific branch. It finds two rows, and the second deducts. Biweekly adds no code either: a third row in a month gets ordinal 3, which is simply "not the second".

A semimonthly month can have one or three paydays only if a weekend or holiday rule moves the month-end payday forward into the next month. That happens under `next_business_day`, or when an earlier business day isn't allowed, for example because it would fall before the period end. `PaydayRule` already flags those cases (`needs_decision` when no allowed shift exists), and §4.2 stops the run for review instead of guessing. So turning the switch on for a client includes checking its payday rule and the year calendar on the pay schedule screen (§8). If month end can move forward, Q2 decides what happens.

### 4.1 Which runs can be scheduled paydays

Only a run with `cycle = "regular"`, `run_purpose = "regular"`, `correction_status` null, `parallel_run = false`, no `test_workspace_role`, status not `retired_history`. Everything else (off-cycle tips, bonus, commission, final, adjustment, `cycle = "supplemental"`, correction runs, parallel and practice runs) is **not a scheduled payday**. On those runs, scheduled loans are only collected with an active `collect_carried_on_run` decision, and that collects only what is already carried (`owed`). It does not take next month's installment early. Collect decisions are accepted only on these runs; on a regular payday that isn't the second, carried amounts wait for the next scheduled payday.

Supplemental corrective paychecks can't take one even with a decision, because that flow already refuses any loan change (`CorrectivePayrollComponents#validate_loans!`). The override UI says so.

A paycheck that is a correction entry (`correction_entry?`) never collects, because it bypasses the net-pay floor.

### 4.2 Algorithm

Two parts. `LoanSchedules::MonthPaydays.for(pay_period)` is computed once per run and doesn't depend on any loan: it gives the run's **position** in its month, or `needs_review`. Then each loan's **rule** (§4.5) decides from that position whether the run is the loan's scheduled payday. The steps below describe `second_payday_of_month`, the only rule in v1.

Let *M* be the calendar month of the run's `pay_date`.

1. If the run is not eligible (§4.1) → `not_scheduled` for every rule.
2. Find the `CompanyPaySchedule` rows effective between `M.begin − 45 days` and `pay_date`. 45 days covers any period end that can pay in *M*: the longest allowed payday offset is 31 days (`MAX_EXCEPTION_OFFSET_DAYS`). If there is not exactly one, or it is `manual` (`period_rule` or `pay_date_rule`), or it is not `confirmed` → `needs_review`.
3. Rows = `PaydayRule.year_calendar(schedule, M.year)[:pay_dates]` with `pay_on` in *M*. These are recorded regular runs (their stored pay dates; a voided run counts through its correction run) plus projected paydays for period ends with no run yet, after the company's weekend/holiday rule.
4. Keep rows with `pay_on ≤ pay_date`. If any kept projected row is `needs_decision` or `calendar_unavailable`, or could land in *M* on or before `pay_date` through its `previous_on`/`next_on` → `needs_review`.
5. Find this run's row (`pay_period_id`). If it is missing, or another row has the same `pay_on` → `needs_review`.
6. Position = this row's place by `(pay_on, period_end)`, plus the count of paydays in *M* when the rule needs the whole month (§4.5). Then, per loan, the rule decides: `second_payday_of_month` is scheduled when position is 2, and not scheduled at 1 or ≥ 3.
7. If a loan's rule says scheduled but a `due` for *M* already exists for that loan from a **different, non-voided** run → `needs_review` for that loan ("November's scheduled loan deduction was already recorded on the Nov 25 payroll").
8. If a later month already has a `due` from a committed run for a loan on this run → `needs_review`, so slot runs commit in pay-date order.
9. If the position is `needs_review` and the run has an active `confirm_payday_position` decision ("this is the 2nd payday of December") → use that position (`slot_basis = staff_decision`), and every loan's rule evaluates it as usual. Staff confirm a fact about the calendar, not a per-loan outcome, so the same decision serves any rule. Decisions are accepted only while the position is `needs_review`. If it later becomes definite, the decision is ignored and the board says so.

The result (status, month, position, basis, decision id, the schedule id and the dated rows it used) goes into each line and is shown on the run board.

### 4.3 Worked cases

| Case | Result |
|---|---|
| Semimonthly, period ends 15th and month end, pay date = end + 5 days | Paydays by **pay date**: the run ending Nov 30 pays Dec 5, the run ending Dec 15 pays Dec 20. December's second payday is Dec 20. |
| Biweekly Fridays Jan 8, 2027 onward | Apr 2, Apr 16, Apr 30 → only Apr 16 deducts. |
| First payday's run doesn't exist yet | Its projected row counts. The Jun 25 run created before the Jun 11 run is still the second payday. |
| Runs created out of order and the earlier one gets a different date than projected | The later run's slot is recomputed at its commit (§5.4). If it already committed, rule 7 stops the newcomer for review instead of recording a second due. |
| Run's pay date moves before commit | Line drift → "unapprove and recalculate". |
| Holiday shift | Uses the shifted `pay_on`. A biweekly Friday Jan 1, 2027 payday moved by `keep_in_calendar_year` to Jan 4 stays a January payday: Jan 4, 15, 29 → Jan 15 deducts. Under `previous_business_day` it moves to Dec 31, 2026, so January's paydays are Jan 15, 29 → Jan 29 deducts, and December 2026 gains a payday. |
| A month left with one payday (month-end payday shifted forward) | No scheduled payday that month. The board on that month's only payday warns "November has one payday; no scheduled loan deduction this month (next: Dec 15)". See open question Q2. |
| Pay frequency change | The month (or its 45-day lead-in) overlaps two schedules → `needs_review` on every regular run in that month. Staff record the decision once per run. |
| Manual or unconfirmed schedule | `needs_review`. Turning on the switch requires a confirmed automatic schedule (§8). |

### 4.4 Committed pay-date corrections

`PayPeriodPayDateCorrectionService` (same-year moves on committed runs) gains a guard when the company has any scheduled loan. It refuses a move that takes a run with a `due` into another month, or that changes the month's second payday among committed runs: "This payroll recorded November's scheduled loan deductions. Moving it to December would change which payday is scheduled. Contact an org admin." The rule elsewhere is to stop rather than guess; this guard applies it to committed pay-date corrections.

### 4.5 Schedule rules, and what adding one takes

`deduction_schedule` is a string value with one registry entry per value:

```ruby
module LoanSchedules
  # every_payday is not in the registry: it is today's code path, untouched (§8).
  RULES = {
    "second_payday_of_month" => Rules::NthPaydayOfMonth.new(2)
  }.freeze
end

class LoanSchedules::Rules::NthPaydayOfMonth
  def initialize(n) = @n = n
  def scheduled?(position) = position.ordinal == @n   # position comes from MonthPaydays
  def needs_whole_month? = false                     # only paydays up to this run matter
  def label_key = "loan_schedules.nth_payday_of_month.#{@n}"  # "Second payday of each month"
end
```

The contract for a rule is: given the run's position in its month, say whether this run is the scheduled payday, picking **at most one payday per calendar month**. Everything else is shared by every rule and never mentions a specific value: the ledger (one `due` per loan per month), the carry math, the commit checks, waivers, run decisions, worksheet drafts, stub and report wording ("carries to the next scheduled payday"), the switch and its blockers. Labels and helper text come from the registry through the API (`deduction_schedule_options`). The loan form renders its radio options from that list, and the frontend treats the value as an opaque string.

**Adding "first payday of each month"** is:
1. A migration that replaces `employee_loans_deduction_schedule_check` with the extra value.
2. One registry line, `"first_payday_of_month" => Rules::NthPaydayOfMonth.new(1)`, plus its label and helper text ("Taken once a month, on the first payday").
3. Tests: add the value to the shared rule examples (below), which run the §9 position cases and one multi-month carry sequence for every registered rule, and add a rule unit spec for any edge the new value has. For the first payday, a month whose earlier payday shifted out leaves the 2nd row as position 1.
4. A line in this doc.

No change to the ledger, calculator, commit, stubs, reports, switch or worksheet drafts.

A rule that needs later paydays, such as "last payday of each month", sets `needs_whole_month?`. `MonthPaydays` then also checks projected paydays after the run and returns `needs_review` more often. That's still only a rule change. A rule that isn't monthly (say, every other payday) would break the one-due-per-month contract and needs a ledger key change. That is out of scope.

## 5. Calculation

### 5.1 Entry point

`LoanSchedules.applies?(loan)` is true only when `loan.deduction_schedule != "every_payday"`, and its rule is `LoanSchedules::RULES.fetch(loan.deduction_schedule)`. An unknown value raises. For any other loan, every line of today's code runs exactly as now.

If a loan is on a non-default schedule but the company switch is not on (a practice copy, or an inconsistent state), calculation fails closed: "Truck loan deducts on the second payday of each month, but scheduled loan deductions are off for this client." (The rule's label goes in the message.) It never falls back to every payday. Practice copies (where switches are always off) therefore can't calculate scheduled loans in v1.

`scheduled_amount` is `loan.payment_amount` exactly as entered ("Amount taken each time"). Nothing multiplies, prorates or derives it from the number of paydays. The only additions are amounts carried from a skipped or short scheduled payday.

`EmployeeLoan#scheduled_payment_for` takes an optional `pay_period:`. For scheduled loans it delegates to `LoanSchedules::Due.for(loan, run_context)`:

```
position = MonthPaydays (memoized per run)
slot     = rule(loan).evaluate(position, run decisions)   # scheduled | collect_only | not_scheduled | needs_review
scheduled_amount = slot.scheduled? && no due for M yet ? loan.payment_amount : 0
carried_in       = owed(loan)                        # ledger, §3.1
target_raw       = slot.scheduled? ? scheduled_amount + carried_in
                 : slot.collect_only? ? carried_in
                 : 0
target           = balance_tracked ? min(target_raw, balance_for_calc) : target_raw
                   # balance_for_calc = today's training_replay_balance_before(pay_date)
```

### 5.2 Order inside `apply_employee_deductions` (scheduled loans only)

1. **Default amount.** The three paths (§2) use `target` as the requested amount in place of `payment_amount`, the field amount or the employee-deduction amount. A non-scheduled payday gives 0, so no row is built.
2. **Worksheet override** (`named_loan_payments`). Staff may lower it or skip it (0). An amount above `target` is rejected: "Truck loan: at most $150.00 can be taken this payday (scheduled $100.00 + carried $50.00)." A positive override on a run that isn't a scheduled payday and has no collect decision is rejected with "…deducts on the second payday of each month; this run isn't one." `NamedPayrollLoanInput.validate!` and `PayrollLoanConfigurationGuard` call the same `Due` so they agree with the calculator.
3. **Taxes** are untouched: loans are post-tax, and a larger catch-up only adds pressure on the net-pay floor.
4. **Net-pay floor.** The existing `cap_deductions_to_available_pay!` cuts the loan row in its existing place in the order. Named-loan rows are built last, so today they are cut first. One added rule, scheduled loans only: if the floor would cut a `garnishment`/`child_support` row (`DeductionType#garnishment?`, or a payroll field with that category) while a scheduled-loan row still has an amount, the cut moves to the loan first. A voluntary catch-up must never come out of a court-ordered withholding. Every-payday loans and companies with the switch off see no change.
5. **Balance cap** is already in `target`; `record_payment!` also caps at commit, as today.
6. **Lines.** At the end of `calculate_net_pay`, `LoanSchedules::Lines.sync!(payroll_item)` writes one line per scheduled loan evaluated on this item (`scheduled`, `collect_only` or `needs_review`; `taken` = final row amount, 0 if skipped). Historical recalculations (`calculation_context` present) never consult the schedule; they replay saved rows as today.
7. **Short** = `target − taken`. It is not stored separately: it stays in `owed` through the ledger arithmetic.

### 5.3 `loan_schedule_snapshot` on the deduction row

For scheduled loans only, the existing jsonb gains `deduction_schedule`, `slot` (`month`, `status`, `basis`, `decision_id`), `scheduled_amount`, `carried_in`, `target`, `switch_activation_id`. Every-payday rows keep exactly today's five keys.

### 5.4 Commit (`record_payment!` and `CommitEffects`)

Inside the existing locked section (loans locked in `(employee_id, id)` order, plus the switch activation `FOR SHARE`, §8):

1. Recompute `MonthPaydays` and, per line, the loan's rule and `Due`. Any difference from the line or snapshot (rule, position, slot status, month, basis/decision, `scheduled_amount`, `carried_in`, `target`, schedule setting, switch activation) raises the existing message: "Truck loan: repayment schedule changed. Unapprove and recalculate this payroll before committing." This catches a waiver, another run's commit or void, a moved pay date and a schedule edit made after calculation.
2. `taken` must equal the deduction row amount (0 when there is no row) and be ≤ `target`.
3. Write `due` rows for `scheduled` lines, then `record_payment!` as today, which also appends the `payment` entry.
4. Approve and commit refuse a run with any `needs_review` line (`validate_loan_schedule_slot!` next to `validate_expected_entries!`).

`record_payment!` keeps its current idempotency: a repeated call for the same item returns the existing amount, and the `payment` entry is `create_or_find_by` on `loan_transaction_id`.

## 6. Permissions, audit and UI

### 6.1 Who

New `StaffRolePolicy` capability `manage_loan_schedule_exceptions: %w[super_admin org_admin accountant]`, plus the existing company-access checks. It covers waiving, reversing a waiver, and run decisions (override and needs-review). Setting a loan's schedule uses the Loans screen's existing permission. Lowering or skipping on the worksheet uses `payroll_operations`, as today.

### 6.2 Audit

Every waiver, waiver reversal, decision and decision revoke writes the row itself (actor, reason, timestamps) and an `AuditLog.record!`:

- `employee_loans#waive_scheduled_carry` and `#reverse_scheduled_carry_waiver` (metadata: loan, amount, owed before/after, reason);
- `pay_periods#loan_schedule_decision` and `#revoke_loan_schedule_decision`;
- `employee_loans#update` with before/after `deduction_schedule`.

Reasons: required, 5–500 characters, matching `ModuleSwitch.turn_off!`.

### 6.3 Screens (only when the switch is on)

**Loan setup and edit** (`web/src/pages/EmployeeLoans.tsx`; the import flow `InstallmentLoanSetup.tsx` stays every-payday):

```
When to deduct           (•) Every payday   ( ) Second payday of each month
Amount taken each time   [ 100.00 ]
First deduction on or after   [ 2026-11-01 ]   → first deduction: Nov 30, 2026
```

That's the whole change to the form. The choices come from `deduction_schedule_options` (§4.5), so a later rule appears without frontend work. With "Second payday of each month" chosen, one helper line from the registry sits under the amount: "Taken once a month, on the second payday." There are no other fields. With the switch on, the amount label reads "Amount taken each time" for both choices, since it's accurate for both. With the switch off, the form is exactly today's.

**Loan detail, "Scheduled deductions" panel:** next scheduled payday (projected), carried now with origins ("$50.00 from Nov 25, 2026"), and a history table (month · scheduled · taken · short · waived · reversed). **Waive carried amount** (capability only) opens amount (default all) and required reason. The copy says plainly that for a balance-tracked loan a waiver drops the catch-up but **does not reduce the loan balance**; the balance is still repaid by later installments. For a recurring deduction, the waived amount is never collected.

**Worksheet** (`PayRunLoanInputs.tsx`; `NamedPayrollLoanInput.options` adds keys only for scheduled loans: `deduction_schedule`, `slot_status`, `scheduled_amount`, `carried_amount`, `carried_from`, `target`, `taken`, `short`, `next_scheduled_payday`):

```
Truck loan · second payday      $100.00   [ default | amount ]                      (normal case: nothing else shown)
  with a carry:                 $100.00 + carried $50.00 (Nov 25) = up to $150.00   [ default | amount ]
  if short after calculation:   Taken $90.00 · Short $60.00 → carries to Dec 31, 2026
First payday of the month:      Not deducted this payday · Next: Dec 31, 2026
```

**Run board:**
- `needs_review` blocker card with the reason and the rows used, plus "Which payday of December is this? 1st / 2nd / 3rd" (capability, reason). Staff confirm the calendar position once per run, whatever schedules the run's loans use.
- On off-cycle and correction runs, "Collect carried loan amounts on this run" (capability, reason). Staff can then lower or skip per employee.
- A correction run whose source was a scheduled payday shows: "The payroll this corrects was a scheduled payday for some loans and took their deductions. They will carry to Dec 23 unless you collect them on this run."

Decisions can be made or revoked only while the run is draft or calculated; any change requires recalculation (commit check, §5.4). Decisions and waivers are immediate audited writes, not worksheet-draft fields (§6.5).

### 6.4 Manual payments

On a scheduled loan with `owed > 0`, the Record payment form shows "Apply to carried amount (up to $X)", checked by default. When checked it appends a `payment` entry linked to the manual `LoanTransaction` for `min(amount, owed)`. See Q3.

### 6.5 Worksheet drafts (p2.07 overlap)

p2.07 (issue #861, branch `feat/m45-p2-07-draft-hours-worksheet-861`) adds an autosaved, conflict-safe worksheet draft. It is approved but not merged, and it lands after #1063. Its shapes, as described by firm ops (this design was written against that description, not its code):

- **Frontend** `web/src/pages/pay-periods/pay-run/worksheetDraft.ts`: `buildWorksheetDraftPayload` / `applyWorksheetDraftPayload` persist and restore `loansMap` (as `loan_deduction`) and `namedLoanDrafts` (as `named_loan_payments[employee][loan_id]`). They diff and serialize only `{mode, amount}` on `NamedLoanDraft`.
- **Backend** `api/app/services/pay_period_worksheet_drafts.rb`: validates `named_loan_payments` as a generic JSON-scalar hash (depth ≤ 6, strings ≤ 500), keeps a `worksheet_revision` per run, and serializes writes under `PayPeriodWorksheetDrafts.with_lock`.

**Rules this design follows:**

1. **`NamedLoanDraft` stays `{mode, amount}`.** No new fields and no new `mode` values. Skipping a scheduled loan is still `override` with amount `0`, and lowering it is `override` with a smaller amount, which p2.07 already round-trips. Anything staff type into the worksheet for a loan fits that shape.
2. **Waivers and run decisions are not draft state.** A waiver, a waiver reversal, a needs-review decision, an off-cycle or correction "collect carried amounts" override and its revocation are each an immediate, audited server write with a required reason (§6.2). They are never stored in the worksheet draft and never autosaved. An audited money decision should be one deliberate click, not a background save. So `worksheetDraft.ts` needs no new diff or serialize logic for them.
3. **New `NamedLoanOption` fields are read-only and server-owned.** `slot_status`, `scheduled_amount`, `carried_amount`, `carried_from`, `target`, `taken`, `short` and `next_scheduled_payday` are display data from `NamedPayrollLoanInput.options`. They must not be written into the draft. A restored draft is always shown against the freshly loaded options.
4. **No silent clamping on restore.** If a restored `override` amount is now above the loan's current `target` (for example, someone waived part of the carry after the draft was saved), `applyWorksheetDraftPayload` keeps the drafted number. The row then shows "Above this payday's $100.00 limit; lower it or reset to default", and `run_payroll` rejects it with the §5.2 message. Quietly lowering a drafted money amount would hide a change from the person who typed it.
5. **Any write outside `run_payroll` that changes a draft or calculated run's loan inputs goes through one hook:** `LoanSchedules::OpenRunInputs.touch!(pay_periods:, employee_loan_ids:, actor:, expected_revisions: {})`. The writes are:
   - waiver and waiver reversal (they change `owed`, so `target` on every open run containing the loan);
   - run decision create and revoke (they change which loans the run may take);
   - loan schedule edits on the Loans screen (`deduction_schedule`, `payment_amount`, `first_deduction_date`);
   - a manual payment applied to the carry (§6.4).

   Inside the hook, for each affected pay period in `status IN (draft, calculated)`:
   - Under `PayPeriodWorksheetDrafts.with_lock(pay_period)`, look for unsaved draft edits on any `named_loan_payments[employee_id][loan_id]` key for those loans. If one exists, or the caller's `expected_revisions[pay_period.id]` doesn't match, raise a conflict. The endpoint answers `409` with "The Dec 23 payroll has an unsaved worksheet change to Truck loan. Save or discard it, then try again." The stale tab gets p2.07's conflict prompt instead of overwriting.
   - Otherwise bump `worksheet_revision`, so other open tabs see the change at their next save or poll.

   Lock order matches commit: affected pay periods first (by id, via `with_lock`), then the `EmployeeLoan` row (`with_lock`). The affected set is queried before locking and queried again inside the locks; if it grew, the hook raises the same conflict, and the client retries once. Approved runs are not touched here. Their protection is the commit-time drift check (§5.4).
6. **Run decisions** send the run's current `worksheet_revision` from the run board, so a decision made from a stale tab is refused rather than applied to inputs the user hasn't seen.

**Landing order (either can go first):**

- **p2.07 lands first (expected).** PR 2 implements `OpenRunInputs.touch!` with `PayPeriodWorksheetDrafts.with_lock`, the overlap check and the revision bump. PR 3 adds `worksheetDraft.ts` tests (below) and the restore warning in rule 4.
- **This build lands first.** `OpenRunInputs.touch!` ships as a seam that only takes the pay-period locks and returns. There is no draft or revision to check yet; drift is still caught at commit (§5.4). When p2.07 rebases, it fills in that one method, with the overlap check and the revision bump, and adds the endpoints in rule 5 to its conflict spec list. `buildWorksheetDraftPayload` needs no change, because `NamedLoanDraft` keeps its shape (rule 1).

Either way, the PR that lands second owns the integration tests in §9 ("Worksheet drafts").

## 7. Pay stubs and reports

Wording, built by `LoanSchedules::StatementText` from the frozen line:

| Situation | Text under the deduction row |
|---|---|
| Full scheduled, nothing carried | none (plain "Truck loan $100.00") |
| Carry included | "Includes $50.00 carried from Nov 25, 2026" |
| Several origins | "Includes $150.00 carried from Oct 23 and Nov 25, 2026" (more than 3 dates: "…from Sep 24, 2026 and 3 earlier paydays") |
| Short | "$90.00 of $150.00 taken; $60.00 carries to your next scheduled payday" |
| Skipped (no row) | Statement note: "Truck loan: $100.00 scheduled for this payday was not taken and carries to your next scheduled payday." |
| Balance cap | "Final payment; loan paid off" |
| Collected on an off-cycle/correction run | "Carried amount from Nov 25, 2026 collected on this payroll" |

The text is a separate `detail` line, **not part of the label**, because `PayrollStatementYtdBreakdown` groups YTD by normalized label and a changing label would split YTD rows.

Rendering:
- `PayStubGenerator#render_deductions` (PDF) and `#statement` (data for the employee app, AIRE worker statements and client pay stubs via `EmployeePayStatements::Presenter`, `EmployeeStatements::Presenter`, `Integrations::Aire::WorkerStatementsController`). `detail`/`notes` keys are present only when a line exists.
- `PayrollPreviewPdf` (draft preview).
- Posted stubs (`EmployeeDocuments::PostPayStub`) read the frozen line, so reprints match.

Reports:
- **Installment loan report** (`InstallmentLoanReportBuilder`, PDF + XLSX): add When to deduct, Amount taken each time, Carried as of date, Waived to date. Schedule events (due / short / waived / reversed) are interleaved with loan transactions for scheduled loans. All values are computed from entries dated on or before `as_of_date` and in `pay_period_scope`.
- **New XLSX sheet "Scheduled loan deductions"** covering both tracking modes (the installment report only lists balance-tracked loans): employee, loan, schedule, month, scheduled, taken, short, carried after, waived, reason.
- Payroll register: unchanged amounts; no new column in v1.

## 8. The switch

- Key `payroll.loan_deduction_schedules`, label "Scheduled loan deductions", added to `ModuleSwitch::KEYS` and `LABELS`. Its activation checks (`CHECKS`): "Confirmed automatic pay schedule reviewed for this client", "Payday holiday rule reviewed: month-end payday stays in its month, or Q2's outcome accepted" and "Demo test payroll script passed (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §10)".
- **Activation blocker:** the company's current `CompanyPaySchedule` must be `confirmed` and non-manual.
- **Turn-off blocker:** refused while any loan has `deduction_schedule != "every_payday"` (each must be switched back, which needs `owed = 0`). Turning the switch off can therefore never silently move a client from monthly to every-payday deductions.
- Added to `ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS`, so commit, void, reopen and correction flows hold the activation `FOR SHARE`. With no activation row this adds one more value to an `IN (…)` list and locks nothing.
- `EmployeeLoan` validation: `deduction_schedule` must be `every_payday` or a key of `LoanSchedules::RULES`, and anything other than `every_payday` only when `ModuleSwitch.on?(company, key)`.

### Why switch-off is byte-for-byte today's behavior

1. **Schema.** One new `employee_loans` column whose default equals today's behavior, and three new tables. No column is added to `pay_periods`, `payroll_items`, `payroll_item_deductions`, `payroll_item_field_entries` or `loan_transactions`, so `PriorProviderHistory::SourceAdapter.digest`, evidence checksums and `MigrationPromotion::TargetFingerprint` don't change.
2. **Data.** With the switch off, no loan can be set to a non-default schedule (validation), and the switch can't be turned off while one is. So every loan is `every_payday`, `LoanSchedules.applies?` is false everywhere, and no line or ledger row is ever written.
3. **Code paths.** Each change is a branch on `applies?(loan)` (or "any line exists" for stubs/reports); the else-branch is the current code untouched. `loan_schedule_snapshot`, `named_loan_options` and statement payloads emit no new keys for every-payday loans.
4. **Proof in CI** (PR 1, kept forever): a characterization spec builds a fixture company with every loan path (legacy deduction, payroll field, named override, direct amount, balance cap, net-pay floor, void, reopen), runs calculate → approve → commit → void, and compares `PayrollItem`/`PayrollItemDeduction`/`LoanTransaction` attributes, statement hashes, stub PDF text and the source digest with golden values recorded on `main` before the migration. The same spec then repeats with the switch **on** and all loans every-payday and must match too. The existing full suite stays green.

## 9. Test plan

Unit (RSpec, `api/spec/services/loan_schedules/`, `api/spec/models/`):
- Ledger: owed arithmetic; `owed ≥ 0` under concurrent writes; FIFO carried-from with reversals and waivers; append-only triggers; unique indexes reject duplicate due, payment and reversal rows.
- `MonthPaydays` + rules (shared examples run for every value in `LoanSchedules::RULES`): semimonthly by pay date across month end; biweekly two- and three-payday months; projected first payday; out-of-order creation; same-day tie; holiday shift into and out of the month under each `PaydayRule` rule; one-payday month; schedule change inside the 45-day lead-in; manual and unconfirmed schedules; voided run without a correction run; correction run occupying a voided slot; existing due from another run (rule 7); later-month due (rule 8); staff decisions accepted only while `needs_review`.
- `Due`: balance cap; balance below scheduled amount; collect-only limited to owed; collect-only never adds next month; correction entries excluded.
- Calculator: each of the three loan paths; override above target rejected; skip; net-pay floor in the existing order; garnishment protection rule; taxes unchanged; historical calculation ignores schedules; fails closed when the switch is off but a loan is scheduled.
- Commit: each drift type raises "unapprove and recalculate"; idempotent re-entry; due before payment; `needs_review` blocks approve and commit.
- Permissions: waiver, waiver reversal and decisions for each role (allowed: super_admin, org_admin, accountant; denied: admin, manager, client roles); reasons required; AuditLog rows.
- RLS isolation for the three tables.
- Registry: every `RULES` key is allowed by the DB check constraint and every constraint value except `every_payday` is in `RULES` (catches a half-added schedule); unknown values are rejected by the model.
- Fixtures, factories and spec names are client-neutral (synthetic companies and employees only).

Multi-month sequences (one spec file, a semimonthly company first, since that's the most common shape, then the same sequences on a biweekly company, real `PayPeriodLifecycleService` calls):
1. Miss → catch-up: skip in Jan → Feb takes 2×.
2. Partial: net pay fits $20 of $50 → next month $80.
3. Waive: carry $100, waive $60 → next $140; reverse the waiver → recalculated run must refresh.
4. Three-payday month: only the 2nd deducts; 1st and 3rd show "next scheduled payday".
5. Off-cycle: bonus run takes nothing; with a collect decision it takes only the carry; the next scheduled payday then takes just the installment.
6. Void after commit → carry returns; correction run takes nothing without a decision, or the carry with one; no second due.
7. Unapprove → waiver elsewhere → re-approve blocked at commit until recalculated.
8. Balance payoff mid-catch-up: target capped at balance, loan paid off, nothing further; a void of that run reactivates the loan with the correct owed.
9. Unpaid reopen of the scheduled payday: copied overrides dropped; result as in 6.
10. Switch off: golden comparison (§8); turn-off blocked while a loan is scheduled.
11. Every-payday loan beside a scheduled one for the same employee: the every-payday loan is unchanged.

Frontend (Vitest): loan form option hidden when the switch is off; worksheet rows for each slot status; waiver dialog validation; run decision card. One Playwright Chromium spec for setup → calculate → stub detail (run on the ASUS runner).

Worksheet drafts (p2.07; owned by whichever PR lands second, §6.5):
- `worksheetDraft.ts` round-trip: a scheduled loan's `default`, `override 0` (skip) and lowered `override` survive `buildWorksheetDraftPayload` → reload → `applyWorksheetDraftPayload` unchanged. No `NamedLoanOption` field (`target`, `carried_amount`, …) appears in the payload.
- Restore after a waiver: a drafted amount above the new `target` is kept and flagged, not clamped; `run_payroll` rejects it.
- Backend: waiver, waiver reversal, decision create and revoke, loan schedule edit and carry-applied manual payment each bump `worksheet_revision` on affected draft and calculated runs. Each returns 409 when an overlapping `named_loan_payments[employee][loan]` draft edit exists or the expected revision is stale. None of them touch approved or committed runs.
- Two-tab scenario: tab A drafts Truck loan = $40 on the Dec 23 run; tab B waives part of the carry. Tab B gets the 409 until tab A saves or discards. After tab A saves and tab B waives, tab A's next save gets the conflict prompt.

## 10. End-to-end test payroll script (demo company)

Use a new-shape demo company (`ModuleSwitch.turn_on_for_demo!`) with synthetic employees. Expected values are exact; record each step's result in the PR.

Setup: a confirmed **semimonthly** schedule with periods 1st–15th and 16th–month end. To keep the dates easy to read, it pays on the period end with the payday rule set to keep the scheduled date (`no_shift`), so the paydays are the 15th and the last day of each month. The switch is on. Four synthetic employees:
- **Employee A**: balance-tracked, $1,000.00, amount taken each time $100.00, second payday.
- **Employee B**: recurring, amount taken each time $50.00, second payday.
- **Employee C**: balance-tracked, $25.00, every payday (control).
- **Employee D**: balance-tracked, $130.00, amount taken each time $100.00, second payday.

| Step | Run | Expect |
|---|---|---|
| 1 | Jan 15 regular | A/B/D not deducted ("Next: Jan 31"); C $25. |
| 2 | Jan 31 regular, commit | A $100, B $50, D $100 (balance $30), C $25. Stubs plain, no carry text. |
| 3 | Feb 15 regular | A/B/D none. |
| 4 | Feb 28 regular: set A to 0; give B hours so only $20 fits | A stub note "not taken… carries"; B "$20.00 of $50.00 taken; $30.00 carries"; D $30 "Final payment; loan paid off". |
| 5 | Mar 1 bonus run | No loans. Accountant adds "Collect carried loan amounts" with a reason; set A to 0 on this run. B takes $30 only. |
| 6 | Mar 15 regular (none), then Mar 31 regular | A $200 "Includes $100.00 carried from Feb 28, 2027"; B $50; D none (paid off). |
| 7 | Void Mar 31; open its correction run | Correction run shows the carry notice and takes nothing. Owed: A $200, B $50. |
| 8 | Org admin waives $100 of A's carry with a reason | A owed $100; loan detail shows the waiver; balance unchanged at $900. |
| 9 | Apr 15 regular, then Apr 30 regular | Apr 15 none. Apr 30: A $200 "Includes $100.00 carried from Mar 31, 2027"; B $100 "Includes $50.00 carried from Mar 31, 2027". |
| 10 | Create the May 31 run before the May 15 run | May 31 is shown as the second payday. |
| 11 | Edit the schedule so June overlaps two schedules (on a copy) | Board shows "needs review"; approve blocked until a decision. |
| 12 | Try to turn the switch off | Refused: loans still on second payday. |
| 13 | Reports | Installment loan report and "Scheduled loan deductions" sheet match steps 1–9. |

**Biweekly check (short, separate demo company):** a confirmed biweekly schedule with Friday paydays Apr 2, Apr 16 and Apr 30, 2027, and one employee with a $50.00 recurring deduction on the second payday. Run all three: only Apr 16 deducts, and Apr 2 and Apr 30 show "Not deducted this payday".

## 11. Open questions (each has a default the build will use)

- **Q1. Employee not on the scheduled payday's run** (unpaid leave, not yet rehired). Default: no due that month, matching today's every-payday behavior, where an absent payday doesn't catch up later. Alternative: accrue the due anyway.
- **Q2. A month left with one payday by a holiday shift.** For a semimonthly client this matters only if its payday rule can move the month-end payday into the next month (§4.0). Default: no scheduled deduction that month, with a board warning on that payday. Alternative: treat the last payday of a one-payday month as scheduled.
- **Q3. Manual (cash) payments.** Default: applied to the carried amount first (checkbox on). Alternative: they reduce only the balance.
- **Q4. Company "admin" role.** The decision names org admin and accountant. Default: `super_admin`, `org_admin`, `accountant` only. Should `admin` be included?
- **Q5. Showing short and skipped amounts on employee stubs.** Default: yes, with the wording in §7. Alternative: report only.

## 12. Size and PR split

About 60 files including specs. It touches money and a migration, so per the team agreements it should run as a `shimizu-program` with `/kickoff`.

| PR | Scope | Files (≈) | Behavior change |
|---|---|---|---|
| 1. Schema, ledger, switch | migration (column, 3 tables, RLS, append-only triggers), models, `RlsTables`, `ModuleSwitch` key/checks/blockers, `StaffRolePolicy` capability, `LoanSchedules::Ledger`, switch-off golden spec | 15 | none (nothing can be set yet) |
| 2. Slot + calculator + lifecycle | `MonthPaydays`, rule registry (`second_payday_of_month`), `Due`, `Lines`, calculator hooks, `NamedPayrollLoanInput`/guard, `record_payment!`/`reverse_payroll_payment!`, `CommitEffects`, approve/commit validation, reopen copy filter, pay-date correction guard, `OpenRunInputs.touch!` (§6.5), multi-month specs | 21 | only for scheduled loans |
| 3. API + UI | loan form, loan detail panel, waive/reverse, worksheet rows (draft restore warning, §6.5 rule 4), run decisions and board cards, manual-payment option, Vitest incl. `worksheetDraft.ts` round-trip | 16 | UI only behind the switch |
| 4. Stubs + reports + E2E | `StatementText`, stub PDF/data, presenters, preview, installment report and new sheet, Playwright spec, §10 run on a demo company | 10 | stubs/reports only for scheduled loans |

PR 2 depends on 1; PRs 3 and 4 can run in parallel after 2. p2.07 (worksheet drafts) is expected to merge before PR 2; if it doesn't, the seam in §6.5 lets either side land first. A client is turned on only after PR 4, the §10 script passing on a demo company, and a reviewed test payroll for that client.
