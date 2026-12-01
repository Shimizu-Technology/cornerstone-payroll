# frozen_string_literal: true

class EmployeeHrTask < ApplicationRecord
  STATUSES = %w[open done waived not_applicable cancelled].freeze

  belongs_to :company
  belongs_to :employee
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :completed_by, class_name: "User", optional: true
  has_many :events, class_name: "EmployeeHrTaskEvent", dependent: :restrict_with_error

  validates :task_key, inclusion: { in: HrTaskCatalog::ENTRIES.keys }
  validates :source_type, inclusion: { in: HrTaskCatalog::SOURCE_TYPES }
  validates :owner_party, inclusion: { in: HrTaskCatalog::OWNER_PARTIES }
  validates :status, inclusion: { in: STATUSES }
  validates :note, length: { maximum: 1000 }

  def open?
    status == "open"
  end
end
