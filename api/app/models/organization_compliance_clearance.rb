# frozen_string_literal: true

# A platform admin's record that a compliance review cleared an organization
# (#970). tax_practice_counsel gates turning on the org.tax_practice.*
# switches for every non-demo organization. Granting and revoking happen only
# through OrganizationComplianceClearanceService; history is never edited or
# deleted, so a revoked clearance stays on file and a new grant is a new row.
class OrganizationComplianceClearance < ApplicationRecord
  TAX_PRACTICE_COUNSEL = "tax_practice_counsel"
  KINDS = [ TAX_PRACTICE_COUNSEL ].freeze
  REASON_MAX_LENGTH = 2_000
  REVOKING_ATTRIBUTES = %w[revoked_at revoked_by_id revoke_reason updated_at].freeze

  belongs_to :organization
  belongs_to :granted_by, class_name: "User"
  belongs_to :revoked_by, class_name: "User", optional: true

  validates :kind, inclusion: { in: KINDS }
  validates :granted_at, presence: true
  validates :reason, presence: true, length: { maximum: REASON_MAX_LENGTH }
  validates :revoke_reason, length: { maximum: REASON_MAX_LENGTH }, allow_nil: true
  validate :revoke_fields_consistent
  validate :history_unchanged, on: :update

  before_destroy :prevent_destroy

  scope :active, -> { where(revoked_at: nil) }
  scope :for_kind, ->(kind) { where(kind: kind) }

  def self.active_for?(organization, kind)
    active.for_kind(kind).exists?(organization_id: organization.is_a?(Organization) ? organization.id : organization)
  end

  def active?
    revoked_at.nil?
  end

  private

  def revoke_fields_consistent
    if revoked_at.nil?
      errors.add(:revoked_by, "must be blank while the clearance is active") if revoked_by_id.present?
      errors.add(:revoke_reason, "must be blank while the clearance is active") if revoke_reason.present?
      return
    end

    errors.add(:revoked_by, "must be present when revoked") if revoked_by_id.blank?
    errors.add(:revoke_reason, "must be present when revoked") if revoke_reason.blank?
    errors.add(:revoked_at, "must be on or after granted_at") if granted_at.present? && revoked_at < granted_at
  end

  def history_unchanged
    if revoked_at_in_database.present?
      errors.add(:base, "Revoked compliance clearances cannot be modified") if has_changes_to_save?
      return
    end

    changed = changed_attribute_names_to_save - REVOKING_ATTRIBUTES
    errors.add(:base, "Compliance clearance history cannot be modified") if changed.any?
  end

  def prevent_destroy
    errors.add(:base, "Compliance clearance history must be retained")
    throw :abort
  end
end
