# frozen_string_literal: true

require_relative "support/loan_schedule_guards"

# Loan deduction schedules, PR 1 (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md
# §3.2). Adds the per-loan "when to deduct" setting, whose default keeps every
# loan on today's behavior, and three company-scoped tables: the append-only
# schedule ledger, run-level staff decisions and per-paycheck calculation
# lines. Nothing writes them until the scheduled-deduction code ships, and the
# company switch that allows a schedule is off by default.
class CreateLoanDeductionSchedules < ActiveRecord::Migration[8.1]
  TABLES = %i[employee_loan_schedule_entries pay_period_loan_schedule_decisions payroll_item_loan_schedule_lines].freeze
  # Targets of the composite foreign keys that keep an entry's loan
  # transaction on its own loan and a line's pay schedule on its own company.
  LOAN_TRANSACTION_KEY = "idx_loan_transactions_loan_key"
  PAY_SCHEDULE_KEY = "idx_company_pay_schedules_tenant_key"
  # Canonical top-down order: foreign key parents before their children.
  ROLLBACK_LOCK_ORDER = (%i[
    companies users company_module_switches company_pay_schedules pay_periods payroll_items
    employee_loans loan_transactions
  ] + TABLES).freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :employee_loans, :deduction_schedule, :string, null: false, default: "every_payday"
    add_check_constraint :employee_loans, "deduction_schedule IN ('every_payday', 'second_payday_of_month')",
      name: "employee_loans_deduction_schedule_check"
    # IS NOT NULL first: a CHECK passes when it evaluates to NULL (R3-B1).
    # numeric accepts 'NaN', which compares above every number.
    add_check_constraint :employee_loans,
      "deduction_schedule = 'every_payday' OR (payment_amount IS NOT NULL AND payment_amount > 0 AND payment_amount <> 'NaN')",
      name: "employee_loans_scheduled_payment_amount"
    add_index :loan_transactions, %i[id employee_loan_id company_id], unique: true, name: LOAN_TRANSACTION_KEY
    add_index :company_pay_schedules, %i[id company_id], unique: true, name: PAY_SCHEDULE_KEY

    create_entries
    create_decisions
    create_lines

    execute LoanScheduleGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    # Every table the drops touch, foreign key parents included (dropping a
    # child's foreign key removes triggers on its parent, which needs an
    # ACCESS EXCLUSIVE lock there), is locked before the first check, in
    # ROLLBACK_LOCK_ORDER and with NOWAIT. Taking them one by one as each drop
    # runs deadlocked live payroll transactions; against live traffic the
    # rollback now fails at once and is retried in a quiet window. The locks
    # are held to the end of the migration, so no write can commit between
    # the checks below and the drops.
    execute "LOCK TABLE #{ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE NOWAIT"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM employee_loan_schedule_entries)") ||
        connection.select_value("SELECT EXISTS (SELECT 1 FROM pay_period_loan_schedule_decisions)") ||
        connection.select_value("SELECT EXISTS (SELECT 1 FROM payroll_item_loan_schedule_lines)") ||
        connection.select_value("SELECT EXISTS (SELECT 1 FROM employee_loans WHERE deduction_schedule <> 'every_payday')")
      raise ActiveRecord::IrreversibleMigration,
        "Scheduled loan deduction history must be retained. Switch every loan to every payday and roll back the application code."
    end

    TABLES.reverse_each { |table| drop_table table }
    execute LoanScheduleGuards.drop_sql
    remove_index :company_pay_schedules, name: PAY_SCHEDULE_KEY
    remove_index :loan_transactions, name: LOAN_TRANSACTION_KEY
    remove_check_constraint :employee_loans, name: "employee_loans_scheduled_payment_amount"
    remove_check_constraint :employee_loans, name: "employee_loans_deduction_schedule_check"
    remove_column :employee_loans, :deduction_schedule
  end

  private

  def create_entries
    create_table :employee_loan_schedule_entries do |t|
      t.bigint :company_id, null: false
      t.bigint :employee_loan_id, null: false
      t.string :entry_type, null: false
      t.decimal :amount, precision: 10, scale: 2, null: false
      t.date :due_month
      t.date :slot_pay_date
      t.bigint :pay_period_id
      t.bigint :payroll_item_id
      t.bigint :loan_transaction_id
      t.bigint :reverses_entry_id
      t.text :reason
      t.bigint :recorded_by_id
      t.datetime :created_at, null: false

      t.index %i[employee_loan_id due_month], unique: true, where: "entry_type = 'due'",
        name: "idx_loan_schedule_one_due_per_month"
      t.index :loan_transaction_id, unique: true, where: "loan_transaction_id IS NOT NULL",
        name: "idx_loan_schedule_entries_loan_transaction"
      # One reversal per payment or waiver.
      t.index :reverses_entry_id, unique: true, where: "reverses_entry_id IS NOT NULL",
        name: "idx_loan_schedule_entries_reverses_entry"
      # The target of the reversal foreign key, so a reversal stays on its own loan and company.
      t.index %i[id employee_loan_id company_id], unique: true, name: "idx_loan_schedule_entries_loan_key"
      t.index %i[company_id employee_loan_id], name: "idx_loan_schedule_entries_company_loan"
      t.index :pay_period_id, name: "idx_loan_schedule_entries_pay_period"
      t.index :payroll_item_id, name: "idx_loan_schedule_entries_payroll_item"
      t.index :recorded_by_id, name: "idx_loan_schedule_entries_recorded_by"

      t.check_constraint "entry_type IN ('due', 'payment', 'payment_reversal', 'waiver', 'waiver_reversal')",
        name: "loan_schedule_entries_type_check"
      t.check_constraint "amount > 0 AND amount <> 'NaN'", name: "loan_schedule_entries_amount_positive"
      t.check_constraint <<~SQL.squish, name: "loan_schedule_entries_due_shape"
        (entry_type = 'due' AND due_month IS NOT NULL AND slot_pay_date IS NOT NULL AND pay_period_id IS NOT NULL
          AND EXTRACT(DAY FROM due_month) = 1
          AND date_trunc('month', slot_pay_date::timestamp)::date = due_month)
        OR (entry_type <> 'due' AND due_month IS NULL AND slot_pay_date IS NULL)
      SQL
      t.check_constraint "(entry_type IN ('payment', 'payment_reversal')) = (loan_transaction_id IS NOT NULL)",
        name: "loan_schedule_entries_payment_transaction"
      t.check_constraint <<~SQL.squish, name: "loan_schedule_entries_waiver_reason"
        entry_type NOT IN ('waiver', 'waiver_reversal')
        OR (reason IS NOT NULL AND char_length(btrim(reason)) BETWEEN 5 AND 500 AND recorded_by_id IS NOT NULL)
      SQL
      # A reversal names the payment or waiver it reverses; nothing else names one.
      t.check_constraint "(entry_type IN ('payment_reversal', 'waiver_reversal')) = (reverses_entry_id IS NOT NULL)",
        name: "loan_schedule_entries_reversal_link"
      t.check_constraint "reverses_entry_id IS NULL OR reverses_entry_id <> id", name: "loan_schedule_entries_not_self_reversal"
    end

    add_foreign_key :employee_loan_schedule_entries, :companies, on_delete: :restrict
    add_foreign_key :employee_loan_schedule_entries, :employee_loans,
      column: %i[employee_loan_id company_id], primary_key: %i[id company_id],
      name: "fk_loan_schedule_entries_loan", on_delete: :restrict
    add_foreign_key :employee_loan_schedule_entries, :pay_periods,
      column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: "fk_loan_schedule_entries_pay_period", on_delete: :restrict
    add_foreign_key :employee_loan_schedule_entries, :payroll_items,
      column: %i[payroll_item_id company_id], primary_key: %i[id company_id],
      name: "fk_loan_schedule_entries_payroll_item", on_delete: :restrict
    add_foreign_key :employee_loan_schedule_entries, :loan_transactions,
      column: %i[loan_transaction_id employee_loan_id company_id], primary_key: %i[id employee_loan_id company_id],
      name: "fk_loan_schedule_entries_loan_transaction", on_delete: :restrict
    add_foreign_key :employee_loan_schedule_entries, :employee_loan_schedule_entries,
      column: %i[reverses_entry_id employee_loan_id company_id], primary_key: %i[id employee_loan_id company_id],
      name: "fk_loan_schedule_entries_reverses", on_delete: :restrict
    add_foreign_key :employee_loan_schedule_entries, :users,
      column: :recorded_by_id, name: "fk_loan_schedule_entries_recorded_by", on_delete: :restrict
  end

  def create_decisions
    create_table :pay_period_loan_schedule_decisions do |t|
      t.bigint :company_id, null: false
      t.bigint :pay_period_id, null: false
      t.string :decision, null: false
      t.jsonb :covers, null: false, default: []
      t.text :reason, null: false
      t.bigint :decided_by_id, null: false
      t.datetime :revoked_at
      t.bigint :revoked_by_id
      t.text :revoke_reason
      t.timestamps

      t.index :pay_period_id, unique: true, where: "revoked_at IS NULL AND decision <> 'take_missed_month'",
        name: "idx_loan_schedule_one_active_decision"
      t.index %i[company_id pay_period_id], name: "idx_loan_schedule_decisions_company_pay_period"
      t.index %i[id company_id], unique: true, name: "idx_loan_schedule_decisions_tenant_key"
      # The target of the line foreign key, so a line's decision is on the line's own run.
      t.index %i[id pay_period_id company_id], unique: true, name: "idx_loan_schedule_decisions_period_key"
      t.index :decided_by_id, name: "idx_loan_schedule_decisions_decided_by"
      t.index :revoked_by_id, name: "idx_loan_schedule_decisions_revoked_by"

      t.check_constraint <<~SQL.squish, name: "loan_schedule_decisions_decision_check"
        decision IN ('scheduled_payday', 'not_scheduled_payday', 'take_missed_month', 'collect_carried_on_run')
      SQL
      t.check_constraint "char_length(btrim(reason)) BETWEEN 5 AND 500", name: "loan_schedule_decisions_reason_length"
      # R3-S4: a missed-month decision always names the loans it covers; no other decision names any.
      t.check_constraint <<~SQL.squish, name: "loan_schedule_decisions_covers_shape"
        (decision = 'take_missed_month' AND jsonb_typeof(covers) = 'array' AND jsonb_array_length(covers) > 0)
        OR (decision <> 'take_missed_month' AND covers = '[]'::jsonb)
      SQL
      t.check_constraint <<~SQL.squish, name: "loan_schedule_decisions_revoke_shape"
        (revoked_at IS NULL AND revoked_by_id IS NULL AND revoke_reason IS NULL)
        OR (revoked_at IS NOT NULL AND revoked_by_id IS NOT NULL AND revoke_reason IS NOT NULL
          AND char_length(btrim(revoke_reason)) BETWEEN 5 AND 500)
      SQL
    end

    add_foreign_key :pay_period_loan_schedule_decisions, :companies, on_delete: :restrict
    add_foreign_key :pay_period_loan_schedule_decisions, :pay_periods,
      column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: "fk_loan_schedule_decisions_pay_period", on_delete: :restrict
    add_foreign_key :pay_period_loan_schedule_decisions, :users,
      column: :decided_by_id, name: "fk_loan_schedule_decisions_decided_by", on_delete: :restrict
    add_foreign_key :pay_period_loan_schedule_decisions, :users,
      column: :revoked_by_id, name: "fk_loan_schedule_decisions_revoked_by", on_delete: :restrict
  end

  def create_lines
    create_table :payroll_item_loan_schedule_lines do |t|
      t.bigint :company_id, null: false
      t.bigint :pay_period_id, null: false
      t.bigint :payroll_item_id, null: false
      t.bigint :employee_loan_id, null: false
      t.string :slot_status, null: false
      t.string :blocked_reason
      t.string :slot_basis, null: false
      t.date :slot_month, null: false
      t.integer :payday_position
      t.jsonb :month_paydays, null: false, default: []
      t.bigint :company_pay_schedule_id
      # The slot decision (scheduled_payday, not_scheduled_payday or
      # collect_carried_on_run). Missed-month decisions are per entry in `missed`.
      t.bigint :decision_id
      t.bigint :switch_activation_id, null: false
      t.decimal :scheduled_amount, precision: 10, scale: 2, null: false
      # [{month, slot_pay_date, amount, covered, decision_id}] (R2-B3, R3-S4)
      t.jsonb :missed, null: false, default: []
      t.decimal :missed_amount, precision: 10, scale: 2, null: false, default: 0
      t.decimal :carried_in, precision: 10, scale: 2, null: false
      t.jsonb :carried_from, null: false, default: []
      t.decimal :target, precision: 10, scale: 2, null: false
      t.decimal :requested, precision: 10, scale: 2
      t.decimal :taken, precision: 10, scale: 2, null: false
      t.boolean :balance_capped, null: false, default: false
      t.timestamps

      t.index %i[payroll_item_id employee_loan_id], unique: true, name: "idx_loan_schedule_lines_item_loan"
      t.index %i[employee_loan_id slot_month], name: "idx_loan_schedule_lines_loan_month"
      t.index %i[company_id pay_period_id], name: "idx_loan_schedule_lines_company_pay_period"
      t.index :decision_id, name: "idx_loan_schedule_lines_decision"
      t.index :switch_activation_id, name: "idx_loan_schedule_lines_activation"
      t.index :company_pay_schedule_id, name: "idx_loan_schedule_lines_pay_schedule"

      t.check_constraint "slot_status IN ('scheduled', 'not_scheduled', 'collect_only', 'needs_review', 'blocked')",
        name: "loan_schedule_lines_status_check"
      t.check_constraint <<~SQL.squish, name: "loan_schedule_lines_blocked_reason"
        (slot_status = 'blocked' AND blocked_reason IS NOT NULL
          AND blocked_reason IN ('already_recorded', 'later_month_recorded', 'missed_month', 'duplicate_period'))
        OR (slot_status <> 'blocked' AND blocked_reason IS NULL)
      SQL
      t.check_constraint "slot_basis IN ('schedule', 'staff_decision', 'run_override')",
        name: "loan_schedule_lines_basis_check"
      t.check_constraint "EXTRACT(DAY FROM slot_month) = 1", name: "loan_schedule_lines_month_start"
      t.check_constraint <<~SQL.squish, name: "loan_schedule_lines_amounts"
        scheduled_amount >= 0 AND missed_amount >= 0 AND carried_in >= 0 AND target >= 0 AND taken >= 0
        AND (requested IS NULL OR requested >= 0) AND taken <= target
      SQL
      t.check_constraint <<~SQL.squish, name: "loan_schedule_lines_amounts_finite"
        scheduled_amount <> 'NaN' AND missed_amount <> 'NaN' AND carried_in <> 'NaN' AND target <> 'NaN'
        AND taken <> 'NaN' AND (requested IS NULL OR requested <> 'NaN')
      SQL
      t.check_constraint <<~SQL.squish, name: "loan_schedule_lines_json_arrays"
        jsonb_typeof(month_paydays) = 'array' AND jsonb_typeof(missed) = 'array' AND jsonb_typeof(carried_from) = 'array'
      SQL
    end

    add_foreign_key :payroll_item_loan_schedule_lines, :companies, on_delete: :restrict
    add_foreign_key :payroll_item_loan_schedule_lines, :pay_periods,
      column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: "fk_loan_schedule_lines_pay_period", on_delete: :restrict
    add_foreign_key :payroll_item_loan_schedule_lines, :payroll_items,
      column: %i[payroll_item_id company_id], primary_key: %i[id company_id],
      name: "fk_loan_schedule_lines_payroll_item", on_delete: :restrict
    add_foreign_key :payroll_item_loan_schedule_lines, :employee_loans,
      column: %i[employee_loan_id company_id], primary_key: %i[id company_id],
      name: "fk_loan_schedule_lines_loan", on_delete: :restrict
    add_foreign_key :payroll_item_loan_schedule_lines, :pay_period_loan_schedule_decisions,
      column: %i[decision_id pay_period_id company_id], primary_key: %i[id pay_period_id company_id],
      name: "fk_loan_schedule_lines_decision", on_delete: :restrict
    add_foreign_key :payroll_item_loan_schedule_lines, :company_module_switches,
      column: %i[switch_activation_id company_id], primary_key: %i[id company_id],
      name: "fk_loan_schedule_lines_activation", on_delete: :restrict
    add_foreign_key :payroll_item_loan_schedule_lines, :company_pay_schedules,
      column: %i[company_pay_schedule_id company_id], primary_key: %i[id company_id],
      name: "fk_loan_schedule_lines_pay_schedule", on_delete: :restrict
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    TABLES.each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
