# frozen_string_literal: true

require "rails_helper"

RSpec.describe "ReleaseNotes::Visibility gate parity", type: :model do
  let!(:organization) { create(:organization) }
  let!(:admin) { create(:user, organization: organization, company: profiled_on_company, role: "super_admin") }

  # 1. Profiled live company with client portal, employee app, subdomain, and module switches ON
  let!(:profiled_on_company) do
    create(:company, organization: organization, name: "Harbor Foods")
  end

  # 2. Profiled live company with client portal OFF, employee portal profile ON but activation revoked
  let!(:profiled_off_company) do
    create(:company, organization: organization, name: "Island Builders")
  end

  # 3. Unprofiled live company with client_payroll_approval_required = true
  let!(:unprofiled_approval_company) do
    create(:company, organization: organization, name: "Lagoon Motors", client_payroll_approval_required: true)
  end

  # 4. Unprofiled live company with cornerstone_workbook intake source (LegacyProfileBuilder -> payroll_portals)
  let!(:unprofiled_workbook_company) do
    create(:company, organization: organization, name: "Coral Bakery",
      payroll_intake_source_types: [ "cornerstone_workbook" ])
  end

  # 5. Unprofiled live company with active AIRE source and no client portal users (client_portal_enabled -> false)
  let!(:unprofiled_aire_company) do
    create(:company, organization: organization, name: "Reef Aviation")
  end

  # 6. Unprofiled plain manual company with an active assigned client user (client_portal_enabled -> true)
  let!(:unprofiled_assigned_client_company) do
    create(:company, organization: organization, name: "Pacific Hardware")
  end

  # 7. Demo company with demo-only switch and employee app activations
  let!(:demo_company) do
    create(:company, organization: organization, name: "Demo Sand", demo: true)
  end

  # 8. Practice copy company (switches and employee app must always stay false)
  let!(:practice_copy_company) do
    create(:company, organization: organization, name: "Practice Copy",
      payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
      migration_rehearsal_status: "ready", migration_source_company: profiled_on_company)
  end

  let(:today) { PayrollBusinessClock.today }

  let(:all_companies) do
    [
      profiled_on_company,
      profiled_off_company,
      unprofiled_approval_company,
      unprofiled_workbook_company,
      unprofiled_aire_company,
      unprofiled_assigned_client_company,
      demo_company,
      practice_copy_company
    ]
  end

  before do
    EmployeeAppSwitch::Enforcement.reset_cache!

    # Profiled ON company: client portal ON, employee portal + subdomain + stubs + tax_forms ON + activated
    ClientOperatingProfile.create!(
      company: profiled_on_company,
      effective_on: today - 30.days,
      version: 1,
      offering: "payroll_portals",
      hours_source: "manual",
      client_portal_enabled: true,
      employee_portal_enabled: true,
      options: OperatingProfileCatalog.default_options.deep_merge(
        "subdomain_enabled" => true,
        "employee_portal" => {
          "features" => {
            "stubs" => true,
            "tax_forms" => true,
            "profile_requests" => false,
            "delivery_consent" => true,
            "w4_requests" => false
          }
        }
      ),
      reason: "Parity test setup"
    )
    %w[
      employee_portal_enabled
      subdomain_enabled
      employee_portal.features.stubs
      employee_portal.features.tax_forms
    ].each do |part|
      EmployeeAppActivation.create!(
        company: profiled_on_company,
        part: part,
        activated_at: 1.day.ago,
        activated_by: admin
      )
    end
    # Note: delivery_consent is true in profile but NOT activated -> must be false!

    # Profiled OFF company: client portal OFF, employee portal ON in profile but activation revoked
    ClientOperatingProfile.create!(
      company: profiled_off_company,
      effective_on: today - 30.days,
      version: 1,
      offering: "payroll_service",
      hours_source: "manual",
      client_portal_enabled: false,
      employee_portal_enabled: true,
      options: OperatingProfileCatalog.default_options.deep_merge(
        "subdomain_enabled" => true,
        "employee_portal" => { "features" => { "stubs" => true } }
      ),
      reason: "Parity test setup"
    )
    EmployeeAppActivation.create!(
      company: profiled_off_company,
      part: "employee_portal_enabled",
      activated_at: 2.days.ago,
      activated_by: admin,
      revoked_at: 1.day.ago,
      revoked_by: admin,
      revoke_reason: "Paused"
    )

    # Demo company profile + activations + demo-only switch
    ClientOperatingProfile.create!(
      company: demo_company,
      effective_on: today - 10.days,
      version: 1,
      offering: "workforce_suite",
      hours_source: "manual",
      client_portal_enabled: true,
      employee_portal_enabled: true,
      options: OperatingProfileCatalog.default_options.deep_merge(
        "subdomain_enabled" => true,
        "employee_portal" => {
          "features" => {
            "stubs" => true,
            "w4_requests" => true
          }
        }
      ),
      reason: "Demo parity setup"
    )
    %w[employee_portal_enabled subdomain_enabled employee_portal.features.stubs employee_portal.features.w4_requests].each do |part|
      EmployeeAppActivation.create!(company: demo_company, part: part, activated_at: 1.day.ago, activated_by: admin)
    end

    # Practice copy profile + activation rows (must still read false)
    ClientOperatingProfile.create!(
      company: practice_copy_company,
      effective_on: today - 10.days,
      version: 1,
      offering: "payroll_portals",
      hours_source: "manual",
      client_portal_enabled: true,
      employee_portal_enabled: true,
      options: OperatingProfileCatalog.default_options.deep_merge("subdomain_enabled" => true),
      reason: "Practice parity setup"
    )
    EmployeeAppActivation.create!(
      company: practice_copy_company,
      part: "employee_portal_enabled",
      activated_at: 1.day.ago,
      activated_by: admin
    )

    # Unprofiled AIRE company: active aire_services source
    create(:time_tracking_source, company: unprofiled_aire_company, source_type: "aire_services", active: true)

    # Unprofiled manual company with an active client portal user
    create(:user, :with_client_assignment, organization: organization, company: unprofiled_assigned_client_company, role: "client")

    # Turn on a sample of CompanyModuleSwitches across companies
    CompanyModuleSwitch.create!(company: profiled_on_company, key: "hr.checklists", turned_on_at: 1.day.ago, turned_on_by: admin)
    CompanyModuleSwitch.create!(company: profiled_on_company, key: "payroll.remittance_estimates", turned_on_at: 1.day.ago, turned_on_by: admin)
    CompanyModuleSwitch.create!(company: demo_company, key: "timekeeping.phone_clock", turned_on_at: 1.day.ago, turned_on_by: admin)
    # Closed switch must not match
    CompanyModuleSwitch.create!(
      company: profiled_off_company,
      key: "hr.policies",
      turned_on_at: 2.days.ago,
      turned_on_by: admin,
      turned_off_at: 1.day.ago,
      turned_off_by: admin,
      off_reason: "Disabled"
    )
    # Demo-only switch row on non-demo company must still read false
    CompanyModuleSwitch.create!(company: profiled_on_company, key: "timekeeping.phone_clock", turned_on_at: 1.day.ago, turned_on_by: admin)
    # Org module switch: turn on one, leave the other off
    OrganizationModuleSwitch.create!(organization: organization, key: "org.firm_ops.enabled", turned_on_at: 1.day.ago, turned_on_by: admin)
  end

  def oracle_switch_on?(company, switch_key)
    if ModuleSwitch::KEYS.include?(switch_key)
      ModuleSwitch.on?(company, switch_key)
    elsif OrganizationModuleSwitch::KEYS.include?(switch_key)
      OrganizationModuleSwitch.for_organization(company.organization).for_key(switch_key).open.exists?
    elsif switch_key == "client_portal_enabled"
      CompanyFeatures.for(company, on: today, retire_windows: false).client_portal_enabled?
    elsif switch_key == "employee_portal_enabled"
      CompanyFeatures.for(company, on: today, retire_windows: false).employee_portal_enabled?
    elsif switch_key == "subdomain_enabled"
      CompanyFeatures.for(company, on: today, retire_windows: false).subdomain_enabled?
    elsif switch_key.start_with?("employee_portal.features.")
      feature = switch_key.delete_prefix("employee_portal.features.")
      CompanyFeatures.for(company, on: today, retire_windows: false).employee_portal_feature?(feature)
    else
      raise "Unhandled switch key in parity spec: #{switch_key}"
    end
  end

  it "matches ModuleSwitch, OrganizationModuleSwitch, CompanyFeatures, and LegacyProfileBuilder for every allowed switch key across live, demo, unprofiled, and practice companies" do
    allow(EmployeeAppSwitch::Enforcement).to receive(:verified?).and_return(true)
    allow(EmployeeAppSwitch::Enforcement).to receive(:live_runtime_allowed?).and_return(true)
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_reader_allowed?).and_return(true)

    # Test single-company parity via a staff accountant restricted strictly to each company
    # (so creating a test user never alters LegacyProfileBuilder#active_client_portal_users?!).
    notes_by_key = ReleaseNote::ALLOWED_MODULE_SWITCH_KEYS.index_with do |key|
      create(:release_note, :published, organization: organization, title: "Parity #{key}", module_switch_key: key)
    end

    all_companies.each do |company|
      scoped_staff = create(:user, organization: organization, company: company, role: "accountant",
        explicit_company_assignments: true)
      create(:company_assignment, user: scoped_staff, company: company,
        workspace_access_level: (company.practice_copy? ? "reviewer" : nil))

      visibility = ReleaseNotes::Visibility.new(
        user: scoped_staff,
        organization: organization,
        audience: "firm_staff",
        company: company
      )
      visible_ids = visibility.visible_notes.map(&:id).to_set

      notes_by_key.each do |switch_key, note|
        expected = oracle_switch_on?(company, switch_key)
        actual = visible_ids.include?(note.id)
        expect(actual).to eq(expected),
          "Staff single-company parity mismatch for company=#{company.name.inspect} " \
          "(demo=#{company.demo?}, practice=#{company.practice_copy?}) " \
          "switch=#{switch_key.inspect}: visibility=#{actual} vs oracle=#{expected}"
      end
    end

    # Spot-check that our fixture set actually exercises both true and false for key categories
    expect(oracle_switch_on?(unprofiled_approval_company, "client_portal_enabled")).to be(true)
    expect(oracle_switch_on?(unprofiled_workbook_company, "client_portal_enabled")).to be(true)
    expect(oracle_switch_on?(unprofiled_aire_company, "client_portal_enabled")).to be(false)
    expect(oracle_switch_on?(unprofiled_assigned_client_company, "client_portal_enabled")).to be(true)
    expect(oracle_switch_on?(profiled_off_company, "client_portal_enabled")).to be(false)
    expect(oracle_switch_on?(profiled_on_company, "employee_portal_enabled")).to be(true)
    expect(oracle_switch_on?(profiled_on_company, "employee_portal.features.delivery_consent")).to be(false)
    expect(oracle_switch_on?(practice_copy_company, "employee_portal_enabled")).to be(false)
    expect(oracle_switch_on?(demo_company, "timekeeping.phone_clock")).to be(true)
    # Phone clock is generally available: an open switch on a live company counts, with none it is off.
    expect(oracle_switch_on?(profiled_on_company, "timekeeping.phone_clock")).to be(true)
    expect(oracle_switch_on?(profiled_off_company, "timekeeping.phone_clock")).to be(false)
  end

  it "matches EmployeeAppSwitch::Enforcement across verified, waiver-with-window, waiver-reader-denied, waiver-no-window, and live-runtime-denied states" do
    employee_app_keys = PlatformModuleCatalog::EMPLOYEE_APP_SWITCH_KEYS
    notes_by_key = employee_app_keys.index_with do |key|
      create(:release_note, :published, organization: organization, title: "EA #{key}", module_switch_key: key)
    end

    scenarios = [
      { name: "verified=true, live=true", verified: true, waiver: false, window: false, demo_reader: true, live_allowed: true },
      { name: "waiver with covering window and demo_reader=true", verified: false, waiver: true, window: true, demo_reader: true, live_allowed: true },
      { name: "waiver with covering window and demo_reader=false", verified: false, waiver: true, window: true, demo_reader: false, live_allowed: true },
      { name: "waiver without covering window", verified: false, waiver: true, window: false, demo_reader: true, live_allowed: true },
      { name: "live runtime denied", verified: true, waiver: false, window: false, demo_reader: true, live_allowed: false }
    ]

    scenarios.each do |scenario|
      EmployeeAppEarlyAccessWindow.open.where(organization: organization).find_each do |open_window|
        open_window.update!(ended_at: Time.current, ended_by: admin, end_reason: "Next parity scenario")
      end
      if scenario[:window]
        EmployeeAppEarlyAccessWindow.create!(
          organization: organization,
          company_ids: [ demo_company.id ],
          expires_on: today + 7.days,
          reason: "Parity waiver test",
          set_by: admin
        )
      end

      allow(EmployeeAppSwitch::Enforcement).to receive(:verified?).and_return(scenario[:verified])
      allow(EmployeeAppSwitch::Enforcement).to receive(:waiver_state?).and_return(scenario[:waiver])
      allow(EmployeeAppSwitch::Enforcement).to receive(:demo_reader_allowed?).and_return(scenario[:demo_reader])
      allow(EmployeeAppSwitch::Enforcement).to receive(:live_runtime_allowed?).and_return(scenario[:live_allowed])

      [ profiled_on_company, demo_company, practice_copy_company ].each do |company|
        scoped_staff = create(:user, organization: organization, company: company, role: "accountant",
          explicit_company_assignments: true)
        create(:company_assignment, user: scoped_staff, company: company,
        workspace_access_level: (company.practice_copy? ? "reviewer" : nil))

        visibility = ReleaseNotes::Visibility.new(
          user: scoped_staff,
          organization: organization,
          audience: "firm_staff",
          company: company
        )
        visible_ids = visibility.visible_notes.map(&:id).to_set

        notes_by_key.each do |switch_key, note|
          expected = oracle_switch_on?(company, switch_key)
          actual = visible_ids.include?(note.id)
          expect(actual).to eq(expected),
            "Enforcement parity mismatch (#{scenario[:name]}) company=#{company.name.inspect} " \
            "switch=#{switch_key.inspect}: visibility=#{actual} vs oracle=#{expected}"
        end
      end
    end
  end
end
