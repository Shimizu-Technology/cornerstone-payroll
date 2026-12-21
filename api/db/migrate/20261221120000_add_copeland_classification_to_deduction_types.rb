# frozen_string_literal: true

# Certified payroll CP-1.4b (docs/certified-payroll/BUILD_PLAN.md, SPEC.md
# §5.3): the Copeland Act (29 CFR Part 3) class of each deduction type, and
# the date a worker's written authorization for a deduction was put on file.
# Every existing type starts unclassified, which blocks approval only on a
# paycheck with covered certified hours (CertifiedPayroll::CopelandCheck), so
# ordinary payroll is unchanged. Both tables are already RLS-protected.
class AddCopelandClassificationToDeductionTypes < ActiveRecord::Migration[8.1]
  CATEGORIES = %w[statutory permitted_3_5 dol_approved_3_6 restricted unclassified].freeze

  def change
    change_table :deduction_types, bulk: true do |t|
      t.string :copeland_category, limit: 40, null: false, default: "unclassified"
      t.boolean :written_authorization_required, null: false, default: false
      t.string :dol_approval_reference, limit: 200
      t.date :dol_approval_expires_on
    end
    add_check_constraint :deduction_types, "copeland_category IN (#{CATEGORIES.map { |key| "'#{key}'" }.join(', ')})",
      name: "deduction_types_copeland_category_check"
    add_check_constraint :deduction_types,
      "copeland_category <> 'dol_approved_3_6' OR (dol_approval_reference IS NOT NULL AND btrim(dol_approval_reference) <> '')",
      name: "deduction_types_copeland_dol_reference_check"
    add_check_constraint :deduction_types,
      "dol_approval_expires_on IS NULL OR dol_approval_reference IS NOT NULL",
      name: "deduction_types_copeland_expiry_check"

    add_column :employee_deductions, :written_authorization_on_file_on, :date
  end
end
