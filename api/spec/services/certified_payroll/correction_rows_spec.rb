# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/CALCULATION_DESIGN.md §10 rows A13 (correction copy),
# E7 (ReplaceCheckService), F2 (AdminOverrideService), F5 (commit and
# correction issue) and F8 (bucketed certified original), through the real
# correction services.
RSpec.describe "Certified payroll correction rows (CP-1.3a §10 A13, E7, F2, F5, F8)" do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) }
  let(:rollback) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }
  let(:gate_error) { PayPeriodLifecycleService::InvalidTransitionError }
  let(:lineage_message) { "Joaquin Cruz's pay on this correction replaces certified pay. Turn certified payroll back on and recalculate Joaquin Cruz." }

  def carpenter(days, hours = 8) = days.map { |day| [ format("2026-06-%02d", day), hours, j2.fetch(:project), j2.fetch(:carpenter) ] }

  def void!(target)
    PayPeriodCorrectionService.void!(authorization: rollback, pay_period: target.reload, actor: admin, reason: "Synthetic void",
      acknowledge_later_runs: true)
  end

  def correction!(target) = PayPeriodCorrectionService.create_correction_run!(source_pay_period: target.reload, actor: admin, reason: "Redo")

  def change_rates!(employee, **options)
    EmployeeCompensationChangeService.new(employee: employee, actor: admin, source: "staff", reason: "Spec pay rate change",
      effective_on: "2026-06-01", **options).call!
    employee.reload
  end

  before { open_certified_switch!(company, admin) }

  it "A13 leaves a copied correction paycheck out of the warning, and F6 still blocks it" do
    helper = worker.employee_wage_rates.create!(label: "Helper", rate: 15, is_primary: true, active: true)
    certified_entries!(run, worker, admin, (8..12).map { |day| [ format("2026-06-%02d", day), 8, nil, nil, { wage_rate: helper } ] })
    certified_calculate!(run, worker)
    certified_commit!(run, admin)
    void!(run)
    replacement = correction!(run)
    change_rates!(worker, historical_correction: true, wage_rate_edits: [ { id: helper.id, rate: 8 } ])
    item = certified_calculate!(replacement, worker)
    expect(item.timekeeping_source).to eq("correction_reference")
    expect(item.certified_lines.first.applied_basic_rate).to eq(8)
    expect(PayrollWageWarnings.new(replacement.reload).send(:minimum_wage_warnings)).to eq([])
    expect { certified_approve!(replacement, admin) }.to raise_error(gate_error, /pay rate 8.00 on June 8, 2026 is below the 9.25 minimum wage/)
  end

  it "E7 refuses ReplaceCheckService raising an ordinary paycheck's hours in a certified week" do
    certified_entries!(run, worker, admin, (8..12).map { |day| [ format("2026-06-%02d", day), 7, nil, nil ] })
    certified_calculate!(run, worker)
    certified_commit!(run, admin)
    ordinary = weekly_run!(company, "2026-06-12", "2026-06-13", "2026-06-19", run_purpose: "bonus")
    item = certified_calculate!(ordinary, worker, hours_worked: 5)
    certified_commit!(ordinary, admin)
    company.assign_check_numbers!([ item.reload ]) if item.check_number.blank?
    expect do
      ReplaceCheckService.replace!(payroll_item: item.reload, corrected_inputs: { hours_worked: 10 }, reason: "Worker was short five hours",
        actor: admin)
    end.to raise_error(ReplaceCheckService::InvalidStateError, /worked 45.00 hours in the week of June 7, 2026/)
    expect(item.reload.hours_worked.to_d).to eq(5)
  end

  it "F2 refuses the AdminOverrideService rollback of certified pay with the switch off" do
    certified_entries!(run, worker, admin, carpenter(8..12))
    certified_calculate!(run, worker)
    certified_commit!(run, admin)
    close_certified_switch!(company, admin)
    options = { pay_period: run.reload, actor: admin, reason: "Payroll paid in error", verified: true, impersonated: false,
      confirmation: AdminOverrideService.payroll_confirmation(run), unpaid_acknowledgement: true }
    [ false, true ].each do |reopen|
      expect { AdminOverrideService.rollback_payroll!(**options, reopen: reopen) }
        .to raise_error(PayPeriodCorrectionService::InvalidStateError, PayPeriodCorrectionService::CERTIFIED_SWITCH_MESSAGE)
    end
    expect(run.reload).not_to be_voided
  end

  describe "F5 at commit and at correction issue" do
    let(:replacement) do
      certified_entries!(run, worker, admin, carpenter(8..12))
      certified_calculate!(run, worker)
      certified_commit!(run, admin)
      void!(run)
      correction!(run).tap do |target|
        CertifiedPayrollTimeEntry.where(pay_period: target, employee: worker).delete_all
        certified_calculate!(target, worker, bonus: 100) # A bonus-only replacement: no hours, no lines.
      end
    end

    it "blocks commit once the switch is off after a bonus-only replacement was approved" do
      certified_approve!(replacement, admin)
      close_certified_switch!(company, admin)
      expect { PayPeriodLifecycleService.new(pay_period: replacement.reload, actor: admin).commit! }
        .to raise_error(gate_error, include(lineage_message))
    end

    # IssueCorrectivePaycheckService only corrects regular runs, so a correction run's paycheck is corrected in place.
    it "refuses a later correction that gives the bonus-only replacement 40 ordinary hours" do
      certified_commit!(replacement, admin)
      item = PayrollItem.find_by!(pay_period: replacement, employee: worker)
      company.assign_check_numbers!([ item ]) if item.check_number.blank?
      expect do
        ReplaceCheckService.replace!(payroll_item: item.reload, corrected_inputs: { hours_worked: 40 }, reason: "Pay the week as ordinary hours",
          actor: admin)
      end.to raise_error(ReplaceCheckService::InvalidStateError, lineage_message)
      expect(item.reload.hours_worked.to_d).to eq(0)
    end
  end

  describe "F8 IssueCorrectivePaycheckService on a bucketed certified original (7.17)" do
    let(:bucket) { { "label" => "Field", "rate" => 15, "regular_hours" => 0, "overtime_hours" => 0, "holiday_hours" => 8, "pto_hours" => 0 } }
    let(:preview) { ->(inputs) { IssueCorrectivePaycheckService.preview(original_pay_period: run, employee: worker, corrected_inputs: inputs) } }

    before do
      certified_entries!(run, worker, admin, carpenter(8..11))
      certified_calculate!(run, worker, wage_rate_hours: [ bucket ])
      certified_commit!(run, admin)
    end

    it "passes withholding-only and an unchanged bucket echo, keeping the holiday bucket, in preview and issue" do
      result = preview.call({ additional_withholding: 5 })
      expect(result.dig(:corrected, :gross_pay).to_d).to eq(BigDecimal("719.36"))
      # A full-form echo sends every custom column back (review round 2: omitting one is a change).
      columns = PayrollItem.find_by!(pay_period: run, employee: worker).custom_columns_data.merge("wage_rate_hours" => [ bucket ])
      echoed = preview.call({ custom_columns_data: columns, additional_withholding: 5 })
      expect(echoed.dig(:corrected, :gross_pay).to_d).to eq(BigDecimal("719.36"))
      supplemental, item = IssueCorrectivePaycheckService.issue!(original_pay_period: run, employee: worker,
        corrected_inputs: { custom_columns_data: columns, bonus: 25 }, pay_date: Date.new(2026, 6, 26),
        reason: "Add the missed safety bonus", actor: admin)
      expect(supplemental.reload).to be_committed
      expect(item.gross_pay.to_d).to eq(25)
    end

    it "issues a withholding-only corrective paycheck, keeping the original's certified pay and buckets" do
      original = PayrollItem.find_by!(pay_period: run, employee: worker)
      saved = original.custom_columns_data.fetch("wage_rate_hours")
      supplemental, item = IssueCorrectivePaycheckService.issue!(original_pay_period: run, employee: worker,
        corrected_inputs: { additional_withholding_override: 5 }, pay_date: Date.new(2026, 6, 26), reason: "Employee asked for extra withholding",
        actor: admin)
      expect(supplemental.reload).to be_committed
      expect([ item.gross_pay.to_d, item.hours_worked.to_d, item.additional_withholding.to_d, item.net_pay.to_d ]).to eq([ 0, 0, 5, -5 ])
      expect(original.reload.custom_columns_data.fetch("wage_rate_hours")).to eq(saved)
      expect(original.certified_lines.count).to eq(4)
    end

    it "refuses changed hours, a changed bucket and a holiday change, in preview and in issue" do
      {
        { hours_worked: 30 } => CertifiedPayroll::CorrectionInputs::MESSAGE,
        { custom_columns_data: { "wage_rate_hours" => [ bucket.merge("regular_hours" => 8) ] } } => CertifiedPayroll::CorrectionInputs::MESSAGE,
        { holiday_hours: 4 } => CertifiedPayroll::CorrectionInputs::LEAVE_IN_BUCKETS,
        { custom_columns_data: { "wage_rate_hours" => [ bucket.merge("holiday_hours" => 4) ] } } => CertifiedPayroll::CorrectionInputs::LEAVE_IN_BUCKETS,
        # Review round 1 (GPT 5): a repriced bucket, and an explicit empty or nil bucket list, are changes too.
        { custom_columns_data: { "wage_rate_hours" => [ bucket.merge("rate" => 30) ] } } => CertifiedPayroll::CorrectionInputs::MESSAGE,
        { custom_columns_data: { "wage_rate_hours" => [] } } => CertifiedPayroll::CorrectionInputs::MESSAGE,
        { custom_columns_data: { "wage_rate_hours" => nil } } => CertifiedPayroll::CorrectionInputs::MESSAGE
      }.each do |inputs, message|
        expect { preview.call(inputs) }.to raise_error(IssueCorrectivePaycheckService::UnsupportedEmployeeError, message)
        expect do
          IssueCorrectivePaycheckService.issue!(original_pay_period: run, employee: worker, corrected_inputs: inputs, pay_date: Date.new(2026, 6, 26),
            reason: "Correct the paycheck", actor: admin)
        end.to raise_error(IssueCorrectivePaycheckService::UnsupportedEmployeeError, message)
      end
      # ReplaceCheckService takes buckets as wage_rate_hours: an explicit nil is a submission of none, an omitted key isn't.
      original = PayrollItem.find_by!(pay_period: run, employee: worker)
      expect(CertifiedPayroll::CorrectionInputs.changed?(original, { wage_rate_hours: nil })).to be(true)
      expect(CertifiedPayroll::CorrectionInputs.changed?(original, { wage_rate_hours: [ bucket ] })).to be(false)
      expect(CertifiedPayroll::CorrectionInputs.changed?(original, { bonus: 5 })).to be(false)
    end
  end
end
