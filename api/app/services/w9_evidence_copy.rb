# frozen_string_literal: true

class W9EvidenceCopy
  class AccessDenied < StandardError; end
  class Unavailable < StandardError; end

  MAX_PDF_BYTES = 10.megabytes

  def initialize(review_request:, actor:, storage: R2StorageService.new)
    @review_request = review_request
    @actor = actor
    @storage = storage
  end

  def masked!
    authorize!(:payroll_operations)
    submission = load_submission_without_tin!
    raise Unavailable, "For a paper Form W-9, download the uploaded signed original." if submission.paper_upload?

    bytes = @storage.download_with_limit(submission.pdf_storage_key, max_bytes: MAX_PDF_BYTES)
    unless bytes && Digest::SHA256.hexdigest(bytes) == submission.pdf_sha256
      raise Unavailable, "The signed Form W-9 copy could not be verified."
    end
    audit!("masked_copy", submission)
    bytes
  rescue R2StorageService::DownloadError
    raise Unavailable, "The signed Form W-9 copy is unavailable."
  end

  # Admin-only (:manage_client_configuration, never view-as) exact-original
  # agency/payer copy. AuditLog is written BEFORE reading tin_encrypted.
  def agency!
    authorize!(:manage_client_configuration)
    submission = load_submission_without_tin!
    raise Unavailable, "For a paper Form W-9, use the employer's signed original." if submission.paper_upload?

    EmployeeW9Submission.transaction do
      audit!("agency_copy", submission)
      verified_tin = submission.read_verified_tin!
      requester = [ submission.company.name, submission.company.full_address ].compact_blank.join("\n")
      W9OfficialPdf.new(
        form_revision: submission.form_revision,
        payload: submission.payload,
        signed_on: submission.received_on,
        typed_name: submission.typed_name,
        signer_title: submission.signer_title,
        requester: requester,
        agency: { submission: submission, tin: verified_tin }
      ).generate
    end
  end

  private

  attr_reader :review_request, :actor

  def load_submission_without_tin!
    EmployeeW9Submission.without_tin
      .where(company_id: review_request.company_id)
      .includes(:company)
      .find(review_request.employee_w9_submission_id)
  end

  def authorize!(capability)
    company = review_request.company
    raise ModuleSwitch::Off, "Digital W-9 is not enabled for this company" unless ModuleSwitch.on?(company, W9Digital::KEY)
    return if actor&.payroll_access_allowed? && actor.can_access_company?(company.id) &&
      StaffRolePolicy.allowed?(actor, capability, company: company) &&
      (capability != :manage_client_configuration || Current.view_as_grant.nil?)

    raise AccessDenied, "You do not have access to this Form W-9 copy."
  end

  def audit!(copy, submission)
    AuditLog.record!(
      user: actor,
      company_id: review_request.company_id,
      organization_id: review_request.company.organization_id,
      action: "employee_w9##{copy}",
      record_type: "EmployeeW9Submission",
      record_id: submission.id,
      event_category: "compliance",
      metadata: {
        employee_id: review_request.employee_id,
        review_request_id: review_request.id,
        tin_type: submission.tin_type,
        backup_withholding_item2_struck: submission.backup_withholding_item2_struck?
      }
    )
  end
end
