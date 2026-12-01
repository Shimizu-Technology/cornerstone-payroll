# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Payroll calculation with hr.w4_summary on vs off", :portal_notifications do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, demo: false, auto_create_fit_check: false) }
  let(:actor) { create(:user, company: company, role: "org_admin") }
  let(:employee) do
    create(
      :employee,
      company: company,
      pay_rate: 28,
      pay_frequency: "biweekly",
      filing_status: "married",
      allowances: 0,
      hire_date: Date.new(2024, 1, 1)
    )
  end
  let(:period) do
    create(
      :pay_period,
      :calculated,
      company: company,
      start_date: Date.new(2024, 1, 1),
      end_date: Date.new(2024, 1, 14),
      pay_date: Date.new(2024, 1, 19)
    )
  end

  def run_payroll_snapshot
    payroll = PayPeriod.find(period.id)
    selected_election = employee.w4_election_on(payroll.pay_date)
    item = payroll.payroll_items.build(employee: employee, employment_type: "hourly", pay_rate: 28, hours_worked: 80)
    PayrollCalculator.for(employee, item).calculate
    item.save!

    lifecycle = PayPeriodLifecycleService.new(pay_period: payroll, actor: actor)
    lifecycle.approve!
    lifecycle.commit!

    {
      selected_election_id: selected_election&.id,
      pay: item.reload.attributes.slice(
        "gross_pay",
        "net_pay",
        "withholding_tax",
        "social_security_tax",
        "medicare_tax",
        "additional_withholding",
        "check_number"
      ),
      w4_snapshot: item.tax_rule_snapshot.to_h["w4"],
      liability_postings: PayrollLiabilityEntry.joins(:payroll_liability_posting)
        .where(payroll_liability_postings: { pay_period_id: payroll.id })
        .order(:component_key)
        .pluck(:component_key, :amount),
      final_record: PayrollFinalRecordService.new(pay_period: payroll).call.slice(:journal, :ytd_reconciliation)
    }
  end

  it "produces identical payroll calculation, election selection, postings, and final record with hr.w4_summary on vs off" do
    travel_to(Time.utc(2024, 1, 20, 2)) do
      create(:tax_table, filing_status: "married")
      create(:tax_table, filing_status: "single")
      period
      actor
      employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2024, 1, 1),
        filing_status: "married",
        w4_form_version: 2024,
        w4_signed_on: Date.new(2024, 1, 1),
        w4_dependent_credit: 2000,
        additional_withholding: 15,
        w4_source_reference: "2024 signed W-4 (exempt review note)",
        source: "staff",
        reason: "2024 paper W-4 exempt note",
        created_by: actor
      )
      employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2024, 2, 1),
        filing_status: "single",
        w4_form_version: 2024,
        w4_signed_on: Date.new(2024, 1, 18),
        source: "staff",
        reason: "Upcoming W-4 change",
        created_by: actor
      )

      baseline = nil
      with_portal_email do
        CompanyModuleSwitch.transaction(requires_new: true) do
          expect(ModuleSwitch.on?(company, "hr.w4_summary")).to be(false)
          baseline = run_payroll_snapshot
          raise ActiveRecord::Rollback
        end

        ModuleSwitch.turn_on!(company, "hr.w4_summary", actor: actor, expected_id: nil)
        ModuleSwitch.turn_on!(company, "hr.checklists", actor: actor, expected_id: nil)
        ModuleSwitch.turn_on!(
          company,
          "hr.checklists.client_view",
          actor: actor,
          expected_id: nil,
          checks: { "staff_script" => "Synthetic rehearsal passed" }
        )
        expect(ModuleSwitch.on?(company, "hr.w4_summary")).to be(true)

        # Render both staff and client summaries before running payroll.
        staff_summary = EmployeeW4SummaryBuilder.new(employee: employee, as_of_pay_date: period.pay_date, audience: :staff).call
        client_summary = EmployeeW4SummaryBuilder.new(employee: employee, as_of_pay_date: period.pay_date, audience: :client).call
        expect(staff_summary.dig(:effective_election, :id)).to eq(baseline.fetch(:selected_election_id))
        expect(client_summary.dig(:effective_election, :id)).to eq(baseline.fetch(:selected_election_id))

        with_switch_on = run_payroll_snapshot
        expect(with_switch_on).to eq(baseline)
      end
    end
  end

  it "keeps W-4 summary code outside protected payroll and filing services" do
    services = %w[
      payroll_calculator hourly_payroll_calculator salary_payroll_calculator contractor_payroll_calculator
      guam_tax_calculator guam_tax_calculator_v2 pay_period_lifecycle_service payroll_liability_posting_service
      payroll_final_record_service form_941_gu_aggregator quarterly_compliance_packet_builder
      w2_gu_aggregator form_1099_nec_aggregator
    ]
    services.each do |name|
      path = Rails.root.join("app/services/#{name}.rb")
      expect(path.read).not_to match(/EmployeeW4SummaryBuilder|hr\.w4_summary/), path.to_s
    end
  end
end
