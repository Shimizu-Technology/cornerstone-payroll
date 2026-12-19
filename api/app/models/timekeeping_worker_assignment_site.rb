# frozen_string_literal: true

class TimekeepingWorkerAssignmentSite < ApplicationRecord
  belongs_to :company
  belongs_to :worker_assignment, class_name: "TimekeepingWorkerAssignment"
  belongs_to :site, class_name: "TimekeepingSite"

  validate :tenant_relations_match

  private

  def tenant_relations_match
    if worker_assignment && company_id && worker_assignment.company_id != company_id
      errors.add(:worker_assignment, "must belong to the same company")
    end
    if site && company_id && site.company_id != company_id
      errors.add(:site, "must belong to the same company")
    end
  end
end
