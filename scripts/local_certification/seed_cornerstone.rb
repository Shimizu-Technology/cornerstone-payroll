# frozen_string_literal: true

require "json"
require_relative "manual_printer_fixture"

database_name = ActiveRecord::Base.connection_db_config.database.to_s
unless Rails.env.test? && ENV["E2E_TEST_MODE"] == "true" && database_name.start_with?("cornerstone_aire_certification_")
  abort "Refusing to seed outside an isolated Cornerstone certification test database"
end

input_path = ENV.fetch("AIRE_CERTIFICATION_FIXTURE_PATH")
output_path = ENV.fetch("CERTIFICATION_FIXTURE_PATH")
aire_base_url = ENV.fetch("AIRE_BASE_URL")
aire = JSON.parse(File.read(input_path))
abort "Unsupported AIRE certification fixture" unless aire.fetch("schema_version") == 1
policy = JSON.parse(File.read(ENV.fetch("CERTIFICATION_POLICY_FIXTURE_PATH")))
abort "Unsupported certification policy fixture" unless policy.fetch("schema_version") == 1
pay_date_offset_days = policy.fetch("pay_date_offset_days")
cutoff_days = policy.fetch("cutoff_days")

populated = {
  organizations: Organization.count,
  companies: Company.count,
  users: User.count,
  employees: Employee.count,
  pay_periods: PayPeriod.count
}.reject { |_name, count| count.zero? }
abort "Refusing to seed a populated Cornerstone certification database: #{populated.inspect}" if populated.any?

start_date = Date.iso8601(aire.fetch("start_date"))
end_date = Date.iso8601(aire.fetch("end_date"))
pay_date = Date.iso8601(aire.fetch("pay_date"))
cutoff_at = Time.iso8601(aire.fetch("cutoff_at"))
previous_end_date = start_date - 1.day
previous_start_date = previous_end_date.day == 15 ? previous_end_date.beginning_of_month : previous_end_date.change(day: 16)
previous_pay_date = previous_end_date + pay_date_offset_days.days
next_start_date = end_date + 1.day
next_end_date = next_start_date.day == 16 ? next_start_date.end_of_month : next_start_date.change(day: 15)
next_pay_date = next_end_date + pay_date_offset_days.days
# Manual adjustments are off-cycle runs paid when their period ends, not on the
# next regular payday, so they share the target run's tax year whenever they can.
manual_pay_date = next_end_date
unless previous_pay_date.iso8601 == policy.fetch("previous_regular_pay_date") &&
       cutoff_at.in_time_zone("Pacific/Guam").to_date == previous_pay_date + cutoff_days.days
  abort "The certification policy and its previous regular payday disagree"
end
# The real database clock pins the calendar to the coming weeks, so near a year
# end these paydays fall in a year whose withholding Payroll refuses until it is
# approved. Say so here rather than failing mid-certificate.
payday_years = [pay_date, manual_pay_date].map(&:year).uniq
unsupported_years = payday_years.reject do |year|
  AnnualTaxConfig.supported_withholding_year?(year)
end
if unsupported_years.any?
  abort "Certification needs #{unsupported_years.join(', ')} payroll (paydays #{pay_date} and #{manual_pay_date}), " \
    "and this Payroll build refuses #{unsupported_years.join(', ')} withholding until it is approved. " \
    "Rerun once AnnualTaxConfig.supported_withholding_year? allows it."
end

