# frozen_string_literal: true

# Shared shape of organization and company entitlement rows: one current row
# per tenant (superseded_at IS NULL), an append-only history, and a required
# audit reason. A stored version is closed only by setting superseded_at and,
# for a prior-day row, ends_on; every other field stays as written.
module EntitlementVersioning
  extend ActiveSupport::Concern

  ENFORCEMENT_MODES = %w[advisory enforced].freeze
  REASON_MAX_LENGTH = 500
  CLOSING_ATTRIBUTES = %w[superseded_at ends_on lock_version updated_at].freeze

  included do
    belongs_to :changed_by, class_name: "User", optional: true

    validates :effective_on, presence: true
    validates :version, numericality: { only_integer: true, greater_than: 0 }
    validates :enforcement_mode, inclusion: { in: ENFORCEMENT_MODES }
    validates :reason, presence: true, length: { maximum: REASON_MAX_LENGTH }
    validate :ends_on_not_before_effective_on
    validate :history_unchanged, on: :update
    before_destroy :prevent_destroy

    scope :current, -> { where(superseded_at: nil) }
  end

  def current?
    superseded_at.nil?
  end

  def enforced?
    enforcement_mode == "enforced"
  end

  private

  def ends_on_not_before_effective_on
    return if ends_on.blank? || effective_on.blank? || ends_on >= effective_on

    errors.add(:ends_on, "must be on or after the effective date")
  end

  def history_unchanged
    if superseded_at_in_database.present?
      errors.add(:base, "Superseded entitlement versions cannot be modified") if has_changes_to_save?
      return
    end

    changed = changed_attribute_names_to_save - CLOSING_ATTRIBUTES
    errors.add(:base, "Entitlement history can't be changed; write a new version") if changed.any?
  end

  def prevent_destroy
    errors.add(:base, "Entitlement versions are append-only and cannot be deleted")
    throw :abort
  end

  def validate_string_array(attribute, allowed)
    value = self[attribute]
    unless value.is_a?(Array) && value.all?(String)
      errors.add(attribute, "must be a list of module keys")
      return
    end

    errors.add(attribute, "can't repeat a module") if value.uniq.size != value.size
    unknown = value - allowed
    errors.add(attribute, "includes unknown modules: #{unknown.join(', ')}") if unknown.any?
  end

  def validate_limit(name, minimum:, allow_nil:, maximum: nil)
    return unless limits.is_a?(Hash) && limits.key?(name)

    value = limits[name]
    return if value.nil? && allow_nil
    return if value.is_a?(Integer) && value >= minimum && (maximum.nil? || value <= maximum)

    message = if maximum
      "#{name} must be #{allow_nil ? 'empty or ' : ''}a whole number between #{minimum} and #{maximum}"
    else
      "#{name} must be #{allow_nil ? 'empty or ' : ''}a whole number of at least #{minimum}"
    end
    errors.add(:limits, message)
  end
end
