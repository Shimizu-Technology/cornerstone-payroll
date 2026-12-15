# frozen_string_literal: true

require_relative "support/timekeeping_hours_report_export_guards"

# Saved staff hours exports (p2.05): the payroll-hours PDF, per-employee
# timesheet PDF and detailed and summary CSVs a reviewer generated. Each row
# keeps the exact bytes, their SHA-256, the period and scope, the totals it
# showed and a fingerprint of the time and review state it was made from, so
# a later correction marks it stale without ever changing it.
class CreateTimekeepingHoursReportExports < ActiveRecord::Migration[8.1]
  TABLES = %w[timekeeping_hours_report_exports].freeze
  MAX_BYTES = 10 * 1024 * 1024

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_table :timekeeping_hours_report_exports do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :reference, null: false
      t.string :export_kind, null: false
      t.date :period_start, null: false
      t.date :period_end, null: false
      t.string :period_source, null: false
      # The timesheet's person ("employee:<id>" or "contributor:<user id>").
      t.string :person_key
      # The reviewer's scope when it was made: review groups and time-only.
      t.jsonb :scope, null: false, default: {}
      t.jsonb :summary, null: false, default: {}
      t.string :readiness, null: false
      t.string :content_sha256, null: false
      t.string :source_fingerprint, null: false
      t.string :file_name, null: false
      t.string :content_type, null: false
      t.integer :byte_size, null: false
      t.binary :content, null: false
      t.references :created_by_user, null: false, index: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :created_at, null: false

      t.index :reference, unique: true, name: :idx_tk_hours_exports_reference
      t.index %i[company_id period_start period_end], name: :idx_tk_hours_exports_period
      t.index %i[company_id created_at], name: :idx_tk_hours_exports_created

      t.check_constraint "export_kind IN ('payroll_hours_pdf', 'timesheet_pdf', 'detail_csv', 'summary_csv')",
        name: :tk_hours_exports_kind_check
      t.check_constraint "period_end >= period_start AND period_end - period_start <= 92", name: :tk_hours_exports_period_check
      t.check_constraint "(export_kind = 'timesheet_pdf') = (person_key IS NOT NULL)", name: :tk_hours_exports_person_check
      t.check_constraint "readiness IN ('complete', 'draft')", name: :tk_hours_exports_readiness_check
      t.check_constraint "source_fingerprint ~ '^[0-9a-f]{64}$'", name: :tk_hours_exports_fingerprint_check
      # The stored checksum is the checksum of the stored bytes.
      t.check_constraint "content_sha256 = encode(sha256(content), 'hex')", name: :tk_hours_exports_checksum_check
      t.check_constraint "byte_size = octet_length(content) AND byte_size BETWEEN 1 AND #{MAX_BYTES}",
        name: :tk_hours_exports_size_check
      t.check_constraint "char_length(btrim(file_name)) BETWEEN 1 AND 200", name: :tk_hours_exports_file_name_check
    end
    execute TimekeepingHoursReportExportGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The migration maintenance owner needs BYPASSRLS to check all tenants under FORCE RLS.
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration,
        "Saved hours report exports must be retained. Switch off Phone clock and roll back the application code."
    end

    drop_table :timekeeping_hours_report_exports
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_hours_report_exports()"
  end

  private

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
