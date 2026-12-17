# frozen_string_literal: true

# Owner maintenance (acceptance.sh): the ids of the fixture records the
# isolation and capture tests use, found by their fixtures.json keys, as one
# KNOWN_IDS JSON line. Read-only.
fixtures = JSON.parse(Rails.root.parent.join("ops/local-prod/fixtures.json").read)
emails = fixtures.fetch("identities").to_h { |identity| [ identity.fetch("key"), identity.fetch("email") ] }
document = fixtures.dig("isolation", "document", "file_name")
timecard = fixtures.dig("isolation", "timecard", "employee_name")

ids = TenantScope.as_system(reason: "Read the local mirror's fixture ids for its acceptance tests") do
  organization = Organization.find_by!(slug: "cornerstone-local")
  companies = organization.companies.where.not(test_workspace_manifest: nil).index_by { |company| company.test_workspace_manifest["demo_fixture_key"] }
  employee = lambda do |company, key|
    person = DemoCompany::Roster.find_person(company.test_workspace_manifest.fetch("demo_fixture_key"), key: key)
    Employee.find_by!(company: company, ssn_encrypted: DemoCompany::Roster.ssn_variants(person))
  end
  records = fixtures.dig("isolation", "companies").to_h do |spec|
    company = companies.fetch(spec.fetch("company"))
    worker = employee.call(company, spec.fetch("employee"))
    punch = TimekeepingPunch.where(company_id: company.id, employee_id: worker.id).order(:id).first!
    item = PayrollItem.where(company_id: company.id, employee_id: worker.id).order(:id).last!
    entry = PunchEntry.joins(:timecard).where(company_id: company.id, timecards: { employee_name: timecard }).first!
    [ spec.fetch("company"), {
      company_id: company.id, employee_id: worker.id, pay_period_id: item.pay_period_id, payroll_item_id: item.id,
      document_id: ClientDocument.find_by!(company_id: company.id, file_name: document).id,
      punch_ids: TimekeepingPunch.where(company_id: company.id, employee_id: worker.id).order(:id).pluck(:id), shift_id: punch.shift_id,
      punch_entry_id: entry.id, timecard_id: entry.timecard_id,
      link_id: EmployeeAccountLink.find_by(company_id: company.id, employee_id: worker.id)&.id,
      # The employee app's statement id is the posted stub's employee document id.
      statement_id: EmployeeDocument.where(company_id: company.id, status: "posted",
        payroll_item_id: PayrollItem.where(company_id: company.id, employee_id: worker.id).select(:id)).order(:id).last!.id
    } ]
  end
  capture = fixtures.fetch("capture")
  kitchen = companies.fetch(capture.dig("reminder", "company"))
  invitee = fixtures.dig("timekeeping", "unlinked_invitee")
  records.merge(
    "users" => emails.transform_values { |email| User.find_by!(email: email).id },
    "capture" => {
      company_id: kitchen.id, reminder_config_id: PayrollReminderConfig.find_by!(company: kitchen).id,
      reminder_pay_period_id: PayPeriod.where(company: kitchen).order(:pay_date).last!.id,
      register_pay_period_id: PayPeriod.where(company: kitchen, status: "committed").order(:pay_date).last!.id,
      invitee_employee_id: employee.call(kitchen, invitee.fetch("employee")).id,
      unapproved_employee_id: employee.call(companies.fetch(capture.dig("unapproved_employee", "company")), capture.dig("unapproved_employee", "employee")).id
    }
  )
end
puts "KNOWN_IDS #{JSON.generate(ids)}"
