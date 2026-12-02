# frozen_string_literal: true

require_relative "20261202150100_create_w4_review_evidence"

class ValidateW4ReviewEvidence < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    execute "SET lock_timeout = '5s'"
    CreateW4ReviewEvidence::LINK_FKS.each do |table, _, _, name|
      validate_foreign_key table, name: name
    end
    validate_check_constraint :employee_change_requests, name: CreateW4ReviewEvidence::KIND_CHECK
    validate_check_constraint :employee_change_requests, name: CreateW4ReviewEvidence::SIGNATURE_CHECK
    validate_check_constraint :employee_w4_elections, name: CreateW4ReviewEvidence::ELECTION_CHECK
    validate_check_constraint :employee_signed_form_uploads, name: CreateW4ReviewEvidence::UPLOAD_CHECK
  ensure
    execute "RESET lock_timeout"
  end

  def down
    # Expanding the constraints is independent of validating existing rows.
  end
end
