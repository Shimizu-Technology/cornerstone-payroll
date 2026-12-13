# frozen_string_literal: true

# Workforce hours exports and activity history (#883), shared by the staff
# controllers and the company-scoped time supervisor controllers. Every
# authorization decision is made by Timekeeping::WorkforceAccess, which
# re-reads the actor, company and review groups on each request. Downloads
# are recorded in AuditLog (and so appear in the activity history). A support
# view session or Clerk impersonation can neither read nor download.
module TimekeepingWorkforceReportActions
  extend ActiveSupport::Concern

  included do
    include RecentVerification

    prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
    # After authentication (the including controller's own before_actions),
    # so the Clerk token claims are known.
    before_action :refuse_workforce_view_as!

    rescue_from ModuleSwitch::Off, with: :render_workforce_module_off
    rescue_from Timekeeping::ShiftReview::Error, with: :render_workforce_error
    rescue_from Timekeeping::WorkforceHoursExport::Error, with: :render_workforce_error
  end

  private

  def workforce_access!(review_group_id: params[:review_group_id])
    Timekeeping::WorkforceAccess.resolve!(
      company: current_company,
      actor: current_user,
      audience: timekeeping_audience,
      controller_path: controller_path,
      review_group_id: review_group_id,
      action_name: action_name
    )
  end

  def refuse_workforce_view_as!
    return false unless impersonated_session? || request.headers[ViewAsGrant::HEADER].present?

    render json: { code: "view_as_forbidden", error: "Support view and Sign in as sessions cannot read or download timekeeping hours or activity." },
      status: :forbidden
    true
  end

  def record_workforce_download!(action:, label:, summary:, metadata:)
    skip_default_audit_log!
    AuditLog.record!(
      user: current_user,
      company_id: current_company.id,
      action: action,
      record_type: "timekeeping_workforce_report",
      subject_name: label,
      event_category: "export",
      metadata: metadata.merge("summary" => summary, "audience" => timekeeping_audience.to_s)
    )
  end

  def render_workforce_module_off
    render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
  end

  def render_workforce_error(error)
    details = error.respond_to?(:details) ? error.details : {}
    render json: { code: error.code, error: error.message }.merge(details), status: error.status
  end
end
