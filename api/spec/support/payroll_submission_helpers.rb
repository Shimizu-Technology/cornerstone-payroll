# frozen_string_literal: true

# Synthetic pay-period submission fixtures. No real client data.
module PayrollSubmissionHelpers
  def synthetic_pdf(name = "payroll_2026-11-17.pdf", marker: SecureRandom.hex(6))
    portal_upload(name, "%PDF-1.4\n% synthetic #{marker}\n%%EOF\n", "application/pdf")
  end

  def synthetic_workbook(name = "changes.xlsx")
    portal_upload(name, office_zip, "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
  end

  def manual_biweekly_schedule!(company, anchor: nil, effective_on: Date.new(2026, 1, 1))
    CompanyPaySchedule.create!(company: company, frequency: "biweekly", period_rule: anchor ? "biweekly" : "manual",
      period_start_weekday: anchor&.wday, period_anchor_date: anchor, pay_date_rule: "manual", timezone: "Pacific/Guam",
      source: "operator_confirmed", confirmation_status: "needs_confirmation", effective_on: effective_on)
  end

  RAISE_STILL_WAITING = "Approve or decline every raise the client asked for before importing."

  # The client's files for this payroll ask for a raise nobody has decided.
  def client_asks_for_raise!(run, employee, sender:, wage: "99.00")
    period = PayrollSubmissionPeriod.create!(company: run.company, pay_period: run, source: "pay_period", start_date: run.start_date, end_date: run.end_date)
    period.submissions.create!(company: run.company, revision: 1, submitted_by: sender, submitted_at: Time.current, content_fingerprint: SecureRandom.hex(32),
      request_fingerprint: SecureRandom.hex(32), change_rows: [ { "kind" => "wage_change", "employee_id" => employee.id, "new_wage" => wage,
        "wage_unit" => "hourly", "wage_per" => "hour" } ])
    period
  end

  # Staff's answer, so the import can go ahead at the old rate.
  def decline_client_raise!(period, actor:)
    raises = PayrollSubmissions::Raises.new(period: period, actor: actor)
    row = raises.list[:rows].sole
    result = raises.decline!(employee_id: row[:employee_id], key: row[:key], reason: "Not this payday")
    raise result[:message] unless result[:ok]
  end

  def stub_portal_user(controller, user, company)
    allow_any_instance_of(controller).to receive(:current_user) { User.find(user.id) }
    allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
  end
end

RSpec.configure do |config|
  config.include PayrollSubmissionHelpers
end
