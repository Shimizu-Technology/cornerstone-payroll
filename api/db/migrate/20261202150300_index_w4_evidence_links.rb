# frozen_string_literal: true

require_relative "support/w4_concurrent_indexes"

class IndexW4EvidenceLinks < ActiveRecord::Migration[8.1]
  include W4ConcurrentIndexes

  disable_ddl_transaction!

  def up
    install_w4_index :employee_change_requests, :idx_change_requests_once_per_w4_signature, :employee_w4_signature_id,
      where: "employee_w4_signature_id IS NOT NULL"
    install_w4_index :employee_w4_elections, :idx_w4_elections_once_per_request, :employee_change_request_id,
      where: "employee_change_request_id IS NOT NULL"
    install_w4_index :employee_signed_form_uploads, :idx_signed_form_uploads_request_unique_sha256, %i[employee_change_request_id sha256],
      where: "employee_change_request_id IS NOT NULL"
  end

  def down
    remove_index :employee_signed_form_uploads, name: :idx_signed_form_uploads_request_unique_sha256, if_exists: true, algorithm: :concurrently
    remove_index :employee_w4_elections, name: :idx_w4_elections_once_per_request, if_exists: true, algorithm: :concurrently
    remove_index :employee_change_requests, name: :idx_change_requests_once_per_w4_signature, if_exists: true, algorithm: :concurrently
  end
end
