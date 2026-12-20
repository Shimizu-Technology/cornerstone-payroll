# frozen_string_literal: true

# Shared gate for the worker separation preview and final pay rehearsal
# endpoints (p3.11). Admin-only by the base controller and the staff role
# policy; a time supervisor, an employee, a client and a View As or Clerk "act"
# session are all refused, and a company outside the gate
# (Timekeeping::FinalPayRehearsal.enabled_for?) gets a 404.
module FinalPayRehearsalAccess
  extend ActiveSupport::Concern

  included do
    include Auditable
    include RecentVerification
    prepend_before_action :prevent_caching
    before_action :refuse_impersonation
    # Before any parameter or worker lookup: a company outside the gate
    # answers 404 module_switched_off whatever was sent. The service re-checks
    # under the Company lock.
    before_action :ensure_enabled!
    rescue_from Timekeeping::FinalPayRehearsal::Error, with: :render_rehearsal_error
    rescue_from Timekeeping::FinalPayRules::UnknownKind, with: :render_rules_error
    rescue_from ActiveRecord::ReadOnlyError, with: :render_view_as_forbidden
    rescue_from ActiveRecord::RecordInvalid, with: :render_record_invalid
  end

  private

  def rehearsal_service
    Timekeeping::FinalPayRehearsal.new(company: current_company, actor: current_user,
      revalidate: ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) })
  end

  def ensure_enabled!
    return if Timekeeping::FinalPayRehearsal.enabled_for?(current_company)

    raise Timekeeping::FinalPayRehearsal::Error.new("module_switched_off",
      "Final pay rehearsal is switched off for this company.", status: :not_found)
  end

  def prevent_caching
    response.headers["Cache-Control"] = "private, no-store"
  end

  def refuse_impersonation
    render_view_as_forbidden if impersonated_session?
  end

  def render_view_as_forbidden(_error = nil)
    render json: { code: "view_as_forbidden", error: "Exit Sign in as before working with a worker's separation or final pay." },
      status: :forbidden
  end

  def render_rehearsal_error(error)
    render json: { code: error.code, error: error.message, details: error.details }, status: error.status
  end

  def render_rules_error(error)
    render json: { code: "invalid_separation", error: error.message }, status: :unprocessable_entity
  end

  def render_record_invalid(error)
    render json: { code: "invalid_rehearsal", error: error.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
  end
end
