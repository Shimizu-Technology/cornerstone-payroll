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
#   the write fails. Call it inside a mutation's transaction, so a failed
#   audit rolls the mutation back, or before send_data for a download.
# - tax_audit(category, ...) defers the entry until the action has rendered,
#   then writes it with the response status before the response leaves. If
#   that write fails the rendered body is discarded for a 503.
# - render_tax_denied(:forbidden or :not_found, ...) writes a denied entry and
#   renders the plain 403 or 404, before or inside a Tax scope. Only a failed
#   audit write turns a denial into a 503; it never becomes a 500 or a 200.
#
# Every failed write responds 503 with no taxpayer data. Inside a Tax scope
# the entry must name that scope's organization; before any scope it may name
# any organization, or none.
module TaxAuditable
  extend ActiveSupport::Concern

  class AuditWriteFailed < StandardError; end

  DENIALS = { forbidden: [ 403, "Forbidden" ], not_found: [ 404, "Not found" ] }.freeze
  UNAVAILABLE = { error: "Tax audit logging is unavailable. Try again shortly.", code: "tax_audit_unavailable" }.freeze
  # Rendered-response headers that could describe or deliver the withheld body.
  WITHHELD_HEADERS = %w[Content-Disposition Content-Transfer-Encoding Content-Length ETag Last-Modified].freeze

  included do
    around_action :write_deferred_tax_audit
    rescue_from TaxAuditable::AuditWriteFailed, with: :render_tax_audit_unavailable
  end

  private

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
    @tax_audit_pending = [ event_category, attributes ]
  end

  def render_tax_denied(status = :forbidden, event_category: "security", reason: nil, **attributes)
    code, message = DENIALS.fetch(status)
    record_tax_audit!(event_category, outcome: "denied", http_status: code, reason: reason, **attributes)
    response.headers["Cache-Control"] = "no-store"
    render json: { error: message }, status: code
  end

  def write_deferred_tax_audit
    @tax_audit_pending = nil
    yield
    return unless @tax_audit_pending

    event_category, attributes = @tax_audit_pending
    @tax_audit_pending = nil
    status = response.status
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
    user = Current.real_user || Current.user
    user if user.is_a?(User)
  end
end
