# frozen_string_literal: true

require "rails_helper"

RSpec.describe "HR compliance database integrity" do
  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company) }
  let(:actor) { create(:user, company: company, role: "super_admin") }
  let(:connection) { ApplicationRecord.connection }

  def expect_blocked(sql, message)
    expect {
      connection.transaction(requires_new: true) { connection.execute(sql) }
    }.to raise_error(ActiveRecord::StatementInvalid, message)
  end

  it "protects submissions and only permits the first agency outcome for submitted items" do
    ModuleSwitch.turn_on!(company, "hr.checklists", actor: actor, expected_id: nil)
    activation = ModuleSwitch.turn_on!(company, "hr.new_hire_report", actor: actor,
      expected_id: nil, checks: { "submitter" => "Cornerstone" })
    task = NewHireReportTracking.seed(HrEmploymentSpan.new(employee), activation)
    submission = NewHireReportSubmission.create!(company: company, recorded_by: actor, channel: "mail",
      submitted_on: Date.new(2026, 8, 4), submitted_by_name: "Sample Reporter", reference: "Sample postmark")
    item = NewHireReportSubmissionItem.create!(company: company, employee_hr_task: task,
      first_work_day: Date.new(2026, 8, 3), first_compensated_on: Date.new(2026, 8, 3))
    submission_row = "new_hire_report_submissions WHERE id = #{submission.id}"
    item_where = "WHERE id = #{item.id}"

    expect_blocked("DELETE FROM #{submission_row}", /submissions are immutable/)
    expect_blocked("UPDATE new_hire_report_submissions SET channel = 'fax' WHERE id = #{submission.id}", /submissions are immutable/)
    expect_blocked("DELETE FROM new_hire_report_submission_items #{item_where}", /items cannot be deleted/)
    expect_blocked("TRUNCATE new_hire_report_submission_items", /items cannot be deleted/)
    expect_blocked("TRUNCATE new_hire_report_submissions, new_hire_report_submission_items", /submissions are immutable/)
    expect_blocked("UPDATE new_hire_report_submission_items SET new_hire_report_submission_id = #{submission.id},
      result = 'accepted' #{item_where}", /must be submitted before recording an outcome/)
    item.update!(new_hire_report_submission: submission, result: "submitted")
    expect_blocked("UPDATE new_hire_report_submission_items SET first_work_day = '2026-08-02' #{item_where}", /evidence is immutable/)
    connection.execute("UPDATE new_hire_report_submission_items SET result = 'rejected' #{item_where}")
    expect_blocked("UPDATE new_hire_report_submission_items SET result = 'accepted' #{item_where}", /can only be recorded once/)
    expect_blocked("DELETE FROM new_hire_report_submission_items #{item_where}", /items cannot be deleted/)
    expect(item.reload).to have_attributes(result: "rejected", first_work_day: Date.new(2026, 8, 3))
  end

  it "protects completed I-9 identity even when writes bypass Rails validations" do
    prior = EmployeeI9Record.create!(company: company, employee: employee, form_choice: "new_form",
      section2_completed_on: Date.new(2025, 8, 4))
    event = EmployeeStatusEvent.create!(company: company, employee: employee, event_type: "reactivated",
      source: "operator", previous_status: "terminated", resulting_status: "active", effective_date: Date.new(2026, 8, 3))
    record = EmployeeI9Record.create!(company: company, employee: employee, employment_event: event,
      form_choice: "supplement_b", prior_i9_record: prior, supplement_b_completed_on: Date.new(2026, 8, 3))

    %w[company_id employee_id employment_event_id prior_i9_record_id].each do |column|
      expect_blocked("UPDATE employee_i9_records SET #{column} = NULL WHERE id = #{record.id}", /identity cannot change/)
    end
    expect_blocked("UPDATE employee_i9_records SET supplement_b_completed_on = NULL WHERE id = #{record.id}",
      /completion cannot be cleared/)
    record.update!(paper_location: "HR cabinet")
    expect(record.reload).to have_attributes(prior_i9_record: prior, employment_event: event, paper_location: "HR cabinet")
  end
end
