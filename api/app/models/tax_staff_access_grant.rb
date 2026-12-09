# frozen_string_literal: true

class TaxStaffAccessGrant < ApplicationRecord
  TAX_ROLES = %w[admin employee].freeze
  STATUSES = %w[active revoked].freeze

  belongs_to :organization
  belongs_to :user
  belongs_to :granted_by, class_name: "User", optional: true
  belongs_to :revoked_by, class_name: "User", optional: true

  validates :tax_role, presence: true, inclusion: { in: TAX_ROLES }
  validates :status, presence: true, inclusion: { in: STATUSES }
  validates :granted_at, presence: true
  validates :revocation_reason, length: { maximum: 500 }, allow_nil: true
  validates :tax_user_id, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validate :user_must_belong_to_organization
  validate :revocation_fields_consistent_with_status
  validate :only_one_active_grant_per_user
  validate :only_one_active_grant_per_tax_user

  scope :active, -> { where(status: "active") }
  scope :revoked, -> { where(status: "revoked") }
  scope :for_organization, ->(organization_id) { where(organization_id: organization_id) }

  # What tax_staff_grant_lookup returns for an active grant (#970).
  ActiveLookup = Data.define(:id, :organization_id, :user_id, :tax_role, :status) do
    def admin?
      tax_role == "admin"
    end
  end

  # The user's active grant in the organization, read through the SECURITY
  # DEFINER tax_staff_grant_lookup and never from the query cache, so a
  # revocation takes effect on the very next request. nil when there is none.
  def self.lookup_active(user_id:, organization_id:)
    return nil unless user_id.present? && organization_id.present?

    sql = sanitize_sql_array([
      "SELECT id, organization_id, user_id, tax_role, status FROM tax_staff_grant_lookup(?, ?)",
      Integer(user_id), Integer(organization_id)
    ])
    row = uncached { connection.select_one(sql) }
    row && ActiveLookup.new(**row.symbolize_keys.slice(*ActiveLookup.members))
  end

  def active?
    status == "active"
  end

  def revoked?
    status == "revoked"
  end

  def self.active_for_user?(user)
    return false unless user.is_a?(User) && user.persisted? && user.organization_id.present?

    query = -> { active.exists?(organization_id: user.organization_id, user_id: user.id) }
    if TenantScope.current
      query.call
    else
      TenantScope.as_system(reason: "Check active Tax staff access grant for user", &query)
    end
  end

  def self.active_grant_for_user(user)
    return nil unless user.is_a?(User) && user.persisted? && user.organization_id.present?

    query = -> { active.find_by(organization_id: user.organization_id, user_id: user.id) }
    if TenantScope.current
      query.call
    else
      TenantScope.as_system(reason: "Read active Tax staff access grant for user", &query)
    end
  end

  private

  def user_must_belong_to_organization
    return if user.blank? || organization_id.blank?
    return if user.organization_id == organization_id

    errors.add(:user, "must belong to the grant's organization")
  end

  def revocation_fields_consistent_with_status
    if active?
      errors.add(:revoked_at, "must be blank for an active grant") if revoked_at.present?
      errors.add(:revoked_by, "must be blank for an active grant") if revoked_by_id.present?
    elsif revoked?
      errors.add(:revoked_at, "must be present for a revoked grant") if revoked_at.blank?
    end
  end

  def only_one_active_grant_per_user
    return unless active? && organization_id.present? && user_id.present?

    scope = self.class.active.where(organization_id: organization_id, user_id: user_id)
    scope = scope.where.not(id: id) if persisted?
    return unless scope.exists?

    errors.add(:user, "already has an active Tax staff access grant in this organization")
  end

  def only_one_active_grant_per_tax_user
    return unless active? && tax_user_id.present?

    scope = self.class.active.where(tax_user_id: tax_user_id)
    scope = scope.where.not(id: id) if persisted?
    return unless scope.exists?

    errors.add(:tax_user_id, "is already bound to another active Tax staff access grant")
  end
end
