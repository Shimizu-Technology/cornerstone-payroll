# frozen_string_literal: true

require "rails_helper"

RSpec.describe "ModuleSwitch demo activation", type: :request do
  include EmployeeLinkHelpers

  let(:organization) { create(:organization, client_limit: 5) }
  let(:live_company) { create(:company, organization: organization, name: "Live Client Co") }
  let(:admin) { create(:user, company: live_company, organization: organization, role: "admin", clerk_id: "demo_switch_admin") }
  let(:accountant) { create(:user, company: live_company, organization: organization, role: "accountant") }
  let(:demo_company) do
    create(:company,
      organization: organization,
      name: "Harbor Finch Kitchen",
      payroll_environment: "live",
      demo: true,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-finch-kitchen" })
  end
  let(:practice_copy) do
    create(:company,
      organization: organization,
      name: "Live Client Sandbox",
      payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox",
      migration_rehearsal_status: "ready",
      migration_source_company: live_company)
  end

  describe "ModuleSwitch.turn_on_for_demo!" do
    it "refuses non-demo live companies and writes no switch or audit row" do
      expect do
        ModuleSwitch.turn_on_for_demo!(live_company, "hr.checklists", actor: admin, expected_id: nil)
      end.to raise_error(ModuleSwitch::Forbidden, /only for demo companies/)

      expect(CompanyModuleSwitch.where(company: live_company)).to be_empty
      expect(AuditLog.where(company_id: live_company.id, action: "module_switch#turned_on")).to be_empty
    end

    it "rechecks the persisted company under FOR KEY SHARE and refuses a stale in-memory demo object" do
      stale_live = Company.find(live_company.id)
      stale_live.demo = true

      expect(stale_live.demo?).to be(true)
      expect do
        ModuleSwitch.turn_on_for_demo!(stale_live, "hr.checklists", actor: admin, expected_id: nil)
      end.to raise_error(ModuleSwitch::Forbidden, /only for demo companies/)

      expect(CompanyModuleSwitch.where(company: live_company)).to be_empty
      expect(AuditLog.where(company_id: live_company.id, action: "module_switch#turned_on")).to be_empty
    end

    it "refuses practice copies" do
      expect do
        ModuleSwitch.turn_on_for_demo!(practice_copy, "hr.checklists", actor: admin, expected_id: nil)
      end.to raise_error(ModuleSwitch::Forbidden, /only for demo companies/)

      expect(CompanyModuleSwitch.where(company: practice_copy)).to be_empty
    end

    it "refuses non-admin operators" do
      create(:company_assignment, user: accountant, company: demo_company)
      expect do
        ModuleSwitch.turn_on_for_demo!(demo_company, "hr.checklists", actor: accountant, expected_id: nil)
      end.to raise_error(ModuleSwitch::Forbidden, /Staff administrator access required/)
    end

    it "still enforces parent order, pto block, and readiness checks on demo companies" do
      expect do
        ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_digital", actor: admin, expected_id: nil,
          checks: { "staff_script" => "Passed" })
      end.to raise_error(ModuleSwitch::Invalid, /Turn on Paper W-4 summary first/)

      expect do
        ModuleSwitch.turn_on_for_demo!(demo_company, "hr.pto_handoff", actor: admin, expected_id: nil)
      end.to raise_error(ModuleSwitch::Invalid, /payroll PTO/)

      ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_summary", actor: admin, expected_id: nil)
      expect do
        ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_digital", actor: admin, expected_id: nil, checks: {})
      end.to raise_error(ModuleSwitch::Invalid, /readiness check/)
    end

    it "activates SECOND_FACTOR_KEYS on demo companies with full audit evidence" do
      ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_summary", actor: admin, expected_id: nil)
      activation = ModuleSwitch.turn_on_for_demo!(
        demo_company,
        "hr.w4_digital",
        actor: admin,
        expected_id: nil,
        checks: { "staff_script" => "Demo walkthrough" },
        reason: "Demo company setup"
      )

      expect(activation).to be_open
      expect(activation.turned_on_by).to eq(admin)
      expect(activation.checks).to contain_exactly(include(
        "key" => "staff_script",
        "result" => "Demo walkthrough"
      ))

      audit = AuditLog.where(company_id: demo_company.id, action: "module_switch#turned_on", record_id: activation.id).last
      expect(audit).to be_present
      expect(audit.user_id).to eq(admin.id)
      expect(audit.metadata).to include(
        "key" => "hr.w4_digital",
        "demo_setup" => true,
        "reason" => "Demo company setup",
        "operator_user_id" => admin.id,
        "second_factor_waived_for_demo" => true
      )
    end

    it "enforces W4GoLiveGates on hr.w4_assisted_signing (blocks without proxy secret, records server-computed checks with proxy secret)" do
      ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_summary", actor: admin, expected_id: nil)
      ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_digital", actor: admin, expected_id: nil,
        checks: { "staff_script" => "Demo walkthrough" })

      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with(AssistedW4ProxyIp::SECRET_ENV).and_return(nil)

      expect do
        ModuleSwitch.turn_on_for_demo!(demo_company, W4AssistedSigning::SWITCH_KEY, actor: admin, expected_id: nil, checks: {})
      end.to raise_error(ModuleSwitch::NotReady) { |err| expect(err.failures.map(&:key)).to eq([ "assisted_proxy" ]) }
      expect(ModuleSwitch.on?(demo_company, W4AssistedSigning::SWITCH_KEY)).to be(false)

      allow(ENV).to receive(:[]).with(AssistedW4ProxyIp::SECRET_ENV).and_return("test-proxy-secret")
      expect do
        ModuleSwitch.turn_on_for_demo!(demo_company, W4AssistedSigning::SWITCH_KEY, actor: admin, expected_id: nil,
          checks: { "manual" => "disallowed" })
      end.to raise_error(ModuleSwitch::Invalid, /computed by the server/)

      activation = ModuleSwitch.turn_on_for_demo!(demo_company, W4AssistedSigning::SWITCH_KEY, actor: admin, expected_id: nil, checks: {})
      expect(activation).to be_open
      expect(activation.checks.pluck("key")).to eq(%w[w4_digital drt_answer counsel_assisted_text lock_in_guard assisted_proxy])
    end
  end

  describe "EmployeeAppSwitch::Update.turn_on_w4_requests_for_demo!" do
    it "refuses live companies, stale in-memory demo objects, and practice copies" do
      expect do
        EmployeeAppSwitch::Update.turn_on_w4_requests_for_demo!(company: live_company, actor: admin, reason: "Demo setup")
      end.to raise_error(EmployeeAppSwitch::Forbidden, /only for demo companies/)

      stale_live = Company.find(live_company.id)
      stale_live.demo = true
      expect do
        EmployeeAppSwitch::Update.turn_on_w4_requests_for_demo!(company: stale_live, actor: admin, reason: "Demo setup")
      end.to raise_error(EmployeeAppSwitch::Forbidden, /only for demo companies/)

      expect do
        EmployeeAppSwitch::Update.turn_on_w4_requests_for_demo!(company: practice_copy, actor: admin, reason: "Demo setup")
      end.to raise_error(EmployeeAppSwitch::Forbidden, /only for demo companies/)
    end
  end

  describe "ModuleSwitch.turn_on! and HTTP controller second-factor gate" do
    it "keeps second-factor enforcement intact on ModuleSwitch.turn_on! for both live and demo companies" do
      [ live_company, demo_company ].each do |target|
        ModuleSwitch.turn_on!(target, "hr.w4_summary", actor: admin, expected_id: nil)
        expect do
          ModuleSwitch.turn_on!(target, "hr.w4_digital", actor: admin, expected_id: nil,
            checks: { "staff_script" => "Walkthrough" }, session_claims: nil)
        end.to raise_error(ModuleSwitch::StepUpRequired)
      end
    end

    it "returns the MFA enrollment 403 payload via HTTP even for a demo company when second factor is not enrolled" do
      ModuleSwitch.turn_on!(demo_company, "hr.w4_summary", actor: admin, expected_id: nil)

      allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(admin)
      allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(admin.id)

      patch "/api/v1/admin/companies/#{demo_company.id}/module_switches",
        params: { key: "hr.w4_digital", on: true, expected_id: nil, checks: { staff_script: "Walkthrough" } },
        headers: { "X-Company-Id" => demo_company.id.to_s },
        as: :json

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq(
        "code" => MfaPolicy::ENROLLMENT_REQUIRED_CODE,
        "error" => "Set up two-step sign-in on your own account before turning on Digital W-4."
      )
      expect(ModuleSwitch.on?(demo_company, "hr.w4_digital")).to be(false)
    end

    it "returns the second-factor reverification 403 payload via HTTP when second factor is stale on a demo company" do
      ModuleSwitch.turn_on!(demo_company, "hr.w4_summary", actor: admin, expected_id: nil)

      patch "/api/v1/admin/companies/#{demo_company.id}/module_switches",
        params: { key: "hr.w4_digital", on: true, expected_id: nil, checks: { staff_script: "Walkthrough" } },
        headers: bearer(admin.clerk_id, fva: [ 0, 30 ], two_factor_enabled: true).merge("X-Company-Id" => demo_company.id.to_s),
        as: :json

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq(
        "clerk_error" => {
          "type" => "forbidden",
          "reason" => "reverification-error",
          "metadata" => {
            "reverification" => {
              "level" => "second_factor",
              "afterMinutes" => MfaPolicy::STEP_UP_MAX_AGE_MINUTES
            }
          }
        }
      )
      expect(ModuleSwitch.on?(demo_company, "hr.w4_digital")).to be(false)
    end
  end
end
