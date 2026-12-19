# frozen_string_literal: true

class W9EvidenceCopy
  class AccessDenied < StandardError; end
  class Unavailable < StandardError; end
  class Invalid < StandardError; end

  MAX_PDF_BYTES = 10.megabytes

  def initialize(review_request:, actor:, storage: R2StorageService.new)
    @review_request = review_request
    @actor = actor
    @storage = storage
  end

  def masked!
    authorize!(:payroll_operations)
    submission = load_submission!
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

  def agency!(reason: nil)
    submission = review_request.submission
    EmployeeTaxIdHistory.with_audited_w9_agency_tin(review_request, actor: actor, reason: reason) do |verified_tin|
      W9OfficialPdf.new(
        form_revision: submission.form_revision,
        payload: submission.payload,
        signed_on: submission.received_on,
        typed_name: submission.typed_name,
        signer_title: submission.signer_title,
        requester: submission.requester_text,
        agency: { submission: submission, tin: verified_tin }
      ).generate
    end
  end

  private

  attr_reader :review_request, :actor

  def load_submission!
    EmployeeW9Submission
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
    return if ClientManagerPolicy.allowed?(actor, CLIENT_ACTIONS.fetch(capability), company: company)

    raise AccessDenied, "You do not have access to this Form W-9 copy."
  end

  # A client manager opens the masked copy with W-9 review allowed and the full
  # copy with full copies allowed (ClientManagerPolicy).
  CLIENT_ACTIONS = { payroll_operations: :review_w9, manage_client_configuration: :full_form_copy }.freeze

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
