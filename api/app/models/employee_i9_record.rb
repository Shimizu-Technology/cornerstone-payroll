# frozen_string_literal: true

class EmployeeI9Record < ApplicationRecord
  belongs_to :company
  belongs_to :employee
  belongs_to :employment_event, class_name: "EmployeeStatusEvent", optional: true
  belongs_to :prior_i9_record, class_name: "EmployeeI9Record", optional: true

  validates :form_choice, inclusion: { in: %w[new_form supplement_b] }, allow_nil: true
  validates :section1_completed_by_name, :section2_completed_by_name, :paper_location, length: { maximum: 160 }
  validates :note, length: { maximum: 500 }

  def section2_target_on
    first_work_day && first_work_day + (expected_short_employment? ? 0 : 3)
  end

  def retain_until
    root = form_choice == "supplement_b" ? prior_i9_record : self
    original_hire = root.employment_span_start || root.first_work_day
    return unless original_hire

    records = self.class.where(company_id: company_id, employee_id: employee_id, prior_i9_record_id: root.id,
      form_choice: "supplement_b").includes(:employment_event)
    separations = [ root, *records ].filter_map do |record|
      HrEmploymentSpan.new(employee, record.employment_event).separation
    end
    [ original_hire.advance(years: 3), separations.max&.advance(years: 1) ].compact.max
  end
end
