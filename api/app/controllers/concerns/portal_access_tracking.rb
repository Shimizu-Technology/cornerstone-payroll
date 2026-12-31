# frozen_string_literal: true

module PortalAccessTracking
  extend ActiveSupport::Concern

  included do
    prepend_around_action :track_portal_failure
  end

  private

  def track_portal_failure
    yield
    record_portal_failure(response.status, response.status == 403 ? "access_denied" : "request_failed") unless response.successful?
  rescue StandardError => error
    if rescue_with_handler(error)
      record_portal_failure(response.status, response.status == 403 ? "access_denied" : "request_failed") unless response.successful?
    else
      status = ActionDispatch::ExceptionWrapper.status_code_for_exception(error.class.name)
      record_portal_failure(status, status >= 500 ? "internal_error" : "request_failed")
      raise
    end
  ensure
    Current.finish_action
  end

  def record_portal_failure(status, reason)
    # Never resolve the requested resource or copy request params/error messages.
    # The failure callback can run after the request context has been reset.
    Current.set(real_user: @view_as_real_user || Current.real_user, view_as_grant: @applied_view_as_grant || Current.view_as_grant,
      clerk_sign_in_as: @clerk_sign_in_as || Current.clerk_sign_in_as) do
      TenantScope.as_system(reason: "Record portal security failure") do
        AuditLog.record!(user: @view_as_real_user || current_user, actor: AuditActor.system_job("Portal Access"), company_id: nil,
          action: "portal_access#failed", record_type: "portal_access", event_category: "security",
          metadata: { status: status, reason: reason, operation: action_name },
          ip_address: request.remote_ip, user_agent: request.user_agent, request_id: request.request_id)
      end
    end
  rescue StandardError => error
    Rails.logger.error("Portal failure audit unavailable: #{error.class.name}")
    AuditLogFailure.report(error, doing: "Writing an activity log entry", action: "portal_access#failed")
  end

  def portal_activity_response(resource)
    logs = bounded_page(PortalActivity.feed(resource))
    staff_view = current_user.staff_member?
    render json: { data: logs.map { |log| PortalActivity.serialize(log, staff_view: staff_view) }, meta: bounded_page_meta(logs) }
  end
end
