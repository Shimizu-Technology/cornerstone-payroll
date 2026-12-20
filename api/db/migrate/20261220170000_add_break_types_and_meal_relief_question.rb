# frozen_string_literal: true

# Breaks and lunch, W-B1 (timekeeping UX plan v2/v3, Dec 20).
#
# - timekeeping_policy_settings.meal_relief_question: the after-lunch "I did
#   no work" question becomes opt-in per company (default off). Existing rows
#   read false, which is the new default; nothing else changes on them.
# - timekeeping_kiosk_settings.break_types: the column default becomes lunch
#   only. Existing rows keep the types they hold (no backfill).
# - timekeeping_break_types: company-defined break types (name, kind, paid,
#   expected length, unpaid minimum). An unpaid type must be a meal of at
#   least 30 minutes (29 CFR 785.18, 785.19), enforced here as well as in the
#   service. New and empty, company RLS (EXPECT_RLS 328 -> 329, after W-D's lock grants).
# - timekeeping_breaks.company_break_type_id / break_type_label: the type a
#   break was started from and its name, snapshotted at break start. Nullable;
#   existing breaks are not backfilled. break_type, minimum_unpaid_meal_seconds
#   and the compensation check are unchanged.
# - timekeeping_breaks.meal_relief_source: "company_policy" when the lunch
#   counted as unpaid by the company's no-question default rather than the
#   worker's answer. Set with the break's end (the lifecycle trigger keeps
#   metadata immutable after start), only on a relieved, completed unpaid
#   meal. Nullable; existing breaks are not backfilled.
# - timekeeping_shift_exceptions: a new worker-report type,
#   meal_interruption_report ("I worked during lunch"), from the phone or the
#   kiosk, one per break. It is append-only like every exception; the
#   supervisor resolves it through a normal shift correction.
class AddBreakTypesAndMealReliefQuestion < ActiveRecord::Migration[8.1]
  TYPES = :timekeeping_break_types
  OLD_BREAK_TYPES_DEFAULT = %w[paid_rest unpaid_meal].freeze
  NEW_BREAK_TYPES_DEFAULT = %w[unpaid_meal].freeze

  OLD_EXCEPTION_TYPES = %w[meal_waiver split_shift_emergency long_break_review stale_shift_review late_delivery_review].freeze
  NEW_EXCEPTION_TYPES = (OLD_EXCEPTION_TYPES + %w[meal_interruption_report]).freeze
  OLD_KIOSK_TYPES = %w[long_break_review stale_shift_review late_delivery_review].freeze
  NEW_KIOSK_TYPES = (OLD_KIOSK_TYPES + %w[meal_interruption_report]).freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :timekeeping_policy_settings, :meal_relief_question, :boolean, default: false, null: false
    change_column_default :timekeeping_kiosk_settings, :break_types, from: OLD_BREAK_TYPES_DEFAULT, to: NEW_BREAK_TYPES_DEFAULT

    create_table TYPES do |t|
      t.bigint :company_id, null: false
      t.string :built_in_key
      t.string :name, null: false
      t.string :kind, null: false
      t.boolean :paid, null: false
      t.integer :expected_minutes, null: false
      t.integer :minimum_unpaid_minutes
      t.string :status, null: false, default: "active"
      t.integer :sort_order, null: false, default: 0
      t.datetime :archived_at
      t.bigint :archived_by_user_id
      t.bigint :created_by_user_id, null: false
      t.bigint :updated_by_user_id
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_tk_break_types_tenant_key
      t.index "company_id, lower(btrim((name)::text))", unique: true, where: "status = 'active'",
        name: :idx_tk_break_types_active_name
      t.index %i[company_id built_in_key], unique: true, where: "built_in_key IS NOT NULL AND status = 'active'",
        name: :idx_tk_break_types_built_in
      t.index %i[company_id status sort_order], name: :idx_tk_break_types_company_status
      t.index :archived_by_user_id, where: "archived_by_user_id IS NOT NULL", name: :idx_tk_break_types_archived_by
      t.index :created_by_user_id, name: :idx_tk_break_types_created_by
      t.index :updated_by_user_id, where: "updated_by_user_id IS NOT NULL", name: :idx_tk_break_types_updated_by

      t.check_constraint "kind IN ('unpaid_meal', 'paid_rest', 'on_duty_meal')", name: :tk_break_types_kind_check
      t.check_constraint "built_in_key IS NULL OR built_in_key = kind", name: :tk_break_types_built_in_check
      t.check_constraint "char_length(btrim(name)) BETWEEN 1 AND 80", name: :tk_break_types_name_check
      t.check_constraint "expected_minutes BETWEEN 1 AND 180", name: :tk_break_types_expected_check
      # 29 CFR 785.18 / 785.19: only a meal of 30 minutes or more can be
      # unpaid; rest and on-duty breaks are always paid.
      t.check_constraint <<~SQL.squish, name: :tk_break_types_pay_check
        (kind = 'unpaid_meal' AND paid = false AND minimum_unpaid_minutes IS NOT NULL
          AND minimum_unpaid_minutes BETWEEN 30 AND 180 AND expected_minutes >= minimum_unpaid_minutes)
        OR (kind IN ('paid_rest', 'on_duty_meal') AND paid = true AND minimum_unpaid_minutes IS NULL)
      SQL
      t.check_constraint "status IN ('active', 'archived')", name: :tk_break_types_status_check
      t.check_constraint "(status = 'active' AND archived_at IS NULL AND archived_by_user_id IS NULL) OR " \
        "(status = 'archived' AND archived_at IS NOT NULL AND archived_by_user_id IS NOT NULL)",
        name: :tk_break_types_archival_check
      t.check_constraint "sort_order BETWEEN 0 AND 1000", name: :tk_break_types_sort_check
    end
    add_foreign_key TYPES, :companies, on_delete: :restrict
    add_foreign_key TYPES, :users, column: :archived_by_user_id, on_delete: :restrict
    add_foreign_key TYPES, :users, column: :created_by_user_id, on_delete: :restrict
    add_foreign_key TYPES, :users, column: :updated_by_user_id, on_delete: :restrict

    add_column :timekeeping_breaks, :company_break_type_id, :bigint
    add_column :timekeeping_breaks, :break_type_label, :string, limit: 80
    add_index :timekeeping_breaks, %i[company_break_type_id company_id], where: "company_break_type_id IS NOT NULL",
      name: :idx_timekeeping_breaks_company_break_type
    add_foreign_key :timekeeping_breaks, TYPES, column: %i[company_break_type_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_breaks_company_break_type, on_delete: :restrict
    add_check_constraint :timekeeping_breaks,
      "break_type_label IS NULL OR char_length(btrim(break_type_label)) BETWEEN 1 AND 80",
      name: :timekeeping_breaks_type_label_check
    add_check_constraint :timekeeping_breaks, "company_break_type_id IS NULL OR break_type_label IS NOT NULL",
      name: :timekeeping_breaks_company_type_label_check
    add_column :timekeeping_breaks, :meal_relief_source, :string, limit: 32
    add_check_constraint :timekeeping_breaks, <<~SQL.squish, name: :timekeeping_breaks_meal_relief_source_check
      meal_relief_source IS NULL
      OR (meal_relief_source = 'company_policy' AND break_type = 'unpaid_meal' AND status = 'completed'
          AND fully_relieved IS TRUE)
    SQL

    replace_exception_checks(NEW_EXCEPTION_TYPES, NEW_KIOSK_TYPES)
    add_check_constraint :timekeeping_shift_exceptions, <<~SQL.squish, name: :timekeeping_shift_exceptions_meal_report_check
      exception_type <> 'meal_interruption_report'
      OR (authority_kind = 'worker_report' AND employee_id IS NOT NULL AND related_shift_id IS NULL
        AND worker_consented = false AND employer_consented = false AND extraordinary_emergency = false
        AND capture_channel IN ('phone', 'kiosk')
        AND COALESCE(metadata ->> 'break_id', '') ~ '^[1-9][0-9]*$')
    SQL
    add_index :timekeeping_shift_exceptions, "company_id, shift_id, ((metadata ->> 'break_id'::text))", unique: true,
      where: "exception_type = 'meal_interruption_report'", name: :idx_timekeeping_shift_exceptions_meal_report_unique

    install_rls_policies
  end

  # The migration's transaction holds these locks through the checks, so a
  # row written concurrently either commits before the check (and refuses the
  # rollback) or waits and fails once the shape is gone.
  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TYPES}, timekeeping_breaks, timekeeping_shift_exceptions, timekeeping_policy_settings IN ACCESS EXCLUSIVE MODE"
    refusals = {
      TYPES.to_s => "SELECT EXISTS (SELECT 1 FROM #{TYPES})",
      "timekeeping_breaks" => "SELECT EXISTS (SELECT 1 FROM timekeeping_breaks WHERE company_break_type_id IS NOT NULL " \
        "OR break_type_label IS NOT NULL OR meal_relief_source IS NOT NULL)",
      "timekeeping_shift_exceptions" => "SELECT EXISTS (SELECT 1 FROM timekeeping_shift_exceptions WHERE exception_type = 'meal_interruption_report')",
      "timekeeping_policy_settings" => "SELECT EXISTS (SELECT 1 FROM timekeeping_policy_settings WHERE meal_relief_question)"
    }
    refusals.each do |table, sql|
      next unless connection.select_value(sql)

      raise ActiveRecord::IrreversibleMigration, "#{table} has W-B1 rows. Roll back application code instead."
    end

    remove_index :timekeeping_shift_exceptions, name: :idx_timekeeping_shift_exceptions_meal_report_unique
    remove_check_constraint :timekeeping_shift_exceptions, name: :timekeeping_shift_exceptions_meal_report_check
    replace_exception_checks(OLD_EXCEPTION_TYPES, OLD_KIOSK_TYPES)

    remove_check_constraint :timekeeping_breaks, name: :timekeeping_breaks_meal_relief_source_check
    remove_column :timekeeping_breaks, :meal_relief_source
    remove_check_constraint :timekeeping_breaks, name: :timekeeping_breaks_company_type_label_check
    remove_check_constraint :timekeeping_breaks, name: :timekeeping_breaks_type_label_check
    remove_foreign_key :timekeeping_breaks, name: :fk_timekeeping_breaks_company_break_type
    remove_index :timekeeping_breaks, name: :idx_timekeeping_breaks_company_break_type
    remove_column :timekeeping_breaks, :break_type_label
    remove_column :timekeeping_breaks, :company_break_type_id

    drop_table TYPES

    change_column_default :timekeeping_kiosk_settings, :break_types, from: NEW_BREAK_TYPES_DEFAULT, to: OLD_BREAK_TYPES_DEFAULT
    remove_column :timekeeping_policy_settings, :meal_relief_question
  end

  private

  def replace_exception_checks(types, kiosk_types)
    remove_check_constraint :timekeeping_shift_exceptions, name: :timekeeping_shift_exceptions_type_check
    add_check_constraint :timekeeping_shift_exceptions, "exception_type IN (#{quoted(types)})",
      name: :timekeeping_shift_exceptions_type_check
    remove_check_constraint :timekeeping_shift_exceptions, name: :timekeeping_shift_exceptions_kiosk_check
    add_check_constraint :timekeeping_shift_exceptions, <<~SQL.squish, name: :timekeeping_shift_exceptions_kiosk_check
      capture_channel <> 'kiosk'
      OR (exception_type IN (#{quoted(kiosk_types)}) AND kiosk_device_id IS NOT NULL AND kiosk_session_id IS NOT NULL
        AND actor_user_id IS NULL AND employee_account_link_id IS NULL)
    SQL
  end

  def quoted(values)
    values.map { |value| connection.quote(value) }.join(", ")
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TYPES}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{TYPES} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TYPES} FORCE ROW LEVEL SECURITY"
  end
end
