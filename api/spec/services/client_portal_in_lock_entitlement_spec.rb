# frozen_string_literal: true

require "rails_helper"

# p1.06 review: client write services that already hold the Company lock
# re-read the client portal entitlement inside it, so a plan downgrade can't
# slip between the controller's pre-check and the write. Staff callers and
# advisory companies are never gated here.
RSpec.describe "Client portal entitlement inside the company lock" do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, client_payroll_approval_required: true) }
  let(:owner) { create(:user, company: company, organization: organization, role: "super_admin") }
  let(:staff) { create(:user, company: company, organization: organization, role: "org_admin") }
  let(:client) do
    create(:user, company: company, organization: organization, role: "client").tap { |user| CompanyAssignment.create!(user: user, company: company) }
  end
  let(:assigner) { PlatformEntitlements::InitialAssigner.new(actor: owner, reason: "Assign the spec plan") }

  def assign_company!(plan_key, mode: "enforced")
    assigner.assign_company!(company: company, plan_key: plan_key, enforcement_mode: mode, addon_module_keys: [])
  end

  describe PlatformEntitlements, ".with_portal_write_locks" do
    it "refuses an enforced Base company for a client and leaves staff on the default chain" do
      assign_company!("base")
      expect { described_class.with_portal_write_locks(company, actor: client, expected_organization_id: organization.id) { flunk } }
        .to raise_error(PlatformEntitlements::ModuleNotEntitled) { |error| expect(error.module_key).to eq("company.portals_and_hr") }

      expect(OrganizationLock).to receive(:lock_all!).with([ organization.id ], hash_including(mode: "FOR KEY SHARE")).and_call_original
      locked = described_class.with_portal_write_locks(company, actor: staff, expected_organization_id: organization.id) { |locks| locks[:company] }
      expect(locked).to eq(company)
    end

    it "refuses a client who can't open the company any more" do
      assign_company!("portals_hr")
      CompanyAssignment.where(user: client).delete_all
      client.update_columns(explicit_company_assignments: true)
      expect { described_class.with_portal_write_locks(company, actor: client, expected_organization_id: organization.id) { flunk } }
        .to raise_error(UserCompanyAccessLocks::ClientAccessChanged)
    end

    it "takes Organization FOR SHARE for a client write that is entitled" do
      assign_company!("portals_hr")
      expect(OrganizationLock).to receive(:lock_all!).with([ organization.id ], hash_including(mode: "FOR SHARE")).and_call_original
      expect(described_class.with_portal_write_locks(company, actor: client, expected_organization_id: organization.id) { :written })
        .to eq(:written)
    end
  end

  describe ClientEmployeeUpdateService do
    let!(:employee) { create(:employee, company: company, phone: "671-555-0100") }

    def update!(actor, phone)
      described_class.new(employee: employee.reload, company: company.reload, requested_by: actor, attrs: { phone: phone }).update!
    end

    def create!(actor)
      described_class.new(employee: Employee.new(company: company), company: company.reload, requested_by: actor,
        attrs: { first_name: "Quinn", last_name: "Example" }).create!
    end

    it "refuses a client update or create for an enforced Base company inside the lock" do
      assign_company!("base")
      expect { update!(client, "671-555-0199") }.to raise_error(PlatformEntitlements::ModuleNotEntitled)
      expect { create!(client) }.to raise_error(PlatformEntitlements::ModuleNotEntitled)
      expect(employee.reload.phone).to eq("671-555-0100")
      expect(EmployeeChangeRequest.where(company: company)).to be_empty
    end

    it "checks after taking the company lock" do
      assign_company!("base")
      expect(company).to receive(:lock!).ordered.and_call_original
      expect(PlatformEntitlements).to receive(:require_module!).ordered.and_call_original
      expect do
        described_class.new(employee: employee, company: company, requested_by: client, attrs: { phone: "671-555-0199" }).update!
      end.to raise_error(PlatformEntitlements::ModuleNotEntitled)
    end

    it "keeps staff callers and advisory companies working" do
      expect { update!(client, "671-555-0111") }.not_to raise_error

      assign_company!("base")
      expect { update!(staff, "671-555-0122") }.not_to raise_error
    end
  end

  describe PayrollReview::RevisionService do
    before do
      ensure_verified_test_tax_years(2024, 2026)
    end

    let!(:employee) { create(:employee, company: company) }
    let!(:pay_period) { create(:pay_period, company: company, status: "calculated", calculated_at: Time.current) }
    let!(:revision) do
      create(:payroll_item, company: company, pay_period: pay_period, employee: employee,
        hours_worked: 80, gross_pay: 1_600, total_deductions: 250, net_pay: 1_350)
      service = described_class.new(pay_period: pay_period, actor: staff)
      service.issue!.tap do
        pay_period.update!(status: "approved")
        service.publish!
      end
    end

    def client_approve!
      described_class.new(pay_period: pay_period, actor: client).approve!(approver: client, recorded_by: client,
        method: "client_portal", acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT, revision_id: revision.id)
    end

    it "refuses client approve and request changes for an enforced Base company" do
      assign_company!("base")
      expect { client_approve! }.to raise_error(PlatformEntitlements::ModuleNotEntitled)
      expect do
        described_class.new(pay_period: pay_period, actor: client).request_changes!(revision_id: revision.id, note: "Fix hours")
      end.to raise_error(PlatformEntitlements::ModuleNotEntitled)
      expect(revision.reload).to have_attributes(status: "pending", changes_requested_at: nil)
    end

    it "lets staff record an approval on an enforced Base company" do
      assign_company!("base")
      approved = described_class.new(pay_period: pay_period, actor: staff).approve!(approver: client, recorded_by: staff,
        method: "email_attestation", acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT,
        evidence_reference: "gmail-message-123", revision_id: revision.id)
      expect(approved).to be_approved
    end

    it "keeps client approval working for an advisory company" do
      assign_company!("base", mode: "advisory")
      expect(client_approve!).to be_approved
    end
  end

  describe PayrollSubmissions::CreateRevision do
    let(:company) { create(:company, organization: organization, payroll_intake_source_types: [ "mosa_revel" ]) }
    let!(:run) { create(:pay_period, company: company, start_date: Date.new(2026, 10, 19), end_date: Date.new(2026, 11, 1), pay_date: Date.new(2026, 11, 5)) }
    let(:catalog) { PayrollSubmissions::Catalog.new(company: company, today: Date.new(2026, 11, 14)) }

    def send_revision(**extra)
      described_class.new(company: company.reload, actor: client, catalog: catalog, entry: catalog.resolve("2026-10-19_2026-11-01"),
        params: { revel_payroll: synthetic_pdf, workbook_choice: "none", no_changes: true, **extra }).call
    end

    it "refuses a client revision for an enforced Base company inside the lock" do
      assign_company!("base")
      expect { send_revision }.to raise_error(PlatformEntitlements::ModuleNotEntitled)
      expect(PayrollSubmission.count).to eq(0)
    end

    it "keeps advisory and entitled companies working" do
      expect(send_revision.submission.revision).to eq(1)
      assign_company!("portals_hr")
      expect(send_revision(based_on_revision: 1).submission.revision).to eq(2)
    end
  end

  describe ClientOperatingProfiles::UpdateService do
    let(:admin) { create(:user, company: company, organization: organization, role: "org_admin") }
    let(:today) { PayrollBusinessClock.today }
    let(:passing) { instance_double(ClientOperatingProfiles::LifecycleModePreflight::Result, passed?: true) }

    before do
      stub_const("OperatingProfileCatalog::LOCKED_TOGGLE_MILESTONES",
        OperatingProfileCatalog::LOCKED_TOGGLE_MILESTONES.except("client_portal.employee_lifecycle_mode"))
      stub_const("OperatingProfileCatalog::M4_TO_M6_TOGGLE_IDS",
        OperatingProfileCatalog::M4_TO_M6_TOGGLE_IDS - [ "client_portal.employee_lifecycle_mode" ])
      stub_const("CompanyFeatures::LOCKED_OFF", CompanyFeatures::LOCKED_OFF - [ "client_portal.employee_lifecycle_mode" ])
      allow(ClientOperatingProfiles::LifecycleModePreflight).to receive(:evaluate).and_return(passing)
      create(:pay_period, company: company, start_date: today, end_date: today + 13, pay_date: today + 18)
      # The portal stayed on through a downgrade (possible before p1.09).
      ClientOperatingProfile.create!(
        ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: today - 30).merge(
          offering: "payroll_portals", hours_source: "manual", client_portal_enabled: true, employee_portal_enabled: false,
          changed_by: admin, reason: "Portal on before the plan"
        )
      )
    end

    def save!(mode)
      described_class.new(company: company.reload, actor: admin, effective_on: today.iso8601, reason: "Lifecycle mode",
        changes: { "client_portal.employee_lifecycle_mode" => mode },
        lock_version: company.client_operating_profiles.history_order.first.lock_version).call
    end

    it "refuses switching to client_managed for an enforced Base company with the portal still on" do
      assign_company!("base")
      expect { save!("client_managed") }
        .to raise_error(PlatformEntitlements::ModuleNotEntitled) { |error| expect(error.switch_key).to eq("client_portal_enabled") }
      expect(company.client_operating_profiles.count).to eq(1)
      expect(company.client_operating_profiles.first.lifecycle_mode_activated_at).to be_nil
    end

    it "activates client_managed in advisory mode and still lets an enforced company switch away" do
      activated = save!("client_managed")
      expect(activated.lifecycle_mode_activated_at).to be_present

      assign_company!("base")
      reverted = save!("approval_first")
      expect(reverted.option_value("client_portal.employee_lifecycle_mode")).to eq("approval_first")
      expect(reverted.lifecycle_mode_activated_at).to be_nil
    end
  end
end
