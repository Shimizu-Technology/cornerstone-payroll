# frozen_string_literal: true

class TimeTrackingSource < ApplicationRecord
  SOURCE_TYPES = %w[aire_services cornerstone_tax custom].freeze
  UUID_PATTERN = /\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i

  has_one :lock_rollout_selection, class_name: "TimeTrackingLockRolloutSelection", dependent: :restrict_with_error

  belongs_to :company
  # A demo company uses manual hours only; no external source can be registered.
  validate { errors.add(:base, Company::DEMO_UNAVAILABLE_MESSAGE) if company&.demo? }
  has_many :time_tracking_entry_allocations, dependent: :restrict_with_error
  has_many :time_tracking_legacy_identity_bindings, dependent: :restrict_with_error
  has_many :time_tracking_employee_mappings, dependent: :destroy
  has_many :time_tracking_late_hours_runs, dependent: :restrict_with_error
  has_many :time_tracking_manual_allocations, dependent: :restrict_with_error
  has_many :time_tracking_classification_reconciliations, dependent: :restrict_with_error
  has_many :aire_verified_history_rollout_receipts, dependent: :restrict_with_error
  has_many :time_tracking_imports, dependent: :destroy
  has_many :time_tracking_delegations, dependent: :destroy
  has_many :aire_payroll_calendar_periods, dependent: :restrict_with_error

  encrypts :shared_secret

  before_validation :assign_connection_uuid, on: :create
  before_validation :require_existing_payroll_history, on: :create
  before_validation :require_history_when_enabling_complete_protocol, on: :update

  validates :name, :source_type, :base_url, :shared_secret, presence: true
  validates :connection_uuid, presence: true, uniqueness: true
  validates :source_type, inclusion: { in: SOURCE_TYPES }
  validates :expected_source_instance_id, format: { with: UUID_PATTERN }, allow_nil: true
  validates :source_protocol, :source_protocol_version, :identity_verified_at, presence: true, if: :remote_identity_pinned?
  validate :history_gate_cannot_be_disabled, on: :update
  validate :authorization_origin_is_secure
  validate :producer_identity_is_immutable, on: :update
  validates :remote_source_identifier, format: { with: /\A[a-z0-9_]+\z/ }, allow_nil: true
  validate :source_capabilities_are_strings
  validate :remote_identity_fields_are_complete
  validates :name, uniqueness: { scope: :company_id }
  validates :company_id, uniqueness: { conditions: -> { where(active: true) }, message: "can only have one active time tracking source" }, if: :active?
  validate :base_url_must_be_http_url
  validate :source_type_must_not_change, on: :update

  validate :valid_lock_rollout

  validate :phone_clock_must_be_off_to_activate, if: -> { active? && (new_record? || active_changed?) }

  scope :active, -> { where(active: true) }

  def connector
    TimeTracking::Connector.new(self)
  end

  def supports?(capability)
    connector.supports?(capability)
  end

  # The original migration default is retained as immutable legacy evidence.
  # Only an unused, ungated source can append its first explicit later decision.
  def cutoff_enforcement_starts_on
    lock_rollout_selection&.starts_on || super
  end

  def historical_reconciliation_complete?
    return true unless historical_reconciliation_required?
    return false unless remote_identity_pinned?

    self.class.approved_history_receipts.where(time_tracking_source_id: id, company_id: company_id,
      source_instance_id: expected_source_instance_id).exists?
  end

  # Ids of the given sources whose history is approved, in one query.
  def self.historical_reconciliation_complete_ids(sources)
    pending = sources.select { |source| source.historical_reconciliation_required? && source.remote_identity_pinned? }
    approved = if pending.any?
      approved_history_receipts.where(time_tracking_source_id: pending.map(&:id))
        .pluck(:time_tracking_source_id, :company_id, :source_instance_id).to_set
    else
      Set.new
    end
    sources.filter_map do |source|
      source.id if !source.historical_reconciliation_required? ||
        approved.include?([ source.id, source.company_id, source.expected_source_instance_id ])
    end
  end

  def self.approved_history_receipts
    AireVerifiedHistoryRolloutReceipt.where(coverage_verified: true)
      .where("accepted_manifest_sha256 = manifest_sha256").where.not(approved_by_id: nil).where.not(release_owner: nil)
  end

  def shared_secret_configured?
    shared_secret.present?
  end

  def remote_identity_pinned?
    expected_source_instance_id.present?
  end

  def delegation_for(user)
    return unless user

    if time_tracking_delegations.loaded?
      time_tracking_delegations.find { |delegation| delegation.user_id == user.id }
    else
      time_tracking_delegations.find_by(user_id: user.id)
    end
  end

  private

  def valid_lock_rollout
    if source_type == "aire_services" && cutoff_enforcement_starts_on.blank?
      errors.add(:cutoff_enforcement_starts_on, "must be configured before publishing AIRE payroll calendars")
    elsif cutoff_enforcement_starts_on && ![ 1, 16 ].include?(cutoff_enforcement_starts_on.day)
      errors.add(:cutoff_enforcement_starts_on, "must be a semimonthly period start (1st or 16th)")
    end
    if persisted? && will_save_change_to_cutoff_enforcement_starts_on?
      errors.add(:cutoff_enforcement_starts_on, "is immutable after configuration")
    end
  end

  # One clock per company: a source can't be connected or reactivated while Phone clock is on.
  # SourceConfigurationService holds the module switch family lock around the save, so this
  # check can't race a concurrent turn-on (ModuleSwitch.with_phone_clock_family_lock).
  def phone_clock_must_be_off_to_activate
    return unless company

    # Validations run inside the save's transaction, so the lock taken here (the same order
    # ModuleSwitch.turn_on! uses: Organization, Company, the Phone clock advisory lock) is held
    # until the source row commits. Taking it again when SourceConfigurationService already holds it
    # changes nothing. The read is uncached so it sees what a turn-on committed while we waited.
    # A company that isn't saved, or has no organization, can't have Phone clock on (turning it on locks the organization).
    return unless company.persisted? && company.organization_id

    ModuleSwitch.with_phone_clock_family_lock(company) do
      phone_clock_on = ActiveRecord::Base.uncached { ModuleSwitch.on?(company, ModuleSwitch::PHONE_CLOCK_KEY) }
      errors.add(:base, ModuleSwitch::PHONE_CLOCK_SOURCE_BLOCKER) if phone_clock_on
    end
  end

  def require_existing_payroll_history
    return unless company

    if company.pay_periods.where(status: "committed", cycle: "regular", run_purpose: "regular").exists?
      self.historical_reconciliation_required = true
    end
  end

  def require_history_when_enabling_complete_protocol
    return unless source_type == "custom" && remote_source_identifier.present?

    gated_capabilities = %w[payroll_calendar_v2 finalized_batch_v2 exact_line_receipts_v2]
    newly_added = (Array(source_capabilities) & gated_capabilities) -
      (Array(source_capabilities_in_database) & gated_capabilities)
    return if newly_added.empty?

    # Only an applied batch proves this source has already processed payroll.
    # A calendar-only publication cannot exempt newly enabled batch receipts.
    return if time_tracking_imports.where(contract_version: "2.0", status: "applied").exists?
    return if newly_added == [ "payroll_calendar_v2" ] && aire_payroll_calendar_periods.exists?

    require_existing_payroll_history
  end

  def history_gate_cannot_be_disabled
    if historical_reconciliation_required_change == [ true, false ]
      errors.add(:historical_reconciliation_required, "cannot be cleared through ordinary source setup")
    end
  end

  def assign_connection_uuid
    self.connection_uuid ||= SecureRandom.uuid
  end

  def base_url_must_be_http_url
    uri = URI.parse(base_url.to_s)
    TimeTracking::DestinationPolicy.new.validate_configuration!(
      uri,
      enforce_production: Rails.env.production? && active?
    )
  rescue TimeTracking::DestinationPolicy::Error => e
    errors.add(:base_url, e.message)
  rescue URI::InvalidURIError
    errors.add(:base_url, "must be an HTTP or HTTPS URL with a host and no embedded credentials")
  end

  def producer_identity_is_immutable
    if remote_source_identifier_in_database.present? && will_save_change_to_remote_source_identifier?
      errors.add(:remote_source_identifier, "cannot change after verification")
    end
  end

  def authorization_origin_is_secure
    return if authorization_origin.blank?

    uri = URI.parse(authorization_origin)
    unless uri.scheme == "https" && uri.port == 443 && uri.host.present? && uri.userinfo.nil? && uri.query.nil? && uri.fragment.nil? && uri.path.in?([ "", "/" ])
      errors.add(:authorization_origin, "must be an HTTPS origin without a path or credentials")
    end
  rescue URI::InvalidURIError
    errors.add(:authorization_origin, "must be a valid HTTPS origin")
  end

  def source_type_must_not_change
    return unless will_save_change_to_source_type?

    errors.add(:source_type, "cannot be changed after creation")
  end

  def source_capabilities_are_strings
    values = source_capabilities
    unless values.is_a?(Array) && values.all? { |value| value.is_a?(String) && value.match?(/\A[a-z0-9_]+\z/) }
      errors.add(:source_capabilities, "must contain only capability keys")
    end
  end

  def remote_identity_fields_are_complete
    values = [ expected_source_instance_id, source_protocol, source_protocol_version, identity_verified_at ]
    return if values.all?(&:blank?) || values.all?(&:present?)

    errors.add(:base, "Remote source identity must be saved as one complete verified record")
  end
end
