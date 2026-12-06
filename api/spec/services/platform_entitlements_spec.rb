# frozen_string_literal: true

require "rails_helper"

RSpec.describe PlatformEntitlements do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization, client_limit: 5) }
  let(:company) { create(:company, organization: organization) }
  let(:actor) { create(:user, company: company, role: :super_admin) }
  let(:assigner) { PlatformEntitlements::InitialAssigner.new(actor: actor, reason: "Assign the firm plan") }

  def system(&block)
    TenantScope.as_system(reason: "Platform entitlements spec", &block)
  end

  describe ".for_organization / .for_company" do
    it "defaults a legacy organization and company to advisory with Core Payroll only" do
      org_view = system { described_class.for_organization(organization) }
      expect(org_view).to have_attributes(legacy?: true, enforcement_mode: "advisory", enforced?: false, module_keys: [])
      expect(org_view.limits).to include("client_limit" => 5, "staff_seat_limit" => nil, "seasonal_seat_limit" => 0)
      expect(org_view.permits?("org.firm_ops")).to be(true)

      view = system { described_class.for_company(company) }
      expect(view).to have_attributes(legacy?: true, enforcement_mode: "advisory", plan_key: nil, payer_type: nil, module_keys: %w[core.payroll])
      expect(view.permits_switch?("hr.checklists")).to be(true)
    end

    it "keeps an unassigned company advisory inside an enforced organization" do
      system { assigner.assign_organization!(organization: organization, enforcement_mode: "enforced") }

      view = system { described_class.for_company(company) }
      expect(view.organization_view.enforced?).to be(true)
      expect(view).to have_attributes(legacy?: true, enforcement_mode: "advisory")
      expect(view.permits_switch?("hr.checklists")).to be(true)
      # Organization-scoped switches follow the organization's mode.
      expect(view.permits_switch?("payroll.filing_corrections_and_notices")).to be(false)
    end

    it "applies cross-scope precedence and also_entitled_by" do
      system do
        assigner.assign_organization!(organization: organization, enforcement_mode: "enforced", enabled_module_keys: %w[org.firm_ops])
        assigner.assign_company!(company: company, plan_key: "base", enforcement_mode: "enforced")
      end
      view = system { described_class.for_company(company) }

      expect(view.module_keys).to eq(%w[core.payroll])
      expect(view.permits_switch?("payroll.remittance_estimates")).to be(true)
      expect(view.permits_switch?("hr.checklists")).to be(false)
      expect(view.permits_switch?("employee_portal_enabled")).to be(false)
      expect(view.permits_switch?("payroll.filing_corrections_and_notices")).to be(true)
      expect(view.switch_entitled?("payroll.register_import")).to be(true)
      expect(view.entitled?("org.website")).to be(true)
      expect(view.permits?("org.tax_practice")).to be(false)
    end

    it "grants Register Import through the company add-on without Firm Operations" do
      system { assigner.assign_company!(company: company, plan_key: "portals_hr", addon_module_keys: %w[company.register_import], enforcement_mode: "enforced") }
      view = system { described_class.for_company(company) }
      expect(view.switch_entitled?("payroll.register_import")).to be(true)
      expect(view.permits_switch?("hr.checklists")).to be(true)
      expect(view.permits_switch?("timekeeping.phone_clock")).to be(false)
    end

    it "treats a practice copy as holding no entitlements" do
      practice = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")
      view = system { described_class.for_company(practice) }
      expect(view).to have_attributes(practice_copy?: true, legacy?: false, enforcement_mode: "advisory", module_keys: [])
    end
  end

  describe PlatformEntitlements::InitialAssigner do
    it "writes version 1 effective Guam today with an insert-only audit entry and seeded client limit" do
      travel_to Time.utc(2026, 12, 6, 15, 0) do # Dec 7 in Guam
        record = system do
          assigner.assign_organization!(organization: organization, enforcement_mode: "advisory", enabled_module_keys: %w[org.tax_practice])
        end
        expect(record).to have_attributes(version: 1, effective_on: Date.new(2026, 12, 7), superseded_at: nil, changed_by_id: actor.id,
          reason: "Assign the firm plan")
        expect(record.limits).to eq("client_limit" => 5, "seasonal_seat_limit" => 0, "custom_domain_limit" => 1)
        expect(record.module_keys).to eq(%w[org.tax_practice org.website])

        audit = system { AuditLog.find_by!(action: "organization_entitlements#assigned", record_id: record.id) }
        expect(audit).to have_attributes(organization_id: organization.id, company_id: nil, user_id: actor.id, event_category: "configuration")
        expect(audit.metadata).to include("version" => 1, "reason" => "Assign the firm plan", "before" => nil)
      end
    end

    it "supersedes a same-day row and closes a prior-day row with ends_on yesterday" do
      travel_to Time.utc(2026, 12, 5, 0, 0) do
        system { assigner.assign_company!(company: company, plan_key: "base", enforcement_mode: "advisory") }
      end
      travel_to Time.utc(2026, 12, 6, 0, 0) do
        system do
          assigner.assign_company!(company: company, plan_key: "portals_hr", enforcement_mode: "advisory")
          assigner.assign_company!(company: company, plan_key: "workforce_suite", enforcement_mode: "enforced", payer_type: "client")
        end
      end

      rows = system { CompanyEntitlement.where(company: company).order(:version).to_a }
      expect(rows.map(&:version)).to eq([ 1, 2, 3 ])
      expect(rows[0]).to have_attributes(effective_on: Date.new(2026, 12, 5), ends_on: Date.new(2026, 12, 5))
      expect(rows[0].superseded_at).to be_present
      expect(rows[1]).to have_attributes(effective_on: Date.new(2026, 12, 6), ends_on: nil)
      expect(rows[1].superseded_at).to be_present
      expect(rows[2]).to have_attributes(plan_key: "workforce_suite", payer_type: "client", superseded_at: nil, ends_on: nil)
      expect(system { AuditLog.where(action: "company_entitlements#assigned", company_id: company.id).count }).to eq(3)
    end

    it "syncs organizations.client_limit when an explicit client limit is assigned" do
      system { assigner.assign_organization!(organization: organization, enforcement_mode: "enforced", limits: { client_limit: nil }) }
      expect(organization.reload.client_limit).to be_nil
      expect(system { PlatformEntitlements.for_organization(organization) }.limits["client_limit"]).to be_nil
    end

    it "defaults payer_type to firm, rejects an unknown payer and requires a reason" do
      record = system { assigner.assign_company!(company: company, plan_key: "base", enforcement_mode: "advisory") }
      expect(record.payer_type).to eq("firm")

      expect { system { assigner.assign_company!(company: company, plan_key: "base", enforcement_mode: "advisory", payer_type: "agency") } }
        .to raise_error(ActiveRecord::RecordInvalid, /Payer type/)
      blank = PlatformEntitlements::InitialAssigner.new(actor: actor, reason: "  ")
      expect { system { blank.assign_company!(company: company, plan_key: "base", enforcement_mode: "advisory") } }
        .to raise_error(ActiveRecord::RecordInvalid, /Reason/)
      expect(system { CompanyEntitlement.where(company: company).count }).to eq(1)
    end

    it "defaults the company custom domain limit when the website add-on is entitled" do
      record = system do
        assigner.assign_company!(company: company, plan_key: "base", addon_module_keys: %w[company.website], enforcement_mode: "advisory")
      end
      expect(record.limits).to eq("custom_domain_limit" => 1)
    end

    it "refuses practice copies and allows demo companies" do
      practice = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")
      expect { system { assigner.assign_company!(company: practice, plan_key: "base", enforcement_mode: "advisory") } }
        .to raise_error(PlatformEntitlements::InitialAssigner::PracticeCopyRefused)

      demo = create(:company, organization: organization, payroll_environment: "live", demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "entitlement-demo" })
      record = system { assigner.assign_company!(company: demo, plan_key: "workforce_suite", enforcement_mode: "enforced") }
      expect(record).to be_persisted
    end

    it "runs under its own scope when the caller has none" do
      allow(RlsContextGuard).to receive(:mode).and_return("raise")
      record = assigner.assign_company!(company: company, plan_key: "base", enforcement_mode: "advisory")
      expect(record).to be_persisted
      org_record = assigner.assign_organization!(organization: organization, enforcement_mode: "advisory")
      expect(org_record).to be_persisted
    end

    it "rejects conflicting tenant scopes and allows system scope for company assignment" do
      allow(RlsContextGuard).to receive(:mode).and_return("raise")
      other_company = create(:company, organization: organization)

      expect do
        TenantScope.with_company(other_company.id) do
          assigner.assign_company!(company: company, plan_key: "base", enforcement_mode: "advisory")
        end
      end.to raise_error(TenantScope::ConflictingContextError)

      expect do
        TenantScope.with_company(company.id) do
          assigner.assign_organization!(organization: organization, enforcement_mode: "advisory")
        end
      end.to raise_error(TenantScope::ConflictingContextError)

      record = TenantScope.as_system(reason: "Verify system scope assignment") do
        assigner.assign_company!(company: company, plan_key: "base", enforcement_mode: "advisory")
      end
      expect(record).to be_persisted
    end
  end

  describe PlatformEntitlements::Capacity do
    it "counts active live payroll clients only" do
      company
      create(:company, organization: organization)
      create(:company, organization: organization, active: false)
      create(:company, organization: organization, payroll_environment: "live", demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "capacity-demo" })
      create(:company, organization: organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")
      create(:company)

      expect(described_class.active_live_payroll_client_count(organization)).to eq(2)
      expect(Company.live_payroll.active.where(organization: organization).count).to eq(2)
    end

    it "counts active billable staff and excludes super admins, clients, employees and inactive staff" do
      %i[org_admin admin manager accountant tax_only].each { |role| create(:user, company: company, role: role) }
      create(:user, company: company, role: :manager, active: false)
      %i[super_admin client employee portal_employee].each { |role| create(:user, company: company, role: role) }
      create(:user, role: :admin)

      expect(described_class.billable_staff_seat_count(organization)).to eq(5)
    end

    it "adds seasonal seats through seasonal_seats_active_until on the Guam calendar" do
      system do
        assigner.assign_organization!(organization: organization, enforcement_mode: "enforced",
          limits: { staff_seat_limit: 3, seasonal_seat_limit: 2 }, seasonal_seats_active_until: Date.new(2026, 12, 6))
      end
      view = system { PlatformEntitlements.for_organization(organization) }

      travel_to Time.utc(2026, 12, 6, 13, 59) do # Dec 6, 23:59 Guam
        expect(described_class.seasonal_boost_active?(view)).to be(true)
        expect(described_class.staff_seat_capacity(view)).to eq(5)
      end
      travel_to Time.utc(2026, 12, 6, 14, 0) do # Dec 7, 00:00 Guam
        expect(described_class.seasonal_boost_active?(view)).to be(false)
        expect(described_class.staff_seat_capacity(view)).to eq(3)
      end
    end
  end

  describe PlatformEntitlements::ConflictChecker do
    it "respects also_entitled_by for payroll.register_import across company and organization scopes" do
      open_switch = CompanyModuleSwitch.new(id: 99, company: company, key: "payroll.register_import", turned_on_at: Time.current)
      allow(CompanyModuleSwitch).to receive(:open).and_return(
        instance_double(ActiveRecord::Relation, where: instance_double(ActiveRecord::Relation, order: [ open_switch ]))
      )

      org_with_firm_ops = PlatformEntitlements::OrganizationView.new(
        organization,
        OrganizationEntitlement.new(organization: organization, enforcement_mode: "enforced", enabled_module_keys: %w[org.firm_ops])
      )
      org_without_firm_ops = PlatformEntitlements::OrganizationView.new(
        organization,
        OrganizationEntitlement.new(organization: organization, enforcement_mode: "enforced", enabled_module_keys: [])
      )
      company_base_enforced = CompanyEntitlement.new(company: company, organization: organization, plan_key: "base",
        addon_module_keys: [], enforcement_mode: "enforced")
      company_with_addon = CompanyEntitlement.new(company: company, organization: organization, plan_key: "base",
        addon_module_keys: %w[company.register_import], enforcement_mode: "enforced")

      # Entitled via org.firm_ops -> no conflict
      via_org = described_class.for_company(
        company: company,
        proposed_view: PlatformEntitlements::CompanyView.new(company, company_base_enforced, org_with_firm_ops)
      )
      expect(via_org[:company_switches]).to be_empty

      # Entitled via company.register_import -> no conflict
      via_company = described_class.for_company(
        company: company,
        proposed_view: PlatformEntitlements::CompanyView.new(company, company_with_addon, org_without_firm_ops)
      )
      expect(via_company[:company_switches]).to be_empty

      # Neither entitled under enforced mode -> blocking conflict
      unentitled = described_class.for_company(
        company: company,
        proposed_view: PlatformEntitlements::CompanyView.new(company, company_base_enforced, org_without_firm_ops)
      )
      expect(unentitled[:has_blocking_conflicts]).to be(true)
      expect(unentitled[:company_switches]).to contain_exactly(
        include(key: "payroll.register_import", owning_module: "company.register_import",
          also_entitled_by: %w[org.firm_ops], blocking: true)
      )
    end
  end
end
