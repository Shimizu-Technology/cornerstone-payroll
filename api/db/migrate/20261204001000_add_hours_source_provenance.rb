# frozen_string_literal: true

class AddHoursSourceProvenance < ActiveRecord::Migration[8.1]
  def up
    TenantScope.as_system(reason: "Preserve hours source defaults for pay runs open at cutover") do
      execute "SET LOCAL lock_timeout = '5s'"
      add_column :companies, :primary_hours_source, :string
      add_column :companies, :legacy_run_hours_source, :string
      add_column :pay_periods, :primary_hours_source, :string
      add_column :payroll_items, :hours_source_key, :string

      execute <<~SQL
        WITH active_aire AS (
          SELECT company_id FROM time_tracking_sources WHERE active AND source_type = 'aire_services'
        ), effective_profiles AS (
          SELECT DISTINCT ON (company_id) company_id, hours_source, intake_adapter
          FROM client_operating_profiles
          WHERE effective_on <= (CURRENT_TIMESTAMP AT TIME ZONE 'Pacific/Guam')::date
            AND (ends_on IS NULL OR ends_on >= (CURRENT_TIMESTAMP AT TIME ZONE 'Pacific/Guam')::date)
            AND reason IS DISTINCT FROM 'Backfilled from legacy company configuration'
          ORDER BY company_id, effective_on DESC, version DESC
        )
        UPDATE companies AS company SET legacy_run_hours_source = COALESCE(
          (SELECT CASE
            WHEN profile.hours_source IN ('manual', 'salaried_only') THEN profile.hours_source
            WHEN profile.hours_source = 'connected_app' AND active_aire.company_id IS NOT NULL THEN 'connected_app'
            WHEN profile.hours_source = 'intake_adapter'
              AND profile.intake_adapter IN ('spike_email', 'mosa_revel', 'cornerstone_workbook')
              AND company.payroll_intake_source_types ? profile.intake_adapter THEN profile.intake_adapter
          END FROM effective_profiles AS profile
            LEFT JOIN active_aire USING (company_id) WHERE profile.company_id = company.id),
          (SELECT 'connected_app' FROM active_aire WHERE active_aire.company_id = company.id),
          CASE WHEN company.payroll_intake_primary_portal_source IN ('mosa_revel', 'cornerstone_workbook')
            AND company.payroll_intake_source_types ? company.payroll_intake_primary_portal_source
            THEN company.payroll_intake_primary_portal_source END,
          'manual'
        )
      SQL
    end
  end

  def down
    TenantScope.as_system(reason: "Roll back hours-source provenance columns") do
      execute "SET LOCAL lock_timeout = '5s'"
      remove_column :payroll_items, :hours_source_key
      remove_column :pay_periods, :primary_hours_source
      remove_column :companies, :legacy_run_hours_source
      remove_column :companies, :primary_hours_source
    end
  end
end
