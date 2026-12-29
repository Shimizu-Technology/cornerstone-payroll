# frozen_string_literal: true

require "rails_helper"

# Regression specs for the money review round 2 blockers on #1293 at ac0f1bd
# (docs/certified-payroll/CALCULATION_DESIGN.md §3.5 and §5.2). Each one
# passed on ac0f1bd.
RSpec.describe "Certified payroll money review round 2 (CP-1.3a)" do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) }
  let(:gate_error) { PayPeriodLifecycleService::InvalidTransitionError }

  def carpenter(days, hours = 8) = days.map { |day| [ format("2026-06-%02d", day), hours, j2.fetch(:project), j2.fetch(:carpenter) ] }

  def committed_with_check!(**attributes)
    certified_entries!(run, worker, admin, carpenter(8..11))
    item = certified_calculate!(run, worker, **attributes)
    certified_commit!(run, admin)
    company.assign_check_numbers!([ item.reload ]) if item.check_number.blank?
    item.reload
  end

  def replace!(item, inputs)
    ReplaceCheckService.replace!(payroll_item: item.reload, corrected_inputs: inputs, reason: "Add the missed safety bonus", actor: admin)
  end

  before { open_certified_switch!(company, admin) }

  describe "GPT 1: a bucket echo can't change committed certified pay" do
    it "refuses a holiday bucket echoed without its label, and keeps the original buckets exactly on a true echo" do
      holiday = worker.employee_wage_rates.create!(label: "Holiday", rate: 22, is_primary: false, active: true)
      bucket = { "employee_wage_rate_id" => holiday.id, "label" => "Holiday", "rate" => 22, "regular_hours" => 0, "overtime_hours" => 0,
                 "holiday_hours" => 8, "pto_hours" => 0 }
      item = committed_with_check!(wage_rate_hours: [ bucket ])
      gross = item.gross_pay.to_d
      saved = item.custom_columns_data.fetch("wage_rate_hours")

      expect { replace!(item, { wage_rate_hours: [ bucket.except("label") ], bonus: 10 }) }
        .to raise_error(ReplaceCheckService::InvalidInputError, CertifiedPayroll::CorrectionInputs::MESSAGE)
      expect(item.reload.gross_pay.to_d).to eq(gross)

      replaced = replace!(item, { wage_rate_hours: [ bucket.merge("rate" => "22.00") ], bonus: 10 })
      expect(replaced.gross_pay.to_d).to eq(gross + 10)
      expect(replaced.custom_columns_data.fetch("wage_rate_hours")).to eq(saved)
    end

    it "refuses changed totals sent beside unchanged buckets instead of dropping them (#1612)" do
      bucket = { "label" => "Field", "rate" => 15, "regular_hours" => 0, "overtime_hours" => 0, "holiday_hours" => 8, "pto_hours" => 0 }
      item = committed_with_check!(wage_rate_hours: [ bucket ])
      check_number = item.check_number
      [ [ { hours_worked: item.hours_worked + 10 }, CertifiedPayroll::CorrectionInputs::MESSAGE ],
        [ { holiday_hours: 16 }, CertifiedPayroll::CorrectionInputs::LEAVE_IN_BUCKETS ] ].each do |totals, message|
        expect { replace!(item, { wage_rate_hours: [ bucket ], **totals }) }
          .to raise_error(ReplaceCheckService::InvalidInputError, message)
      end
      expect(item.reload.check_number).to eq(check_number)
    end

    it "still replaces a check whose saved bucket has no label when it's echoed unchanged (#1612)" do
      bucket = { "label" => "Field", "rate" => 15, "regular_hours" => 0, "overtime_hours" => 0, "holiday_hours" => 8, "pto_hours" => 0 }
      item = committed_with_check!(wage_rate_hours: [ bucket ])
      unlabeled = item.custom_columns_data.fetch("wage_rate_hours").map { |row| row.merge("label" => "") }
      item.update_columns(custom_columns_data: item.custom_columns_data.merge("wage_rate_hours" => unlabeled))
      gross = item.gross_pay.to_d

      replaced = replace!(item, { wage_rate_hours: unlabeled, bonus: 10 })
      expect(replaced.gross_pay.to_d).to eq(gross + 10)
      expect(replaced.holiday_hours.to_d).to eq(8)
    end

    it "refuses adding an all-zero bucket to a paycheck with scalar holiday hours" do
      item = committed_with_check!(holiday_hours: 8)
      gross = item.gross_pay.to_d
      zero = { "label" => "Field", "rate" => 15, "regular_hours" => 0, "overtime_hours" => 0, "holiday_hours" => 0, "pto_hours" => 0 }
      expect { replace!(item, { wage_rate_hours: [ zero ], bonus: 10 }) }
        .to raise_error(ReplaceCheckService::InvalidInputError, CertifiedPayroll::CorrectionInputs::MESSAGE)
      expect([ item.reload.gross_pay.to_d, item.wage_rate_hours ]).to eq([ gross, [] ])
    end

    it "refuses a corrective paycheck that omits the original's other custom columns (Gemini)" do
      bucket = { "label" => "Field", "rate" => 15, "regular_hours" => 0, "overtime_hours" => 0, "holiday_hours" => 8, "pto_hours" => 0 }
      item = committed_with_check!(wage_rate_hours: [ bucket ])
      item.update_columns(custom_columns_data: item.custom_columns_data.merge("crew" => "North"))
      expect do
        IssueCorrectivePaycheckService.issue!(original_pay_period: run, employee: worker,
          corrected_inputs: { custom_columns_data: { "wage_rate_hours" => [ bucket ] }, bonus: 25 }, pay_date: Date.new(2026, 6, 26),
          reason: "Add the missed safety bonus", actor: admin)
      end.to raise_error(IssueCorrectivePaycheckService::UnsupportedEmployeeError, /Custom column changes/)
    end
  end

  it "Gemini 1: a negative bucket can't offset worked hours toward G5 and G6" do
    certified_entries!(run, worker, admin, carpenter(8..12, 7))
    certified_calculate!(run, worker)
    certified_approve!(run, admin)
    ordinary = weekly_run!(company, "2026-06-12", "2026-06-13", "2026-06-19", run_purpose: "bonus")
    item = certified_calculate!(ordinary, worker, wage_rate_hours: [
      { "label" => "Offset", "rate" => 10, "regular_hours" => -8, "overtime_hours" => 0, "holiday_hours" => 0, "pto_hours" => 0 },
      { "label" => "Work", "rate" => 30, "regular_hours" => 8, "overtime_hours" => 0, "holiday_hours" => 0, "pto_hours" => 0 }
    ])
    expect([ item.hours_worked.to_d, item.gross_pay.to_d ]).to eq([ 0, 160 ])
    expect { certified_approve!(ordinary, admin) }.to raise_error(gate_error,
      "Joaquin Cruz has negative hours on the June 12–13 payroll. Negative hours can't offset hours worked on another payroll.")
  end
end
