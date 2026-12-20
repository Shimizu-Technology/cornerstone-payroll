# frozen_string_literal: true

module EmployeeW9Actions
  extend ActiveSupport::Concern

  included do
    before_action :set_private_headers!
    before_action :require_digital_w9!
    before_action :load_w9_contractor!

    rescue_from W9InviteService::Error, SignedFormUploadService::Error do |error|
      render json: { error: error.message, code: error.try(:code), details: { error.field => [ error.message ] } }.compact, status: :unprocessable_entity
    end

    rescue_from ModuleSwitch::Off do |error|
      render json: { error: error.message, code: "module_switched_off" }, status: :not_found
    end

    rescue_from W9InviteService::AccessDenied do |error|
      render json: { error: error.message }, status: :forbidden
    end

    rescue_from W9InviteService::GateBlocked do |error|
      render json: { error: error.message, code: error.code || "w9_ceremony_not_approved" }, status: :service_unavailable
    end

    rescue_from SignedFormUploadService::DuplicateUploadError do |error|
      render json: { error: error.message, code: "duplicate_upload", details: { error.field => [ error.message ] } }, status: :conflict
    end

    rescue_from SignedFormUploadService::TargetNotFoundError do |error|
      render json: { error: error.message }, status: :not_found
    end

    rescue_from R2StorageService::ConfigurationError, R2StorageService::UploadError do |error|
      render json: { error: error.message }, status: :service_unavailable
    end
  end

  def show
    ceremony = W9CeremonyVersion.ensure_draft!
    invites = EmployeeW9Invite.where(company_id: current_company_id, employee_id: @contractor.id).recent_first.limit(5)
    quarantined = EmployeeW9ReviewRequest.quarantined.where(company_id: current_company_id, employee_id: @contractor.id)
    submissions = EmployeeW9Submission
      .where(company_id: current_company_id, employee_id: @contractor.id)
      .where.not(id: quarantined.select(:employee_w9_submission_id))
      .includes(:review_request, :signed_form_upload)
      .recent_first
      .limit(10)
    uploads_enabled = ModuleSwitch.on?(current_company, EmployeeSignedFormUpload::SWITCH_KEY)
    read_only = Current.view_as_grant.present? || (client_audience? && current_user.client_viewer?)
    blocked_invite = EmployeeW9Invite.blocking_delivery_for(
      company_id: current_company_id,
      employee_id: @contractor.id,
      email: @contractor.email
    )

    skip_default_audit_log!
    render json: {
      data: onboarding_w9_details(quarantined, read_only: read_only).merge(
        employee_id: @contractor.id,
        w9_on_file: @contractor.w9_on_file?,
        recipient_email_default: @contractor.email,
        delivery_blocked: blocked_invite.present?,
        delivery_blocked_status: blocked_invite&.delivery_status,
        delivery_blocked_at: blocked_invite&.delivery_status_at&.utc&.iso8601,
        paper_uploads_enabled: uploads_enabled,
        can_invite: !read_only && ceremony.usable_for_company?(current_company) && blocked_invite.nil?,
        ceremony_gate_blocked: !ceremony.usable_for_company?(current_company),
        can_upload_paper: !read_only && uploads_enabled && !@contractor.w9_intake_closed?,
        can_download_paper: can_download_paper_scan?,
        paper_retention_notice: SignedFormUploadActions::PAPER_RETENTION_NOTICE,
        invites: invites.map { |invite| serialize_invite(invite) },
        submissions: submissions.map { |sub| serialize_submission(sub) }
      )
    }
  end

  def create_invite
    return if client_audience? && refuse_impersonated_client_form_write!
    if Current.view_as_grant || (client_audience? && current_user.client_viewer?)
      return render json: { error: "You do not have permission to send Digital W-9 invites." }, status: :forbidden
    end

    result = W9InviteService.create!(
      company: current_company,
      employee: @contractor,
      actor: current_user,
      recipient_email: params[:recipient_email],
      email_binding_confirmed: params[:email_binding_confirmed],
      ip_address: request.remote_ip,
      user_agent: request.user_agent
    ) { revalidate_w9_write_access! }

    skip_default_audit_log!
    payload = serialize_invite(result.invite)
    payload[:delivery_status] = result.delivery_status if result.invite.delivery_status == "unknown" && result.delivery_status.present?
    payload[:invite_url] = W9Notifications::InviteEmail.invite_url(result.raw_token) if current_company.demo?
    render json: { data: payload }, status: :created
  end

  def paper_upload
    return if client_audience? && refuse_impersonated_client_form_write!
    if Current.view_as_grant || (client_audience? && current_user.client_viewer?)
      return render json: { error: "You do not have permission to upload signed paper W-9 forms." }, status: :forbidden
    end
    unless ModuleSwitch.on?(current_company, EmployeeSignedFormUpload::SWITCH_KEY)
      raise ModuleSwitch::Off, "Signed paper form uploads are not enabled for this company"
    end

    result = W9PaperUploadService.new(
      company: current_company,
      employee: @contractor,
      actor: current_user,
      file: params[:file],
      received_on: params[:received_on],
      legibility_confirmed: params[:legibility_confirmed],
      replaces_upload_id: params[:replaces_upload_id],
      notes: params[:notes],
      ip_address: request.remote_ip,
      user_agent: request.user_agent
    ).call! { revalidate_w9_write_access! }

    skip_default_audit_log!
    render json: {
      data: {
        upload_id: result.upload.id,
        submission: serialize_submission(result.submission),
        review_request_id: result.review_request.id
      }
    }, status: :created
  end

  private

  # Same rule as the scan download itself (SignedFormUploadActions#can_download_w4?):
  # a client viewer never, and a client manager only while the full-copy rules
  # allow it once the form gate is open (ClientManagerPolicy.scan_copy_denial).
  def can_download_paper_scan?
    return true unless client_audience?
    return false if current_user.client_viewer?

    ClientManagerPolicy.scan_copy_denial(current_user, current_company).nil?
  end

  def set_private_headers!
    response.headers["Cache-Control"] = "private, no-store"
    response.headers["X-Content-Type-Options"] = "nosniff"
  end

  def require_digital_w9!
    raise ModuleSwitch::Off, "Digital W-9 is not enabled for this company" unless ModuleSwitch.on?(current_company, W9Digital::KEY)
  end

  def load_w9_contractor!
    @contractor = Employee.where(company_id: current_company_id).find_by(id: params[:employee_id])
    return render json: { error: "Contractor not found" }, status: :not_found unless @contractor
    return if @contractor.contractor?

    render json: { error: "Digital W-9 applies only to 1099 contractors." }, status: :unprocessable_entity
  end

  # Onboarding slice 2 (spec v5 §3.1, §8.2, §8.4), only while the company's
  # hr.form_requests gate is open, so the response is unchanged otherwise.
  # A quarantined W-9 shows only that it reached the wrong person, and when.
  def onboarding_w9_details(quarantined, read_only:)
    return {} unless OnboardingFormAccess.gate_open?(current_company)

    latest_quarantine = quarantined.order(quarantined_at: :desc, id: :desc).pick(:quarantined_at)
    open_request = OnboardingFormRequest.open_requests.w9
      .where(company_id: current_company_id, employee_id: @contractor.id).order(:id).last
    permissions = if read_only
      OnboardingFormAccess::STAFF_CAPABILITIES.keys.index_with { false }
    else
      OnboardingFormAccess.permissions(current_user, current_company)
    end
    {
      onboarding: {
        permissions: permissions,
        w9_intake: @contractor.w9_intake_pending? ? {
          pending: true,
          closed_at: @contractor.w9_intake_closed_at&.utc&.iso8601,
          w9_applied: EmployeeW9ReviewRequest.where(company_id: current_company_id, employee_id: @contractor.id,
            status: "applied").exists? && @contractor.form_1099_tin.present?
        } : nil,
        open_request: open_request && OnboardingFormRequests.serialize(open_request),
        quarantined_at: latest_quarantine&.utc&.iso8601
      }
    }
  end

  def serialize_invite(invite)
    {
      id: invite.id,
      status: invite.status,
      revoke_reason: invite.revoke_reason,
      masked_email: invite.masked_email,
      email_binding_confirmed_at: invite.email_binding_confirmed_at.utc.iso8601,
      expires_at: invite.expires_at.utc.iso8601,
      completed_at: invite.completed_at&.utc&.iso8601,
      access_events_count: Array(invite.access_events).size,
      delivery_status: invite.delivery_status,
      delivery_status_at: invite.delivery_status_at&.utc&.iso8601,
      bounce_type: invite.bounce_type,
      blocks_current_email: invite.delivery_blocked? && EmployeeLinks.same_email?(invite.recipient_email, @contractor.email),
      created_at: invite.created_at.utc.iso8601
    }
  end

  def serialize_submission(sub)
    {
      id: sub.id,
      source: sub.source,
      form_revision: sub.form_revision,
      received_on: sub.received_on.iso8601,
      tin_type: sub.tin_type,
      masked_tin: sub.masked_tin,
      backup_withholding_item2_struck: sub.backup_withholding_item2_struck?,
      applied_for: sub.applied_for?,
      signed_form_upload_id: sub.signed_form_upload_id,
      original_filename: sub.signed_form_upload&.original_filename,
      review_request_id: sub.review_request&.id,
      review_status: sub.review_request&.status,
      tin_follow_up_due_on: sub.review_request&.tin_follow_up_due_on&.iso8601,
      created_at: sub.created_at.utc.iso8601
    }
  end
end
