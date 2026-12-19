# frozen_string_literal: true

# Issue #1057: bonus and other supplemental runs choose a supplemental
# withholding method (flat rate or aggregate, Treas. Reg. 31.3402(g)-1).
# The tax-year rates live on the annual tax configuration; a draft run may
# override the company's method with a recorded reason.
class AddSupplementalWithholdingMethod < ActiveRecord::Migration[8.1]
  def change
    change_table :annual_tax_configs, bulk: true do |t|
      t.decimal :supplemental_flat_rate, precision: 6, scale: 5, default: "0.22", null: false
      t.decimal :supplemental_mandatory_rate, precision: 6, scale: 5, default: "0.37", null: false
      t.decimal :supplemental_mandatory_threshold, precision: 14, scale: 2, default: "1000000.0", null: false
    end
    add_check_constraint :annual_tax_configs,
      "supplemental_flat_rate >= 0 AND supplemental_flat_rate < 1 AND supplemental_mandatory_rate >= 0 AND " \
      "supplemental_mandatory_rate < 1 AND supplemental_mandatory_threshold > 0",
      name: "annual_tax_supplemental_rates"

    change_table :pay_periods, bulk: true do |t|
      t.string :supplemental_withholding_method
      t.text :supplemental_withholding_method_reason
      t.references :supplemental_withholding_method_set_by, foreign_key: { to_table: :users }, index: false
      t.datetime :supplemental_withholding_method_set_at
    end
    add_check_constraint :pay_periods,
      "supplemental_withholding_method IS NULL OR supplemental_withholding_method IN ('flat_rate', 'aggregate')",
      name: "pay_periods_supplemental_withholding_method_check"
    add_check_constraint :pay_periods,
      "(supplemental_withholding_method IS NULL AND supplemental_withholding_method_reason IS NULL) OR " \
      "(supplemental_withholding_method IS NOT NULL AND length(btrim(supplemental_withholding_method_reason)) > 0)",
      name: "pay_periods_supplemental_withholding_reason_check"
  end
end
