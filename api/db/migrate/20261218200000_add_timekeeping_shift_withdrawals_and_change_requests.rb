# frozen_string_literal: true

require_relative "support/timekeeping_phone_clock_guards"
require_relative "support/timekeeping_shift_change_request_guards"

# AP-6: a worker may withdraw their own pending manual entry, or ask for a
# change to a pending completed shift that a reviewer then approves (applied
# as an ordinary audited correction) or rejects.
#
# 1. timekeeping_shifts gains a 'withdrawn' status and withdrawn_at. A
#    withdrawn shift keeps its recorded times exactly as entered (the
#    lifecycle trigger allows only status and withdrawn_at to change, once,
#    from a completed manual entry) and is immutable after. The no-overlap
#    exclusion skips withdrawn shifts so the worker can enter that time again.
# 2. timekeeping_shift_change_requests records every withdrawal and change
#    request, never deleted, with only a pending request's decision columns
#    writable (TimekeepingShiftChangeRequestGuards). It is a tenant table with
#    the company RLS policy (lib/rls_tables.rb).
class AddTimekeepingShiftWithdrawalsAndChangeRequests < ActiveRecord::Migration[8.1]
  LIFECYCLE_CHECK = :timekeeping_shifts_lifecycle_check
  WITHDRAWAL_CHECK = :timekeeping_shifts_withdrawal_check
  STATUS_CHECK = :timekeeping_shifts_status_check
  EXCLUSION = "timekeeping_shifts_no_overlapping_intervals"
  EXCLUSION_BODY = "EXCLUDE USING gist (company_id WITH =, clock_subject_id WITH =, tsrange(clocked_in_at, clocked_out_at, '[)') WITH &&)"

  ACTIVE_BRANCH = <<~SQL.squish
    status IN ('working', 'on_break')
    AND clocked_out_at IS NULL
    AND clock_out_work_date IS NULL
    AND worked_seconds IS NULL
    AND undone_at IS NULL
    AND undone_action_key IS NULL
  SQL
  CLOSED_FACTS = <<~SQL.squish
    clocked_out_at IS NOT NULL
    AND clock_out_work_date IS NOT NULL
    AND clocked_out_at >= clocked_in_at
    AND clock_out_work_date >= clock_in_work_date
    AND worked_seconds IS NOT NULL
    AND worked_seconds >= 0
    AND undone_at IS NULL
    AND undone_action_key IS NULL
  SQL
  UNDONE_BRANCH = <<~SQL.squish
    status = 'undone'
    AND clocked_out_at IS NOT NULL
    AND clocked_out_at = clocked_in_at
    AND clock_out_work_date IS NOT NULL
    AND clock_out_work_date = clock_in_work_date
    AND worked_seconds IS NOT NULL
    AND worked_seconds = 0
    AND paid_break_seconds = 0
    AND unpaid_break_seconds = 0
    AND undone_at IS NOT NULL
    AND undone_at >= clocked_in_at
    AND undone_action_key IS NOT NULL
    AND char_length(btrim(undone_action_key)) BETWEEN 1 AND 128
  SQL

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :timekeeping_shifts, :withdrawn_at, :datetime

    remove_check_constraint :timekeeping_shifts, name: STATUS_CHECK
    add_check_constraint :timekeeping_shifts, "status IN ('working', 'on_break', 'completed', 'undone', 'withdrawn')",
      name: STATUS_CHECK, validate: false
    execute "ALTER TABLE timekeeping_shifts VALIDATE CONSTRAINT #{STATUS_CHECK}"

    remove_check_constraint :timekeeping_shifts, name: LIFECYCLE_CHECK
    add_check_constraint :timekeeping_shifts, lifecycle_sql(include_withdrawn: true), name: LIFECYCLE_CHECK, validate: false
    execute "ALTER TABLE timekeeping_shifts VALIDATE CONSTRAINT #{LIFECYCLE_CHECK}"

    add_check_constraint :timekeeping_shifts, <<~SQL.squish, name: WITHDRAWAL_CHECK, validate: false
      (status = 'withdrawn') = (withdrawn_at IS NOT NULL)
      AND (status <> 'withdrawn' OR (entry_source = 'manual_recovery' AND withdrawn_at >= clocked_out_at))
    SQL
    execute "ALTER TABLE timekeeping_shifts VALIDATE CONSTRAINT #{WITHDRAWAL_CHECK}"

    # A withdrawn entry no longer holds its time: the worker may enter it again.
    execute "ALTER TABLE timekeeping_shifts DROP CONSTRAINT #{EXCLUSION}"
    execute "ALTER TABLE timekeeping_shifts ADD CONSTRAINT #{EXCLUSION} #{EXCLUSION_BODY} WHERE (status <> 'withdrawn')"

    execute TimekeepingPhoneClockGuards.schema_sql(include_worker_undo: true, include_withdrawal: true)

    create_change_requests
    execute TimekeepingShiftChangeRequestGuards.schema_sql
    install_rls_policy
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The migration maintenance owner needs BYPASSRLS to check all tenants under FORCE RLS.
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE timekeeping_shift_change_requests, timekeeping_shifts IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_shift_change_requests)") ||
        connection.select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_shifts WHERE status = 'withdrawn')")
      raise ActiveRecord::IrreversibleMigration,
        "Withdrawn entries and shift change requests must be retained. Switch off Phone clock and roll back the application code."
    end

    drop_table :timekeeping_shift_change_requests
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_shift_change_request()"

    execute TimekeepingPhoneClockGuards.schema_sql(include_worker_undo: true)

    execute "ALTER TABLE timekeeping_shifts DROP CONSTRAINT #{EXCLUSION}"
    execute "ALTER TABLE timekeeping_shifts ADD CONSTRAINT #{EXCLUSION} #{EXCLUSION_BODY}"

    remove_check_constraint :timekeeping_shifts, name: WITHDRAWAL_CHECK
    remove_check_constraint :timekeeping_shifts, name: LIFECYCLE_CHECK
    add_check_constraint :timekeeping_shifts, lifecycle_sql(include_withdrawn: false), name: LIFECYCLE_CHECK
    remove_check_constraint :timekeeping_shifts, name: STATUS_CHECK
    add_check_constraint :timekeeping_shifts, "status IN ('working', 'on_break', 'completed', 'undone')", name: STATUS_CHECK
    remove_column :timekeeping_shifts, :withdrawn_at
  end

  private

  def lifecycle_sql(include_withdrawn:)
    branches = [ ACTIVE_BRANCH, "status = 'completed' AND #{CLOSED_FACTS}" ]
    branches << "status = 'withdrawn' AND #{CLOSED_FACTS}" if include_withdrawn
    branches << UNDONE_BRANCH
    branches.map { |branch| "(#{branch})" }.join(" OR ")
  end

  def create_change_requests
    create_table :timekeeping_shift_change_requests do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id, null: false
      t.bigint :shift_id, null: false
      t.bigint :module_switch_id, null: false
      t.references :requested_by_user, null: false, index: { name: :idx_tk_shift_change_requests_requester },
        foreign_key: { to_table: :users, on_delete: :restrict }
      t.bigint :employee_account_link_id, null: false
      t.string :kind, null: false
      t.string :status, null: false
      t.text :reason, null: false
      # The shift's effective times when the worker asked, for the reviewer and the history.
      t.jsonb :original_snapshot, null: false
      t.datetime :requested_clocked_in_at
      t.datetime :requested_clocked_out_at
      t.integer :requested_unpaid_break_seconds
      t.string :action_key, null: false
      t.string :request_fingerprint, null: false
      t.datetime :requested_at, null: false
      t.references :decided_by_user, index: { name: :idx_tk_shift_change_requests_decider },
        foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :decided_at
      t.text :decision_reason
      t.string :decision_action_key
      t.string :decision_fingerprint
      t.bigint :shift_correction_id
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_tk_shift_change_requests_tenant_key
      t.index %i[company_id clock_subject_id action_key], unique: true, name: :idx_tk_shift_change_requests_action_key
      t.index %i[company_id decided_by_user_id decision_action_key], unique: true, where: "decision_action_key IS NOT NULL",
        name: :idx_tk_shift_change_requests_decision_key
      t.index %i[company_id shift_id], unique: true, where: "status = 'pending'", name: :idx_tk_shift_change_requests_one_pending
      t.index %i[company_id shift_id], unique: true, where: "kind = 'withdrawal'", name: :idx_tk_shift_change_requests_one_withdrawal
      t.index %i[company_id status requested_at], name: :idx_tk_shift_change_requests_queue
      t.index %i[company_id employee_id requested_at], name: :idx_tk_shift_change_requests_employee

      t.check_constraint "kind IN ('withdrawal', 'change')", name: :tk_shift_change_requests_kind_check
      t.check_constraint "status IN ('withdrawn', 'pending', 'approved', 'rejected', 'cancelled')",
        name: :tk_shift_change_requests_status_check
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 1000", name: :tk_shift_change_requests_reason_check
      t.check_constraint "jsonb_typeof(original_snapshot) = 'object'", name: :tk_shift_change_requests_snapshot_check
      t.check_constraint "action_key ~ '^[A-Za-z0-9._:-]{1,128}$'", name: :tk_shift_change_requests_action_key_check
      t.check_constraint "request_fingerprint ~ '^[0-9a-f]{64}$'", name: :tk_shift_change_requests_fingerprint_check
      t.check_constraint <<~SQL.squish, name: :tk_shift_change_requests_kind_shape_check
        (kind = 'withdrawal' AND status = 'withdrawn'
          AND requested_clocked_in_at IS NULL AND requested_clocked_out_at IS NULL AND requested_unpaid_break_seconds IS NULL)
        OR (kind = 'change' AND status IN ('pending', 'approved', 'rejected', 'cancelled')
          AND requested_clocked_in_at IS NOT NULL AND requested_clocked_out_at IS NOT NULL
          AND requested_clocked_out_at > requested_clocked_in_at
          AND requested_clocked_out_at - requested_clocked_in_at <= INTERVAL '24 hours'
          AND (requested_unpaid_break_seconds IS NULL OR requested_unpaid_break_seconds >= 0))
      SQL
      t.check_constraint <<~SQL.squish, name: :tk_shift_change_requests_decision_check
        (status IN ('withdrawn', 'pending')
          AND decided_by_user_id IS NULL AND decided_at IS NULL AND decision_reason IS NULL
          AND decision_action_key IS NULL AND decision_fingerprint IS NULL AND shift_correction_id IS NULL)
        OR (status = 'approved'
          AND decided_by_user_id IS NOT NULL AND decided_at IS NOT NULL
          AND decision_action_key IS NOT NULL AND decision_fingerprint IS NOT NULL AND shift_correction_id IS NOT NULL)
        OR (status = 'rejected'
          AND decided_by_user_id IS NOT NULL AND decided_at IS NOT NULL
          AND decision_reason IS NOT NULL AND char_length(btrim(decision_reason)) BETWEEN 1 AND 1000
          AND decision_action_key IS NOT NULL AND decision_fingerprint IS NOT NULL AND shift_correction_id IS NULL)
        OR (status = 'cancelled'
          AND decided_by_user_id = requested_by_user_id AND decided_at IS NOT NULL
          AND decision_reason IS NOT NULL AND char_length(btrim(decision_reason)) BETWEEN 1 AND 1000
          AND decision_action_key IS NOT NULL AND decision_fingerprint IS NOT NULL AND shift_correction_id IS NULL)
      SQL
      t.check_constraint "decision_action_key IS NULL OR decision_action_key ~ '^[A-Za-z0-9._:-]{1,128}$'",
        name: :tk_shift_change_requests_decision_key_check
      t.check_constraint "decision_fingerprint IS NULL OR decision_fingerprint ~ '^[0-9a-f]{64}$'",
        name: :tk_shift_change_requests_decision_fingerprint_check
      t.check_constraint "decided_at IS NULL OR decided_at >= requested_at", name: :tk_shift_change_requests_decided_at_check
    end

    add_foreign_key :timekeeping_shift_change_requests, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_tk_shift_change_requests_subject, on_delete: :restrict
    add_foreign_key :timekeeping_shift_change_requests, :timekeeping_shifts,
      column: %i[shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_tk_shift_change_requests_shift, on_delete: :restrict
    add_foreign_key :timekeeping_shift_change_requests, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_shift_change_requests_module_switch, on_delete: :restrict
    add_foreign_key :timekeeping_shift_change_requests, :employee_account_links,
      column: %i[employee_account_link_id employee_id company_id requested_by_user_id],
      primary_key: %i[id employee_id company_id user_id],
      name: :fk_tk_shift_change_requests_link, on_delete: :restrict
    add_foreign_key :timekeeping_shift_change_requests, :timekeeping_shift_corrections,
      column: %i[shift_correction_id company_id shift_id], primary_key: %i[id company_id shift_id],
      name: :fk_tk_shift_change_requests_correction, on_delete: :restrict
  end

  def install_rls_policy
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), 'timekeeping_shift_change_requests', NULL, NULL, false)"
    return unless connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    execute "ALTER TABLE timekeeping_shift_change_requests ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE timekeeping_shift_change_requests FORCE ROW LEVEL SECURITY"
  end
end
