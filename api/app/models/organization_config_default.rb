# frozen_string_literal: true

# One effective-dated version of an organization's (firm's) configuration
# defaults for the settings in PlatformConfigCatalog::ORG_DEFAULTABLE_KEYS.
# options holds flat setting keys ({ "tips.default" => "already_paid_out" });
# a key left out inherits the plan or platform default.
#
# Non-superseded versions form a timeline with no overlaps (enforced by the
# organization_config_defaults_no_overlap exclusion constraint). A version is
# closed only by setting ends_on or superseded_at; every other field stays as
# written. Written through OrganizationConfigDefaults::UpdateService.
class OrganizationConfigDefault < ApplicationRecord
  REASON_MAX_LENGTH = 500
  CLOSING_ATTRIBUTES = %w[superseded_at ends_on lock_version updated_at].freeze

  belongs_to :organization
  belongs_to :changed_by, class_name: "User", optional: true

  # Set only by the company transfer's internal timeline copy (p1.12's
  # OrganizationCompanyTransfer), which carries past effective ranges intact.
  # Never set from a request.
  attribute :allow_historical_effective_on, :boolean, default: false

  before_validation :normalize_options

  validates :effective_on, presence: true
  validates :version, numericality: { only_integer: true, greater_than: 0 }
  validates :reason, presence: true, length: { maximum: REASON_MAX_LENGTH }
  validate :ends_on_not_before_effective_on
  validate :effective_on_not_in_past, on: :create
  # Options are frozen once written (history_unchanged).
  validate :options_allowlisted, on: :create
  validate :history_unchanged, on: :update
  before_destroy :prevent_destroy

  scope :current, -> { where(superseded_at: nil) }
  scope :active_on, ->(date) {
    resolved = date.to_date
    current.where("effective_on <= ? AND (ends_on IS NULL OR ends_on >= ?)", resolved, resolved)
  }

  def self.for_date(organization_id, date)
    active_on(date).find_by(organization_id: organization_id)
  end

  def current?
    superseded_at.nil?
  end

  def defines?(key)
    options.is_a?(Hash) && options.key?(key.to_s)
  end

  def value_for(key)
    options.fetch(key.to_s)
  end

  def serialize
    {
      id: id, version: version, effective_on: effective_on&.iso8601, ends_on: ends_on&.iso8601,
      superseded_at: superseded_at&.utc&.iso8601, lock_version: lock_version, options: options,
      changed_by_id: changed_by_id, reason: reason, created_at: created_at&.utc&.iso8601
    }
  end

  private

  def normalize_options
    self.options = {} if options.nil?
    self.options = options.deep_stringify_keys if options.is_a?(Hash)
  end

  def ends_on_not_before_effective_on
    return if ends_on.blank? || effective_on.blank? || ends_on >= effective_on

    errors.add(:ends_on, "must be on or after the effective date")
  end

  def effective_on_not_in_past
    return if allow_historical_effective_on || effective_on.blank?
    return if effective_on >= PayrollBusinessClock.today

    errors.add(:effective_on, "can't be before today (#{PayrollBusinessClock.today.iso8601})")
  end

  def options_allowlisted
    PlatformConfigCatalog.validation_errors(options).each { |message| errors.add(:options, message) }
  end

  def history_unchanged
    if superseded_at_in_database.present?
      errors.add(:base, "Superseded firm default versions cannot be modified") if has_changes_to_save?
      return
    end

    changed = changed_attribute_names_to_save - CLOSING_ATTRIBUTES
    errors.add(:base, "Firm default history can't be changed; write a new version") if changed.any?
  end

  def prevent_destroy
    errors.add(:base, "Firm default versions are append-only and cannot be deleted")
    throw :abort
  end
end
