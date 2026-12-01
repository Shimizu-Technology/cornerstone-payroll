# frozen_string_literal: true

class PolicyAcknowledgment < ApplicationRecord
  METHODS = %w[paper_recorded].freeze

  belongs_to :company
  belongs_to :company_policy_version
  belongs_to :employee
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :recorded_by, class_name: "User"

  before_validation :normalize_fields
  before_update :prevent_mutation
  before_destroy :prevent_mutation

  validates :method, inclusion: { in: METHODS }
  validates :acknowledged_on, presence: true
  validates :paper_location, presence: true, length: { maximum: 500 }
  validates :note, length: { maximum: 1000 }, allow_blank: true
  validates :employee_id, uniqueness: { scope: %i[company_id company_policy_version_id],
    message: "already has a recorded acknowledgment for this policy version" }
  validate :acknowledged_on_not_in_future
  validate :company_consistency

  def readonly?
    persisted?
  end

  private

  def normalize_fields
    self.paper_location = paper_location.to_s.strip if paper_location.is_a?(String)
    self.note = note.is_a?(String) ? note.strip.presence : note
  end

  def acknowledged_on_not_in_future
    return if acknowledged_on.blank?
    return if acknowledged_on <= PayrollBusinessClock.today

    errors.add(:acknowledged_on, "cannot be in the future")
  end

  def company_consistency
    if company_policy_version && company_policy_version.company_id != company_id
      errors.add(:company_policy_version, "must belong to the same company")
    end
    errors.add(:employee, "must belong to the same company") if employee && employee.company_id != company_id
    errors.add(:module_switch, "must belong to the same company") if module_switch && module_switch.company_id != company_id
  end

  def prevent_mutation
    errors.add(:base, "Policy acknowledgments are append-only")
    throw :abort
  end
end
