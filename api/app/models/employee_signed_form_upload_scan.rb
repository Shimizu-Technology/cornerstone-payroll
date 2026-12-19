# frozen_string_literal: true

# Scan state for a signed form upload. The upload row is append-only retained
# evidence, so its scan_status column keeps the status recorded at upload and
# scanner results land here instead. A database trigger lets only scan_status
# and updated_at change, never back to not_scanned or away from infected, and
# refuses deletes.
class EmployeeSignedFormUploadScan < ApplicationRecord
  belongs_to :company
  belongs_to :employee_signed_form_upload, inverse_of: :scan_state

  validates :scan_status, inclusion: { in: EmployeeSignedFormUpload::SCAN_STATUSES }
  validates :employee_signed_form_upload_id, uniqueness: true

  before_destroy :prevent_destroy

  private

  def prevent_destroy
    errors.add(:base, "Signed form upload scan results must be retained")
    throw :abort
  end
end
