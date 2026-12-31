# frozen_string_literal: true

# Fail-closed Tax audit logging for Tax Practice, Tax Portal and public intake
# controllers (#969). It writes only to tax_audit_logs through
# TaxAuditLog.append!, never to Payroll's AuditLog, and doesn't depend on
# CompanyRlsScoped or Payroll's Auditable, so an ActionController::API base
# that enters with_tax_staff or with_tax_portal itself can include it.
#
# Three ways to record an entry:
#
# - record_tax_audit!(category, ...) writes now and raises AuditWriteFailed if
#   the write fails. Call it inside a mutation's or upload's transaction, so a
#   failed audit rolls the change back, or before send_data for a download.
# - tax_audit(category, ...) defers a read, download or export entry until the
#   action has rendered, then writes it with the response status before the
#   response leaves. If that write fails the rendered body is discarded for a
#   503. It refuses mutation and upload, which must roll back with their audit.
# - render_tax_denied(:unauthorized, :forbidden or :not_found, ...) writes a
#   denied entry and renders the plain 401, 403 or 404, before or inside a Tax
#   scope. Only a failed
#   audit write turns a denial into a 503; it never becomes a 500 or a 200.
#
# The deferred entry is written from send_action, which runs inside every
# around_action, so it always lands inside the controller's Tax scope however
# the base class orders include TaxAuditable and its scope callback. A scope
# the action enters and leaves itself has closed by then, so a deferred
# success entry is refused (503); use record_tax_audit! inside such a scope.
#
# Every failed write responds 503 with no taxpayer data. PostgreSQL decides
# what an entry may claim: inside a Tax scope only that scope's organization
# (and portal client); before any scope only a denied or error outcome.
module TaxAuditable
  extend ActiveSupport::Concern

  class AuditWriteFailed < StandardError; end

  DENIALS = { unauthorized: [ 401, "Unauthorized" ], forbidden: [ 403, "Forbidden" ], not_found: [ 404, "Not found" ] }.freeze
  DEFERRED_CATEGORIES = %w[read download export security].freeze
  UNAVAILABLE = { error: "Tax audit logging is unavailable. Try again shortly.", code: "tax_audit_unavailable" }.freeze
  # Rendered-response headers that could describe, deliver or point at the
  # withheld body, including a signed redirect or a proxy-served file.
  WITHHELD_HEADERS = %w[
    Content-Disposition Content-Transfer-Encoding Content-Length ETag Last-Modified Location X-Sendfile X-Accel-Redirect
  ].freeze

  included do
    rescue_from TaxAuditable::AuditWriteFailed, with: :render_tax_audit_unavailable
  end

  private

  # An exception from the action reaches here before the scope callbacks
  # unwind and before any rescue_from (including a rescue_from StandardError)
  # turns it into a response, so the pending entry records the status Rails
  # maps the exception to (404 for RecordNotFound, 500 otherwise) and the
  # exception carries on to those handlers.
  def send_action(method_name, *args)
    result = super
    write_pending_tax_audit(response.status)
    record_uncarried_tax_changes
    result
  rescue AuditWriteFailed
    raise
  rescue StandardError => error
    write_pending_tax_audit(ActionDispatch::ExceptionWrapper.status_code_for_exception(error.class.name)) if @tax_audit_pending
    raise
  end

  # Changes the action saved after its own entry, or without one. They are
  # already saved, so a failure is reported (record_tax_audit!) and the
  # response stands.
  def record_uncarried_tax_changes
    changes = Current.audit_changes or return
    return if changes.waiting_company_ids(tax: true).empty? && (is_a?(Auditable) || changes.waiting_company_ids.empty?)

    record_tax_audit!("mutation", http_status: response.status, metadata: { after_action: true })
  rescue AuditWriteFailed
    nil
  end

  def record_tax_audit!(event_category, outcome: "success", **attributes)
    TaxAuditLog.append!(**tax_audit_attributes(event_category, outcome: outcome, **attributes))
  rescue AuditWriteFailed
    raise
  rescue StandardError => error
    Rails.error.report(error, handled: true, severity: :error,
      context: { event: "tax_audit_write_failed", action: attributes[:action] || tax_audit_action, request_id: request.request_id })
    raise AuditWriteFailed, "Tax audit write failed"
  end

  def tax_audit(event_category, **attributes)
    unless DEFERRED_CATEGORIES.include?(event_category.to_s)
      raise ArgumentError, "Record #{event_category} with record_tax_audit! inside its transaction so a failed audit rolls it back"
    end
    raise ArgumentError, "tax_audit was already called for this action" if @tax_audit_pending

    @tax_audit_pending = [ event_category, attributes ]
  end

  # Replaces any deferred entry, so the denial is recorded once. code: an
  # optional machine-readable refusal code for the client (never taxpayer
  # data), added to the plain body.
  def render_tax_denied(status = :forbidden, event_category: "security", reason: nil, code: nil, **attributes)
    @tax_audit_pending = nil
    http_status, message = DENIALS.fetch(status)
    record_tax_audit!(event_category, outcome: "denied", http_status: http_status, reason: reason, **attributes)
    response.headers["Cache-Control"] = "no-store"
    render json: { error: message, code: code }.compact, status: http_status
  end

  def write_pending_tax_audit(status)
    return unless @tax_audit_pending

    event_category, attributes = @tax_audit_pending
    @tax_audit_pending = nil
    outcome = if status < 400 then "success"
    elsif [ 401, 403, 404 ].include?(status) then "denied"
    else "error"
    end
    record_tax_audit!(event_category, outcome: outcome, http_status: status, **attributes)
  end

  # Replaces anything already rendered: render would raise DoubleRenderError,
  # and the withheld body must never leave.
  def render_tax_audit_unavailable
    @tax_audit_pending = nil
    WITHHELD_HEADERS.each { |header| response.headers.delete(header) }
    response.headers["Cache-Control"] = "no-store"
    self.status = :service_unavailable
    self.content_type = "application/json"
    self.response_body = UNAVAILABLE.to_json
  end

  def tax_audit_attributes(event_category, action: nil, resource: nil, organization_id: tax_audit_organization_id,
                           tax_client_id: tax_audit_tax_client_id, metadata: {}, **attributes)
    if resource
      attributes[:resource_type] ||= resource.class.name
      attributes[:resource_id] ||= resource.id
    end
    {
      organization_id: organization_id, event_category: event_category, action: action.presence || tax_audit_action,
      tax_client_id: tax_client_id, ip_address: request.remote_ip, user_agent: request.user_agent,
      request_id: request.request_id, metadata: metadata
    }.merge(tax_audit_actor).merge(attributes)
  end

  def tax_audit_action
    "#{controller_path}##{action_name}"
  end

  # Overridden by Tax base controllers once they resolve the organization or
  # client, before or after entering their scope.
  def tax_audit_organization_id
    @tax_audit_organization_id
  end

  def tax_audit_tax_client_id
    @tax_audit_tax_client_id
  end

  # The signed-in person, whatever role they're acting in; a Tax Portal base
  # returns "tax_client" and public intake "public_intake".
  def tax_audit_actor_type
    tax_audit_user ? "staff" : "anonymous"
  end

  def tax_audit_actor
    user = tax_audit_user
    { actor_type: tax_audit_actor_type, actor_user_id: user&.id }
  end

  # The real person behind a View-As session, never the user being viewed.
  def tax_audit_user
    user = Current.real_user || Current.user || (current_user if respond_to?(:current_user, true))
    user if user.is_a?(User)
  end
end
