# frozen_string_literal: true

class AuditLog < ApplicationRecord
  belongs_to :user, optional: true
  belongs_to :company, optional: true
  belongs_to :organization, optional: true

  before_validation :derive_actor, :attribute_clerk_sign_in_as, on: :create

  validates :actor_type, inclusion: { in: AuditActor::TYPES }
  validate :forbid_tax_client_actor
  validates :actor_name, presence: true, unless: :user

  validates :action, presence: true
  validates :event_category, presence: true

  scope :newest_first, -> { order(created_at: :desc, id: :desc) }
  scope :oldest_first, -> { order(created_at: :asc, id: :asc) }

  def readonly?
    persisted?
  end

  def display_metadata
    metadata.is_a?(Hash) ? metadata.except(ClerkSignInAs::METADATA_KEY, ClerkSignInAs::METADATA_KEY.to_sym) : metadata
  end

  def clerk_sign_in_as_snapshot
    return unless view_as_grant_id.nil? && ClerkSignInAs::PERSON_ACTOR_TYPES.include?(actor_type) && metadata.is_a?(Hash)

    snapshot = metadata[ClerkSignInAs::METADATA_KEY]
    snapshot if snapshot.is_a?(Hash)
  end

  def staff_display_metadata(staff_organization_id:)
    details = display_metadata
    snapshot = clerk_sign_in_as_snapshot
    return details unless snapshot && staff_organization_id && organization_id == staff_organization_id &&
      snapshot["organization_id"] == organization_id &&
      (snapshot["iss"] == ClerkSignInAs::DASHBOARD_ISSUER || real_user_id)

    ids = { "account_id" => snapshot["sub"], "actor_session_id" => snapshot["sid"], "session_id" => snapshot["token_sid"] }.compact
    ids.empty? ? details : details.merge(ClerkSignInAs::METADATA_KEY => ids)
  end

  def self.record!(
    actor: nil,
    user: (Current.user unless actor),
    organization_id: nil,
    company_id: Current.company_id,
    action:,
    record_type:,
    record_id: nil,
    subject_name: nil,
    metadata: {},
    ip_address: Current.ip_address,
    user_agent: Current.user_agent,
    request_id: Current.request_id,
    event_category: "activity"
  )
    if (grant = Current.view_as_grant)
      user = Current.real_user
      company_id = grant.company_id
      organization_id = Current.organization_id || user.organization_id
    end
    actor = user ? AuditActor.for_user(user) : actor || Current.actor
    current_user = Current.user
    if user.nil? && current_user && actor && %w[staff_user client_user].include?(actor.type)
      user = current_user if actor.id == current_user.id.to_s && actor.type == AuditActor.for_user(current_user).type
    elsif user.nil? && current_user && actor&.type == "employee" && actor == AuditActor.for_user(current_user)
      # An employee app login; AuditActor.employee (an Employee record, no
      # login) never matches, because its role and email differ.
      user = current_user
    end
    organization_id ||= Current.organization_id || user&.organization_id || Company.where(id: company_id).pick(:organization_id)

    if actor.nil? && Rails.env.production?
      message = "[AuditLog] Missing actor for #{action}"
      Rails.logger.warn(message)
      Rails.error.report(StandardError.new(message), handled: true, severity: :warning, context: { request_id: request_id })
      actor = AuditActor.system_job("Unknown actor")
    end

    attributes = {
      user: user,
      real_user_id: Current.real_user&.id,
      view_as_grant_id: grant&.id,
      organization_id: organization_id,
      company_id: company_id,
      action: action,
      record_type: record_type,
      record_id: record_id,
      subject_name: subject_name,
      metadata: metadata || {},
      ip_address: ip_address,
      user_agent: user_agent,
      request_id: request_id,
      event_category: event_category,
      actor_type: actor&.type,
      actor_id: actor&.id,
      actor_name: actor&.name,
      actor_email: actor&.email,
      actor_role: actor&.role
    }
    log = if grant
      ActiveRecord::Base.while_preventing_writes(false) { create!(attributes) }
    else
      create!(attributes)
    end
    # Authentication can happen before a separate domain action in the same request.
    Current.domain_audit_recorded = true unless action.start_with?("authentication#")
    log
  end

  private

  def attribute_clerk_sign_in_as
    self.metadata = display_metadata if metadata.is_a?(Hash)
    return if view_as_grant_id || !Current.clerk_sign_in_as || !ClerkSignInAs::PERSON_ACTOR_TYPES.include?(actor_type)

    # A direct create! may leave the firm out; the ids are shown only to that firm.
    self.organization_id ||= company&.organization_id || user&.organization_id
    assign_attributes(Current.clerk_sign_in_as.audit_attributes(organization_id: organization_id, metadata: metadata))
  end

  def forbid_tax_client_actor
    return unless actor_type == "tax_client"

    errors.add(:actor_type, "tax_client actors must be audited in tax_audit_logs, not audit_logs")
  end

  def derive_actor
    actor = user ? AuditActor.for_user(user) : Current.actor if actor_type.nil? || user
    return unless actor

    self.actor_type = actor.type
    self.actor_id = actor.id if user || actor_id.nil?
    self.actor_name = actor.name if user || actor_name.nil?
    self.actor_email = actor.email if user || actor_email.nil?
    self.actor_role = actor.role if user || actor_role.nil?
  end
end
