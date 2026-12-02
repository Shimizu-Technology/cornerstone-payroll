# frozen_string_literal: true

class EmployeeI9Record < ApplicationRecord
  belongs_to :company
  belongs_to :employee
  belongs_to :employment_event, class_name: "EmployeeStatusEvent", optional: true
  belongs_to :prior_i9_record, class_name: "EmployeeI9Record", optional: true
  has_many :signed_form_uploads, class_name: "EmployeeSignedFormUpload", dependent: :restrict_with_error

  validates :form_choice, inclusion: { in: %w[new_form supplement_b] }, allow_nil: true
  validates :section1_completed_by_name, :section2_completed_by_name, :paper_location, length: { maximum: 160 }
  validates :note, length: { maximum: 500 }

  def section2_target_on
    first_work_day && first_work_day + (expected_short_employment? ? 0 : 3)
  end

  def retention_details
    root = form_choice == "supplement_b" ? prior_i9_record : self
    rehire_ids = HrEmploymentSpan.rehire_events.where(company_id: company_id, employee_id: employee_id).select(:id)
    records = self.class.where(company_id: company_id, employee_id: employee_id, prior_i9_record_id: root.id,
      form_choice: "supplement_b", employment_event_id: rehire_ids).includes(:employment_event)
    separations = [ root, *records ].map do |record|
      HrEmploymentSpan.new(employee, record.employment_event).separation
    end
    if separations.any? { |date| date.nil? || date > PayrollBusinessClock.today }
      return { keep_while_employed: true, retain_until: nil }
    end

    original_hire = root.first_work_day || root.employment_span_start
    start = records.any? ? [ original_hire, root.section2_completed_on ].compact.max : original_hire
    { keep_while_employed: false, retain_until: start && [ start.advance(years: 3), separations.max.advance(years: 1) ].max }
  end

  def retain_until
    retention_details.fetch(:retain_until)
  end
end
