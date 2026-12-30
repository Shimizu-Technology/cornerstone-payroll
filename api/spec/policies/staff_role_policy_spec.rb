# frozen_string_literal: true

require "rails_helper"

RSpec.describe StaffRolePolicy do
  describe ".allowed?" do
    let(:organization) { create(:organization) }
    let(:company) { create(:company, organization: organization) }

    expected_roles = {
      staff_workspace: %w[super_admin org_admin admin manager accountant],
      payroll_operations: %w[super_admin org_admin admin manager accountant],
      manage_payroll_fields: %w[super_admin org_admin admin manager accountant],
      use_printer_profiles: %w[super_admin org_admin admin manager accountant],
      create_printer_profiles: %w[super_admin org_admin admin manager accountant],
      manage_printer_profile_library: %w[super_admin org_admin admin manager],
      manage_client_check_settings: %w[super_admin org_admin admin manager],
      view_record_activity: %w[super_admin org_admin admin manager accountant],
      manage_filing_review: %w[super_admin org_admin admin manager accountant],
      manage_client_configuration: %w[super_admin org_admin admin manager],
      manage_client_administration: %w[super_admin org_admin admin manager],
      manage_employee_status: %w[super_admin org_admin admin manager accountant],
      manage_own_aire_account_link: %w[super_admin org_admin admin manager accountant],
      manage_historical_time_reconciliation: %w[super_admin org_admin admin manager accountant],
      manage_organization: %w[super_admin org_admin admin],
      view_whole_team_clocked_in: %w[super_admin org_admin admin],
      manage_organization_modules: %w[super_admin org_admin],
      reveal_hidden_employee_notes: %w[super_admin org_admin],
      manage_platform: %w[super_admin]
    }

    expected_roles.each do |capability, allowed_roles|
      User.roles.each_key do |role|
        expected = allowed_roles.include?(role)

        it "#{expected ? 'allows' : 'denies'} #{role} for #{capability}" do
          user = build(:user, organization: organization, company: company, role: role)

          expect(described_class.allowed?(user, capability)).to eq(expected)
        end
      end
    end

    it "denies a missing user" do
      expect(described_class.allowed?(nil, :staff_workspace)).to be(false)
    end
  end

  describe ".historical_reconciliation_allowed?" do
    it "uses home fallback only when no current unarchived client assignment exists" do
      home = create(:company)
      target = create(:company, organization: home.organization)
      actor = create(:user, role: "accountant", company: home)
      sql_allowed = ->(company) do
        ApplicationRecord.connection.select_value("SELECT historical_time_reconciliation_actor_allowed(#{actor.id}, #{company.id})")
      end
      expect(sql_allowed.call(home)).to be(true)
      expect(sql_allowed.call(target)).to be(false)
      expect(described_class.historical_reconciliation_allowed?(actor, home)).to be(true)
      assignment = create(:company_assignment, user: actor, company: target)
      actor = User.find(actor.id)
      expect(described_class.historical_reconciliation_allowed?(actor, home)).to be(false)
      expect(sql_allowed.call(home)).to be(false)
      expect(sql_allowed.call(target)).to be(true)
      expect(described_class.historical_reconciliation_allowed?(actor, target)).to be(true)
      db_now = ApplicationRecord.connection.select_value("SELECT CURRENT_TIMESTAMP")
      assignment.update!(expires_at: [ 1.minute.ago, db_now - 1.minute ].min)
      actor = User.find(actor.id)
      expect(described_class.historical_reconciliation_allowed?(actor, home)).to be(true)
      expect(described_class.historical_reconciliation_allowed?(actor, target)).to be(false)
      expect(sql_allowed.call(home)).to be(true)
      expect(sql_allowed.call(target)).to be(false)
      home.update!(active: false)
      expect(sql_allowed.call(home)).to be(false)
      expect(described_class.historical_reconciliation_allowed?(actor, home)).to be(false)
      expect(described_class.allowed?(actor, :manage_client_configuration)).to be(false)
      expect(described_class.capability_for(controller_path: "api/v1/admin/aire_payroll_calendars", action_name: "publish"))
        .to eq(:manage_client_configuration)
    end
  end

  describe "high-impact endpoint registry" do
    it "separates retirement evidence and election edits from payroll read access" do
      %w[employee_retirement_year_inputs employee_retirement_elections].each do |resource|
        expect(described_class.capability_for(controller_path: "api/v1/admin/#{resource}", action_name: "index")).to eq(:payroll_operations)
        expect(described_class.capability_for(controller_path: "api/v1/admin/#{resource}", action_name: "create")).to eq(:manage_client_configuration)
      end
      %w[create update].each do |action|
        expect(described_class.capability_for(controller_path: "api/v1/admin/annual_retirement_limits", action_name: action)).to eq(:manage_platform)
      end
    end

    it "lets payroll operations read certified payroll setup and leaves every change to client configuration (CP-0.3, CP-0.4, CP-1.7)" do
      reads = { "projects" => %w[index show], "classifications" => %w[index], "wage_determinations" => %w[index download_document],
                "certifying_officials" => %w[index] }
      writes = {
        "projects" => %w[create update], "regimes" => %w[create update destroy], "classifications" => %w[create update],
        "wage_determinations" => %w[create update upload_document], "wd_rates" => %w[create update destroy import],
        "certifying_officials" => %w[create destroy]
      }
      reads.each do |controller, actions|
        actions.each do |action|
          expect(described_class.capability_for(controller_path: "api/v1/admin/certified_payroll/#{controller}", action_name: action))
            .to eq(:payroll_operations)
        end
      end
      writes.each do |controller, actions|
        actions.each do |action|
          expect(described_class.capability_for(controller_path: "api/v1/admin/certified_payroll/#{controller}", action_name: action))
            .to eq(:manage_client_configuration)
        end
      end
    end

    it "gates the Roles & access guide like the shift review it explains" do
      expect(described_class.capability_for(controller_path: "api/v1/admin/timekeeping_roles_access", action_name: "show"))
        .to eq(:manage_client_configuration)
    end

    it "leaves time locks and cutoffs to Timekeeping::LockAuthority, and who may hold a grant to organization admins" do
      %w[timekeeping_cutoffs timekeeping_period_locks].each do |controller|
        expect(described_class.capability_for(controller_path: "api/v1/admin/#{controller}", action_name: "change")).to eq(:staff_workspace)
      end
      %w[index create revoke].each do |action|
        expect(described_class.capability_for(controller_path: "api/v1/admin/timekeeping_lock_grants", action_name: action))
          .to eq(:manage_time_tracking_lock)
      end
      %w[show update].each do |action|
        expect(described_class.capability_for(controller_path: "api/v1/admin/timekeeping_cutoff_modes", action_name: action))
          .to eq(:manage_time_tracking_lock)
      end
      expect(described_class.capability_for(controller_path: "api/v1/admin/aire_payroll_calendars", action_name: "change_cutoff"))
        .to eq(:manage_time_tracking_lock)
    end

    it "gates hours exports and timekeeping activity like shift review (#883)" do
      {
        "timekeeping_workforce_exports" => %w[show download],
        "timekeeping_activity_history" => %w[index export],
        "timekeeping_today" => %w[show whos_working]
      }.each do |controller, actions|
        actions.each do |action|
          expect(described_class.capability_for(controller_path: "api/v1/admin/#{controller}", action_name: action))
            .to eq(:manage_client_configuration)
        end
      end
    end

    it "references real controller actions" do
      described_class::ACTION_CAPABILITIES.each_key do |endpoint|
        controller_path, action_name = endpoint.split("#", 2)
        controller_class = "#{controller_path.camelize}Controller".constantize

        expect(controller_class.action_methods).to include(action_name), endpoint
      end
    end

    it "references real controllers and known capabilities" do
      described_class::CONTROLLER_CAPABILITIES.each do |controller_path, capability|
        expect { "#{controller_path.camelize}Controller".constantize }.not_to raise_error
        expect(described_class::CAPABILITY_ROLES).to have_key(capability)
      end

      described_class::ACTION_CAPABILITIES.each_value do |capability|
        expect(described_class::CAPABILITY_ROLES).to have_key(capability)
      end
    end

    it "lets payroll staff change worker status but keeps termination on client configuration" do
      %w[deactivate reactivate].each do |action_name|
        expect(described_class.capability_for(controller_path: "api/v1/admin/employees", action_name: action_name))
          .to eq(:manage_employee_status)
      end
      expect(described_class.capability_for(controller_path: "api/v1/admin/employees", action_name: "terminate"))
        .to eq(:manage_client_configuration)
    end

    it "keeps the explicitly reviewed endpoint classifications stable" do
      expect(described_class.capability_for(
        controller_path: "api/v1/admin/pay_periods",
        action_name: "commit"
      )).to be_nil
      expect(described_class.capability_for(
        controller_path: "api/v1/admin/pay_schedule_settings",
        action_name: "update"
      )).to eq(:manage_client_configuration)
      expect(described_class.capability_for(
        controller_path: "api/v1/admin/pay_component_tax_rules",
        action_name: "create"
      )).to eq(:manage_organization)
      expect(described_class.capability_for(
        controller_path: "api/v1/admin/historical_imports",
        action_name: "index"
      )).to eq(:payroll_operations)
      %w[show_aire_account_link create_aire_account_link destroy_aire_account_link].each do |action_name|
        expect(described_class.capability_for(
          controller_path: "api/v1/admin/time_tracking_sources", action_name: action_name
        )).to eq(:manage_own_aire_account_link)
      end
      %w[save_delegation destroy_delegation].each do |action_name|
        expect(described_class.capability_for(
          controller_path: "api/v1/admin/time_tracking_sources", action_name: action_name
        )).to eq(:manage_source_delegations)
      end
      %w[create_manual_allocation retry_manual_allocation].each do |action_name|
        expect(described_class.capability_for(
          controller_path: "api/v1/admin/aire_payroll_cockpits", action_name: action_name
        )).to eq(:manage_historical_time_reconciliation)
      end
      %w[preview apply lock archive_unlinked_workers update_worker verify_cutover update_cutover_review approve_cutover preview_ytd_bridge apply_ytd_bridge].each do |action_name|
        expect(described_class.capability_for(
          controller_path: "api/v1/admin/historical_imports",
          action_name: action_name
        )).to eq(:manage_client_configuration)
      end
      expect(described_class.capability_for(
        controller_path: "api/v1/admin/historical_imports",
        action_name: "download_cutover_evidence"
      )).to eq(:payroll_operations)
      expect(described_class.capability_for(
        controller_path: "api/v1/admin/payroll_filing_responsibilities",
        action_name: "index"
      )).to eq(:payroll_operations)
      expect(described_class.capability_for(
        controller_path: "api/v1/admin/payroll_filing_responsibilities",
        action_name: "upsert"
      )).to eq(:manage_filing_review)
      expect(described_class.capability_for(
        controller_path: "api/v1/admin/printer_profiles",
        action_name: "apply_to_all_companies"
      )).to eq(:manage_printer_profile_library)
      %w[update destroy].each do |action_name|
        expect(described_class.capability_for(
          controller_path: "api/v1/admin/printer_profiles",
          action_name: action_name
        )).to be_nil
      end
      %w[create clone].each do |action_name|
        expect(described_class.capability_for(
          controller_path: "api/v1/admin/printer_profiles",
          action_name: action_name
        )).to eq(:create_printer_profiles)
      end
      %w[apply clear_active].each do |action_name|
        expect(described_class.capability_for(
          controller_path: "api/v1/admin/printer_profiles",
          action_name: action_name
        )).to eq(:use_printer_profiles)
      end
      expect(described_class.capability_for(
        controller_path: "api/v1/admin/organizations",
        action_name: "index"
      )).to eq(:manage_platform)
    end

    it "gates every prior-provider history action with the ordinary payroll operations capability" do
      %w[index preview create save_draft discard_draft activate reverse source_file].each do |action|
        expect(described_class.capability_for(controller_path: "api/v1/admin/prior_provider_histories", action_name: action)).to eq(:payroll_operations)
      end
    end

    it "gates employee notes on payroll_operations and restricts hidden note reveal to super_admin and org_admin" do
      %w[index create hide].each do |action|
        expect(described_class.capability_for(controller_path: "api/v1/admin/employee_notes", action_name: action)).to eq(:payroll_operations)
      end
      expect(described_class.capability_for(controller_path: "api/v1/admin/employee_notes", action_name: "original")).to eq(:reveal_hidden_employee_notes)
    end

    it "gates Form 941-X paired group creation and splitting on manage_filing_review" do
      %w[create_paired_group split_into_paired_group].each do |action|
        expect(described_class.capability_for(controller_path: "api/v1/admin/form_941x_corrections", action_name: action)).to eq(:manage_filing_review)
      end
    end

    it "restricts organization and company entitlement writes to manage_platform while keeping read capabilities scoped" do
      expect(described_class.capability_for(controller_path: "api/v1/admin/organizations/entitlements", action_name: "show")).to eq(:manage_organization)
      expect(described_class.capability_for(controller_path: "api/v1/admin/organizations/entitlements", action_name: "update")).to eq(:manage_platform)
      expect(described_class.capability_for(controller_path: "api/v1/admin/companies/entitlements", action_name: "show")).to eq(:manage_client_administration)
      expect(described_class.capability_for(controller_path: "api/v1/admin/companies/entitlements", action_name: "update")).to eq(:manage_platform)
    end

    it "gates organization module switches and delegated Tax shared login settings on manage_organization_modules" do
      %w[index update].each do |action|
        expect(described_class.capability_for(controller_path: "api/v1/admin/organizations/module_switches", action_name: action))
          .to eq(:manage_organization_modules)
      end
      expect(described_class.capability_for(controller_path: "api/v1/admin/tax_staff_access_grants", action_name: "update_settings"))
        .to eq(:manage_organization_modules)
      expect(described_class.capability_for(controller_path: "api/v1/admin/tax_staff_access_grants", action_name: "index"))
        .to eq(:manage_organization)
    end

    it "gates close-out checklist defaults, company checklist items and run checklist items" do
      expectations = {
        "api/v1/admin/organizations/checklist_defaults" => [ %w[show update], :manage_organization_modules ],
        "api/v1/admin/companies/checklist_items" => [ %w[show update], :manage_client_configuration ],
        "api/v1/admin/pay_periods/custom_checklist_items" => [ %w[index update], :payroll_operations ],
        "api/v1/admin/fulfillment_step_defaults" => [ %w[show update], :manage_client_configuration ],
        "api/v1/admin/pay_periods/fulfillment_steps" => [ %w[create], :payroll_operations ]
      }
      expectations.each do |controller_path, (actions, capability)|
        actions.each do |action|
          expect(described_class.capability_for(controller_path: controller_path, action_name: action)).to eq(capability)
        end
      end
      expect(described_class::CAPABILITY_ROLES.fetch(:manage_organization_modules)).to eq(%w[super_admin org_admin])
      expect(described_class::DELEGATABLE_CAPABILITIES).to include(:manage_client_configuration)
    end
  end
end
