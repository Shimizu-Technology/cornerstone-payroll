# frozen_string_literal: true

require_relative "support/timekeeping_policy_settings_guards"

# Company timekeeping policy (p1.08 B5, defaults-policy-research-memo 3.2).
# One row per company; a company without one reads the defaults in
# Timekeeping::PolicySettings.for. The database allows both long-break pay
# policies, and the model and API refuse unpaid_until_reviewed until the
# long-break correction follow-up ships (memo 2.3, 2.4). The model checks it
# on a new row and whenever long_break_pay_policy changes, so a row set to
# unpaid_until_reviewed by hand in the database still saves other fields;
# repair it to paid_until_reviewed before changing long_break_pay_policy.
# The client's wording approval is the time, the user and the wording
# revision together: all three or none (memo 5.2).
class CreateTimekeepingPolicySettings < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_policy_settings

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.bigint :company_id, null: false
      t.string :long_break_pay_policy, null: false, default: "paid_until_reviewed"
      t.integer :long_meal_threshold_minutes, null: false, default: 90
      t.integer :long_rest_threshold_minutes, null: false, default: 30
      t.integer :stale_shift_hours, null: false, default: 14
      t.integer :stale_shift_post_schedule_hours, null: false, default: 3
      t.integer :unscheduled_long_shift_hours, null: false, default: 12
      t.integer :late_delivery_review_seconds, null: false, default: 120
      t.string :meal_pay_reporting_mode, null: false, default: "separate"
      t.datetime :kiosk_wording_approved_at
      t.bigint :kiosk_wording_approved_by_user_id
      t.string :kiosk_wording_approved_revision
      t.text :kiosk_wording_approval_note
      t.bigint :updated_by_user_id
      t.integer :version, null: false, default: 1
      t.timestamps

      t.index :company_id, unique: true, name: :idx_tk_policy_settings_company
      t.index :updated_by_user_id, where: "updated_by_user_id IS NOT NULL", name: :idx_tk_policy_settings_updated_by
      t.index :kiosk_wording_approved_by_user_id, where: "kiosk_wording_approved_by_user_id IS NOT NULL",
        name: :idx_tk_policy_settings_wording_approver

      t.check_constraint "long_break_pay_policy IN ('paid_until_reviewed', 'unpaid_until_reviewed')",
        name: :tk_policy_settings_long_break_pay_policy_check
      t.check_constraint "long_meal_threshold_minutes BETWEEN 60 AND 180", name: :tk_policy_settings_long_meal_check
      t.check_constraint "long_rest_threshold_minutes BETWEEN 20 AND 60", name: :tk_policy_settings_long_rest_check
      t.check_constraint "stale_shift_hours BETWEEN 13 AND 24", name: :tk_policy_settings_stale_shift_check
      t.check_constraint "stale_shift_post_schedule_hours BETWEEN 1 AND 8", name: :tk_policy_settings_post_schedule_check
      t.check_constraint "unscheduled_long_shift_hours BETWEEN 8 AND 23 AND unscheduled_long_shift_hours < stale_shift_hours",
        name: :tk_policy_settings_unscheduled_long_shift_check
      t.check_constraint "late_delivery_review_seconds BETWEEN 60 AND 600", name: :tk_policy_settings_late_delivery_check
      t.check_constraint "meal_pay_reporting_mode IN ('separate', 'combined')", name: :tk_policy_settings_meal_reporting_check
      t.check_constraint "(kiosk_wording_approved_at IS NULL AND kiosk_wording_approved_by_user_id IS NULL " \
        "AND kiosk_wording_approved_revision IS NULL) OR (kiosk_wording_approved_at IS NOT NULL " \
        "AND kiosk_wording_approved_by_user_id IS NOT NULL AND kiosk_wording_approved_revision IS NOT NULL " \
        "AND length(btrim(kiosk_wording_approved_revision)) > 0)",
        name: :tk_policy_settings_wording_approval_pair_check
      t.check_constraint "kiosk_wording_approval_note IS NULL OR char_length(kiosk_wording_approval_note) <= 500",
        name: :tk_policy_settings_wording_note_check
      t.check_constraint "version >= 1", name: :tk_policy_settings_version_check
    end

    add_foreign_key TABLE, :companies, on_delete: :restrict
    add_foreign_key TABLE, :users, column: :updated_by_user_id, on_delete: :restrict
    add_foreign_key TABLE, :users, column: :kiosk_wording_approved_by_user_id, on_delete: :restrict

    execute TimekeepingPolicySettingsGuards.schema_sql
    install_rls_policy
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    TimekeepingPolicySettingsGuards.refuse_retained_policy_settings!(connection)

    # Dropping the table drops its triggers, check constraints, foreign keys
    # and RLS policies with it.
    drop_table TABLE
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_policy_settings()"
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
