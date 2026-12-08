# frozen_string_literal: true

require_relative "support/timekeeping_kiosk_guards"

# "I'm going home now" (p1.08 B4b, spec 8.1 M10, 8.10). A worker whose
# clock-in didn't save tells the manager, at the tablet, when they left. It
# writes no shift or punch; the manager sees the lost clock-in's countdown
# time and the leaving time side by side and adds the shift. Append-only.
class CreateTimekeepingKioskLeavingReports < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_kiosk_leaving_reports

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.bigint :company_id, null: false
      t.bigint :kiosk_device_id, null: false
      t.bigint :kiosk_session_id, null: false
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id, null: false
      # The clock-in that didn't save.
      t.bigint :intent_id, null: false
      # The request's Idempotency-Key, so a retry replays.
      t.string :action_key, null: false
      t.datetime :reported_at, null: false
      t.datetime :created_at, null: false

      t.index %i[company_id kiosk_device_id action_key], unique: true, name: :idx_tk_kiosk_leaving_key
      t.index %i[company_id intent_id], unique: true, name: :idx_tk_kiosk_leaving_intent
      t.index %i[id company_id], unique: true, name: :idx_tk_kiosk_leaving_tenant_key
      t.index %i[company_id kiosk_session_id], name: :idx_tk_kiosk_leaving_session
    end

    add_foreign_key TABLE, :companies, on_delete: :restrict
    add_foreign_key TABLE, :timekeeping_kiosk_devices,
      column: %i[kiosk_device_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_kiosk_leaving_device, on_delete: :restrict
    add_foreign_key TABLE, :timekeeping_kiosk_sessions,
      column: %i[kiosk_session_id company_id kiosk_device_id clock_subject_id],
      primary_key: %i[id company_id kiosk_device_id clock_subject_id],
      name: :fk_tk_kiosk_leaving_session, on_delete: :restrict
    add_foreign_key TABLE, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_tk_kiosk_leaving_subject, on_delete: :restrict
    add_foreign_key TABLE, :timekeeping_kiosk_action_intents,
      column: %i[intent_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_kiosk_leaving_intent, on_delete: :restrict

    execute TimekeepingKioskGuards.leaving_reports_schema_sql
    install_rls_policy
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The kiosk tables force RLS; without this the guard would see no rows.
    execute "SET LOCAL row_security = off"
    TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection)

    # Dropping the table drops its triggers, foreign keys and policies.
    drop_table TABLE
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_kiosk_leaving_reports()"
  end

  private

  def install_rls_policy
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end
end
