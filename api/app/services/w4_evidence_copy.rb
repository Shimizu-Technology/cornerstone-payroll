# frozen_string_literal: true

class W4EvidenceCopy
  class AccessDenied < StandardError; end
  class Unavailable < StandardError; end
  class Invalid < StandardError; end

  MAX_PDF_BYTES = 10.megabytes

  def initialize(request:, actor:)
    @request = request
    @actor = actor
  end

  def masked!
    authorize!(:payroll_operations)
    if signature
      bytes = R2StorageService.new.download_with_limit(signature.pdf_storage_key, max_bytes: MAX_PDF_BYTES)
      unless bytes && Digest::SHA256.hexdigest(bytes) == signature.pdf_sha256
        raise Unavailable, "The signed W-4 copy could not be verified."
      end
    else
      bytes = W4OfficialPdf.new(form_year: request.proposed_changes.fetch("w4_form_version"),
        entries: request.original_values.fetch("paper_identity", {}).merge(request.proposed_changes),
        signed_on: request.proposed_changes.fetch("w4_signed_on")).generate
    end
    audit!("masked_copy")
    bytes
  rescue R2StorageService::DownloadError
    raise Unavailable, "The signed W-4 copy is unavailable."
  end

  def agency!(reason: nil)
    authorize!(:manage_client_configuration)
    raise Unavailable, "For a paper W-4, use the employer's signed original." unless signature

    EmployeeTaxIdHistory.with_audited_agency_ssn(request, actor: actor, reason: reason) do |ssn|
      W4OfficialPdf.new(form_year: signature.form_year, entries: signature.payload,
        signed_on: signature.received_on, typed_name: signature.typed_name,
        agency: { employee: signature.employee, ssn: ssn, signature: signature }).generate
    end
  end

  private

  attr_reader :request, :actor

  def signature = request.employee_w4_signature

  # Staff by capability. A client manager opens the masked copy with W-4
  # review allowed, and the full copy with full copies allowed
  # (ClientManagerPolicy, which also refuses View As and Sign in as).
  def authorize!(capability)
    raise ModuleSwitch::Off, "This module is off" unless ModuleSwitch.on?(request.company, W4PaperEntryService::KEY)
    return if actor&.payroll_access_allowed? && actor.can_access_company?(request.company_id) &&
      StaffRolePolicy.allowed?(actor, capability, company: request.company) &&
      (capability != :manage_client_configuration || Current.view_as_grant.nil?)
    return if request.w4? && ClientManagerPolicy.allowed?(actor, CLIENT_ACTIONS.fetch(capability), company: request.company)

    raise AccessDenied, "You do not have access to this W-4 copy."
  end

  CLIENT_ACTIONS = { payroll_operations: :review_w4, manage_client_configuration: :full_form_copy }.freeze

  def audit!(copy)
    AuditLog.record!(user: actor, company_id: request.company_id, action: "employee_w4##{copy}",
      record_type: "EmployeeChangeRequest", record_id: request.id, event_category: "compliance",
      metadata: { employee_id: request.employee_id, signature_id: signature&.id }.compact)
  end
end
