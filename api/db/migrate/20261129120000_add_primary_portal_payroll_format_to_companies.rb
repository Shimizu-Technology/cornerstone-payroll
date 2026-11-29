# frozen_string_literal: true

class AddPrimaryPortalPayrollFormatToCompanies < ActiveRecord::Migration[8.0]
  def up
    add_column :companies, :payroll_intake_primary_portal_source, :string

    # Preserve the format that the portal displayed before the explicit setting.
    execute <<~SQL
      UPDATE companies
      SET payroll_intake_primary_portal_source = (
        SELECT source
        FROM jsonb_array_elements_text(payroll_intake_source_types) WITH ORDINALITY AS sources(source, position)
        WHERE source IN ('mosa_revel', 'cornerstone_workbook')
        ORDER BY position
        LIMIT 1
      )
      WHERE payroll_intake_source_types ?| ARRAY['mosa_revel', 'cornerstone_workbook']
    SQL
  end

  def down
    remove_column :companies, :payroll_intake_primary_portal_source
  end
end
