# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Company switcher context", type: :request do
  let!(:home_company) { create(:company, organization: create(:organization, name: "Cornerstone QA")) }
  let!(:shimizu_company) { create(:company, organization: create(:organization, name: "Shimizu Technology LLC")) }
  let!(:platform_user) { create(:user, role: "super_admin", company: home_company, organization: home_company.organization) }

  before do
    allow_any_instance_of(Api::V1::CompaniesController).to receive(:current_user).and_return(platform_user)
  end

  it "returns organization names and a valid selection after a stale company header" do
    get "/api/v1/companies", headers: { "X-Company-Id" => "999999999" }

    expect(response).to have_http_status(:ok)
    companies = response.parsed_body.fetch("companies")
    expect(companies.pluck("organization_name")).to contain_exactly("Cornerstone QA", "Shimizu Technology LLC")
    expect(companies).to all(include("payroll_intake_source_types" => []))
    expect(companies.pluck("id")).to include(response.parsed_body.fetch("current_company_id"))
  end

  it "says which companies the employee app switch can turn on, by the switch's own rule" do
    organization = home_company.organization
    inactive = create(:company, organization: organization, name: "Closed Client", active: false)
    practice_copy = create(
      :company, organization: organization, name: "Practice Copy", payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox", migration_source_company_id: home_company.id, migration_rehearsal_status: "ready"
    )
    demo = create_demo_company(organization: organization)

    get "/api/v1/companies"

    eligibility = response.parsed_body.fetch("companies").to_h { |company| [ company.fetch("id"), company.fetch("employee_app_switch_eligible") ] }
    expect(eligibility).to include(home_company.id => true, demo.id => true, inactive.id => false, practice_copy.id => false)
  end

  it "says which clients use time tracking, so the staff Time & shifts menu can hide the rest" do
    organization = home_company.organization
    clock_demo = create_demo_company(organization: organization)
    paused_demo = create_demo_company(organization: organization, name: "Paused Clock Demo", fixture_key: "paused-clock-demo")
    restaurant_demo = create_demo_company(organization: organization, name: "Starfruit Demo", fixture_key: "starfruit-demo")
    [ clock_demo, paused_demo, home_company ].each do |company|
      TenantScope.with_company(company.id) do
        CompanyModuleSwitch.create!(company: company, key: Timekeeping::PhoneClock::SWITCH_KEY, turned_on_at: 2.days.ago, turned_on_by: platform_user,
          **(company == paused_demo ? { turned_off_at: 1.day.ago, turned_off_by: platform_user, off_reason: "Paused for the season" } : {}))
      end
    end
    # A live client that went through the go-live gates (its row carries the readiness results).
    live_on = create(:company, organization: organization, name: "Live Clock Co", payroll_environment: "live")
    TenantScope.with_company(live_on.id) do
      CompanyModuleSwitch.create!(company: live_on, key: Timekeeping::PhoneClock::SWITCH_KEY, turned_on_at: 2.days.ago,
        turned_on_by: platform_user,
        checks: ModuleSwitch::CHECKS.fetch(Timekeeping::PhoneClock::SWITCH_KEY).map { |key, label| { "key" => key, "label" => label, "result" => "Confirmed" } })
    end
    create(:time_tracking_source, company: shimizu_company, source_type: "aire_services")
    create(:time_tracking_source, company: home_company, source_type: "aire_services", active: false)

    get "/api/v1/companies"

    # The phone clock being on right now is separate from it ever having been on.
    clock = response.parsed_body.fetch("companies").to_h { |company| [ company.fetch("id"), company.fetch("phone_clock_on") ] }
    expect(clock).to include(clock_demo.id => true, paused_demo.id => false, restaurant_demo.id => false, home_company.id => false,
      live_on.id => true)

    # Only the organization's practice company is told it can use Client & task choices and Tax time history.
    practice = response.parsed_body.fetch("companies").to_h { |company| [ company.fetch("id"), company.fetch("timekeeping_practice_company") ] }
    expect(practice).to include(live_on.id => false, home_company.id => false)
    TenantScope.as_system(reason: "Spec: designate the practice company") do
      ClientProfitabilitySetting.for(organization).tap { |setting| setting.practice_company = live_on }.save!
    end
    get "/api/v1/companies"
    practice = response.parsed_body.fetch("companies").to_h { |company| [ company.fetch("id"), company.fetch("timekeeping_practice_company") ] }
    expect(practice).to include(live_on.id => true, home_company.id => false)

    flags = response.parsed_body.fetch("companies").to_h { |company| [ company.fetch("id"), company.values_at("timekeeping_used", "aire_source_active") ] }
    # A live client counts once its phone clock went through the go-live gates (live_on). A stray row without
    # readiness results (home_company) or no row at all (shimizu_company) doesn't.
    expect(flags).to include(clock_demo.id => [ true, false ], paused_demo.id => [ true, false ], restaurant_demo.id => [ false, false ],
      home_company.id => [ false, false ], live_on.id => [ true, false ], shimizu_company.id => [ false, true ])

    client_user = create(:user, role: "client", company: home_company, organization: home_company.organization)
    allow_any_instance_of(Api::V1::CompaniesController).to receive(:current_user).and_return(client_user)
    get "/api/v1/companies"
    expect(response.parsed_body.fetch("companies")).to all(satisfy { |company| !company.key?("timekeeping_used") && !company.key?("aire_source_active") && !company.key?("phone_clock_on") })
  end

  it "shows Client Management to staff who can edit assigned clients, but not to client users" do
    { "super_admin" => true, "manager" => true, "accountant" => true }.each do |role, expected|
      platform_user.update!(role: role)
      get "/api/v1/companies"
      expect(response.parsed_body.fetch("can_view_client_management")).to be(expected), role
    end
    expect(response.parsed_body.fetch("can_manage_clients")).to be(false)

    client_user = create(:user, role: "client", company: home_company, organization: home_company.organization)
    allow_any_instance_of(Api::V1::CompaniesController).to receive(:current_user).and_return(client_user)
    get "/api/v1/companies"
    expect(response.parsed_body["can_view_client_management"]).not_to be(true)
  end
end
