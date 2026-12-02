# frozen_string_literal: true

class IndexW4EvidenceLinks < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_index :employee_change_requests, :employee_w4_signature_id, unique: true,
      where: "employee_w4_signature_id IS NOT NULL", name: :idx_change_requests_once_per_w4_signature, algorithm: :concurrently
    add_index :employee_w4_elections, :employee_change_request_id, unique: true,
      where: "employee_change_request_id IS NOT NULL", name: :idx_w4_elections_once_per_request, algorithm: :concurrently
    add_index :employee_signed_form_uploads, %i[employee_change_request_id sha256], unique: true,
      where: "employee_change_request_id IS NOT NULL", name: :idx_signed_form_uploads_request_unique_sha256, algorithm: :concurrently
  end
end
