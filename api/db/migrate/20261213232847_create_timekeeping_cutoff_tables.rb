# frozen_string_literal: true

# Native timekeeping cutoff controls, notices and approver reminders (p3.06,
# #879). Additive only: four company-scoped tables, each under the standard
# company RLS policy. Nothing reads them until a demo company turns on the
# timekeeping.cutoff_controls switch.
#
# - timekeeping_cutoffs: one row per pay period once an operator first locks,
#   moves or resets its cutoff. Without a row the pay schedule's policy
#   cutoff applies. notice_version counts operator changes, so every change
#   is a new notice.
# - timekeeping_cutoff_events: the append-only history of those changes.
#   request_id makes a retried change a replay instead of a second change.
# - timekeeping_cutoff_acknowledgements: who acknowledged which notice and
#   stage. A manager is keyed by user, a worker by employee, so the same
#   acknowledgment holds on the kiosk, the phone and any browser.
# - timekeeping_cutoff_reminder_deliveries: one row per approver reminder.
#   The unique key (pay period, cutoff time, days before, recipient) is what
#   stops a retried job from sending the same reminder twice.
class CreateTimekeepingCutoffTables < ActiveRecord::Migration[8.1]
  TABLES = %i[
    timekeeping_cutoffs
    timekeeping_cutoff_events
    timekeeping_cutoff_acknowledgements
    timekeeping_cutoff_reminder_deliveries
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :timekeeping_cutoffs do |t|
      t.bigint :company_id, null: false
      t.bigint :pay_period_id, null: false
      t.string :cutoff_source, null: false, default: "policy"
      t.datetime :override_cutoff_at
      t.integer :notice_version, null: false, default: 0
      t.timestamps

      t.index :pay_period_id, unique: true, name: :idx_tk_cutoffs_pay_period
      t.index %i[id company_id pay_period_id], unique: true, name: :idx_tk_cutoffs_tenant_period_key
      t.index :company_id, name: :idx_tk_cutoffs_company

      t.check_constraint "cutoff_source IN ('policy', 'override')", name: :tk_cutoffs_source_check
      t.check_constraint "(cutoff_source = 'override') = (override_cutoff_at IS NOT NULL)",
        name: :tk_cutoffs_override_check
      t.check_constraint "notice_version >= 0", name: :tk_cutoffs_notice_version_check
    end
    add_foreign_key :timekeeping_cutoffs, :companies, on_delete: :restrict
    add_foreign_key :timekeeping_cutoffs, :pay_periods,
      column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_cutoffs_pay_period, on_delete: :restrict

    create_table :timekeeping_cutoff_events do |t|
      t.bigint :company_id, null: false
      t.bigint :timekeeping_cutoff_id, null: false
      t.bigint :pay_period_id, null: false
      t.bigint :actor_user_id, null: false
      t.string :action, null: false
      t.datetime :previous_cutoff_at, null: false
      t.datetime :cutoff_at, null: false
      t.datetime :policy_cutoff_at, null: false
      t.text :reason, null: false
      t.string :request_id, null: false
      t.integer :notice_version, null: false
      t.datetime :created_at, null: false

      t.index %i[company_id request_id], unique: true, name: :idx_tk_cutoff_events_request
      t.index %i[timekeeping_cutoff_id created_at], name: :idx_tk_cutoff_events_cutoff_time
      t.index :actor_user_id, name: :idx_tk_cutoff_events_actor

      t.check_constraint "action IN ('lock_now', 'change', 'reset')", name: :tk_cutoff_events_action_check
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 500", name: :tk_cutoff_events_reason_check
      t.check_constraint "request_id ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'",
        name: :tk_cutoff_events_request_check
      t.check_constraint "notice_version >= 1", name: :tk_cutoff_events_notice_version_check
    end
    add_foreign_key :timekeeping_cutoff_events, :companies, on_delete: :restrict
    # The event's cutoff must be the cutoff of the event's own pay period.
    add_foreign_key :timekeeping_cutoff_events, :timekeeping_cutoffs,
      column: %i[timekeeping_cutoff_id company_id pay_period_id], primary_key: %i[id company_id pay_period_id],
      name: :fk_tk_cutoff_events_cutoff, on_delete: :restrict
    add_foreign_key :timekeeping_cutoff_events, :pay_periods,
      column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_cutoff_events_pay_period, on_delete: :restrict
    add_foreign_key :timekeeping_cutoff_events, :users, column: :actor_user_id, on_delete: :restrict

    create_table :timekeeping_cutoff_acknowledgements do |t|
      t.bigint :company_id, null: false
      t.bigint :pay_period_id, null: false
      t.integer :notice_version, null: false
      t.datetime :cutoff_at, null: false
      t.string :stage, null: false
      t.bigint :user_id
      t.bigint :employee_id
      t.string :surface, null: false
      t.datetime :acknowledged_at, null: false
      t.datetime :created_at, null: false

      t.index %i[company_id pay_period_id notice_version cutoff_at stage user_id], unique: true,
        where: "user_id IS NOT NULL", name: :idx_tk_cutoff_acks_user_notice
      t.index %i[company_id pay_period_id notice_version cutoff_at stage employee_id], unique: true,
        where: "employee_id IS NOT NULL", name: :idx_tk_cutoff_acks_employee_notice
      t.index :user_id, where: "user_id IS NOT NULL", name: :idx_tk_cutoff_acks_user
      t.index :employee_id, where: "employee_id IS NOT NULL", name: :idx_tk_cutoff_acks_employee

      t.check_constraint "stage IN ('24h', '4h', 'locked')", name: :tk_cutoff_acks_stage_check
      t.check_constraint "surface IN ('staff', 'supervisor', 'kiosk', 'phone')", name: :tk_cutoff_acks_surface_check
      t.check_constraint "notice_version >= 0", name: :tk_cutoff_acks_notice_version_check
      t.check_constraint <<~SQL.squish, name: :tk_cutoff_acks_actor_check
        (user_id IS NOT NULL AND employee_id IS NULL AND surface IN ('staff', 'supervisor'))
        OR (employee_id IS NOT NULL AND user_id IS NULL AND surface IN ('kiosk', 'phone'))
      SQL
    end
    add_foreign_key :timekeeping_cutoff_acknowledgements, :companies, on_delete: :restrict
    add_foreign_key :timekeeping_cutoff_acknowledgements, :pay_periods,
      column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_cutoff_acks_pay_period, on_delete: :restrict
    add_foreign_key :timekeeping_cutoff_acknowledgements, :users, on_delete: :restrict
    add_foreign_key :timekeeping_cutoff_acknowledgements, :employees,
      column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_cutoff_acks_employee, on_delete: :restrict

    create_table :timekeeping_cutoff_reminder_deliveries do |t|
      t.bigint :company_id, null: false
      t.bigint :pay_period_id, null: false
      t.bigint :recipient_user_id, null: false
      t.datetime :cutoff_at, null: false
      t.integer :days_before, limit: 2, null: false
      t.integer :notice_version, null: false
      t.integer :pending_shift_count, null: false
      t.string :status, null: false, default: "pending"
      t.integer :attempts, null: false, default: 0
      t.datetime :sent_at
      t.string :last_error_class
      t.timestamps

      t.index %i[company_id pay_period_id cutoff_at days_before recipient_user_id], unique: true,
        name: :idx_tk_cutoff_reminders_once
      t.index %i[status created_at], name: :idx_tk_cutoff_reminders_status
      t.index :recipient_user_id, name: :idx_tk_cutoff_reminders_recipient

      t.check_constraint "days_before IN (1, 2)", name: :tk_cutoff_reminders_days_check
      t.check_constraint "status IN ('pending', 'sent', 'captured', 'refused', 'skipped', 'failed')",
        name: :tk_cutoff_reminders_status_check
      t.check_constraint "attempts >= 0", name: :tk_cutoff_reminders_attempts_check
      t.check_constraint "pending_shift_count > 0", name: :tk_cutoff_reminders_count_check
      t.check_constraint "notice_version >= 0", name: :tk_cutoff_reminders_notice_version_check
      t.check_constraint "(status IN ('sent', 'captured')) = (sent_at IS NOT NULL)", name: :tk_cutoff_reminders_sent_check
    end
    add_foreign_key :timekeeping_cutoff_reminder_deliveries, :companies, on_delete: :restrict
    add_foreign_key :timekeeping_cutoff_reminder_deliveries, :pay_periods,
      column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_cutoff_reminders_pay_period, on_delete: :restrict
    add_foreign_key :timekeeping_cutoff_reminder_deliveries, :users, column: :recipient_user_id, on_delete: :restrict

    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration,
        "Timekeeping cutoff history must be retained. Roll back the application code and keep these tables."
    end

    # Dropping a table drops its check constraints, foreign keys and RLS
    # policies with it. Children first.
    TABLES.reverse_each { |table| drop_table table }
  end

  private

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
