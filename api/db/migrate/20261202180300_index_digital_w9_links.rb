# frozen_string_literal: true

require_relative "support/w4_concurrent_indexes"

class IndexDigitalW9Links < ActiveRecord::Migration[8.1]
  include W4ConcurrentIndexes

  disable_ddl_transaction!

  def up
    install_w4_index :employee_signed_form_uploads, :idx_signed_form_uploads_w9_unique_sha256,
      %i[company_id employee_id sha256], where: "form_kind = 'w9'"
    install_w4_index :employee_w9_submissions, :idx_w9_submissions_once_per_invite,
      :invite_id, where: "invite_id IS NOT NULL"
    install_w4_index :employee_w9_submissions, :idx_w9_submissions_once_per_upload,
      :signed_form_upload_id, where: "signed_form_upload_id IS NOT NULL"
    install_w4_index :employee_w9_review_requests, :idx_w9_review_requests_once_per_submission,
      :employee_w9_submission_id
    install_w4_index :employee_w9_review_requests, :idx_w9_review_requests_one_pending,
      :employee_id, where: "status = 'pending'"
  end

  def down
    remove_index :employee_w9_review_requests, name: :idx_w9_review_requests_one_pending, if_exists: true, algorithm: :concurrently
    remove_index :employee_w9_review_requests, name: :idx_w9_review_requests_once_per_submission, if_exists: true, algorithm: :concurrently
    remove_index :employee_w9_submissions, name: :idx_w9_submissions_once_per_upload, if_exists: true, algorithm: :concurrently
    remove_index :employee_w9_submissions, name: :idx_w9_submissions_once_per_invite, if_exists: true, algorithm: :concurrently
    remove_index :employee_signed_form_uploads, name: :idx_signed_form_uploads_w9_unique_sha256, if_exists: true, algorithm: :concurrently
  end
end
