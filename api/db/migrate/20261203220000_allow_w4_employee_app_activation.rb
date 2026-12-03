# frozen_string_literal: true

class AllowW4EmployeeAppActivation < ActiveRecord::Migration[8.1]
  CONSTRAINT = "employee_app_activations_part_check"
  W4_PART = "employee_portal.features.w4_requests"
  PREVIOUS_PARTS = %w[
    employee_portal_enabled subdomain_enabled employee_portal.features.stubs employee_portal.features.tax_forms
    employee_portal.features.profile_requests employee_portal.features.delivery_consent
  ].freeze

  def up
    TenantScope.as_system(reason: "Allow self-service W-4 activation history") do
      replace_part_check(PREVIOUS_PARTS + [ W4_PART ], validate: false)
    end
  end

  def down
    TenantScope.as_system(reason: "Check whether W-4 activation history allows a schema rollback") do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "SET LOCAL row_security = off"
      execute "LOCK TABLE employee_app_activations IN ACCESS EXCLUSIVE MODE"
      if connection.select_value("SELECT EXISTS (SELECT 1 FROM employee_app_activations WHERE part = #{connection.quote(W4_PART)})")
        raise ActiveRecord::IrreversibleMigration, "W-4 activation history must be retained. Turn off W-4 signing to roll it back."
      end

      replace_part_check(PREVIOUS_PARTS, validate: true)
    end
  end

  private

  def replace_part_check(parts, validate:)
    execute "SET LOCAL lock_timeout = '5s'"
    remove_check_constraint :employee_app_activations, name: CONSTRAINT
    add_check_constraint :employee_app_activations, "part IN (#{parts.map { |part| connection.quote(part) }.join(', ')})",
      name: CONSTRAINT, validate: validate
  end
end
