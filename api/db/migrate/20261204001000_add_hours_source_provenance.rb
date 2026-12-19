# frozen_string_literal: true

class AddHoursSourceProvenance < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  BATCH_SIZE = 500
  FILE_SOURCES = "'mosa_revel', 'cornerstone_workbook', 'spike_email'"

  def up
    with_batch("Add hours source provenance") do
      add_column :client_operating_profiles, :intake_rules_format, :string, default: "inherit", if_not_exists: true
      add_column :companies, :primary_hours_source, :string, if_not_exists: true
      add_column :companies, :legacy_run_hours_source, :string, if_not_exists: true
      add_column :pay_periods, :primary_hours_source, :string, if_not_exists: true
      add_column :payroll_items, :hours_source_key, :string, if_not_exists: true
    end
    backfill
  end

  def backfill(on: connection.select_value("SELECT (CURRENT_TIMESTAMP AT TIME ZONE 'Pacific/Guam')::date"))
    date = connection.quote(on)
    each_batch("companies") do |ids|
      execute <<~SQL
        WITH configuration AS (
          SELECT company.id, company.payroll_intake_source_types AS files,
            company.payroll_intake_primary_portal_source AS portal,
            EXISTS (SELECT 1 FROM time_tracking_sources
              WHERE company_id = company.id AND active AND source_type = 'aire_services') AS aire,
            profile.hours_source, profile.intake_adapter
          FROM companies AS company
          LEFT JOIN LATERAL (
            SELECT hours_source, intake_adapter, reason
            FROM client_operating_profiles
            WHERE company_id = company.id AND effective_on <= #{date}
              AND (ends_on IS NULL OR ends_on >= #{date})
            ORDER BY effective_on DESC, version DESC
            LIMIT 1
          ) AS profile ON profile.reason IS DISTINCT FROM 'Backfilled from legacy company configuration'
          WHERE company.id IN (#{ids})
        ), resolved AS (
          SELECT id, CASE
            WHEN hours_source IN ('manual', 'salaried_only') THEN hours_source
            WHEN hours_source = 'connected_app' AND aire THEN 'connected_app'
            WHEN hours_source = 'intake_adapter' AND intake_adapter IN (#{FILE_SOURCES})
              AND files ? intake_adapter THEN intake_adapter
            WHEN aire THEN 'connected_app'
            WHEN portal IN ('mosa_revel', 'cornerstone_workbook') AND files ? portal THEN portal
            WHEN files ? 'mosa_revel' THEN 'mosa_revel'
            WHEN files ? 'cornerstone_workbook' THEN 'cornerstone_workbook'
            WHEN files ? 'spike_email' THEN 'spike_email'
            ELSE 'manual'
          END AS source FROM configuration
        )
        UPDATE companies AS company
        SET primary_hours_source = COALESCE(company.primary_hours_source, resolved.source),
            legacy_run_hours_source = COALESCE(company.legacy_run_hours_source, resolved.source)
        FROM resolved
        WHERE company.id = resolved.id
          AND (company.primary_hours_source IS NULL OR company.legacy_run_hours_source IS NULL)
      SQL
    end

    each_batch("pay_periods", filter: "status IN ('draft', 'calculated', 'approved') AND voided_at IS NULL") do |ids|
      execute <<~SQL
        WITH hours AS (
          SELECT pay_period_id, CASE
            WHEN COALESCE(hours_source_key, import_source) LIKE 'time_tracking:aire_services:%' THEN 'connected_app'
            WHEN COALESCE(hours_source_key, import_source) LIKE 'time_tracking:cornerstone_tax:%' THEN 'cornerstone_tax_time_tracking'
            WHEN COALESCE(hours_source_key, import_source) LIKE 'time_tracking:%' THEN 'custom_time_tracking'
            WHEN hours_source_key = 'schedule_allocation' THEN NULL
            WHEN hours_source_key IS NOT NULL THEN hours_source_key
            WHEN timekeeping_source = 'schedule' THEN NULL
            WHEN import_source = 'mosa_revel'
              AND jsonb_typeof(COALESCE(custom_columns_data->'mosa_imported_hours', custom_columns_data->'imported_hours')) = 'object'
              AND COALESCE(custom_columns_data->'mosa_imported_hours'->>'regular_hours',
                custom_columns_data->'imported_hours'->>'regular_hours', '0') ~ '^[-+]?0+(\\.0+)?$'
              AND COALESCE(custom_columns_data->'mosa_imported_hours'->>'overtime_hours',
                custom_columns_data->'imported_hours'->>'overtime_hours', '0') ~ '^[-+]?0+(\\.0+)?$' THEN 'manual'
            WHEN import_source IN (#{FILE_SOURCES}, 'timecard_ocr') THEN import_source
            ELSE 'manual'
          END AS source
          FROM payroll_items
          WHERE pay_period_id IN (#{ids})
            AND (hours_worked <> 0 OR overtime_hours <> 0)
        ), counted AS (
          SELECT pay_period_id, source, COUNT(*) AS employees
          FROM hours WHERE source IS NOT NULL GROUP BY pay_period_id, source
        )
        UPDATE pay_periods AS period SET primary_hours_source = COALESCE(
          (SELECT source FROM counted WHERE pay_period_id = period.id
            ORDER BY (source = company.legacy_run_hours_source) DESC, employees DESC, source LIMIT 1),
          company.legacy_run_hours_source
        )
        FROM companies AS company
        WHERE period.id IN (#{ids}) AND company.id = period.company_id
          AND period.primary_hours_source IS NULL
          AND period.status IN ('draft', 'calculated', 'approved') AND period.voided_at IS NULL
      SQL
    end
  end

  def down
    with_batch("Roll back hours source provenance") do
      remove_column :client_operating_profiles, :intake_rules_format, if_exists: true
      remove_column :payroll_items, :hours_source_key, if_exists: true
      remove_column :pay_periods, :primary_hours_source, if_exists: true
      remove_column :companies, :legacy_run_hours_source, if_exists: true
      remove_column :companies, :primary_hours_source, if_exists: true
    end
  end

  private

  def each_batch(table, filter: "TRUE")
    last = 0
    maximum = with_batch("Bound hours source cutover") { connection.select_value("SELECT MAX(id) FROM #{table}") }.to_i
    while last < maximum
      with_batch("Backfill hours source provenance") do
        ids = connection.select_values(<<~SQL)
          SELECT id FROM #{table} WHERE id > #{last} AND id <= #{maximum} AND (#{filter})
          ORDER BY id LIMIT #{BATCH_SIZE}
        SQL
        return if ids.empty?

        yield ids.join(", ")
        last = ids.last
      end
    end
  end

  def with_batch(reason)
    connection.transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      TenantScope.as_system(reason: reason) { yield }
    end
  end
end
