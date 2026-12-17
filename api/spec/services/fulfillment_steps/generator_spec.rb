# frozen_string_literal: true

require "rails_helper"

RSpec.describe FulfillmentSteps::Generator do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, auto_create_fit_check: false) }
  let(:actor) { create(:user, company: company, organization: organization, role: "admin", name: "Avery Operator") }
  let(:assignee) { create(:user, company: company, organization: organization, role: "accountant", name: "Blair Preparer") }

  def turn_on_firm_ops!
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: actor)
  end

  def steps(period)
    PayPeriodFulfillmentStep.where(pay_period_id: period.id).ordered
  end

  def step_rows(period)
    steps(period).map { |step| step.attributes.slice("step_key", "position", "status", "assigned_to_id", "due_on", "proof_required") }
  end

  describe "PayPeriodLifecycleService#commit!" do
    before { ensure_verified_test_tax_years(2026) }

    let(:employee) { create(:employee, company: company) }
    let(:period) do
      create(:pay_period, company: company, status: "approved", approved_at: Time.current, approved_by_id: actor.id,
        start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 14), pay_date: Date.new(2026, 6, 19))
    end

    def add_item!(**attributes)
      create(:payroll_item, company: company, pay_period: period, employee: employee, gross_pay: 1_200, net_pay: 1_008.20,
        withholding_tax: 100, social_security_tax: 74.40, medicare_tax: 17.40,
        employer_social_security_tax: 74.40, employer_medicare_tax: 17.40, **attributes)
    end

    def commit!
      PayPeriodLifecycleService.new(pay_period: period, actor: actor).commit!
    end

    it "generates all four steps from platform defaults with Guam business-day due dates and generated events" do
      add_item!
      turn_on_firm_ops!

      commit!

      expect(period.reload).to be_committed
      expect(step_rows(period)).to eq([
        { "step_key" => "prep_tax_checks", "position" => 1, "status" => "not_started", "assigned_to_id" => nil,
          "due_on" => Date.new(2026, 6, 19), "proof_required" => false },
        { "step_key" => "drop_tax_checks", "position" => 2, "status" => "not_started", "assigned_to_id" => nil,
          "due_on" => Date.new(2026, 6, 22), "proof_required" => true },
        { "step_key" => "prep_payroll_checks", "position" => 3, "status" => "not_started", "assigned_to_id" => nil,
          "due_on" => Date.new(2026, 6, 19), "proof_required" => false },
        { "step_key" => "deliver_payroll_checks", "position" => 4, "status" => "not_started", "assigned_to_id" => nil,
          "due_on" => Date.new(2026, 6, 19), "proof_required" => true }
      ])
      events = PayPeriodFulfillmentStepEvent.where(pay_period_fulfillment_step_id: steps(period).select(:id))
      expect(events.pluck(:event_type, :to_status, :actor_id)).to all(eq([ "generated", "not_started", actor.id ]))
      expect(events.count).to eq(4)
      audit = AuditLog.find_by!(action: "pay_period_fulfillment_steps#generated", record_id: period.id)
      expect(audit.metadata["step_keys"]).to eq(CloseoutChecklists::Catalog::CORE_STEP_KEYS)
    end

    it "uses company rows over organization defaults and marks disabled steps not applicable" do
      add_item!
      turn_on_firm_ops!
      OrganizationFulfillmentStepDefault.create!(organization: organization, core_step_defaults: {
        "drop_tax_checks" => { "due_offset_days_from_payday" => 4 }, "prep_tax_checks" => { "proof_required" => true }
      })
      CompanyFulfillmentStepDefault.create!(company: company, step_key: "prep_tax_checks", enabled: true,
        due_offset_days_from_payday: -2, proof_required: false, default_assignee: assignee)
      CompanyFulfillmentStepDefault.create!(company: company, step_key: "deliver_payroll_checks", enabled: false,
        due_offset_days_from_payday: 0, proof_required: true)

      commit!

      rows = step_rows(period).index_by { |row| row["step_key"] }
      expect(rows.fetch("prep_tax_checks")).to include("status" => "not_started", "assigned_to_id" => assignee.id,
        "due_on" => Date.new(2026, 6, 17), "proof_required" => false)
      expect(rows.fetch("drop_tax_checks")).to include("status" => "not_started", "due_on" => Date.new(2026, 6, 23))
      expect(rows.fetch("deliver_payroll_checks")).to include("status" => "not_applicable", "assigned_to_id" => nil, "due_on" => nil)
    end

    it "marks both payroll-check steps not applicable on a run paid entirely by direct deposit" do
      add_item!(payment_delivery_method: "direct_deposit")
      turn_on_firm_ops!

      commit!

      expect(steps(period).pluck(:step_key, :status)).to eq([
        %w[prep_tax_checks not_started], %w[drop_tax_checks not_started],
        %w[prep_payroll_checks not_applicable], %w[deliver_payroll_checks not_applicable]
      ])
    end

    it "commits with an unassigned step when the default assignee became inactive or lost access" do
      add_item!
      turn_on_firm_ops!
      revoked = create(:user, company: company, organization: organization, role: "accountant", name: "Casey Former")
      assignment = create(:company_assignment, user: revoked, company: company)
      CompanyFulfillmentStepDefault.create!(company: company, step_key: "prep_tax_checks", enabled: true,
        due_offset_days_from_payday: 0, proof_required: false, default_assignee: assignee)
      CompanyFulfillmentStepDefault.create!(company: company, step_key: "prep_payroll_checks", enabled: true,
        due_offset_days_from_payday: 0, proof_required: false, default_assignee: revoked)
      assignee.update!(active: false)
      assignment.update!(expires_at: 1.minute.ago)

      expect { commit! }.not_to raise_error

      expect(period.reload).to be_committed
      expect(steps(period).pluck(:step_key, :assigned_to_id).to_h).to include("prep_tax_checks" => nil, "prep_payroll_checks" => nil)
    end

    it "commits without steps while payroll.firm_ops is off" do
      add_item!

      commit!

      expect(period.reload).to be_committed
      expect(steps(period)).to be_empty
    end

    it "coexists with the commit receipt and the custom close-out checklist in the same commit" do
      add_item!
      turn_on_firm_ops!
      CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
        turned_on_at: Time.current, turned_on_by: actor)
      OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::FIRM_OPS_KEY,
        turned_on_at: Time.current, checks: {})
      OrganizationFulfillmentStepDefault.create!(organization: organization, custom_item_templates: [
        { "item_key" => "federal_deposit", "label" => "Federal deposit", "category" => "tax_remittance", "default_enabled" => true,
          "auto_check_signal" => "none", "proof_required" => false }
      ])

      commit!

      expect(PayrollRunReceipt.where(pay_period_id: period.id).count).to eq(1)
      expect(PayPeriodCustomChecklistItem.where(pay_period_id: period.id).pluck(:item_key)).to eq(%w[federal_deposit])
      expect(steps(period).count).to eq(4)
    end

    it "locks payroll.firm_ops with the other lifecycle switches in sorted order at commit entry" do
      expect(ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS).to eq([
        ModuleSwitch::CERTIFIED_PAYROLL_KEY, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, ModuleSwitch::FIRM_OPS_KEY,
        ModuleSwitch::LOAN_DEDUCTION_SCHEDULES_KEY
      ].sort)
      add_item!
      activation = turn_on_firm_ops!
      allow(ModuleSwitch).to receive(:with_open_locks).and_call_original

      commit!

      expect(ModuleSwitch).to have_received(:with_open_locks)
        .with(company, ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS, organization_lock: "FOR SHARE")
      expect(activation.reload).to be_open
    end
  end

  describe ".generate!" do
    let(:period) do
      create(:pay_period, :committed, company: company, start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 14),
        pay_date: Date.new(2026, 6, 19))
    end
    let(:activations) { { ModuleSwitch::FIRM_OPS_KEY => turn_on_firm_ops! } }

    before { create(:payroll_item, company: company, pay_period: period, employee: create(:employee, company: company), net_pay: 500) }

    it "is idempotent: a repeat adds nothing and leaves existing steps and later default edits alone" do
      expect(described_class.generate!(pay_period: period, company: company, activations: activations, actor: actor).size).to eq(4)
      steps(period).find_by!(step_key: "prep_tax_checks").update!(status: "done", completed_at: Time.current, completed_by: actor)
      CompanyFulfillmentStepDefault.create!(company: company, step_key: "drop_tax_checks", enabled: false,
        due_offset_days_from_payday: 5, proof_required: false)

      expect do
        expect(described_class.generate!(pay_period: period, company: company, activations: activations, actor: actor)).to eq([])
      end.not_to(change { steps(period).pluck(:id, :status, :due_on, :updated_at) })
      expect(PayPeriodFulfillmentStepEvent.where(pay_period_fulfillment_step_id: steps(period).select(:id)).count).to eq(4)
    end

    it "generates nothing without the payroll.firm_ops activation or for a voided run" do
      expect(described_class.generate!(pay_period: period, company: company, activations: {}, actor: actor)).to eq([])
      period.update_columns(correction_status: "voided", voided_at: Time.current)
      expect(described_class.generate!(pay_period: period, company: company, activations: activations, actor: actor)).to eq([])
      expect(steps(period)).to be_empty
    end

    it "records a non-blocking calendar warning on the generated event for an unsupported year" do
      period.update_columns(start_date: Date.new(2025, 12, 14), end_date: Date.new(2025, 12, 27), pay_date: Date.new(2026, 1, 1))

      described_class.generate!(pay_period: period, company: company, activations: activations, actor: actor)

      prep = steps(period).find_by!(step_key: "prep_tax_checks")
      expect(prep.due_on).to eq(Date.new(2025, 12, 31))
      expect(prep.calendar_warning).to eq(PayrollOperationalDeadlines.unsupported_year_warning(2025))
      expect(prep.events.sole.note).to eq(prep.calendar_warning)
      expect(steps(period).find_by!(step_key: "drop_tax_checks").calendar_warning).to be_nil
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

    def build_original!(payment_delivery_method: "paper_check")
      item = original_period.payroll_items.build(employee: employee, company_id: company.id, employment_type: "hourly",
        pay_rate: 15.00, hours_worked: 60, payment_delivery_method: payment_delivery_method)
      PayrollCalculator.for(employee, item).calculate
      item.save!
      EmployeeYtdTotal.find_or_create_by!(employee_id: employee.id, year: 2024).add_payroll_item!(item)
      CompanyYtdTotal.find_or_create_by!(company_id: company.id, year: 2024).add_payroll_item!(item)
      company.assign_check_numbers!([ item ]) if payment_delivery_method == "paper_check"
    end

    def issue!
      IssueCorrectivePaycheckService.issue!(original_pay_period: original_period, employee: employee,
        corrected_inputs: { hours_worked: 80 }, pay_date: Date.new(2024, 1, 26), reason: "Verified corrected target", actor: actor)
    end

    it "generates payroll-check steps and marks tax-check steps not applicable without a linked tax check" do
      build_original!
      turn_on_firm_ops!

      supplemental, = issue!

      expect(steps(supplemental).pluck(:step_key, :status)).to eq([
        %w[prep_tax_checks not_applicable], %w[drop_tax_checks not_applicable],
        %w[prep_payroll_checks not_started], %w[deliver_payroll_checks not_started]
      ])
      # 2024 is outside the loaded calendar years; the weekday fallback keeps the commit going.
      expect(steps(supplemental).find_by!(step_key: "prep_payroll_checks").due_on).to eq(Date.new(2024, 1, 26))
      expect(steps(original_period)).to be_empty
    end

    it "makes the tax-check steps applicable when the corrective run has a FIT deposit check" do
      company.update!(auto_create_fit_check: true)
      build_original!
      turn_on_firm_ops!

      supplemental, = issue!

      expect(NonEmployeeCheck.where(pay_period_id: supplemental.id, auto_generated_type: "fit_deposit")).to exist
      expect(steps(supplemental).pluck(:status)).to eq(%w[not_started not_started not_started not_started])
    end

    it "creates no steps when the corrective run has neither a paper check nor a tax check" do
      build_original!(payment_delivery_method: "direct_deposit")
      employee.update_columns(payment_delivery_method: "direct_deposit")
      turn_on_firm_ops!

      supplemental, = issue!

      expect(supplemental).to be_committed
      expect(steps(supplemental)).to be_empty
    end

    it "skips generation while payroll.firm_ops is off" do
      build_original!

      supplemental, = issue!

      expect(steps(supplemental)).to be_empty
    end
  end
end
