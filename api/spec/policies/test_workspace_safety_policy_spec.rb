# frozen_string_literal: true

require "rails_helper"

RSpec.describe TestWorkspaceSafetyPolicy do
  %w[aire_payroll_cockpits aire_manual_allocations time_tracking_calendars time_tracking_sources].each do |controller|
    it "allows local read views and blocks writes for #{controller}" do
      %w[GET HEAD POST PATCH DELETE].each do |method|
        expect(described_class.blocked?(controller_path: "api/v1/admin/#{controller}",
          action_name: "review", request_method: method)).to eq(!method.in?(%w[GET HEAD]))
      end
    end
  end

  it "blocks W-2GU Copy 1, which has full SSNs, but not the employee copies" do
    expect(described_class.blocked?(controller_path: "api/v1/admin/reports", action_name: "w2_gu_copy_1_drt", request_method: "GET")).to be(true)
    expect(described_class.blocked?(controller_path: "api/v1/admin/reports", action_name: "w2_gu_employee_copies", request_method: "GET")).to be(false)
  end

  it "gives W-2GU Copy 1 the W-2 sign-off's capability" do
    expect(StaffRolePolicy.capability_for(controller_path: "api/v1/admin/reports", action_name: "w2_gu_copy_1_drt"))
      .to eq(StaffRolePolicy.capability_for(controller_path: "api/v1/admin/reports", action_name: "w2_gu_mark_ready"))
    expect(StaffRolePolicy.capability_for(controller_path: "api/v1/admin/reports", action_name: "w2_gu_employee_copies")).to be_nil
  end

  it "blocks organization-wide placeholder email changes in test workspaces while allowing company-local report/clear" do
    expect(described_class.blocked?(controller_path: "api/v1/admin/employee_contact_hygiene", action_name: "mark_placeholder_email", request_method: "POST")).to be(true)
    expect(described_class.blocked?(controller_path: "api/v1/admin/employee_contact_hygiene", action_name: "unmark_placeholder_email", request_method: "DELETE")).to be(true)
    expect(described_class.blocked?(controller_path: "api/v1/admin/employee_contact_hygiene", action_name: "shared_emails", request_method: "GET")).to be(false)
    expect(described_class.blocked?(controller_path: "api/v1/admin/employee_contact_hygiene", action_name: "clear_shared_emails", request_method: "POST")).to be(false)
  end

  it "blocks SSA EFW2C download on practice copies and non-local demos while allowing local demos and gating to client admin" do
    expect(described_class.blocked?(controller_path: "api/v1/admin/w2c_correction_batches", action_name: "efw2c_download", request_method: "GET")).to be(true)

    allow(LocalDeployment).to receive(:local?).and_return(false)
    expect(described_class.blocked?(controller_path: "api/v1/admin/w2c_correction_batches", action_name: "efw2c_download", request_method: "GET", demo: true)).to be(true)

    allow(LocalDeployment).to receive(:local?).and_return(true)
    expect(described_class.blocked?(controller_path: "api/v1/admin/w2c_correction_batches", action_name: "efw2c_download", request_method: "GET", demo: true)).to be(false)

    expect(StaffRolePolicy.capability_for(controller_path: "api/v1/admin/w2c_correction_batches", action_name: "efw2c_download"))
      .to eq(:manage_client_administration)
  end

  it "treats recording several checks issued like recording one: closed in test workspaces, open in a demo" do
    %w[mark_delivered mark_all_delivered].each do |action|
      expect(described_class.blocked?(controller_path: "api/v1/admin/checks", action_name: action, request_method: "POST", demo: false)).to be(true)
      expect(described_class.blocked?(controller_path: "api/v1/admin/checks", action_name: action, request_method: "POST", demo: true)).to be(false)
    end
  end

  it "blocks organization entitlement writes in contained workspaces while allowing organization reads and company entitlement endpoints" do
    [ false, true ].each do |demo|
      expect(described_class.blocked?(controller_path: "api/v1/admin/organizations/entitlements", action_name: "update",
        request_method: "PATCH", demo: demo)).to be(true)
      expect(described_class.blocked?(controller_path: "api/v1/admin/organizations/entitlements", action_name: "show",
        request_method: "GET", demo: demo)).to be(false)
      expect(described_class.blocked?(controller_path: "api/v1/admin/companies/entitlements", action_name: "update",
        request_method: "PATCH", demo: demo)).to be(false)
    end
  end

  it "blocks organization module switch mutations and Tax shared login setting mutations in any contained workspace while allowing read-only inspection" do
    [ false, true ].each do |demo|
      expect(described_class.blocked?(controller_path: "api/v1/admin/organizations/module_switches", action_name: "update", request_method: "PATCH", demo: demo)).to be(true)
      expect(described_class.blocked?(controller_path: "api/v1/admin/organizations/module_switches", action_name: "index", request_method: "GET", demo: demo)).to be(false)
      expect(described_class.blocked?(controller_path: "api/v1/admin/organizations/module_switches", action_name: "show", request_method: "GET", demo: demo)).to be(false)
      expect(described_class.blocked?(controller_path: "api/v1/admin/tax_staff_access_grants", action_name: "update_settings", request_method: "PATCH", demo: demo)).to be(true)
      expect(described_class.blocked?(controller_path: "api/v1/admin/tax_staff_access_grants", action_name: "index", request_method: "GET", demo: demo)).to be(false)
    end
  end

  it "blocks changing the phone number and email clients call from any demo or practice company, while allowing a look" do
    [ false, true ].each do |demo|
      expect(described_class.blocked?(controller_path: "api/v1/admin/organizations/support_contact", action_name: "update", request_method: "PATCH", demo: demo)).to be(true)
      expect(described_class.blocked?(controller_path: "api/v1/admin/organizations/support_contact", action_name: "show", request_method: "GET", demo: demo)).to be(false)
    end
  end

  it "blocks compliance clearance grants and revokes in any contained workspace while allowing the list (#970)" do
    [ false, true ].each do |demo|
      expect(described_class.blocked?(controller_path: "api/v1/admin/organizations/compliance_clearances", action_name: "create", request_method: "POST", demo: demo)).to be(true)
      expect(described_class.blocked?(controller_path: "api/v1/admin/organizations/compliance_clearances", action_name: "revoke", request_method: "POST", demo: demo)).to be(true)
      expect(described_class.blocked?(controller_path: "api/v1/admin/organizations/compliance_clearances", action_name: "index", request_method: "GET", demo: demo)).to be(false)
    end
  end

  it "blocks organization checklist default changes in any contained workspace and keeps company and run checklists usable" do
    [ false, true ].each do |demo|
      expect(described_class.blocked?(controller_path: "api/v1/admin/organizations/checklist_defaults", action_name: "update", request_method: "PATCH", demo: demo)).to be(true)
      expect(described_class.blocked?(controller_path: "api/v1/admin/organizations/checklist_defaults", action_name: "show", request_method: "GET", demo: demo)).to be(false)
      %w[show update].each do |action|
        expect(described_class.blocked?(controller_path: "api/v1/admin/companies/checklist_items", action_name: action, request_method: "PATCH", demo: demo)).to be(false)
      end
      %w[index update].each do |action|
        expect(described_class.blocked?(controller_path: "api/v1/admin/pay_periods/custom_checklist_items", action_name: action, request_method: "PATCH", demo: demo)).to be(false)
      end
    end
    expect(described_class::BLOCKED_ACTIONS.keys).not_to include("api/v1/admin/companies/checklist_items", "api/v1/admin/pay_periods/custom_checklist_items")
  end

  it "keeps saved payees and payment templates usable in every contained company, since they issue nothing" do
    actions = {
      "api/v1/admin/check_payees" => %w[index create update deactivate reactivate],
      "api/v1/admin/check_payment_templates" => %w[index create update deactivate reactivate prefill]
    }
    actions.each do |controller, names|
      names.each do |action|
        [ [ false, false ], [ true, true ], [ true, false ] ].each do |demo, legacy_demo|
          expect(described_class.blocked?(controller_path: controller, action_name: action, request_method: "POST", demo: demo,
            legacy_demo: legacy_demo)).to be(false), "#{controller}##{action} demo=#{demo} legacy=#{legacy_demo}"
        end
      end
    end
    # Creating the payment itself stays closed on practice copies and legacy demos.
    expect(described_class.blocked?(controller_path: "api/v1/admin/non_employee_checks", action_name: "create", request_method: "POST")).to be(true)
  end
end
