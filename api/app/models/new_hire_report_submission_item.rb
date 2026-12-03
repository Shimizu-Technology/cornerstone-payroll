# frozen_string_literal: true

class NewHireReportSubmissionItem < ApplicationRecord
  RESULTS = %w[submitted accepted rejected resubmit].freeze

  belongs_to :company
  belongs_to :employee_hr_task
  belongs_to :employment_event, class_name: "EmployeeStatusEvent", optional: true
  belongs_to :new_hire_report_submission, optional: true

  validates :first_work_day, :first_compensated_on, presence: true
  validates :result, inclusion: { in: RESULTS }, allow_nil: true

  scope :recorded, -> { where.not(result: nil) }

  def hire_on
    [ first_work_day, first_compensated_on ].min
  end
end
