# frozen_string_literal: true

# Pay stub requests and links (#880), shared by the staff controller and the
# company-scoped supervisor controller: the open kiosk requests, one worker's
# sendable statements, a send to the address on file, an audited
# dismissal and an audited link revoke. WorkerStatements::Delivery decides
# who each actor may reach, under the same locks as the change. Nothing here
# carries pay, a PDF, a link token or an email address. A Clerk "Sign in as" or support view-as
# session is refused on every action, reads included.
module WorkerStatementActions
  extend ActiveSupport::Concern

  included do
    include RecentVerification

    rescue_from ModuleSwitch::Off, with: :render_statements_switched_off
    rescue_from Timekeeping::Kiosk::Error, with: :render_statement_error

    # Set first, so an auth or authorization refusal is uncached too.
    prepend_before_action do
      response.headers["Cache-Control"] = "private, no-store"
      response.headers["Pragma"] = "no-cache"
    end
    before_action :refuse_impersonated_session!
  end

  def index
    render json: statement_delivery.help_payload(company: current_company, actor: current_user, scope: statement_scope)
  end

  def worker
    render json: statement_delivery.worker_statements(
      company: current_company, actor: current_user, scope: statement_scope, employee_id: params[:employee_id]
    )
  end

  def deliver
    skip_default_audit_log!
    input = request.request_parameters
    render json: statement_delivery.send_for_worker!(
      company: current_company, employee_id: params[:employee_id], statement_id: input["statement_id"],
      request_id: input["request_id"], scope: statement_scope, authorize: statement_authorizer
    ), status: :created
  end

  def dismiss
    skip_default_audit_log!
    render json: statement_delivery.dismiss_request!(
      company: current_company, request_id: params[:request_id], reason: request.request_parameters["reason"],
      scope: statement_scope, authorize: statement_authorizer
    )
  end

  def revoke_link
    skip_default_audit_log!
    render json: statement_delivery.revoke_link!(
      company: current_company, link_id: params[:link_id], reason: request.request_parameters["reason"],
      scope: statement_scope, authorize: statement_authorizer
    )
  end

  private

  def statement_delivery
    @statement_delivery ||= WorkerStatements::Delivery.new
  end

  # Clerk "act" impersonation and support view-as can neither read nor send:
  # the lists name workers and pay dates, and a send mails a real person.
  def refuse_impersonated_session!
    return unless impersonated_session?

    render json: { code: "impersonated", error: "Exit Sign in as before using pay stub requests." },
      status: :forbidden
  end

  def render_statements_switched_off
    render json: { code: "module_switched_off", error: "Pay stub links are switched off for this company." }, status: :not_found
  end

  def render_statement_error(error)
    response.set_header("Retry-After", error.retry_after.to_s) if error.retry_after
    render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
  end
end
