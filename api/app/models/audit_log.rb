# frozen_string_literal: true

class AuditLog < ApplicationRecord
  belongs_to :user, optional: true
  belongs_to :company, optional: true
  belongs_to :organization, optional: true
  belongs_to :real_user, class_name: "User", optional: true

  # What a person or a shared tablet does. These entries always say from where.
  PERSON_ACTOR_TYPES = %w[staff_user client_user employee operator kiosk].freeze
  # metadata keys filled in here: who started background work, and how an entry
  # with no web request behind it came to be written.
  STARTED_BY_KEY = "started_by"
  WRITTEN_FROM_KEY = "written_from"
  COLLECTED_KEYS = %w[record_changes record_changes_left_out recalculated started_by written_from].freeze

  before_validation :derive_actor, :attribute_clerk_sign_in_as, on: :create
  before_create :record_where_from, :carry_record_changes, :mark_practice_session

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
    # An entry about a client is filed under that client's own firm, whoever
    # acted: a platform admin's own firm never sees another firm's history.
    organization_id = (firm_of(company_id) if company_id) || organization_id || Current.organization_id || user&.organization_id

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

  # The firm a client belongs to, looked up once per web request.
  def self.firm_of(company_id)
    return Company.where(id: company_id).pick(:organization_id) if Current.request_id.blank?

    firms = Current.client_firms ||= {}
    firms[company_id.to_i] ||= Company.where(id: company_id).pick(:organization_id)
  end

  private

  # The address, device and request id, however the entry is created. A caller
  # that names its own address keeps it.
  def record_where_from
    return if ip_address.present? || request_id.present? && Current.request_id.blank?

    if Current.request_id.present?
      self.ip_address = Current.ip_address
      self.user_agent ||= Current.user_agent
      self.request_id ||= Current.request_id
    elsif (origin = Current.audit_origin)
      # Nothing about a taxpayer reaches this log.
      return if origin.dig("started_by", "type") == "tax_client"

      self.ip_address = origin["ip_address"]
      self.user_agent ||= origin["user_agent"]
      add_metadata(STARTED_BY_KEY => AuditRequestOrigin.starter(origin))
    elsif Current.background_job
      add_metadata(WRITTEN_FROM_KEY => "background_job")
    elsif PERSON_ACTOR_TYPES.include?(actor_type)
      add_metadata(WRITTEN_FROM_KEY => "operator")
    end
  end

  # What this request changed since its last entry. A problem here never costs
  # the person their save: the entry is written without the details.
  def carry_record_changes
    return unless (changes = Current.audit_changes)

    firm_id = company_id ? self.class.firm_of(company_id) : organization_id
    return if organization_id && organization_id != firm_id

    details, taken = changes.take(company_id: company_id, organization_id: firm_id)
    changes.give_back_on_rollback(self.class.current_transaction, taken)
    add_metadata(details) if details.any?
  rescue StandardError => error
    AuditLogFailure.report(error, doing: "Adding changes to an activity log entry", action: action)
  end

  # Every entry a practice session or a job it started writes, however it is
  # created, names the session and the super admin behind it.
  def mark_practice_session
    return unless (practice = PracticeSession.running)

    self.practice_session_id = practice["id"]
    self.real_user_id = practice["staff_user_id"]
  end

  def add_metadata(details)
    self.metadata = (metadata.is_a?(Hash) ? metadata : { "value" => metadata }.compact).merge(details)
  end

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
