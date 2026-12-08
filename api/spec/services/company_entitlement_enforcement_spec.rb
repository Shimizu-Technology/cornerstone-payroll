# frozen_string_literal: true

require "rails_helper"

# p1.06: every company-scoped shared write layer re-reads PlatformEntitlements
# after its locks and refuses to turn on an unentitled module while the owning
# scope is enforced. Advisory and legacy companies keep working, and turning
# things off always goes through.
RSpec.describe "Company-scoped entitlement enforcement" do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "org_admin") }
  let(:owner) { create(:user, company: company, organization: organization, role: "super_admin") }
  let(:assigner) { PlatformEntitlements::InitialAssigner.new(actor: owner, reason: "Assign the spec plan") }

  def assign_company!(plan_key, target: company, mode: "enforced", addons: [])
    assigner.assign_company!(company: target, plan_key: plan_key, enforcement_mode: mode, addon_module_keys: addons)
  end

  def assign_organization!(mode:, modules: [])
    assigner.assign_organization!(organization: organization, enforcement_mode: mode, enabled_module_keys: modules)
  end

  def view(target = company)
    PlatformEntitlements.for_company(target.reload)
  end

  def demo_company
    create(:company, organization: organization, name: "Demo Diner", payroll_environment: "live", demo: true,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "demo-diner" })
  end

  describe "CompanyView#switch_status" do
    it "reports active, not in plan, readiness pending and ready" do
      expect(view.switch_status("hr.checklists", on: false, readiness_pending: false)).to include(
        combined_status: "entitled_ready", entitled: false, advisory: true, enforcement_mode: "advisory", enforcement_scope: "company",
        owning_module: "company.portals_and_hr"
      )

      assign_company!("base")
      expect(view.switch_status("hr.checklists", on: false, readiness_pending: false))
        .to include(combined_status: "not_in_plan", entitled: false, advisory: false, enforcement_mode: "enforced")
      # A switch left on through a downgrade stays active so it can be turned off.
      expect(view.switch_status("hr.checklists", on: true, readiness_pending: false)).to include(combined_status: "active")
      expect(view.switch_status("payroll.remittance_recording", on: false, readiness_pending: true))
        .to include(combined_status: "entitled_off_readiness_pending", entitled: true, owning_module: "core.payroll")

      assign_company!("portals_hr")
      expect(view.switch_status("hr.checklists", on: false, readiness_pending: true)).to include(combined_status: "entitled_off_readiness_pending")
      expect(view.switch_status("hr.checklists", on: false, readiness_pending: false)).to include(combined_status: "entitled_ready", entitled: true)
      expect(PlatformEntitlements::CompanyView::COMBINED_STATUSES).to eq(%w[not_in_plan entitled_off_readiness_pending entitled_ready active])
    end

    it "grants Register Import through the company add-on or the organization's Firm Operations" do
      assign_organization!(mode: "enforced")
      assign_company!("base")
      expect(view.switch_status("payroll.register_import", on: false, readiness_pending: false))
        .to include(combined_status: "not_in_plan", entitled: false, also_entitled_by: %w[org.firm_ops], owning_module: "company.register_import")

      assign_company!("base", addons: %w[company.register_import])
      expect(view.switch_status("payroll.register_import", on: false, readiness_pending: false)).to include(combined_status: "entitled_ready", entitled: true)

      assign_company!("base")
      assign_organization!(mode: "enforced", modules: %w[org.firm_ops])
      expect(view.switch_status("payroll.register_import", on: false, readiness_pending: false)).to include(combined_status: "entitled_ready", entitled: true)
    end

    it "enforces an organization-owned switch on the organization's mode" do
      key = ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY
      assign_company!("workforce_suite")
      expect(view.switch_status(key, on: false, readiness_pending: false))
        .to include(combined_status: "entitled_ready", advisory: true, enforcement_scope: "organization", enforcement_mode: "advisory")

      assign_organization!(mode: "enforced")
      expect(view.switch_status(key, on: false, readiness_pending: false))
        .to include(combined_status: "not_in_plan", advisory: false, enforcement_mode: "enforced", owning_module: "org.firm_ops")
    end
  end

  describe ModuleSwitch do
    it "refuses turn_on! without the plan while enforced, allows it advisory or entitled, and always allows turning off" do
      advisory = ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: nil)
      ModuleSwitch.turn_off!(company, "hr.checklists", actor: admin, expected_id: advisory.id, reason: "Reset")

      assign_company!("base")
      expect { ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: advisory.id) }
        .to raise_error(PlatformEntitlements::ModuleNotEntitled) { |error|
          expect(error.as_json).to include(code: "module_not_entitled", module_key: "company.portals_and_hr", switch_key: "hr.checklists",
            enforcement_scope: "company")
        }
      expect(CompanyModuleSwitch.where(company: company, key: "hr.checklists").open).to be_empty

      assign_company!("portals_hr")
      entitled = ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: advisory.id)
      assign_company!("base")
      expect(ModuleSwitch.turn_off!(company, "hr.checklists", actor: admin, expected_id: entitled.id, reason: "Plan downgraded"))
        .to have_attributes(off_reason: "Plan downgraded")
    end

    it "refuses an organization-owned switch while the organization is enforced, even for an unassigned company" do
      assign_organization!(mode: "enforced")
      expect(view).to be_legacy
      expect { ModuleSwitch.turn_on!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: admin, expected_id: nil) }
        .to raise_error(PlatformEntitlements::ModuleNotEntitled, /Firm Operations/)

      assign_organization!(mode: "enforced", modules: %w[org.firm_ops])
      expect(ModuleSwitch.turn_on!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: admin, expected_id: nil)).to be_open
    end

    it "refuses turn_on_for_demo! on an enforced demo company without the plan" do
      demo = demo_company
      assign_company!("base", target: demo)
      expect { ModuleSwitch.turn_on_for_demo!(demo, "hr.checklists", actor: admin, expected_id: nil) }
        .to raise_error(PlatformEntitlements::ModuleNotEntitled)
      expect(CompanyModuleSwitch.where(company: demo)).to be_empty

      assign_company!("workforce_suite", target: demo)
      expect(ModuleSwitch.turn_on_for_demo!(demo, "hr.checklists", actor: admin, expected_id: nil)).to be_open
    end
  end

  describe EmployeeAppSwitch::Update do
    it "refuses the demo W-4 helper and preflight before readiness while enforced without the plan" do
      demo = demo_company
      assign_company!("base", target: demo)
      expect { described_class.turn_on_w4_requests_for_demo!(company: demo, actor: admin, reason: "Demo W-4") }
        .to raise_error(PlatformEntitlements::ModuleNotEntitled) { |error| expect(error.switch_key).to eq(EmployeeAppSwitch::W4_REQUESTS) }

      preflight = lambda do
        described_class.new(company: company, actor: admin, changes: { EmployeeAppSwitch::MASTER => true },
          reason: "Pilot", session_claims: nil).preflight!
      end
      # Advisory: only readiness can stop it.
      expect do
        preflight.call
      rescue EmployeeAppSwitch::NotReady
        nil
      end.not_to raise_error

      assign_company!("base")
      expect { preflight.call }.to raise_error(PlatformEntitlements::ModuleNotEntitled)
    end

    it "refuses a ProfileWriter turn-on and still writes a turn-off" do
      assign_company!("base")
      expect do
        Company.transaction do
          OrganizationLock.acquire!(organization.id, mode: "FOR SHARE")
          company.lock!
          EmployeeAppSwitch::ProfileWriter.apply!(company: company, actor: admin, values: { EmployeeAppSwitch::MASTER => true }, reason: "Fixture")
        end
      end.to raise_error(PlatformEntitlements::ModuleNotEntitled)
      expect(company.client_operating_profiles).to be_empty

      company.with_lock do
        EmployeeAppSwitch::ProfileWriter.apply!(company: company, actor: admin, values: { EmployeeAppSwitch::MASTER => false }, reason: "Downgrade")
      end
      expect(EmployeeAppSwitch.stored_values(company).fetch(EmployeeAppSwitch::MASTER)).to be(false)
    end
  end

  describe ClientOperatingProfiles::UpdateService do
    let(:start) { PayrollBusinessClock.today + 7 }

    before { create(:pay_period, company: company, start_date: start, end_date: start + 13, pay_date: start + 18) }

    def save!(changes, lock_version: company.client_operating_profiles.history_order.first&.lock_version || 0)
      described_class.new(company: company.reload, actor: admin, effective_on: start.iso8601, changes: changes,
        reason: "Plan check", lock_version: lock_version).call
    end

    it "refuses turning the client portal on (today or scheduled) while enforced without the plan" do
      assign_company!("base")
      expect { save!({ "client_portal_enabled" => true }) }
        .to raise_error(PlatformEntitlements::ModuleNotEntitled) { |error| expect(error.switch_key).to eq("client_portal_enabled") }
      expect(company.client_operating_profiles).to be_empty

      # The legacy payroll_portals preset fails cleanly on the same check.
      preset = OperatingProfileCatalog::OFFERING_PRESETS.fetch("payroll_portals").slice("hours_source", "client_portal_enabled")
      expect { save!(preset.merge("offering" => "payroll_portals")) }.to raise_error(PlatformEntitlements::ModuleNotEntitled)

      expect(save!({ "tips.default" => "already_paid_out" }).option_value("tips.default")).to eq("already_paid_out")
    end

    it "keeps advisory companies and turning the portal off working" do
      profile = save!({ "client_portal_enabled" => true })
      expect(profile.client_portal_enabled).to be(true)

      assign_company!("base")
      expect(save!({ "tips.default" => "already_paid_out" }).client_portal_enabled).to be(true)
      expect(save!({ "client_portal_enabled" => false }).client_portal_enabled).to be(false)
    end
  end

  describe ClientOperatingProfiles::LifecycleModeActivationService do
    let!(:profile) do
      ClientOperatingProfile.create!(
        ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: PayrollBusinessClock.today).merge(
          offering: "payroll_portals", hours_source: "manual", client_portal_enabled: true, employee_portal_enabled: false,
          options: OperatingProfileCatalog.default_options.deep_merge("client_portal" => { "employee_lifecycle_mode" => "client_managed" }),
          changed_by: admin, reason: "Scheduled client-managed mode"
        )
      )
    end

    before { skip "Employee lifecycle mode is locked" if CompanyFeatures::LOCKED_OFF.include?("client_portal.employee_lifecycle_mode") }

    it "refuses activation, lets ensure_attempted! and the hourly job skip cleanly, then activates once entitled" do
      assign_company!("base")
      expect { described_class.activate!(company: company, actor: admin) }.to raise_error(PlatformEntitlements::ModuleNotEntitled)
      expect(described_class.ensure_attempted!(company)).to be_nil

      expect(Rails.error).not_to receive(:report)
      expect { ActivateScheduledLifecycleModesJob.perform_now }.not_to raise_error
      expect(profile.reload).to have_attributes(lifecycle_mode_activated_at: nil, lifecycle_mode_activation_failed_at: nil)
      expect(AuditLog.where(action: [ described_class::ACTIVATED_AUDIT_ACTION, described_class::BLOCKED_AUDIT_ACTION ])).to be_empty

      assign_company!("portals_hr")
      ActivateScheduledLifecycleModesJob.perform_now
      profile.reload
      expect(profile.lifecycle_mode_activated_at.present? || profile.lifecycle_mode_activation_failed_at.present?).to be(true)
    end
  end
end
