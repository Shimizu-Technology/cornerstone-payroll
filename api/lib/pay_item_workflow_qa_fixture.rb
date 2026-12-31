# frozen_string_literal: true

require "base64"
require "json"
require "fileutils"

# Synthetic client shapes for the pay-item release lane. No production records
# are copied, and this is deliberately unavailable through an HTTP endpoint.
class PayItemWorkflowQaFixture
  def self.seed!(output_path:)
    raise "Pay-item QA requires Rails test and E2E_TEST_MODE=true" unless Rails.env.test? && ENV["E2E_TEST_MODE"] == "true"
    raise "Pay-item QA requires an empty application database" if Organization.exists? || Company.exists? || User.exists? || Employee.exists?

    require "factory_bot"
    FactoryBot.find_definitions if FactoryBot.factories.none?
    load Rails.root.join("db/seeds/tax_configs.rb") unless AnnualTaxConfig.for_year(2026)&.config_for("single")

    fixture = ApplicationRecord.transaction { new.build }
    FileUtils.mkdir_p(File.dirname(output_path))
    File.write(output_path, JSON.pretty_generate(fixture))
    fixture
  end

  def build
    organization = Organization.create!(name: "Synthetic Pay-item Firm", slug: "pay-item-qa", status: "active")
    aire = FactoryBot.create(:company, organization: organization, name: "Synthetic Aviation QA", pay_frequency: "semimonthly", auto_create_fit_check: false)
    mosa = FactoryBot.create(:company, organization: organization, name: "Synthetic Hospitality QA", pay_frequency: "semimonthly", auto_create_fit_check: false)
    organization.update!(primary_company: aire)
    admin = User.create!(organization: organization, company: aire, name: "QA Admin", email: "pay-items-admin@example.test", role: "org_admin", active: true)
    accountant = User.create!(organization: organization, company: aire, name: "QA Accountant", email: "pay-items-accountant@example.test", role: "accountant", active: true)
    [ aire, mosa ].each do |company|
      CompanyAssignment.create!(user: accountant, company: company)
      CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0,
        timezone: "Pacific/Guam", effective_on: Date.new(2026, 1, 1), source: "operator_confirmed",
        confirmation_status: "confirmed", confirmed_by: admin, confirmed_at: Time.current,
        notes: "Synthetic QA confirmed workweek")
    end

    recipient = employee(aire, "Allowance Recipient", contractor: true)
    coworker = employee(aire, "Unassigned Coworker", contractor: true)
    admin_recipient = employee(aire, "Admin Recipient", contractor: true)
    chief = employee(aire, "Legacy Chief")
    chief.update!(default_payroll_adjustments: [ { "label" => "Chief Pilot", "amount" => 750, "treatment" => "taxable_addition", "active" => true } ])
    stale_profile = employee(aire, "Stale Profile", contractor: true)
    stale_profile.update!(default_payroll_adjustments: [ { "label" => "Stale profile legacy allowance QA", "amount" => 45, "treatment" => "taxable_addition", "active" => true } ])
    inherited = employee(mosa, "Inherited Default")
    explicit_zero = employee(mosa, "Zero Override")
    private_owner = employee(mosa, "Private Owner")
    fixed = field(mosa, "Shared fixed allowance", default_amount: 125)
    percentage = field(mosa, "Shared percentage deduction", kind: "deduction", tax_treatment: "post_tax_deduction", amount_type: "percentage", default_percentage: 2, default_amount: nil)
    manual = field(mosa, "Shared manual addition", amount_type: "manual", default_amount: 10)
    contribution = field(mosa, "Shared employer benefit", kind: "employer_contribution", tax_treatment: "employer_contribution", default_amount: 50, category: "benefit")
    private_field = field(mosa, "Private allowance", owner_employee: private_owner, default_amount: nil, reporting_group: "401k_pre_tax")
    paused = field(mosa, "Paused allowance", default_amount: 400)
    ended = field(mosa, "Ended allowance", default_amount: 500)
    assignments = {
      inherited: assign(inherited, fixed, amount: nil),
      zero: assign(explicit_zero, fixed, amount: 0),
      personal: assign(private_owner, private_field, amount: 80),
      percentage: assign(inherited, percentage, percentage: nil),
      manual: assign(inherited, manual, amount: 35),
      contribution: assign(inherited, contribution, amount: nil),
      paused: assign(inherited, paused, active: false),
      ended: assign(inherited, ended, end_date: Date.new(2026, 9, 30))
    }
    loan_type = DeductionType.create!(company: mosa, name: "Tracked QA Loan", category: "post_tax", sub_category: "loan", active: true)
    loan = EmployeeLoan.create!(company: mosa, employee: inherited, deduction_type: loan_type,
      name: "Tracked QA Loan", tracking_mode: "balance_tracked", original_amount: 1000,
      current_balance: 1000, opening_balance: 1000, balance_as_of: Date.new(2026, 10, 1),
      balance_source: "other_verified", payment_amount: 100, first_deduction_date: Date.new(2026, 10, 1), status: "active", created_by: admin)
    EmployeeDeduction.create!(employee: inherited, deduction_type: loan_type, amount: 100, active: true)
    standalone = field(mosa, "Standalone QA deduction", kind: "deduction", tax_treatment: "post_tax_deduction", default_amount: 40)
    assign(inherited, standalone, amount: 40)

    # The fixture is one transaction, so each commit's company lock is held to
    # the end. Commits take check write locks in ascending company id
    # (CheckWriteLock), so the first company created commits first.
    chief_history = period(aire, [ chief ], pay_date: Date.new(2026, 9, 15), committed: true, actor: admin)
    history = period(mosa, [ inherited, explicit_zero, private_owner ], pay_date: Date.new(2026, 9, 15), committed: true, actor: admin)
    regular = period(aire, [ recipient, coworker, chief ], pay_date: Date.new(2026, 10, 15))
    before_start = period(aire, [ recipient ], pay_date: Date.new(2026, 10, 12))
    special = period(aire, [ recipient ], pay_date: Date.new(2026, 10, 16), recurring: false)
    hospitality = period(mosa, [ inherited, explicit_zero, private_owner ], pay_date: Date.new(2026, 10, 15))
    admin_regular = period(aire, [ admin_recipient ], pay_date: Date.new(2026, 10, 15))
    stale_regular = period(aire, [ stale_profile ], pay_date: Date.new(2026, 10, 15))
    {
      schema_version: 1, accountant_email: accountant.email, admin_email: admin.email,
      companies: { aire: aire.id, mosa: mosa.id },
      employees: { recipient: recipient.id, coworker: coworker.id, admin_recipient: admin_recipient.id,
        chief: chief.id, inherited: inherited.id, zero: explicit_zero.id, private_owner: private_owner.id, stale_profile: stale_profile.id },
      fields: { fixed: fixed.id, percentage: percentage.id, manual: manual.id, contribution: contribution.id,
        personal: private_field.id, paused: paused.id, ended: ended.id, standalone: standalone.id },
      assignments: assignments.transform_values(&:id), loan_id: loan.id,
      periods: { history: history.id, chief_history: chief_history.id, regular: regular.id,
        before_start: before_start.id, special: special.id, hospitality: hospitality.id, admin_regular: admin_regular.id, stale_regular: stale_regular.id },
      client_hours: client_hours(organization, admin: admin, accountant: accountant),
      client_raises: client_raises(organization, admin: admin)
    }
  end

  private

  # A restaurant that sends a Revel hours report and a tips and loans Excel.
  # Jamie is in the report; Rowan never is, and has an every-payday entry.
  # client-hours-release.spec.ts sends both and follows them to the checks.
  def client_hours(organization, admin:, accountant:)
    company, client, run = restaurant(organization, "Synthetic Cafe QA", manager: "QA Cafe Manager", email: "client-hours-manager@example.test", confirmed_by: admin)
    CompanyAssignment.create!(user: accountant, company: company)
    in_report, not_in_report = [ [ "Jamie", "Counter", 15 ], [ "Rowan", "Upkeep", 20 ] ].map { |first, last, rate| server(company, first, last, rate) }
    job = not_in_report.employee_wage_rates.create!(label: "Upkeep", rate: 20, is_primary: true)
    PayrollStandingChange.create!(company: company, employee: not_in_report, employee_wage_rate: job, kind: "extra_hours")
    { company_id: company.id, client_email: client.email, period_ref: "#{run.start_date.iso8601}_#{run.end_date.iso8601}", pay_period_id: run.id,
      in_report: { id: in_report.id, name: in_report.full_name }, not_in_report: { id: not_in_report.id, name: not_in_report.full_name },
      revel_pdf: Base64.strict_encode64(revel_report(run, { in_report => 64 })) }
  end

  # A restaurant's busiest payday: eleven raises, someone who is never in the
  # report and whose hours come later, vacation, two people starting direct
  # deposit and an insurance to stop. client-raises-release.spec.ts sends it
  # and follows it to the checks.
  def client_raises(organization, admin:)
    company, client, run = restaurant(organization, "Synthetic Bistro QA", manager: "QA Bistro Manager", email: "client-raises-manager@example.test", confirmed_by: admin)
    names = %w[Alder Birch Cedar Dogwood Elm Fir Ginkgo Hazel Ivy Juniper Kapok]
    firsts = %w[Avery Blake Casey Drew Emery Finley Gray Harper Indigo Jules Kendall]
    raised = firsts.zip(names).map { |first, last| server(company, first, last, 15) }
    # Avery's second job pays the same as the first, so it goes up too; Blake's pays more and stays.
    [ [ raised[0], 15 ], [ raised[1], 18 ] ].each do |employee, rate|
      employee.employee_wage_rates.create!(label: "Server", rate: 15, is_primary: true)
      employee.employee_wage_rates.create!(label: "Cashier", rate: rate, is_primary: false)
    end
    away = server(company, "Logan", "Maple", 15)
    # Kendall is never in the report.
    job = raised.last.employee_wage_rates.create!(label: "Cleaning", rate: 15, is_primary: true)
    PayrollStandingChange.create!(company: company, employee: raised.last, employee_wage_rate: job, kind: "extra_hours")
    insurance = assign(away, field(company, "Auto insurance", kind: "deduction", tax_treatment: "post_tax_deduction", default_amount: 40), amount: 40)
    in_report = raised[0..-2].index_with(70).merge(away => 56)
    person = ->(employee) { { id: employee.id, name: employee.full_name } }
    { company_id: company.id, client_email: client.email, period_ref: "#{run.start_date.iso8601}_#{run.end_date.iso8601}", pay_period_id: run.id,
      raised: raised.map(&person), away: person.call(away), insurance_id: insurance.id, revel_pdf: Base64.strict_encode64(revel_report(run, in_report)) }
  end

  # A client that sends the Revel report, its manager's login and one draft payroll.
  def restaurant(organization, name, manager:, email:, confirmed_by:)
    company = FactoryBot.create(:company, organization: organization, name: name, pay_frequency: "semimonthly", auto_create_fit_check: false,
      payroll_intake_source_types: [ "mosa_revel" ])
    CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam", effective_on: Date.new(2026, 1, 1),
      source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: confirmed_by, confirmed_at: Time.current, notes: "Synthetic QA confirmed workweek")
    client = User.create!(organization: organization, company: company, name: manager, email: email, role: "client", active: true)
    CompanyAssignment.create!(user: client, company: company)
    Department.create!(company: company, name: "Cafe")
    run = PayPeriod.create!(company: company, start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 15), pay_date: Date.new(2026, 10, 22), status: "draft")
    # A saved period stays open to the client; an offered one drops off the list after 120 days.
    PayrollSubmissionPeriod.create!(company: company, pay_period: run, source: "pay_period", start_date: run.start_date, end_date: run.end_date, pay_date: run.pay_date)
    [ company, client, run ]
  end

  def server(company, first, last, rate)
    FactoryBot.create(:employee, company: company, department: company.departments.first, first_name: first, last_name: last, pay_rate: rate,
      pay_frequency: "semimonthly", hire_date: Date.new(2026, 1, 1), payment_delivery_method: "paper_check")
  end

  # hours: each person's hours, at the pay Revel still has for them.
  def revel_report(run, hours)
    require Rails.root.join("spec/support/revel_pdf_fixture_helper")
    builder = Object.new.extend(RevelPdfFixtureHelper)
    rows = hours.map { |employee, worked| { name: "#{employee.last_name}, #{employee.first_name}", regular_hours: worked, regular_pay: worked * employee.pay_rate.to_i } }
    File.binread(builder.build_revel_pdf(rows, period_start: run.start_date, period_end: run.end_date))
  ensure
    builder&.cleanup_revel_pdf_fixtures
  end

  def employee(company, name, contractor: false)
    department = company.departments.first || Department.create!(company: company, name: "Synthetic Operations")
    FactoryBot.create(:employee, *(contractor ? [ :contractor ] : []), company: company, department: department,
      first_name: "QA", last_name: name, pay_rate: contractor ? 1000 : 15, pay_frequency: "semimonthly",
      hire_date: Date.new(2026, 1, 1), payment_delivery_method: "paper_check")
  end

  def field(company, name, **attrs)
    PayrollFieldDefinition.create!({ company: company, name: name, kind: "addition",
      tax_treatment: "taxable_addition", category: "other", amount_type: "fixed",
      default_amount: 0, active: true, show_in_payroll_grid: true }.merge(attrs))
  end

  def assign(employee, field, **attrs)
    employee.employee_payroll_fields.create!({ payroll_field_definition: field, active: true }.merge(attrs))
  end

  def period(company, employees, pay_date:, recurring: true, committed: false, actor: nil)
    start_date = pay_date - 20
    period = FactoryBot.create(:pay_period, company: company, start_date: start_date,
      end_date: start_date + 14, pay_date: pay_date, run_purpose: recurring ? "regular" : "adjustment",
      includes_base_salary: true, includes_recurring_items: recurring)
    employees.each do |employee|
      item = FactoryBot.create(:payroll_item, company: company, employee: employee, pay_period: period,
        employment_type: employee.employment_type, pay_rate: employee.pay_rate, hours_worked: employee.contractor? ? 0 : 80)
      next unless committed

      item.sync_default_payroll_adjustments!(employee)
      item.calculate!
      item.save!
    end
    if committed
      period.update!(status: "calculated")
      lifecycle = PayPeriodLifecycleService.new(pay_period: period, actor: actor)
      lifecycle.approve!
      lifecycle.commit!
    end
    period
  end
end
