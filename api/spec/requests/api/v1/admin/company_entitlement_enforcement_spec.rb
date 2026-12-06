# frozen_string_literal: true

require "rails_helper"

# p1.06: combined switch status on the module switches screen, and 403
# module_not_entitled from the staff write endpoints while a company's (or,
# for an organization-owned switch, its organization's) plan is enforced.
RSpec.describe "Company entitlement enforcement (staff)", type: :request do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:actor) { create(:user, company: company, organization: organization, role: "org_admin") }
  let(:owner) { create(:user, company: company, organization: organization, role: "super_admin") }
  let(:assigner) { PlatformEntitlements::InitialAssigner.new(actor: owner, reason: "Assign the spec plan") }
  let(:headers) { { "X-Company-Id" => company.id.to_s } }
  let(:switches_path) { "/api/v1/admin/companies/#{company.id}/module_switches" }
  let(:profile_path) { "/api/v1/admin/companies/#{company.id}/operating_profile" }

  before do
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(actor)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(actor.id)
  end

  def assign_company!(plan_key, mode: "enforced", addons: [])
    assigner.assign_company!(company: company, plan_key: plan_key, enforcement_mode: mode, addon_module_keys: addons)
  end

  def assign_organization!(mode:, modules: [])
    assigner.assign_organization!(organization: organization, enforcement_mode: mode, enabled_module_keys: modules)
  end

  def statuses
    get switches_path, headers: headers
    expect(response).to have_http_status(:ok), response.body
    body = response.parsed_body
    (body.fetch("modules") + body.fetch("forthcoming_switches")).index_by { |row| row.fetch("key") }
  end

  def expect_not_entitled(switch_key:, module_key: "company.portals_and_hr")
    expect(response).to have_http_status(:forbidden), response.body
    expect(response.parsed_body).to include("code" => "module_not_entitled", "module_key" => module_key, "switch_key" => switch_key)
  end

  describe "GET module_switches" do
    it "reports every combined status with its entitlement metadata" do
      assign_company!("portals_hr")
      ModuleSwitch.turn_on!(company, "hr.checklists", actor: actor, expected_id: nil)
      assign_company!("base")

      rows = statuses
      # Left on through the downgrade: still active, so it can be turned off.
      expect(rows.fetch("hr.checklists")).to include("on" => true, "combined_status" => "active", "entitled" => false)
      expect(rows.fetch("hr.policies")).to include(
        "combined_status" => "not_in_plan", "owning_module" => "company.portals_and_hr", "entitled" => false,
        "enforcement_mode" => "enforced", "enforcement_scope" => "company", "advisory" => false
      )
      # Core Payroll: entitled, blocked by readiness (no pay schedule yet).
      expect(rows.fetch("payroll.remittance_estimates")).to include("combined_status" => "entitled_off_readiness_pending", "entitled" => true)
      expect(rows.fetch("payroll.remittance_estimates").fetch("activation_blocker")).to be_present
      # Core Payroll: entitled with nothing left to check.
      expect(rows.fetch("payroll.remittance_recording")).to include("combined_status" => "entitled_ready", "owning_module" => "core.payroll")
      expect(rows.values.pluck("combined_status").uniq)
        .to match_array(%w[active not_in_plan entitled_off_readiness_pending entitled_ready])
    end

    it "keeps a legacy company advisory and maps the organization-owned and cross-scope switches" do
      rows = statuses
      expect(rows.fetch("hr.w4_summary")).to include("combined_status" => "entitled_ready", "advisory" => true, "entitled" => false)
      expect(rows.fetch("payroll.register_import")).to include(
        "on" => false, "owning_module" => "company.register_import", "also_entitled_by" => [ "org.firm_ops" ],
        "combined_status" => "entitled_off_readiness_pending", "advisory" => true
      )

      assign_organization!(mode: "enforced")
      assign_company!("workforce_suite")
      rows = statuses
      expect(rows.fetch(ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)).to include(
        "combined_status" => "not_in_plan", "owning_module" => "org.firm_ops", "enforcement_scope" => "organization",
        "enforcement_mode" => "enforced"
      )
      expect(rows.fetch("hr.w4_summary")).to include("combined_status" => "entitled_ready", "advisory" => false)
      expect(rows.fetch("payroll.register_import")).to include("combined_status" => "not_in_plan", "entitled" => false)

      assign_company!("workforce_suite", addons: %w[company.register_import])
      expect(statuses.fetch("payroll.register_import")).to include("entitled" => true, "combined_status" => "entitled_off_readiness_pending")

      assign_company!("workforce_suite")
      assign_organization!(mode: "enforced", modules: %w[org.firm_ops])
      rows = statuses
      expect(rows.fetch("payroll.register_import")).to include("entitled" => true)
      expect(rows.fetch(ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)).to include("combined_status" => "entitled_ready", "entitled" => true)
    end
  end

  describe "PATCH module_switches" do
    def toggle(key, **attributes)
      patch switches_path, params: { key: key }.merge(attributes), headers: headers, as: :json
    end

    it "answers 403 module_not_entitled while enforced, and still turns a switch off" do
      assign_company!("portals_hr")
      toggle("hr.checklists", on: true, expected_id: nil)
      expect(response).to have_http_status(:ok), response.body
      activation_id = CompanyModuleSwitch.find_by!(company: company, key: "hr.checklists").id

      assign_company!("base")
      toggle("hr.policies", on: true, expected_id: nil)
      expect_not_entitled(switch_key: "hr.policies")
      expect(CompanyModuleSwitch.where(company: company, key: "hr.policies")).to be_empty

      assign_organization!(mode: "enforced")
      toggle(ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, on: true, expected_id: nil)
      expect_not_entitled(switch_key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, module_key: "org.firm_ops")
      expect(response.parsed_body).to include("enforcement_scope" => "organization")

      toggle("hr.checklists", on: false, expected_id: activation_id, reason: "Plan downgraded")
      expect(response).to have_http_status(:ok), response.body
      expect(statuses.fetch("hr.checklists")).to include("on" => false, "combined_status" => "not_in_plan")
    end

    it "lets an advisory company turn a switch on" do
      assign_company!("base", mode: "advisory")
      toggle("hr.w4_summary", on: true, expected_id: nil)
      expect(response).to have_http_status(:ok), response.body
      expect(statuses.fetch("hr.w4_summary")).to include("combined_status" => "active", "advisory" => true)
    end
  end

  describe "operating profile" do
    let(:start) { PayrollBusinessClock.today + 7 }

    before { create(:pay_period, company: company, start_date: start, end_date: start + 13, pay_date: start + 18) }

    def save_profile(changes)
      patch profile_path, params: { effective_on: start.iso8601, changes: changes, reason: "Plan check",
        lock_version: company.client_operating_profiles.history_order.first&.lock_version || 0 }, headers: headers, as: :json
    end

    it "answers 403 module_not_entitled for turning the client portal on, and saves other edits" do
      assign_company!("base")
      save_profile({ "client_portal_enabled" => true })
      expect_not_entitled(switch_key: "client_portal_enabled")
      expect(company.client_operating_profiles).to be_empty

      save_profile({ "tips.default" => "already_paid_out" })
      expect(response).to have_http_status(:ok), response.body

      assign_company!("portals_hr")
      save_profile({ "client_portal_enabled" => true })
      expect(response).to have_http_status(:ok), response.body
    end

    it "answers 403 module_not_entitled for lifecycle mode activation" do
      skip "Employee lifecycle mode is locked" if CompanyFeatures::LOCKED_OFF.include?("client_portal.employee_lifecycle_mode")

      ClientOperatingProfile.create!(
        ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: PayrollBusinessClock.today).merge(
          offering: "payroll_portals", hours_source: "manual", client_portal_enabled: true, employee_portal_enabled: false,
          options: OperatingProfileCatalog.default_options.deep_merge("client_portal" => { "employee_lifecycle_mode" => "client_managed" }),
          changed_by: actor, reason: "Scheduled client-managed mode"
        )
      )
      assign_company!("base")
      post "#{profile_path}/activate_lifecycle_mode", headers: headers, as: :json
      expect_not_entitled(switch_key: "client_portal_enabled")
    end
  end
end
