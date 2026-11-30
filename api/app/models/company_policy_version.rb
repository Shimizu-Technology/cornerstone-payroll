# frozen_string_literal: true

class CompanyPolicyVersion < ApplicationRecord
  belongs_to :company
  belongs_to :company_policy
  belongs_to :module_switch, class_name: "CompanyModuleSwitch", optional: true
  belongs_to :published_by, class_name: "User"
  has_many :acknowledgments, class_name: "PolicyAcknowledgment", dependent: :restrict_with_error

  before_validation :normalize_fields
  before_update :prevent_mutation
  before_destroy :prevent_mutation

  validates :version_number, numericality: { only_integer: true, greater_than: 0 },
    uniqueness: { scope: %i[company_id company_policy_id] }
  validates :version_label, presence: true, length: { maximum: 80 }
  validates :effective_on, :published_at, presence: true
  validates :summary, presence: true, length: { maximum: 2000 }
  validates :master_copy_location, presence: true, length: { maximum: 500 }
  validate :unique_label_per_policy
  validate :company_consistency

  def readonly?
    persisted?
  end

  private

  def normalize_fields
    self.version_label = version_label.to_s.strip if version_label.is_a?(String)
    self.summary = summary.to_s.strip if summary.is_a?(String)
    self.master_copy_location = master_copy_location.to_s.strip if master_copy_location.is_a?(String)
  end

  def unique_label_per_policy
    return if company_id.blank? || company_policy_id.blank? || version_label.blank?

    scope = self.class.where(company_id: company_id, company_policy_id: company_policy_id)
      .where("lower(btrim(version_label)) = ?", version_label.downcase)
    scope = scope.where.not(id: id) if persisted?
    errors.add(:version_label, "is already used on this policy") if scope.exists?
  end

  def company_consistency
    errors.add(:company_policy, "must belong to the same company") if company_policy && company_policy.company_id != company_id
    errors.add(:module_switch, "must belong to the same company") if module_switch && module_switch.company_id != company_id
  end

  def prevent_mutation
    errors.add(:base, "Published policy versions are immutable")
    throw :abort
  end
end
