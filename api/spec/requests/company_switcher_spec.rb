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

  it "serializes final_pay_rehearsal_enabled only for raw demo companies and excludes real companies, practice copies, and legacy demos" do
    organization = home_company.organization
    practice_copy = create(
      :company, organization: organization, name: "Practice Copy", payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox", migration_source_company_id: home_company.id, migration_rehearsal_status: "ready"
    )
    legacy_demo = create_demo_company(organization: organization, name: "Legacy Demo", fixture_key: "legacy-demo-fixture")
    live_demo = create_live_demo_company(organization: organization, name: "Live Demo", fixture_key: "final-pay-rehearsal-flag-demo")

    get "/api/v1/companies"
    expect(response).to have_http_status(:ok)

    flags = response.parsed_body.fetch("companies").to_h { |company| [ company.fetch("id"), company.fetch("final_pay_rehearsal_enabled") ] }
    expect(flags).to include(
      home_company.id => false,
      practice_copy.id => false,
      legacy_demo.id => false,
      live_demo.id => true
    )
  end

  it "says where the Final pay rehearsal switch is on, to staff only, without touching the demo flag" do
    organization = home_company.organization
    opted_in = create(:company, organization: organization, name: "Opted In Co", payroll_environment: "live")
    closed = create(:company, organization: organization, name: "Closed Co", payroll_environment: "live")
    practice_copy = create(
      :company, organization: organization, name: "Practice Copy", payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox", migration_source_company_id: home_company.id, migration_rehearsal_status: "ready"
    )
    [ opted_in, closed, practice_copy ].each do |company|
      TenantScope.with_company(company.id) do
        CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FINAL_PAY_REHEARSAL_KEY, turned_on_at: 2.days.ago, turned_on_by: platform_user,
          **(company == closed ? { turned_off_at: 1.day.ago, turned_off_by: platform_user, off_reason: "Finished" } : {}))
      end
    end

    get "/api/v1/companies"
    flags = response.parsed_body.fetch("companies").to_h { |company| [ company.fetch("id"), company.values_at("final_pay_rehearsal_on", "final_pay_rehearsal_enabled") ] }
    expect(flags).to include(opted_in.id => [ true, false ], closed.id => [ false, false ], practice_copy.id => [ false, false ], home_company.id => [ false, false ])

    client_user = create(:user, role: "client", company: home_company, organization: organization)
    allow_any_instance_of(Api::V1::CompaniesController).to receive(:current_user).and_return(client_user)
    get "/api/v1/companies"
    expect(response.parsed_body.fetch("companies")).to all(satisfy { |company| !company.key?("final_pay_rehearsal_on") })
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

  describe "employee_portal_enabled serialization" do
    let(:today) { PayrollBusinessClock.today }

    def enable_employee_app!(company, activate: true, revoked: false)
      TenantScope.with_company(company.id) do
        ClientOperatingProfile.create!(
          ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: today - 1.day).merge(
            employee_portal_enabled: true
          )
        )
        if activate
          EmployeeAppActivation.create!(
            company: company,
            part: EmployeeAppSwitch::MASTER,
            activated_by: platform_user,
            activated_at: 1.day.ago,
            revoked_at: revoked ? 1.hour.ago : nil,
            revoked_by: revoked ? platform_user : nil,
            revoke_reason: revoked ? "Paused" : nil
          )
        end
      end
    end

    def portal_flags
      get "/api/v1/companies"
      expect(response).to have_http_status(:ok)
      response.parsed_body.fetch("companies").to_h { |company| [ company.fetch("id"), company.fetch("employee_portal_enabled") ] }
    end

    it "serializes employee_portal_enabled for staff and client users based on effective switch state (not demo-only)" do
      organization = home_company.organization
      live_on = create(:company, organization: organization, name: "Live App On")
      live_profile_only = create(:company, organization: organization, name: "Profile Flag Only")
      live_revoked = create(:company, organization: organization, name: "Activation Revoked")
      practice_copy = create(
        :company, organization: organization, name: "Practice Copy", payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company_id: live_on.id, migration_rehearsal_status: "ready"
      )
      demo_on = create_demo_company(organization: organization, name: "Demo App On", fixture_key: "demo-app-on")

      enable_employee_app!(live_on)
      enable_employee_app!(live_profile_only, activate: false)
      enable_employee_app!(live_revoked, activate: true, revoked: true)
      enable_employee_app!(practice_copy)
      enable_employee_app!(demo_on)

      allow(EmployeeAppSwitch::Enforcement).to receive(:database_state).and_return(
        phase: "shadow", enforced: false, kill_switch_bypass: false, enforced_tables: 0,
        protected_tables: RlsTables::PROTECTED_TABLES.size
      )
      allow(EmployeeAppSwitch::Enforcement).to receive(:current_process_guarded?).and_return(true)
      EmployeeAppSwitch::Enforcement.reset_cache!

      # Staff sees true only for companies whose Employee App is effectively open today.
      expect(portal_flags).to include(
        home_company.id => false,
        live_on.id => true,
        live_profile_only.id => false,
        live_revoked.id => false,
        practice_copy.id => false,
        demo_on.id => false
      )

      # Opening a demo early-access window turns demo_on to true in shadow mode.
      TenantScope.as_system(reason: "Spec: demo early access window") do
        EmployeeAppEarlyAccessWindow.create!(
          organization: organization,
          company_ids: [ demo_on.id ],
          expires_on: today + 7.days,
          reason: "Demo walkthrough",
          set_by: platform_user
        )
      end
      expect(portal_flags).to include(demo_on.id => true, live_on.id => true, home_company.id => false)

      # Client user assigned to one ON company and one OFF company gets accurate booleans.
      client_user = create(:user, role: "client", company: home_company, organization: organization)
      CompanyAssignment.create!(user: client_user, company: home_company)
      CompanyAssignment.create!(user: client_user, company: live_on)
      allow_any_instance_of(Api::V1::CompaniesController).to receive(:current_user).and_return(client_user)

      expect(portal_flags).to eq(home_company.id => false, live_on.id => true)
    end

    it "batch-loads employee_portal_enabled with zero N+1 queries across multiple enabled live and demo companies" do
      organization = home_company.organization
      other_org = shimizu_company.organization
      allow(EmployeeAppSwitch::Enforcement).to receive(:database_state).and_return(
        phase: "shadow", enforced: false, kill_switch_bypass: false, enforced_tables: 0,
        protected_tables: RlsTables::PROTECTED_TABLES.size
      )
      allow(EmployeeAppSwitch::Enforcement).to receive(:current_process_guarded?).and_return(true)
      EmployeeAppSwitch::Enforcement.reset_cache!

      live_one = create(:company, organization: organization, name: "Live One")
      demo_one = create_demo_company(organization: organization, name: "Demo One", fixture_key: "demo-one")
      enable_employee_app!(live_one)
      enable_employee_app!(demo_one)
      TenantScope.as_system(reason: "Spec: early access org 1") do
        EmployeeAppEarlyAccessWindow.create!(
          organization: organization, company_ids: [ demo_one.id ], expires_on: today + 7.days,
          reason: "Demo batch 1", set_by: platform_user
        )
      end

      count_queries = lambda do
        count = 0
        callback = lambda do |_name, _start, _finish, _id, payload|
          next if payload[:cached] || payload[:name] == "SCHEMA" || payload[:sql].match?(/\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/)

          count += 1
        end
        ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
          get "/api/v1/companies"
          expect(response).to have_http_status(:ok)
        end
        count
      end

      # Warm process caches before measuring (reload user each request so accessible_company_ids isn't stale).
      allow_any_instance_of(Api::V1::CompaniesController).to receive(:current_user) { User.find(platform_user.id) }
      count_queries.call
      baseline_count = count_queries.call

      live_two = create(:company, organization: other_org, name: "Live Two")
      live_three = create(:company, organization: other_org, name: "Live Three")
      demo_two = create_demo_company(organization: other_org, name: "Demo Two", fixture_key: "demo-two")
      [ live_two, live_three, demo_two ].each { |company| enable_employee_app!(company) }
      TenantScope.as_system(reason: "Spec: early access org 2") do
        EmployeeAppEarlyAccessWindow.create!(
          organization: other_org, company_ids: [ demo_two.id ], expires_on: today + 7.days,
          reason: "Demo batch 2", set_by: platform_user
        )
      end

      scaled_count = count_queries.call
      expect(scaled_count - baseline_count).to be <= 0

      flags = response.parsed_body.fetch("companies").to_h { |company| [ company.fetch("id"), company.fetch("employee_portal_enabled") ] }
      expect(flags).to include(live_one.id => true, live_two.id => true, live_three.id => true, demo_one.id => true, demo_two.id => true)
    end
  end
end
