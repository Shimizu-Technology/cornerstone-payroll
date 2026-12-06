# frozen_string_literal: true

require "rails_helper"

RSpec.describe CloseoutChecklists::RunGenerator do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, auto_create_fit_check: false) }
  let(:actor) { create(:user, company: company, organization: organization, role: "admin", name: "Avery Operator") }

  def template(key, **overrides)
    { "item_key" => key, "label" => key.humanize, "category" => "tax_remittance", "default_enabled" => true,
      "auto_check_signal" => "none", "proof_required" => false }.merge(overrides.stringify_keys)
  end

  def configure_checklist!
    OrganizationFulfillmentStepDefault.create!(organization: organization, custom_item_templates: [
      template("federal_deposit", auto_check_signal: "eftps_recorded", proof_required: true),
      template("retirement_remittance", category: "benefits_remittance", default_enabled: false),
      template("drt_deposit", auto_check_signal: "guam_withholding_recorded")
    ])
    CompanyChecklistItemOverride.create!(company: company, organization: organization, item_key: "retirement_remittance",
      source: "firm_override", enabled: true, due_offset_days_from_payday: 3, default_assignee: actor)
    CompanyChecklistItemOverride.create!(company: company, organization: organization, item_key: "drt_deposit",
      source: "firm_override", enabled: false)
    CompanyChecklistItemOverride.create!(company: company, organization: organization, item_key: "company_child_support",
      source: "company_custom", label: "Child support remittance", category: "garnishment_remittance", proof_required: true)
  end

  def turn_on_firm_ops!
    OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::FIRM_OPS_KEY,
      turned_on_at: Time.current, checks: {})
  end

  def entitle!(enforcement_mode, modules = [], version: 1)
    OrganizationEntitlement.create!(organization: organization, effective_on: PayrollBusinessClock.today, version: version,
      enforcement_mode: enforcement_mode, enabled_module_keys: modules, reason: "Checklist spec")
  end

  def run_items(period)
    PayPeriodCustomChecklistItem.where(pay_period_id: period.id).order(:position)
  end

  before { configure_checklist! }

  describe ".generate!" do
    let(:period) { create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 6, 19)) }

    it "creates the enabled effective items once, with snapshots of label, signal, proof, assignee and due date" do
      turn_on_firm_ops!

      expect(described_class.generate!(pay_period: period, actor: actor)).to eq(%w[federal_deposit retirement_remittance company_child_support])
      expect(run_items(period).map { |item| item.attributes.slice("item_key", "status", "auto_check_signal", "proof_required", "assignee_id", "due_on") })
        .to eq([
          { "item_key" => "federal_deposit", "status" => "pending", "auto_check_signal" => "eftps_recorded", "proof_required" => true,
            "assignee_id" => nil, "due_on" => nil },
          { "item_key" => "retirement_remittance", "status" => "pending", "auto_check_signal" => "none", "proof_required" => false,
            "assignee_id" => actor.id, "due_on" => Date.new(2026, 6, 22) },
          { "item_key" => "company_child_support", "status" => "pending", "auto_check_signal" => "none", "proof_required" => true,
            "assignee_id" => nil, "due_on" => nil }
        ])
      audit = AuditLog.find_by!(action: "pay_period_custom_checklist#generated", record_id: period.id)
      expect(audit.metadata).to include("item_keys" => %w[federal_deposit retirement_remittance company_child_support])

      # A repeat run adds nothing and leaves completed items alone.
      run_items(period).first.update!(status: "completed", completed_at: Time.current, completed_by: actor, completed_by_name: "Avery Operator")
      expect { expect(described_class.generate!(pay_period: period, actor: actor)).to eq([]) }
        .not_to change { run_items(period).pluck(:id, :status, :updated_at) }
    end

    it "generates under advisory or entitled Firm Operations and skips when the switch is off or enforcement lacks the module" do
      expect(described_class.generate!(pay_period: period)).to eq([])
      expect(run_items(period)).to be_empty

      turn_on_firm_ops!
      entitlement = entitle!("enforced")
      expect(described_class.active_for?(company)).to be(false)
      expect(described_class.generate!(pay_period: period)).to eq([])

      entitlement.update!(superseded_at: Time.current)
      entitle!("enforced", [ "org.firm_ops" ], version: 2)
      expect(described_class.active_for?(company)).to be(true)
      expect(described_class.generate!(pay_period: period).size).to eq(3)
    end

    it "drops an assignee who has lost access when the run is generated" do
      turn_on_firm_ops!
      actor.update!(active: false)

      described_class.generate!(pay_period: period)

      expect(run_items(period).find_by!(item_key: "retirement_remittance").assignee_id).to be_nil
    end

    it "records audit logs under the target company's organization when a cross-org super_admin acts" do
      turn_on_firm_ops!
      other_org = create(:organization)
      other_company = create(:company, organization: other_org)
      cross_org_super_admin = create(:user, organization: other_org, company: other_company, role: :super_admin)

      described_class.generate!(pay_period: period, actor: cross_org_super_admin)
      generated_audit = AuditLog.find_by!(action: "pay_period_custom_checklist#generated", record_id: period.id)
      expect(generated_audit.organization_id).to eq(organization.id)
      expect(generated_audit.organization_id).not_to eq(other_org.id)

      described_class.cancel_pending!(pay_period: period, actor: cross_org_super_admin)
      cancelled_audit = AuditLog.find_by!(action: "pay_period_custom_checklist#cancelled", record_id: period.id)
      expect(cancelled_audit.organization_id).to eq(organization.id)
      expect(cancelled_audit.organization_id).not_to eq(other_org.id)
    end
  end

  describe "PayPeriodLifecycleService#commit!" do
    before { ensure_verified_test_tax_years(2026) }

    let(:employee) { create(:employee, company: company) }
    let(:period) do
      create(:pay_period, company: company, status: "approved", approved_at: Time.current, approved_by_id: actor.id,
        start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 14), pay_date: Date.new(2026, 6, 19))
    end

    before do
      create(:payroll_item, company: company, pay_period: period, employee: employee, gross_pay: 1_200, net_pay: 1_008.20,
        withholding_tax: 100, social_security_tax: 74.40, medicare_tax: 17.40,
        employer_social_security_tax: 74.40, employer_medicare_tax: 17.40)
    end

    it "generates the run checklist inside the commit when Firm Operations is on" do
      turn_on_firm_ops!

      PayPeriodLifecycleService.new(pay_period: period, actor: actor).commit!

      expect(period.reload).to be_committed
      expect(run_items(period).pluck(:item_key)).to eq(%w[federal_deposit retirement_remittance company_child_support])
    end

    it "commits without a checklist when Firm Operations is off" do
      PayPeriodLifecycleService.new(pay_period: period, actor: actor).commit!

      expect(period.reload).to be_committed
      expect(run_items(period)).to be_empty
    end
  end

  describe "IssueCorrectivePaycheckService" do
    let!(:tax_table) { create(:tax_table) }
    let(:employee) do
      create(:employee, company: company, department: create(:department, company: company), pay_rate: 15.00,
        pay_frequency: "biweekly", filing_status: "single", allowances: 0)
    end
    let(:original_period) do
      create(:pay_period, :committed, company: company, start_date: Date.new(2024, 1, 1), end_date: Date.new(2024, 1, 14),
        pay_date: Date.new(2024, 1, 19))
    end

    before do
      item = original_period.payroll_items.build(employee: employee, company_id: company.id, employment_type: "hourly",
        pay_rate: 15.00, hours_worked: 60)
      PayrollCalculator.for(employee, item).calculate
      item.save!
      EmployeeYtdTotal.find_or_create_by!(employee_id: employee.id, year: 2024).add_payroll_item!(item)
      CompanyYtdTotal.find_or_create_by!(company_id: company.id, year: 2024).add_payroll_item!(item)
      company.assign_check_numbers!([ item ])
    end

    def issue!
      IssueCorrectivePaycheckService.issue!(original_pay_period: original_period, employee: employee,
        corrected_inputs: { hours_worked: 80 }, pay_date: Date.new(2024, 1, 26), reason: "Verified corrected target", actor: actor)
    end

    it "generates the corrective run's checklist without touching the original run's items" do
      turn_on_firm_ops!
      original_item = PayPeriodCustomChecklistItem.create!(company: company, pay_period: original_period, item_key: "federal_deposit",
        label: "Federal deposit", category: "tax_remittance", status: "completed", completed_at: Time.current,
        completed_by: actor, completed_by_name: "Avery Operator")

      supplemental, = issue!

      expect(run_items(supplemental).pluck(:item_key)).to eq(%w[federal_deposit retirement_remittance company_child_support])
      expect(run_items(supplemental).first.due_on).to be_nil
      expect(run_items(supplemental).second.due_on).to eq(supplemental.pay_date + 3)
      expect(original_item.reload).to have_attributes(status: "completed", completed_by_name: "Avery Operator")
      expect(run_items(original_period).count).to eq(1)
    end

    it "skips generation when Firm Operations is off" do
      supplemental, = issue!

      expect(run_items(supplemental)).to be_empty
    end
  end

  describe "AdminOverrideService.rollback_payroll! cancellation" do
    let(:period) { create(:pay_period, :committed, company: company) }
    let!(:employee) { create(:employee, company: company) }

    before do
      create(:payroll_item, employee: employee, pay_period: period, net_pay: 0)
      turn_on_firm_ops!
      described_class.generate!(pay_period: period, actor: actor)
      run_items(period).find_by!(item_key: "federal_deposit").update!(status: "completed", completed_at: Time.current,
        completed_by: actor, completed_by_name: "Avery Operator", proof_notes: "EFTPS confirmation on file")
      # Firm Operations is revoked and switched off before the rollback.
      entitle!("enforced")
      OrganizationModuleSwitch.open.find_by!(organization: organization).update!(turned_off_at: Time.current, off_reason: "Paused")
      expect(described_class.active_for?(company)).to be(false)
    end

    [ false, true ].each do |reopen|
      it "cancels only pending items on #{reopen ? 'reopen_unpaid' : 'void'} whatever the Firm Operations state" do
        AdminOverrideService.rollback_payroll!(pay_period: period, actor: actor, verified: true, impersonated: false,
          reason: "Review the synthetic payroll records", confirmation: AdminOverrideService.payroll_confirmation(period),
          unpaid_acknowledgement: true, reopen: reopen)

        expect(period.reload).to be_voided
        expect(run_items(period).pluck(:item_key, :status)).to eq([
          %w[federal_deposit completed], %w[retirement_remittance cancelled], %w[company_child_support cancelled]
        ])
        expect(run_items(period).first).to have_attributes(completed_by_name: "Avery Operator", proof_notes: "EFTPS confirmation on file")
        audit = AuditLog.find_by!(action: "pay_period_custom_checklist#cancelled", record_id: period.id)
        expect(audit.metadata["item_keys"]).to eq(%w[retirement_remittance company_child_support])
      end
    end
  end
end
