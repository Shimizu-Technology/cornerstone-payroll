# frozen_string_literal: true

# How far a phone's reported GPS accuracy may widen a site's radius at
# clock-in. Every existing policy keeps today's 100 m; a company can set
# 0 to 250 m.
class AddAccuracyAllowanceToTimekeepingLocationPolicies < ActiveRecord::Migration[8.1]
  def change
    add_column :timekeeping_location_policies, :accuracy_allowance_meters, :integer, default: 100, null: false
    add_check_constraint :timekeeping_location_policies,
      "accuracy_allowance_meters BETWEEN 0 AND 250",
      name: "timekeeping_location_policies_accuracy_allowance_check"
  end
end
