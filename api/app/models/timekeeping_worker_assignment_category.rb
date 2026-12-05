# frozen_string_literal: true

class TimekeepingWorkerAssignmentCategory < ApplicationRecord
  belongs_to :company
  belongs_to :worker_assignment, class_name: "TimekeepingWorkerAssignment"
  belongs_to :work_category, class_name: "TimekeepingWorkCategory"

  validate :tenant_relations_match

  private

  def tenant_relations_match
    if worker_assignment && company_id && worker_assignment.company_id != company_id
      errors.add(:worker_assignment, "must belong to the same company")
    end
    if work_category && company_id && work_category.company_id != company_id
      errors.add(:work_category, "must belong to the same company")
    end
  end
end
