# frozen_string_literal: true

require_relative "support/timekeeping_leave_request_guards"

# p3.05 (#878): worker leave requests with an append-only decision history,
# and the database rule that approved leave never overlaps a scheduled shift.
# Requests record availability only; no leave or PTO balance exists here.
class CreateTimekeepingLeaveRequests < ActiveRecord::Migration[8.1]
  TABLES = %w[
    timekeeping_leave_requests
    timekeeping_leave_request_events
  ].freeze

  LEAVE_TYPES = %w[vacation sick personal unpaid bereavement other].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_leave_requests
    create_leave_request_events
    execute TimekeepingLeaveRequestGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The migration maintenance owner needs BYPASSRLS to check all tenants under FORCE RLS.
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration, "Leave request history must be retained. Switch off Phone clock and roll back the application code."
    end

    execute "DROP TRIGGER IF EXISTS timekeeping_scheduled_shifts_leave_conflict ON timekeeping_scheduled_shifts"
    drop_table :timekeeping_leave_request_events
    drop_table :timekeeping_leave_requests
    execute "DROP FUNCTION IF EXISTS guard_timekeeping_scheduled_shift_leave_conflict()"
    execute "DROP FUNCTION IF EXISTS prevent_timekeeping_leave_request_event_mutation()"
    execute "DROP FUNCTION IF EXISTS guard_timekeeping_leave_request_event_insert()"
    execute "DROP FUNCTION IF EXISTS enforce_timekeeping_leave_request_history()"
    execute "DROP FUNCTION IF EXISTS guard_timekeeping_leave_request_write()"
  end

  private

  def create_leave_requests
    create_table :timekeeping_leave_requests do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id, null: false
      t.references :requested_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :leave_type, null: false
      t.string :other_description
      t.text :note
      t.date :start_date, null: false
      t.date :end_date, null: false
      t.boolean :partial_day, null: false, default: false
      t.integer :start_time_minutes
      t.integer :end_time_minutes
      t.string :timezone, null: false, default: "Pacific/Guam"
      t.datetime :starts_at, null: false
      t.datetime :ends_at, null: false
      t.string :status, null: false, default: "pending"
      t.integer :version, null: false, default: 0
      t.datetime :decided_at
      t.references :decided_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.text :decision_reason
      t.datetime :cancelled_at
      t.references :cancelled_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_tk_leave_requests_tenant_key
      t.index %i[company_id status starts_at], name: :idx_tk_leave_requests_company_status
      t.index %i[company_id clock_subject_id starts_at], name: :idx_tk_leave_requests_subject_start

      t.check_constraint "leave_type IN (#{LEAVE_TYPES.map { |type| "'#{type}'" }.join(', ')})",
        name: :tk_leave_requests_type_check
      t.check_constraint <<~SQL.squish, name: :tk_leave_requests_other_check
        (leave_type = 'other' AND other_description IS NOT NULL AND char_length(btrim(other_description)) BETWEEN 1 AND 120)
        OR (leave_type <> 'other' AND other_description IS NULL)
      SQL
      t.check_constraint "note IS NULL OR char_length(btrim(note)) BETWEEN 1 AND 500", name: :tk_leave_requests_note_check
      t.check_constraint "end_date >= start_date AND end_date - start_date <= 30", name: :tk_leave_requests_dates_check
      t.check_constraint <<~SQL.squish, name: :tk_leave_requests_partial_check
        (partial_day = FALSE AND start_time_minutes IS NULL AND end_time_minutes IS NULL)
        OR (partial_day = TRUE AND start_date = end_date
            AND start_time_minutes IS NOT NULL AND end_time_minutes IS NOT NULL
            AND start_time_minutes BETWEEN 0 AND 1439
            AND end_time_minutes BETWEEN 1 AND 1440 AND end_time_minutes > start_time_minutes)
      SQL
      t.check_constraint "char_length(btrim(timezone)) BETWEEN 1 AND 64", name: :tk_leave_requests_timezone_check
      t.check_constraint "ends_at > starts_at AND ends_at <= starts_at + interval '32 days'", name: :tk_leave_requests_window_check
      t.check_constraint "status IN ('pending', 'approved', 'declined', 'cancelled')", name: :tk_leave_requests_status_check
      t.check_constraint "version >= 0", name: :tk_leave_requests_version_check
      t.check_constraint <<~SQL.squish, name: :tk_leave_requests_lifecycle_check
        (status = 'pending' AND decided_at IS NULL AND decided_by_user_id IS NULL AND decision_reason IS NULL
          AND cancelled_at IS NULL AND cancelled_by_user_id IS NULL)
        OR (status = 'approved' AND decided_at IS NOT NULL AND decided_by_user_id IS NOT NULL
          AND cancelled_at IS NULL AND cancelled_by_user_id IS NULL)
        OR (status = 'declined' AND decided_at IS NOT NULL AND decided_by_user_id IS NOT NULL
          AND decision_reason IS NOT NULL AND cancelled_at IS NULL AND cancelled_by_user_id IS NULL)
        OR (status = 'cancelled' AND cancelled_at IS NOT NULL AND cancelled_by_user_id IS NOT NULL
          AND decided_at IS NULL AND decided_by_user_id IS NULL AND decision_reason IS NULL)
      SQL
      t.check_constraint "decision_reason IS NULL OR char_length(btrim(decision_reason)) BETWEEN 1 AND 500",
        name: :tk_leave_requests_reason_check
      t.check_constraint "decided_by_user_id IS NULL OR decided_by_user_id <> requested_by_user_id",
        name: :tk_leave_requests_self_decision_check
      t.check_constraint "cancelled_by_user_id IS NULL OR cancelled_by_user_id = requested_by_user_id",
        name: :tk_leave_requests_cancel_actor_check
      # A worker never has two waiting or approved requests for the same time.
      t.exclusion_constraint "company_id WITH =, clock_subject_id WITH =, tsrange(starts_at, ends_at, '[)') WITH &&",
        using: :gist,
        where: "status IN ('pending', 'approved')",
        name: :tk_leave_requests_no_overlap
    end

    add_foreign_key :timekeeping_leave_requests, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_tk_leave_requests_subject, on_delete: :restrict
  end

  def create_leave_request_events
    create_table :timekeeping_leave_request_events do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :leave_request_id, null: false
      t.integer :version, null: false
      t.string :event_type, null: false
      t.string :from_status
      t.string :to_status, null: false
      t.references :actor_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :actor_role, null: false
      t.text :reason
      t.bigint :cleared_scheduled_shift_ids, array: true, null: false, default: []
      t.datetime :created_at, null: false

      t.index %i[leave_request_id version], unique: true, name: :idx_tk_leave_request_events_version
      t.index %i[company_id created_at], name: :idx_tk_leave_request_events_company_time

      t.check_constraint "version >= 0", name: :tk_leave_request_events_version_check
      t.check_constraint "actor_role IN ('worker', 'reviewer')", name: :tk_leave_request_events_role_check
      t.check_constraint "reason IS NULL OR char_length(btrim(reason)) BETWEEN 1 AND 500", name: :tk_leave_request_events_reason_check
      t.check_constraint <<~SQL.squish, name: :tk_leave_request_events_transition_check
        (event_type = 'submitted' AND from_status IS NULL AND to_status = 'pending' AND version = 0 AND actor_role = 'worker')
        OR (from_status IS NOT NULL AND (
          (event_type = 'cancelled' AND from_status = 'pending' AND to_status = 'cancelled' AND actor_role = 'worker')
          OR (event_type = 'cancellation_undone' AND from_status = 'cancelled' AND to_status = 'pending' AND actor_role = 'worker')
          OR (event_type = 'approved' AND from_status = 'pending' AND to_status = 'approved' AND actor_role = 'reviewer')
          OR (event_type = 'declined' AND from_status = 'pending' AND to_status = 'declined' AND actor_role = 'reviewer'
              AND reason IS NOT NULL)
          OR (event_type = 'decision_undone' AND from_status IN ('approved', 'declined') AND to_status = 'pending'
              AND actor_role = 'reviewer')
          OR (event_type = 'decision_changed' AND from_status IN ('approved', 'declined')
              AND to_status IN ('approved', 'declined', 'pending') AND to_status <> from_status
              AND actor_role = 'reviewer' AND reason IS NOT NULL)
        ))
      SQL
      t.check_constraint "cardinality(cleared_scheduled_shift_ids) = 0 OR to_status = 'approved'",
        name: :tk_leave_request_events_cleared_check
    end

    add_foreign_key :timekeeping_leave_request_events, :timekeeping_leave_requests,
      column: %i[leave_request_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_leave_request_events_request, on_delete: :restrict
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    TABLES.each do |table_name|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table_name}', NULL, NULL, false)"
      next unless rls_enforced

      execute "ALTER TABLE #{table_name} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table_name} FORCE ROW LEVEL SECURITY"
    end
  end
end