fixture = ApplicationRecord.transaction do
  organization = Organization.create!(
    name: "Local AIRE Certification Firm",
    slug: "local-aire-certification-firm",
    status: "active"
  )
  company = organization.companies.create!(
    name: "Local AIRE Certification Company",
    address_line1: "100 Local Test Lane",
    city: "Hagåtña",
    state: "GU",
    zip: "96910",
    phone: "(671) 555-0199",
    email: "payroll-certification@example.test",
    pay_frequency: "semimonthly",
    ein: "00-0000099"
  )
  organization.update!(primary_company: company)
  admin = User.create!(
    organization: organization,
    company: company,
    email: "cornerstone-certification-admin@example.test",
    name: "Chels Certification",
    role: "org_admin",
    active: true
  )
  workweek = CompanyWorkweek.create!(
    company: company,
    starts_on_weekday: 0,
    starts_at_minutes: 0,
    timezone: "Pacific/Guam",
    source: "operator_confirmed",
    confirmation_status: "confirmed",
    confirmed_by: admin,
    confirmed_at: Time.current,
    notes: "Confirmed for the isolated AIRE certification",
    effective_on: start_date.beginning_of_year
  )
  schedule = CompanyPaySchedule.create!(
    company: company,
    frequency: "semimonthly",
    period_rule: "semimonthly",
    pay_date_rule: "days_after_period_end",
    pay_date_offset_days: pay_date_offset_days,
    timezone: "Pacific/Guam",
    source: "operator_confirmed",
    confirmation_status: "confirmed",
    confirmed_by: admin,
    confirmed_at: Time.current,
    notes: "Confirmed for the isolated AIRE certification",
    effective_on: start_date.beginning_of_year,
    payroll_cutoff_days_before: 7,
    time_tracking_cutoff_rule: "after_previous_regular_payday",
    time_tracking_cutoff_days: cutoff_days,
    payroll_cutoff_at_minutes: 17 * 60
  )
  certified_paydays = { previous_end_date => previous_pay_date, end_date => pay_date, next_end_date => next_pay_date }
  unless certified_paydays.all? { |period_end, payday| schedule.scheduled_pay_date_for(period_end) == payday }
    abort "The certification paydays do not follow the seeded pay schedule"
  end
  department = Department.create!(company: company, name: "Certification Operations")
  employee = Employee.create!(
    company: company,
    department: department,
    first_name: "Ari",
    last_name: "Worker",
    email: aire.fetch("employee_email"),
    ssn_encrypted: "900-00-0099",
    employment_type: "hourly",
    pay_rate: 25,
    pay_frequency: "semimonthly",
    status: "active",
    filing_status: "single",
    allowances: 0,
    additional_withholding: 0,
    retirement_rate: 0,
    roth_retirement_rate: 0,
    hire_date: start_date - 1.year,
    address_line1: "101 Local Test Lane",
    city: "Hagåtña",
    state: "GU",
    zip: "96910"
  )
  wage_rate = EmployeeWageRate.create!(
    employee: employee,
    label: aire.fetch("category_name"),
    rate: 25,
    is_primary: true,
    active: true
  )
  EmployeeDocumentReadiness.seed_new_hire!(employee: employee, actor: admin)
  employee.employee_document_requirements.find_each do |requirement|
    EmployeeDocumentRequirementReviewService.new(
      requirement: requirement,
      actor: admin,
      attributes: {
        status: "waived",
        review_note: "Synthetic certification employee; no real payroll or filing",
        lock_version: requirement.lock_version
      }
    ).call!
  end

  source = TimeTrackingSource.create!(
    company: company,
    name: "Local AIRE Services",
    source_type: "aire_services",
    base_url: aire_base_url,
    shared_secret: aire.fetch("shared_secret"),
    expected_source_instance_id: aire.fetch("integration_profile").fetch("source_instance_id"),
    source_protocol: aire.fetch("integration_profile").fetch("protocol"),
    source_protocol_version: aire.fetch("integration_profile").fetch("protocol_version"),
    source_capabilities: aire.fetch("integration_profile").fetch("capabilities"),
    identity_verified_at: Time.current,
    active: true
  )
  TimeTrackingDelegation.create!(
    company: company,
    time_tracking_source: source,
    user: admin,
    token: aire.fetch("delegation_token")
  )
  TimeTrackingEmployeeMapping.create!(
    company: company,
    time_tracking_source: source,
    employee: employee,
    source_user_id: aire.fetch("employee_id").to_s,
    source_user_uuid: aire.fetch("employee_uuid")
  )
  accountant = User.create!(organization: organization, company: company,
    email: "manual-accountant@example.test", name: "Assigned Manual Accountant", role: "accountant", active: true)
  CompanyAssignment.create!(user: accountant, company: company, granted_by: admin)
  # db:seed leaves a Worksheet 1A year (2027 on) as an unverified FICA-only draft,
  # as production holds it until an operator imports and verifies the final IRS
  # tables. A payday in such a year needs those tables here too: import the
  # audited final manifest committed for the year and verify it, the same two
  # steps production takes. The PDF is not committed, so a stand-in PDF signs
  # the manifest, as in spec/services/worksheet_1a_final_2027_spec.rb.
  payday_years.reject { |year| AnnualTaxConfig.verified_for_year?(year) }.each do |year|
    manifest_path = Rails.root.join("spec/fixtures/worksheet_1a/final_#{year}.json")
    abort "Certification needs verified #{year} withholding, and no final #{year} Worksheet 1A manifest is committed at #{manifest_path}" unless manifest_path.file?
    manifest = JSON.parse(manifest_path.read)
    abort "The committed #{year} Worksheet 1A manifest is a placeholder" if manifest["placeholder"] == true
    stand_in_pdf = "%PDF-1.7\nStand-in for the final IRS Pub 15-T (#{year}) PDF, local certification only\n"
    manifest["source"] = manifest.fetch("source").merge("sha256" => Digest::SHA256.hexdigest(stand_in_pdf))
    importer = Worksheet1aImport.new(manifest.to_json, source_pdf: stand_in_pdf)
    config = importer.apply!(approved_manifest_sha256: importer.dry_run.fetch(:manifest_sha256), imported_by: accountant.id)
    config.verify!(actor: admin, source_note: "Local certification: audited final #{year} Worksheet 1A fixture",
      reviewed_digest: config.review_digest)
  end
  unverified_years = payday_years.reject { |year| AnnualTaxConfig.verified_for_year?(year) }
  abort "Certification could not verify #{unverified_years.join(', ')} withholding" if unverified_years.any?
  ManualPrinterFixture.seed!(company: company, accountant: accountant, admin: admin)
  TimeTrackingDelegation.create!(company: company, time_tracking_source: source,
    user: accountant, token: aire.fetch("manual_delegation_token"))
  manual_employee = employee.dup
  manual_employee.assign_attributes(first_name: "Morgan", last_name: "Manual",
    email: aire.fetch("manual_employee_email"), ssn_encrypted: "900-00-0098")
  manual_employee.save!
  manual_wage_rate = EmployeeWageRate.create!(employee: manual_employee, label: aire.fetch("category_name"),
    rate: 25, is_primary: true, active: true)
  EmployeeDocumentReadiness.seed_new_hire!(employee: manual_employee, actor: admin)
  manual_employee.employee_document_requirements.find_each do |requirement|
    EmployeeDocumentRequirementReviewService.new(requirement: requirement, actor: admin,
      attributes: { status: "waived", review_note: "Synthetic manual certification; no actual employee evidence",
        lock_version: requirement.lock_version }).call!
  end
  TimeTrackingEmployeeMapping.create!(company: company, time_tracking_source: source, employee: manual_employee,
    source_user_id: aire.fetch("manual_employee_id").to_s, source_user_uuid: aire.fetch("manual_employee_uuid"))
  manual_periods = 3.times.map do |index|
    PayPeriod.create!(company: company, company_pay_schedule: schedule, company_workweek: workweek,
      start_date: next_start_date, end_date: next_end_date, pay_date: manual_pay_date, status: "draft",
      run_purpose: "adjustment", run_purpose_source: "operator_selected",
      notes: "Synthetic manual adjustment #{index + 1}; does not replace the published regular calendar")
  end
  browser_period = PayPeriod.create!(company: company, company_pay_schedule: schedule, company_workweek: workweek,
    start_date: next_start_date, end_date: next_end_date, pay_date: manual_pay_date, status: "draft",
    run_purpose: "adjustment", run_purpose_source: "operator_selected",
    notes: "Reserved draft manual browser acceptance; untouched by the scripted certificate")
  previous_pay_period = PayPeriod.create!(
    company: company,
    company_pay_schedule: schedule,
    company_workweek: workweek,
    start_date: previous_start_date,
    end_date: previous_end_date,
    pay_date: previous_pay_date,
    status: "draft",
    notes: "Synthetic previous regular payroll for target-run cutoff certification; never production"
  )
  pay_period = PayPeriod.create!(
    company: company,
    company_pay_schedule: schedule,
    company_workweek: workweek,
    start_date: start_date,
    end_date: end_date,
    pay_date: pay_date,
    status: "draft",
    notes: "Synthetic local AIRE integration certification; never production"
  )
  next_pay_period = PayPeriod.create!(
    company: company,
    company_pay_schedule: schedule,
    company_workweek: workweek,
    start_date: next_start_date,
    end_date: next_end_date,
    pay_date: next_pay_date,
    status: "draft",
    notes: "Synthetic next AIRE period for held-time certification; never production"
  )

  {
    schema_version: 1,
    company_id: company.id,
    admin_email: admin.email,
    manual_accountant_email: accountant.email,
    manual_accountant_id: accountant.id,
    manual_employee_id: manual_employee.id,
    manual_employee_name: manual_employee.full_name,
    manual_employee_wage_rate_id: manual_wage_rate.id,
    manual_pay_period_ids: manual_periods.map(&:id),
    manual_browser_pay_period_id: browser_period.id,
    employee_id: employee.id,
    employee_wage_rate_id: wage_rate.id,
    source_id: source.id,
    previous_pay_period_id: previous_pay_period.id,
    previous_regular_pay_date: previous_pay_date.iso8601,
    pay_period_id: pay_period.id,
    next_pay_period_id: next_pay_period.id,
    start_date: start_date.iso8601,
    end_date: end_date.iso8601,
    pay_date: pay_date.iso8601,
    next_start_date: next_start_date.iso8601,
    next_end_date: next_end_date.iso8601,
    next_pay_date: next_pay_date.iso8601,
    cutoff_at: cutoff_at.iso8601
  }
end

File.write(output_path, JSON.pretty_generate(fixture))
puts "Seeded isolated Cornerstone certification fixture (secrets withheld)"
