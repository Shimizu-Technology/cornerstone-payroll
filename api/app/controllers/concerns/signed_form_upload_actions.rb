# frozen_string_literal: true

module SignedFormUploadActions
  extend ActiveSupport::Concern

  class ScanCopyReasonInvalid < StandardError; end

  PAPER_RETENTION_NOTICE = "Uploaded scans are supplemental copies only. The employer must keep the original signed paper form per IRS/DRT and USCIS retention rules.".freeze

  included do
    include ClientDocumentUploadRateLimit

    before_action :set_private_no_store_headers
    before_action :load_upload_employee!
  end

  def index
    return render_module_off unless ModuleSwitch.on?(current_company, EmployeeSignedFormUpload::SWITCH_KEY)

    requested_kind = params[:form_kind].presence&.to_s&.strip&.downcase
    if requested_kind
      unless EmployeeSignedFormUpload::FORM_KINDS.include?(requested_kind)
        return render json: { error: "Unsupported form kind" }, status: :unprocessable_entity
      end
      return render_i9_forbidden if requested_kind == "i9" && !i9_access_allowed?
      return render_module_off unless form_switch_open?(requested_kind)

      allowed_kinds = [ requested_kind ]
    else
      allowed_kinds = visible_form_kinds
      return render_module_off if allowed_kinds.empty?
    end

    uploads = EmployeeSignedFormUpload
      .where(company_id: current_company_id, employee_id: @upload_employee.id, form_kind: allowed_kinds)
      .includes(:uploaded_by, :employee_w4_election, :employee_i9_record)
      .recent_first
      .to_a
    hidden = quarantined_w9_upload_ids
    uploads.reject! { |item| hidden.include?(item.id) } if hidden.any?
    # Only uploads recorded as scannable have a scan state row to load.
    scannable = uploads.reject { |item| item.scan_status == "not_scanned" }
    ActiveRecord::Associations::Preloader.new(records: scannable, associations: :scan_state).call if scannable.any?

    replaced_by = {}
    uploads.each do |item|
      next if item.replaces_upload_id.blank?

      replaced_by[item.replaces_upload_id] ||= item.id
    end

    can_download = requested_kind == "i9" ? i9_access_allowed? : can_download_w4?
    can_upload = if Current.view_as_grant || (client_audience? && current_user.client_viewer?)
      false
    elsif requested_kind == "i9"
      i9_access_allowed?
    else
      true
    end

    skip_default_audit_log!
    render json: {
      data: uploads.map { |upload| serialize_upload(upload, replaced_by_id: replaced_by[upload.id]) },
      meta: {
        can_upload: can_upload,
        can_download: can_download,
        paper_retention_notice: PAPER_RETENTION_NOTICE
      }
    }
  end

  def create
    return render_module_off unless ModuleSwitch.on?(current_company, EmployeeSignedFormUpload::SWITCH_KEY)
    if Current.view_as_grant
      return render json: { error: "Uploads are not allowed in View as mode." }, status: :forbidden
    end
    return if client_audience? && refuse_impersonated_client_form_write!

    attrs = upload_params
    form_kind = attrs[:form_kind].to_s.strip.downcase
    if form_kind == "w9"
      path = "/#{controller_path.delete_suffix('/employee_signed_form_uploads')}/employees/#{@upload_employee.id}/w9/paper_upload"
      return render json: { error: "Upload a paper W-9 through the contractor's W-9 section.", paper_upload_path: path },
        status: :unprocessable_entity
    end
    unless EmployeeSignedFormUpload::FORM_KINDS.include?(form_kind)
      return render json: { error: "Unsupported form kind", details: { form_kind: [ "Unsupported form kind" ] } }, status: :unprocessable_entity
    end
    return render_i9_forbidden if form_kind == "i9" && !i9_access_allowed?
    return render_module_off unless form_switch_open?(form_kind)

    upload = SignedFormUploadService.new(
      company: current_company,
      employee: @upload_employee,
      actor: current_user,
      form_kind: form_kind,
      file: attrs[:file],
      received_on: attrs[:received_on],
      legibility_confirmed: attrs[:legibility_confirmed],
      employee_w4_election_id: attrs[:employee_w4_election_id],
      employee_change_request_id: attrs[:employee_change_request_id],
      employee_i9_record_id: attrs[:employee_i9_record_id],
      replaces_upload_id: attrs[:replaces_upload_id],
      form_year: attrs[:form_year],
      notes: attrs[:notes],
      extra_required_switches: extra_required_switches_for(form_kind),
      ip_address: request.remote_ip,
      user_agent: request.user_agent
    ).call! { revalidate_upload_write_access! }

    skip_default_audit_log!
    render json: { data: serialize_upload(upload, replaced_by_id: nil) }, status: :created
  rescue ModuleSwitch::Off => error
    render json: { error: error.message, code: "module_switched_off" }, status: :not_found
  rescue SignedFormUploadService::DuplicateUploadError => error
    render json: {
      error: error.message,
      code: "duplicate_upload",
      details: { error.field => [ error.message ] }
    }, status: :conflict
  rescue SignedFormUploadService::TargetNotFoundError => error
    render json: { error: error.message }, status: :not_found
  rescue SignedFormUploadService::Error => error
    render json: { error: error.message, details: { error.field => [ error.message ] } }, status: :unprocessable_entity
  rescue ActiveRecord::RecordInvalid => error
    render json: { error: "Validation failed", details: error.record.errors.messages }, status: :unprocessable_entity
  rescue R2StorageService::ConfigurationError, R2StorageService::UploadError => error
    render json: { error: error.message }, status: :service_unavailable
  end

  def download
    return render_module_off unless ModuleSwitch.on?(current_company, EmployeeSignedFormUpload::SWITCH_KEY)

    upload = EmployeeSignedFormUpload
      .where(company_id: current_company_id, employee_id: @upload_employee.id)
      .find_by(id: params[:id])
    return render json: { error: "Signed form upload not found" }, status: :not_found unless upload

    return render_i9_forbidden if upload.form_kind == "i9" && !i9_access_allowed?
    return render_module_off unless form_switch_open?(upload.form_kind)
    return render_quarantined_scan if quarantined_w9_upload_ids.include?(upload.id)
    if client_audience? && current_user.client_viewer?
      return render json: { error: "View-only users cannot download raw signed form scans.", code: "client_view_only" }, status: :forbidden
    end
    if client_audience? && (denial = client_scan_copy_denial(upload))
      return render json: { error: ClientManagerPolicy.refusal_message(denial), code: "client_manager_#{denial}" },
        status: :forbidden
    end
    full_copy_reason = nil
    if client_audience? && client_scan_full_copy?(upload)
      begin
        full_copy_reason = EmployeeTaxIdHistory.full_copy_reason!(current_user, scan_full_copy_reason_param, ScanCopyReasonInvalid)
      rescue ScanCopyReasonInvalid => error
        code = scan_full_copy_reason_param.to_s.strip.empty? ? "full_copy_reason_required" : "full_copy_reason_invalid"
        return render json: { error: error.message, code: code }, status: :unprocessable_content
      end
      require_direct_second_factor_verification!(
        impersonation_error: "Exit Sign in as before opening a full copy.",
        enrollment_message: "Set up two-step sign-in on your own account before opening a full copy."
      )
      return if performed?
    end

    result = SignedFormUploadDownloadService.new(upload: upload).fetch_verified_bytes!
    unless ModuleSwitch.on?(current_company, EmployeeSignedFormUpload::SWITCH_KEY) && form_switch_open?(upload.form_kind)
      return render_module_off
    end
    if client_audience? && (denial = client_scan_copy_denial(upload))
      return render json: { error: ClientManagerPolicy.refusal_message(denial), code: "client_manager_#{denial}" },
        status: :forbidden
    end
    if client_audience? && full_copy_reason.nil? && client_scan_full_copy?(upload)
      return render json: { error: "Give a reason for opening the full copy.", code: "full_copy_reason_required" },
        status: :unprocessable_content
    end
    return render_quarantined_scan if quarantined_w9_upload_ids.include?(upload.id)

    AuditLog.record!(
      user: current_user,
      company_id: current_company_id,
      organization_id: current_company.organization_id,
      action: "signed_form_upload#download",
      record_type: "EmployeeSignedFormUpload",
      record_id: upload.id,
      event_category: "compliance",
      ip_address: request.remote_ip,
      user_agent: request.user_agent,
      metadata: {
        form_kind: upload.form_kind,
        employee_id: @upload_employee.id,
        sha256: upload.sha256,
        audience: client_audience? ? "client" : "staff",
        **({ full_copy_reason: full_copy_reason } if full_copy_reason).to_h,
        purpose: upload.form_kind == "i9" ? "i9_verification" : "#{upload.form_kind}_review"
      }
    )
    skip_default_audit_log!

    send_data result.bytes,
      filename: result.filename,
      type: result.content_type,
      disposition: "attachment"
  rescue ClientDocumentScanner::Blocked => error
    render json: { error: error.message }, status: :unprocessable_entity
  rescue SignedFormUploadDownloadService::IntegrityError => error
    render json: { error: error.message }, status: :service_unavailable
  end

  private

  # A client's raw W-4 or W-9 scan, once the form gate is open, is a full copy:
  # spec v5 §2 ("Open a full W-4 or W-9 copy": reason, second sign-in step,
  # audited) applies.
  def client_scan_full_copy?(upload)
    %w[w4 w9].include?(upload.form_kind) && ClientManagerPolicy.scan_copy_gate_open?(current_company)
  end

  # The manager's full-copy reason, read only from a POST body (the client
  # route accepts POST for this), so proxy and CDN logs never see it. A reason
  # in a query string counts as missing.
  def scan_full_copy_reason_param
    return unless request.post?

    reason = request.request_parameters["reason"]
    reason if reason.is_a?(String)
  end

  # A client's raw W-4 or W-9 scan (ClientManagerPolicy.scan_copy_denial).
  def client_scan_copy_denial(upload)
    return unless %w[w4 w9].include?(upload.form_kind)

    ClientManagerPolicy.scan_copy_denial(current_user, current_company)
  end

  def set_private_no_store_headers
    response.headers["Cache-Control"] = "private, no-store"
    response.headers["Pragma"] = "no-cache"
    response.headers["X-Content-Type-Options"] = "nosniff"
  end

  def load_upload_employee!
    @upload_employee = Employee.where(company_id: current_company_id).find_by(id: params[:employee_id])
    return if @upload_employee

    render json: { error: "Employee not found" }, status: :not_found
  end

  def upload_params
    source = params[:signed_form_upload].is_a?(ActionController::Parameters) ? params.require(:signed_form_upload) : params
    source.permit(
      :form_kind,
      :file,
      :received_on,
      :legibility_confirmed,
      :employee_w4_election_id,
      :employee_change_request_id,
      :employee_i9_record_id,
      :replaces_upload_id,
      :form_year,
      :notes
    )
  end

  def form_switch_open?(form_kind)
    key = EmployeeSignedFormUpload::FORM_SWITCH_KEYS[form_kind]
    return false unless key.present? && ModuleSwitch.on?(current_company, key)

    extra_required_switches_for(form_kind).all? { |extra_key| ModuleSwitch.on?(current_company, extra_key) }
  end

  def extra_required_switches_for(form_kind)
    return %w[hr.w4_summary hr.checklists.client_view] if client_audience? && form_kind == "w4"

    []
  end

  def visible_form_kinds
    kinds = []
    kinds << "w4" if form_switch_open?("w4")
    kinds << "w9" if form_switch_open?("w9")
    kinds << "i9" if !client_audience? && form_switch_open?("i9") && i9_access_allowed?
    kinds
  end

  def render_module_off
    render json: { error: "Signed paper form uploads are not enabled for this company", code: "module_switched_off" }, status: :not_found
  end

  def render_i9_forbidden
    render json: {
      error: "Form I-9 scans are restricted to roles with an explicit I-9 verification need (8 CFR 274a.2(b)(4)).",
      code: "i9_verification_role_required"
    }, status: :forbidden
  end

  # W-4 and W-9 scans. A client login also needs the full-copy rules once the
  # form gate is open (ClientManagerPolicy.scan_copy_denial).
  def can_download_w4?
    return true unless client_audience?
    return false if current_user.client_viewer?
    return @client_scan_copy_allowed if defined?(@client_scan_copy_allowed)

    @client_scan_copy_allowed = ClientManagerPolicy.scan_copy_denial(current_user, current_company).nil?
  end

  def serialize_upload(upload, replaced_by_id:)
    uploader_name = if client_audience?
      upload.uploaded_by&.client? ? upload.uploaded_by.name : current_company.payroll_firm_name.upcase_first
    else
      upload.uploaded_by&.name
    end
    viewer = client_audience? && current_user.client_viewer?

    {
      id: upload.id,
      form_kind: upload.form_kind,
      employee_id: upload.employee_id,
      employee_w4_election_id: upload.employee_w4_election_id,
      employee_change_request_id: upload.employee_change_request_id,
      employee_i9_record_id: upload.employee_i9_record_id,
      replaces_upload_id: upload.replaces_upload_id,
      replaced_by_upload_id: replaced_by_id,
      received_on: upload.received_on.iso8601,
      form_year: upload.form_year,
      legibility_confirmed_at: upload.legibility_confirmed_at.iso8601,
      original_filename: upload.original_filename,
      content_type: upload.content_type,
      byte_size: upload.byte_size,
      sha256: upload.sha256,
      scan_status: upload.upload_scan_status,
      notes: viewer ? nil : upload.notes,
      uploaded_by_name: uploader_name,
      election_effective_on: upload.employee_w4_election&.effective_on&.iso8601,
      election_source: upload.employee_w4_election&.source,
      linked_to_legacy_source: upload.linked_to_legacy_source?,
      can_download: upload.form_kind == "i9" ? i9_access_allowed? : can_download_w4?,
      retention_guidance: upload.retention_guidance,
      created_at: upload.created_at.iso8601
    }
  end

  # A paper W-9 whose review was quarantined (onboarding spec v5 §8.4). Scans
  # are append-only, so the review's status decides, read fresh each time.
  def quarantined_w9_upload_ids
    ActiveRecord::Base.uncached do
      EmployeeW9Submission.where(company_id: current_company_id, employee_id: @upload_employee.id)
        .where.not(signed_form_upload_id: nil)
        .where(id: EmployeeW9ReviewRequest.quarantined.where(company_id: current_company_id).select(:employee_w9_submission_id))
        .pluck(:signed_form_upload_id).to_set
    end
  end

  def render_quarantined_scan
    render json: { error: W9EvidenceCopy::QUARANTINED, code: "w9_quarantined" }, status: :not_found
  end
end
