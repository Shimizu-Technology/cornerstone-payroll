# frozen_string_literal: true

class AddWorksheet1aSchedules < ActiveRecord::Migration[8.1]
  def change
    add_column :annual_tax_configs, :withholding_source, :jsonb
    add_column :tax_brackets, :schedule_type, :string, default: "standard", null: false
    add_column :tax_brackets, :base_tax, :decimal, precision: 12, scale: 2
    add_column :tax_brackets, :excess_threshold, :decimal, precision: 12, scale: 2
    add_index :tax_brackets, [ :filing_status_config_id, :schedule_type, :bracket_order ],
              unique: true, name: "idx_tax_brackets_schedule_order_unique"
    add_check_constraint :tax_brackets,
                         "(schedule_type = 'standard' AND bracket_order BETWEEN 1 AND 1000) OR " \
                         "(schedule_type = 'step2' AND bracket_order BETWEEN 1001 AND 2000)",
                         name: "tax_brackets_schedule_order_range"
  end
end
