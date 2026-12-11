# frozen_string_literal: true

require Rails.root.join("db/migrate/support/website_module_guards")

# Isolated, append-only Website audit log (#986). Rows are readable strictly
# under TenantScope.with_website_org, with_website_company, or as_website_system,
# and every write goes through SECURITY DEFINER website_audit_log_append via
# WebsiteAuditLog.append!. payroll_app has SELECT only and immutability triggers
# refuse UPDATE, DELETE, and TRUNCATE.
class WebsiteAuditLog < ApplicationRecord
  class AppendFailed < StandardError; end

  ACTOR_TYPES = %w[staff client system public anonymous].freeze
  EVENT_CATEGORIES = %w[read mutation publish teardown domain submission security system_scope].freeze
  OUTCOMES = %w[success denied error].freeze
  LIMITS = {
    actor_label: 200, action: 200, reason: 2_000, record_type: 100, record_id: 200, request_id: 200
  }.freeze
  BULK_WRITES = %i[insert insert! insert_all insert_all! upsert upsert_all update_all delete_all delete].freeze
  APPEND_SQL = <<~SQL.squish.freeze
    SELECT #{WebsiteModuleGuards::APPEND_NAME}(
      #{WebsiteModuleGuards::APPEND_PARAMETERS.map { |name, type| "#{name} => CAST(:#{name.delete_prefix('p_')} AS #{type})" }.join(', ')}
    )
  SQL

  belongs_to :organization
  belongs_to :company, optional: true
  belongs_to :actor_user, class_name: "User", optional: true

  before_create :refuse_direct_write
  before_update :refuse_direct_write
  before_destroy :refuse_direct_write

  scope :newest_first, -> { order(created_at: :desc, id: :desc) }

  module BulkWriteGuard
    BULK_WRITES.each do |name|
      define_method(name) { |*, **| raise ActiveRecord::ReadOnlyRecord, "Website audit entries are written only through WebsiteAuditLog.append!" }
    end
  end
  singleton_class.prepend(BulkWriteGuard)
  relation_delegate_class(ActiveRecord::Relation).prepend(BulkWriteGuard)

  def readonly?
    true
  end

  def delete
    refuse_direct_write
  end

  def self.append!(organization_id:, actor_type:, event_category:, action:, outcome:, company_id: nil,
                   actor_user_id: nil, actor_label: nil, reason: nil, record_type: nil, record_id: nil,
                   request_id: nil, metadata: {})
    actor_type = actor_type.to_s
    event_category = event_category.to_s
    outcome = outcome.to_s
    raise ArgumentError, "Website audit entries require an organization ID" if organization_id.nil?
    raise ArgumentError, "Unknown Website audit actor type: #{actor_type}" unless ACTOR_TYPES.include?(actor_type)
    raise ArgumentError, "Unknown Website audit event category: #{event_category}" unless EVENT_CATEGORIES.include?(event_category)
    raise ArgumentError, "Unknown Website audit outcome: #{outcome}" unless OUTCOMES.include?(outcome)
    raise ArgumentError, "Website audit entries require an action" if action.blank?

    sanitized_metadata = TaxAuditLog.sanitize_metadata(metadata.presence || {})
    sanitized_metadata = { "value" => sanitized_metadata } unless sanitized_metadata.is_a?(Hash)
    values = {
      organization_id: required_id(organization_id, "organization"),
      company_id: optional_id(company_id, "company"),
      actor_type: actor_type,
      actor_user_id: optional_id(actor_user_id, "actor user"),
      actor_label: actor_label,
      event_category: event_category,
      action: action,
      outcome: outcome,
      reason: reason,
      record_type: record_type,
      record_id: record_id,
      request_id: request_id,
      metadata: sanitized_metadata.to_json
    }
    LIMITS.each { |column, limit| values[column] = values[column]&.to_s&.strip&.truncate(limit, omission: "")&.presence }

    id = transaction(requires_new: true) { connection.select_value(sanitize_sql_array([ APPEND_SQL, values ])) }
    raise AppendFailed, "website_audit_log_append returned no id" if id.nil?

    Integer(id)
  end

  def self.required_id(value, label)
    id = value.to_s
    unless id.match?(TenantScope::POSITIVE_ID) && id.to_i <= 2**63 - 1
      raise ArgumentError, "Website audit #{label} ID must be a positive bigint"
    end

    id.to_i
  end

  def self.optional_id(value, label)
    return if value.nil?

    required_id(value, label)
  end
  private_class_method :required_id, :optional_id

  private

  def refuse_direct_write
    raise ActiveRecord::ReadOnlyRecord, "Website audit entries are written only through WebsiteAuditLog.append!"
  end
end
