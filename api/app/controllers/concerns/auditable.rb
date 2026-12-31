# frozen_string_literal: true

# Auto-records AuditLog entries for successful mutating requests and sensitive
# document/export reads. It is included by the admin and client base
# controllers so coverage does not depend on every controller remembering to
# opt in.
#
# Include in any admin controller to get automatic audit logging:
#
#   class EmployeesController < BaseController
#     include Auditable
#   end
#
# By default, logs :create, :update, :destroy. To add custom actions:
#
#   class PayPeriodsController < BaseController
#     include Auditable
#     audit_actions :approve, :commit, :run_payroll, :void
#   end
#
module Auditable
  extend ActiveSupport::Concern

  SAFE_METHODS = %w[GET HEAD OPTIONS].freeze
  SENSITIVE_READ_PATTERN = /(download|export|pdf|print|preview)/i
  FILTERED_PARAM_KEYS = %w[
    controller action format id authenticity_token password password_confirmation
    token access_token refresh_token secret shared_secret ssn ssn_encrypted
    routing_number account_number bank_account ciphertext file upload
  ].freeze

  included do
    class_attribute :_extra_audit_actions, default: []
    after_action :write_audit_log
  end

  class_methods do
    def audit_actions(*actions)
      self._extra_audit_actions = actions.map(&:to_s)
    end
  end

  private

  def write_audit_log
    return unless audit_worthy_request?
    return unless current_audit_actor
    # An action that wrote its own entry, or was refused, still needs this one
    # for anything it saved that no entry carries.
    unless response.successful? && !@skip_default_audit_log && !Current.domain_audit_recorded
      return record_uncarried_changes
    end

    record_type = audit_record_type
    action_label = @default_audit_action_override.presence || "#{record_type}##{action_name}"

    # A file's record names what the route asked for. A stray id in the query or
    # body, which no renderer reads, must not name something else.
    record_id = document_response? ? request.path_parameters[:id] : params[:id]

    if action_name == "create" && record_id.blank? && json_response?
      begin
        body = JSON.parse(response.body)
        record_id = extract_record_id_from_body(body)
      rescue JSON::ParserError
        # ignore
      end
    end

    response_subject = extract_response_subject
    record = audit_record_for_log
    record_id ||= response_subject&.fetch("id", nil)
    record_id ||= record&.id
    changes = audit_changes_for_log(record)
    changed_fields = if changes[:changed_fields].present?
      changes[:changed_fields]
    elsif record.present? || SAFE_METHODS.include?(request.request_method)
      []
    else
      safe_changed_fields - audit_file_purpose.keys
    end

    base_metadata = {
      http_method: request.request_method,
      path: request.path,
      changed_fields: changed_fields,
      before_values: changes[:before_values].presence,
      after_values: changes[:after_values].presence,
      redacted_fields: changes[:redacted_fields].presence,
      response_status: response.status
    }.compact

    log = AuditLog.record!(
      actor: current_audit_actor,
      organization_id: audit_company_id ? Current.user&.organization_id : audit_organization_id,
      company_id: audit_company_id,
      action: action_label,
      record_type: record_type,
      record_id: record_id,
      subject_name: AuditRecordSnapshot.subject_name(record).presence || subject_name_from(response_subject),
      metadata: base_metadata.merge(audit_file_purpose).merge(audit_pay_period_metadata).merge(audit_metadata_for_log(record)),
      ip_address: request.remote_ip,
      user_agent: request.user_agent,
      request_id: request.request_id,
      event_category: audit_event_category
    )
    offer_file_record(log)
    record_uncarried_changes
  rescue StandardError => error
    AuditLogFailure.report(error, doing: "Writing an activity log entry", action: "#{controller_path}##{action_name}")
  end

  # Saved changes no entry took: made after the action's own entry, or about
  # another client or firm. One entry per owner, filed under that owner, so
  # none describes another's records.
  def record_uncarried_changes
    changes = Current.audit_changes or return
    changes.waiting_owners.each do |company_id, organization_id|
      # An earlier one may have carried its firm's changes already.
      next unless changes.waiting_for?(company_id, organization_id)

      AuditLog.record!(
        actor: current_audit_actor, company_id: company_id, organization_id: organization_id,
        action: @default_audit_action_override.presence || "#{audit_record_type}##{action_name}",
        record_type: audit_record_type, record_id: request.path_parameters[:id],
        metadata: { http_method: request.request_method, path: request.path, response_status: response.status },
        event_category: audit_event_category
      )
    end
  end

  def audit_record_type
    controller_path.gsub("api/v1/admin/", "").gsub("api/v1/client/", "client_").gsub("api/v1/", "")
  end

  def current_audit_actor
    Current.actor
  end

  def audit_worthy_request?
    return true unless SAFE_METHODS.include?(request.request_method)
    return true if _extra_audit_actions.include?(action_name)
    return true if document_response?

    action_name.match?(SENSITIVE_READ_PATTERN)
  end

  def audit_company_id
    return nil if organization_scoped_audit_controller?

    current_company_id
  end

  # The firm whose history a firm-wide entry goes in (AuditLog.record! files a
  # client's entry under the client's firm). A platform admin can work on
  # another firm's logins and settings, and that is the other firm's history.
  def audit_organization_id
    return current_organization_id if controller_path.start_with?("api/v1/admin/invoice", "api/v1/admin/expense")

    audit_owner_organization_id || Current.user&.organization_id
  end

  # Controllers that know better say so. nil when the changes don't point to
  # one firm.
  def audit_owner_organization_id
    firm_ids = Current.audit_changes&.waiting_owners.to_a.map(&:last).uniq
    firm_ids.first if firm_ids.one?
  end

  def organization_scoped_audit_controller?
    controller_path.match?(%r{api/v1/admin/(users|organizations|company_assignments|audit_logs|invoices|invoice_|expenses|expense_)})
  end

  def audit_event_category
    if SAFE_METHODS.include?(request.request_method) && (document_response? || action_name.match?(SENSITIVE_READ_PATTERN))
      return "document_access"
    end
    return "export" if document_response? || action_name.match?(SENSITIVE_READ_PATTERN)
    return "security" if controller_path.match?(/users|organizations|company_assignments|invitations/)

    "activity"
  end

  # Why staff asked for a file: they pressed Print or Save, or only opened it.
  # The screen sends it with the request that fetches the file. Anything else
  # is ignored, and a client's own request never records one.
  def audit_file_purpose
    document_response? ? requested_file_purpose : {}
  end

  # The same, for a file recorded just before it is sent.
  def requested_file_purpose
    purpose = params[:purpose]
    audit_staff_request? && purpose.in?(PrintHistory::PURPOSES) ? { "purpose" => purpose } : {}
  end

  # Names this access record to the screen, so printing or saving the file
  # later from an open preview can be recorded against it (PrintHistoryController).
  def offer_file_record(log)
    return unless document_response? && audit_staff_request? && PrintHistory.follow_up?(log)

    response.set_header(PrintHistory::RECORD_HEADER, log.id.to_s)
  end

  def audit_staff_request?
    !controller_path.start_with?("api/v1/client/", "api/v1/employee_portal/")
  end

  def safe_changed_fields
    params.to_unsafe_h
          .reject { |key, _| FILTERED_PARAM_KEYS.include?(key.to_s) }
          .flat_map { |key, value| safe_field_names(key, value) }
          .uniq
          .sort
  end

  def audit_record_for_log
    return audit_record if respond_to?(:audit_record, true)

    nil
  end

  def audit_changes_for_log(record)
    return audit_record_changes if respond_to?(:audit_record_changes, true)

    AuditRecordSnapshot.changes_for(record)
  end

  def audit_metadata_for_log(record)
    return audit_record_metadata(record) if respond_to?(:audit_record_metadata, true)

    {}
  end

  # Tags every request made inside a pay run so the run's Activity feed can
  # find it, whatever record type the controller audits under.
  def audit_pay_period_metadata
    pay_period_id = audit_pay_period_id
    pay_period_id.present? ? { pay_period_id: pay_period_id } : {}
  end

  def audit_pay_period_id
    period = @pay_period if instance_variable_defined?(:@pay_period)
    period.id if period.is_a?(PayPeriod)
  end

  def safe_field_names(prefix, value)
    return [] if FILTERED_PARAM_KEYS.any? { |filtered| prefix.to_s.downcase.include?(filtered) }

    return [ prefix.to_s ] unless value.is_a?(Hash)

    safe_keys = value.keys.reject do |key|
      FILTERED_PARAM_KEYS.any? { |filtered| key.to_s.downcase.include?(filtered) }
    end
    return [ prefix.to_s ] if safe_keys.empty? || safe_keys.all? { |key| dynamic_request_key?(key) }

    safe_keys.flat_map do |key|
      safe_field_names("#{prefix}.#{key}", value[key])
    end
  end

  def dynamic_request_key?(key)
    key.to_s.match?(/\A(?:\d+|[0-9a-f]{8}-[0-9a-f-]{27,})\z/i)
  end

  def document_response?
    response.headers["Content-Disposition"].to_s.match?(/\b(?:attachment|inline)\b/i)
  end

  def extract_response_subject
    return nil unless json_response?

    body = JSON.parse(response.body)
    return body if body.is_a?(Hash) && body["id"].present?
    return body["data"] if body.is_a?(Hash) && body["data"].is_a?(Hash)

    body.values.find { |value| value.is_a?(Hash) && value["id"].present? } if body.is_a?(Hash)
  rescue JSON::ParserError, TypeError
    nil
  end

  # Calling response.body on a streaming response consumes its Enumerator.
  # Only JSON responses can contain a record subject for the generic audit
  # hook, so CSV/PDF/file responses must remain untouched for Rack to stream.
  def json_response?
    response.media_type.to_s.end_with?("json")
  end

  def subject_name_from(subject)
    return nil unless subject

    subject["name"] || subject["title"] || subject["email"] || subject["employee_name"] || subject["payable_to"]
  end

  def extract_record_id_from_body(payload)
    return payload["id"] if payload.is_a?(Hash) && payload["id"].present?
    return payload.dig("data", "id") if payload.is_a?(Hash) && payload.dig("data", "id").present?

    if payload.is_a?(Hash)
      nested_hash = payload.values.find { |value| value.is_a?(Hash) && value["id"].present? }
      return nested_hash["id"] if nested_hash
    end

    nil
  end

  def skip_default_audit_log!
    @skip_default_audit_log = true
  end

  def override_default_audit_action!(action)
    @default_audit_action_override = action
  end
end
