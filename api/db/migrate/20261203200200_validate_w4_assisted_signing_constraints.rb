# frozen_string_literal: true

class ValidateW4AssistedSigningConstraints < ActiveRecord::Migration[8.1]
  def up
    validate_check_constraint :company_module_switches, name: :company_module_switches_key_check
    validate_check_constraint :employee_w4_elections, name: :employee_w4_elections_receipt_method_check
    validate_check_constraint :w4_ceremony_versions, name: :w4_ceremony_kind_check
    validate_check_constraint :cable_connection_tickets, name: :cable_connection_tickets_session_ref_check
    validate_check_constraint :employee_w4_signatures, name: :w4_signature_auth_check

    validate_foreign_key :employee_w4_assisted_sessions, name: :fk_w4_assisted_sessions_employee
    validate_foreign_key :employee_w4_signatures, name: :fk_w4_signatures_assisted_session
    validate_foreign_key :employee_w4_signatures, name: :fk_w4_signatures_assisted_by_user
    validate_foreign_key :employee_w4_signatures, name: :fk_w4_signatures_ceremony_kind
  end

  def down
    # Constraint validation is a no-op on rollback.
  end
end
