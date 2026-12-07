# frozen_string_literal: true

require Rails.root.join("db/migrate/support/tax_audit_log_guards")

# The isolated, append-only Tax audit log (#969). It never shares a row,
# screen or scope with Payroll's AuditLog: rows are readable only under
# TenantScope.with_tax_staff (its own organization) or as_tax_system, and every
# write goes through the SECURITY DEFINER tax_audit_log_append via append!.
# Records are read-only in ActiveRecord; payroll_app has no write grant and
# the table's triggers refuse UPDATE, DELETE and TRUNCATE.
class TaxAuditLog < ApplicationRecord
  ACTOR_TYPES = %w[staff tax_client public_intake system anonymous].freeze
  EVENT_CATEGORIES = %w[read download upload export mutation security system_scope].freeze
  OUTCOMES = %w[success denied error].freeze
  REDACTED = "[REDACTED]"
  TRUNCATED = "[TRUNCATED]"
  # Metadata key segments, alone or as two adjacent segments, that never
  # belong in an audit entry. Keys are split on non-alphanumerics and
  # camelCase, so "accessToken", "api_key" and "bank_account" match while
  # "shipping", "module_key" and "account_status" don't.
  SENSITIVE_KEY_SEGMENTS = %w[
    password passwd passphrase secret token apikey accesskey privatekey secretkey authorization cookie
    session otp totp pin ssn tin itin ein credential credentials signature ciphertext encrypted
    bankaccount accountnumber routingnumber
  ].to_set.freeze
  METADATA_DEPTH = 5
  METADATA_STRING_LIMIT = 1_000
  METADATA_ENTRY_LIMIT = 50
  # Column => maximum length, applied before the write so an oversized value
  # never fails an audit entry.
  LIMITS = {
    actor_label: 200, action: 200, resource_type: 100, resource_id: 200, reason: 2_000,
    ip_address: 100, user_agent: 500, request_id: 200, legacy_source_id: 200,
    legacy_actor_name: 200, legacy_actor_email: 320
  }.freeze
  APPEND_SQL = <<~SQL.squish.freeze
    SELECT #{TaxAuditLogGuards::APPEND_NAME}(
      #{TaxAuditLogGuards::APPEND_PARAMETERS.map { |name, type| "#{name} => CAST(:#{name.delete_prefix('p_')} AS #{type})" }.join(', ')}
    )
  SQL

  belongs_to :organization, optional: true
  belongs_to :actor_user, class_name: "User", optional: true

  before_create :refuse_direct_write
  before_update :refuse_direct_write
  before_destroy :refuse_direct_write

  scope :newest_first, -> { order(occurred_at: :desc, id: :desc) }

  def readonly?
    true
  end

  # Appends one entry and returns its id. occurred_at and legacy_* are accepted
  # only inside TenantScope.as_tax_system; the database raises 42501
  # otherwise, and also when organization_id isn't the active Tax scope's.
  def self.append!(organization_id:, actor_type:, event_category:, action:, outcome:, actor_user_id: nil,
                   actor_label: nil, http_status: nil, resource_type: nil, resource_id: nil, tax_client_id: nil,
                   reason: nil, ip_address: nil, user_agent: nil, request_id: nil, metadata: {}, occurred_at: nil,
                   legacy_source_id: nil, legacy_actor_name: nil, legacy_actor_email: nil)
    actor_type = actor_type.to_s
    event_category = event_category.to_s
    outcome = outcome.to_s
    raise ArgumentError, "Unknown Tax audit actor type: #{actor_type}" unless ACTOR_TYPES.include?(actor_type)
    raise ArgumentError, "Unknown Tax audit event category: #{event_category}" unless EVENT_CATEGORIES.include?(event_category)
    raise ArgumentError, "Unknown Tax audit outcome: #{outcome}" unless OUTCOMES.include?(outcome)
    raise ArgumentError, "Tax audit entries require an action" if action.blank?
    if http_status && !(http_status.is_a?(Integer) && http_status.between?(100, 599))
      raise ArgumentError, "Tax audit HTTP status must be an integer from 100 to 599"
    end

    metadata = sanitize_metadata(metadata.presence || {})
    metadata = { "value" => metadata } unless metadata.is_a?(Hash)
    values = {
      organization_id: optional_id(organization_id, "organization"), actor_type: actor_type,
      event_category: event_category, action: action, outcome: outcome,
      actor_user_id: optional_id(actor_user_id, "actor user"), actor_label: actor_label, http_status: http_status,
      resource_type: resource_type, resource_id: resource_id, tax_client_id: optional_id(tax_client_id, "tax client"),
      reason: reason, ip_address: ip_address, user_agent: user_agent, request_id: request_id,
      metadata: metadata.to_json, occurred_at: occurred_at&.to_time&.utc&.iso8601(6),
      legacy_source_id: legacy_source_id, legacy_actor_name: legacy_actor_name, legacy_actor_email: legacy_actor_email
    }
    LIMITS.each { |column, limit| values[column] = values[column]&.to_s&.strip&.truncate(limit, omission: "")&.presence }

    # A savepoint keeps a refused write from aborting the caller's transaction,
    # so the caller can still roll back or render its fail-closed response.
    transaction(requires_new: true) { Integer(connection.select_value(sanitize_sql_array([ APPEND_SQL, values ]))) }
  end

  # A JSON-safe copy of metadata with sensitive keys redacted and depth,
  # entry count and string length bounded.
  def self.sanitize_metadata(value, depth = 0)
    case value
    when Hash, ActionController::Parameters
      hash = value.respond_to?(:to_unsafe_h) ? value.to_unsafe_h : value
      return TRUNCATED if depth >= METADATA_DEPTH

      hash.first(METADATA_ENTRY_LIMIT).to_h do |key, item|
        key = key.to_s.truncate(100, omission: "")
        [ key, sensitive_key?(key) ? REDACTED : sanitize_metadata(item, depth + 1) ]
      end
    when Array
      return TRUNCATED if depth >= METADATA_DEPTH

      value.first(METADATA_ENTRY_LIMIT).map { |item| sanitize_metadata(item, depth + 1) }
    when nil, true, false, Integer then value
    when Float then value.finite? ? value : value.to_s
    when Numeric then value.to_s
    when Time, DateTime, ActiveSupport::TimeWithZone then value.utc.iso8601(6)
    when Date then value.iso8601
    else value.to_s.truncate(METADATA_STRING_LIMIT)
    end
  end

  def self.sensitive_key?(key)
    segments = key.to_s.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase.split(/[^a-z0-9]+/)
    segments.any? { |segment| SENSITIVE_KEY_SEGMENTS.include?(segment) } ||
      segments.each_cons(2).any? { |pair| SENSITIVE_KEY_SEGMENTS.include?(pair.join) }
  end

  def self.optional_id(value, label)
    return if value.nil?

    id = value.to_s
    raise ArgumentError, "Tax audit #{label} ID must be positive" unless id.match?(TenantScope::POSITIVE_ID)

    id.to_i
  end
  private_class_method :optional_id, :sensitive_key?

  private

  def refuse_direct_write
    raise ActiveRecord::ReadOnlyRecord, "Tax audit entries are written only through TaxAuditLog.append!"
  end
end
