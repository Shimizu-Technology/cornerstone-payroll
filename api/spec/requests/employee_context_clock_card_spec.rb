# frozen_string_literal: true

require "rails_helper"

# Round 1 (I2, I4): Home led with a time clock for a contractor paid by the job.
# The context opens the phone clock for people who clock in: employees, hourly
# contractors, and a flat-fee contractor unless it is clear they don't (their
# company uses clock assignments, they have none and no shift on record).
# Fictional people only.
RSpec.describe "Employee app context: who gets the time clock", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Clock Card Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-clock-card-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-clock-card-demo" })
  end
  let(:other_company) { create(:company, organization: organization, name: "Other Clock Card Co") }
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, view_as_allowed: true, clerk_id: "user_card_admin") }
  let(:employee) { create(:employee, company: company, department: nil, first_name: "Elliot", last_name: "Vale") }
  let(:worker) { create(:user, role: :portal_employee, organization: organization, company: company, name: "Elliot Vale", email: "elliot.card@demo-clock.example", clerk_id: "user_card_elliot") }
  let!(:link) { EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "elliot.card@demo-clock.example"
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 28, 9))
    example.run
  ensure
    travel_back
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
    end
  end

  def headers
    bearer("user_card_elliot").merge("X-Employee-Link-Id" => link.id.to_s)
  end

  def features
    get "/api/v1/employee/context", headers: headers
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("features")
  end

  def make_contractor!(pay_type)
    TenantScope.with_company(company.id) do
      employee.update_columns(employment_type: "contractor", contractor_type: "individual", contractor_pay_type: pay_type)
    end
  end

  def clock_subject!(target = employee, at: company)
    TenantScope.with_company(at.id) do
      TimekeepingClockSubject.create!(company: at, employee: target, subject_kind: "employee")
    end
  end

  def assign!(subject, target = employee)
    TenantScope.with_company(company.id) do
      group = TimekeepingReviewGroup.find_or_create_by!(company: company, name: "Card Group") { |g| g.status = "active"; g.created_by_user = admin }
      TimekeepingWorkerAssignment.create!(company: company, clock_subject: subject, employee: target, review_group: group,
        version: 1, status: "active", assigned_by_user: admin, assigned_at: 1.day.ago)
    end
  end

  # The company puts its clock workers on assignments: a coworker has one.
  def company_uses_assignments!
    coworker = TenantScope.with_company(company.id) { create(:employee, company: company, department: nil, first_name: "Noa", last_name: "Reyes") }
    assign!(clock_subject!(coworker), coworker)
  end

  it "opens the clock for an employee with no clock assignment" do
    expect(features).to include("phone_clock" => true)
  end

  it "opens the clock for an hourly contractor, who logs hours" do
    make_contractor!("hourly")
    expect(features).to include("phone_clock" => true)
  end

  it "keeps the clock for a flat-fee contractor where the company gives nobody an assignment (review, Dec 27)" do
    # A clock-in needs no assignment there, so a missing one says nothing: when unsure, show it.
    make_contractor!("flat_fee")
    expect(features).to include("phone_clock" => true)
  end

  it "keeps the clock for an employee who became a contractor with the default pay type, in a company without assignments" do
    # What timekeeping_leave_requests_spec does: the column default makes them flat-fee.
    TenantScope.with_company(company.id) { employee.update_columns(employment_type: "contractor") }
    expect(employee.reload.contractor_flat_fee?).to be(true)
    expect(features).to include("phone_clock" => true)
  end

  it "leaves the clock out for a flat-fee contractor nobody put on the clock, where the company uses assignments" do
    company_uses_assignments!
    make_contractor!("flat_fee")
    expect(features).not_to have_key("phone_clock")
    # The clock endpoint itself is unchanged: the context only decides what Home shows.
    get "/api/v1/employee/clock", headers: headers
    expect(response).to have_http_status(:ok)
  end

  it "opens it for a flat-fee contractor once staff assign them to the clock" do
    company_uses_assignments!
    make_contractor!("flat_fee")
    assign!(clock_subject!)
    expect(features).to include("phone_clock" => true)
  end

  it "opens it for a flat-fee contractor with a shift on record, so an open shift stays in reach" do
    company_uses_assignments!
    make_contractor!("flat_fee")
    post "/api/v1/employee/clock/in", params: { action_key: "card-in" }.to_json,
      headers: headers.merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:created), response.body
    expect(features).to include("phone_clock" => true)
  end

  it "doesn't count another company's clock record for the same person" do
    company_uses_assignments!
    make_contractor!("flat_fee")
    elsewhere = TenantScope.with_company(other_company.id) { create(:employee, company: other_company, first_name: "Elliot", last_name: "Vale") }
    clock_subject!(elsewhere, at: other_company)
    expect(features).not_to have_key("phone_clock")
  end
end
