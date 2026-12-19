# frozen_string_literal: true

require_relative "support/certified_payroll_guards"
require_relative "support/guam_ccpwr_schedule_seeds"

# Certified payroll CP-4.1 (docs/certified-payroll/BUILD_PLAN.md): global
# effective-dated Guam DOL Common Construction Prevailing Wage Rates (CCPWR)
# schedule, seeded from the official GDOL public notice effective 2026-08-24
# (GuamCcpwrScheduleSeeds). Global reference data (RlsTables::RLS_GLOBAL_TABLES),
# so no company RLS policy and EXPECT_RLS is unchanged. One effective row per
# occupation per date (exclusion constraint), append-only, and read-only for
# payroll_app (CertifiedPayrollGuards). Rolling back drops the schedule table,
# so it refuses once any version beyond the seeded 2026-08-24 schedule exists.
class CreateGuamCcpwrSchedules < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_table :guam_ccpwr_schedules do |t|
      t.string :occupation_key, null: false, limit: 80
      t.string :occupation_name, null: false, limit: 160
      t.integer :version, null: false
      t.decimal :hourly_rate, precision: 12, scale: 4, null: false
      t.date :effective_from, null: false
      t.date :effective_to
      t.string :source_url, null: false, limit: 500
      t.date :source_document_date, null: false
      t.string :source_sha256, null: false, limit: 64
      t.string :source_reference, null: false, limit: 500
      t.references :approved_by, foreign_key: { to_table: :users, on_delete: :restrict }, index: false
      t.datetime :approved_at, null: false
      t.timestamps null: false

      t.index %i[occupation_key version], unique: true, name: "idx_guam_ccpwr_schedules_occupation_version"
      t.check_constraint "occupation_key ~ '^[a-z0-9]+(_[a-z0-9]+)*$'",
        name: "guam_ccpwr_schedules_occupation_key_format"
      t.check_constraint "occupation_name = btrim(occupation_name) AND char_length(occupation_name) >= 1 AND occupation_name !~ '[[:cntrl:]]'",
        name: "guam_ccpwr_schedules_occupation_name_shape"
      t.check_constraint "version > 0", name: "guam_ccpwr_schedules_version_positive"
      # numeric NaN compares greater than every number, so "> 0" alone admits it.
      t.check_constraint "hourly_rate > 0 AND hourly_rate <= 10000 AND hourly_rate <> 'NaN'::numeric",
        name: "guam_ccpwr_schedules_hourly_rate_positive"
      t.check_constraint "effective_to IS NULL OR effective_to >= effective_from",
        name: "guam_ccpwr_schedules_effective_range"
      t.check_constraint "source_url ~ '^https://[^[:space:]]+$'",
        name: "guam_ccpwr_schedules_source_url_https"
      t.check_constraint "source_sha256 ~ '^[0-9a-f]{64}$'",
        name: "guam_ccpwr_schedules_source_sha256_hex"
      t.check_constraint "source_reference = btrim(source_reference) AND char_length(source_reference) >= 1",
        name: "guam_ccpwr_schedules_source_reference_present"
      t.exclusion_constraint "occupation_key WITH =, daterange(effective_from, effective_to, '[]') WITH &&",
        using: :gist, name: "guam_ccpwr_schedules_no_overlap"
    end

    execute CertifiedPayrollGuards.ccpwr_schema_sql(connection.select_value("SELECT current_schema()"))
    seed_rows
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "LOCK TABLE guam_ccpwr_schedules IN ACCESS EXCLUSIVE MODE"
    if connection.select_value(
      "SELECT EXISTS (SELECT 1 FROM guam_ccpwr_schedules WHERE version > #{Integer(GuamCcpwrScheduleSeeds::VERSION)} " \
      "OR effective_from <> #{connection.quote(GuamCcpwrScheduleSeeds::EFFECTIVE_FROM)}::date)"
    )
      raise ActiveRecord::IrreversibleMigration,
        "Guam CCPWR schedule versions beyond the seeded 2026-08-24 schedule must be retained."
    end

    drop_table :guam_ccpwr_schedules
    execute CertifiedPayrollGuards.drop_ccpwr_sql
  end

  private

  def seed_rows
    GuamCcpwrScheduleSeeds::ROWS.each do |row|
      execute <<~SQL
        INSERT INTO guam_ccpwr_schedules
          (occupation_key, occupation_name, version, hourly_rate, effective_from,
           source_url, source_document_date, source_sha256, source_reference,
           approved_at, created_at, updated_at)
        VALUES (
          #{connection.quote(row.fetch(:occupation_key))},
          #{connection.quote(row.fetch(:occupation_name))},
          #{Integer(GuamCcpwrScheduleSeeds::VERSION)},
          #{connection.quote(row.fetch(:hourly_rate))}::numeric(12,4),
          #{connection.quote(GuamCcpwrScheduleSeeds::EFFECTIVE_FROM)}::date,
          #{connection.quote(GuamCcpwrScheduleSeeds::SOURCE_URL)},
          #{connection.quote(GuamCcpwrScheduleSeeds::SOURCE_DOCUMENT_DATE)}::date,
          #{connection.quote(GuamCcpwrScheduleSeeds::SOURCE_SHA256)},
          #{connection.quote(GuamCcpwrScheduleSeeds::SOURCE_REFERENCE)},
          CURRENT_TIMESTAMP, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP
        )
      SQL
    end
  end
end
