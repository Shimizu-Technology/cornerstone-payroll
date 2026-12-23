# frozen_string_literal: true

# Certified payroll CP-1.4b (docs/certified-payroll/BUILD_PLAN.md, SPEC.md
# §5.3): the Copeland Act (29 CFR Part 3) class of each deduction type, and
# the date a worker's written authorization for a deduction was put on file.
# Every existing type starts unclassified, which blocks approval only on a
# paycheck with covered certified hours (CertifiedPayroll::CopelandCheck), so
# ordinary payroll is unchanged. Both tables are already RLS-protected.
#
# The CHECKs are added NOT VALID and then validated, so adding one takes only
# a brief lock and the scan of existing rows (all of them pass: the new
# columns are at their defaults) runs under a lighter one.
class AddCopelandClassificationToDeductionTypes < ActiveRecord::Migration[8.1]
  CATEGORIES = %w[statutory permitted_3_5 dol_approved_3_6 restricted unclassified].freeze
  CHECKS = {
    "deduction_types_copeland_category_check" => "copeland_category IN (#{CATEGORIES.map { |key| "'#{key}'" }.join(', ')})",
    "deduction_types_copeland_dol_reference_check" =>
      "copeland_category <> 'dol_approved_3_6' OR (dol_approval_reference IS NOT NULL AND btrim(dol_approval_reference) <> '')",
    "deduction_types_copeland_expiry_check" =>
      "dol_approval_expires_on IS NULL OR (dol_approval_reference IS NOT NULL AND btrim(dol_approval_reference) <> '')"
  }.freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    change_table :deduction_types, bulk: true do |t|
      t.string :copeland_category, limit: 40, null: false, default: "unclassified"
      t.boolean :written_authorization_required, null: false, default: false
      t.string :dol_approval_reference, limit: 200
      t.date :dol_approval_expires_on
    end
    CHECKS.each { |name, expression| add_check_constraint :deduction_types, expression, name: name, validate: false }
    CHECKS.each_key { |name| validate_check_constraint :deduction_types, name: name }

    add_column :employee_deductions, :written_authorization_on_file_on, :date
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"

    remove_column :employee_deductions, :written_authorization_on_file_on
    CHECKS.each_key { |name| remove_check_constraint :deduction_types, name: name }
    remove_columns :deduction_types, :copeland_category, :written_authorization_required, :dol_approval_reference, :dol_approval_expires_on
  end
end
