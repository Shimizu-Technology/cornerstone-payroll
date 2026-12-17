# frozen_string_literal: true

require "rails_helper"

# CP-1.3b independent money review (CALCULATION_DESIGN.md §11.10): each
# finding reproduced through the real services, then fixed. Hand figures:
# Carpenter 17.48 + 1.25 (C = 1.25 at a 15.00 base), Laborer 11.45 + 0.00.
RSpec.describe "Certified overtime money review (CP-1.3b)" do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) }
  let(:gate_error) { PayPeriodLifecycleService::InvalidTransitionError }
  let(:rollback) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }

  before { open_certified_switch!(company, admin) }

  def carpenter(days, hours) = days.map { |day| [ format("2026-06-%02d", day), hours, j2.fetch(:project), j2.fetch(:carpenter) ] }
  def private_hours(days, hours) = days.map { |day| [ format("2026-06-%02d", day), hours, nil, nil ] }

  def agreement!(effective_on: "2026-01-04", **attributes)
    CertifiedPayrollOtAgreement.create!({ company: company, employee: worker, agreed_on: Date.new(2026, 1, 1),
      effective_on: Date.iso8601(effective_on), document_storage_key: "certified_payroll/synthetic/agreement.pdf",
      recorded_by: admin }.merge(attributes))
  end

  describe "P1-1: regular-rate additions on a committed certified check with overtime" do
    let(:message) do
      "Joaquin Cruz's certified paycheck on the June 7–13 payroll has overtime, so changing its bonus or other additions changes the " \
        "overtime premium. Void the payroll and pay it again on a correction run instead."
    end

    before do
      certified_entries!(run, worker, admin, carpenter(8..12, 9))
      certified_calculate!(run, worker)
      certified_commit!(run, admin)
    end

    it "refuses a missed bonus through ReplaceCheckService and leaves the check as paid" do
      item = PayrollItem.find_by!(pay_period: run, employee: worker)
      company.assign_check_numbers!([ item ]) if item.check_number.blank?
      # 45 h: ST 786.60 + cash 56.25 + premium 5 x 0.5 x 17.48 = 43.70.
      expect(item.reload.gross_pay).to eq(BigDecimal("886.55"))
      expect do
        ReplaceCheckService.replace!(payroll_item: item.reload, corrected_inputs: { bonus: 90 }, reason: "Missed safety bonus for June",
          actor: admin)
      end.to raise_error(ReplaceCheckService::InvalidInputError, message)
      expect { ReplaceCheckService.preview(payroll_item: item.reload, corrected_inputs: { custom_earnings: [ { "label" => "Bonus", "amount" => 90 } ] }) }
        .to raise_error(ReplaceCheckService::InvalidInputError, message)
      expect(item.reload.gross_pay).to eq(BigDecimal("886.55"))
    end

    it "refuses the same bonus as a corrective paycheck" do
      expect do
        IssueCorrectivePaycheckService.issue!(original_pay_period: run, employee: worker, corrected_inputs: { bonus: 90 },
          pay_date: Date.new(2026, 6, 26), reason: "Missed safety bonus for June", actor: admin)
      end.to raise_error(IssueCorrectivePaycheckService::UnsupportedEmployeeError, message)
      expect(PayrollItem.find_by!(pay_period: run, employee: worker).correction_payroll_items).to be_empty
    end

    it "pays the bonus in the regular rate through void and a correction run" do
      PayPeriodCorrectionService.void!(authorization: rollback, pay_period: run.reload, actor: admin, reason: "Synthetic void",
        acknowledge_later_runs: true)
      replacement = PayPeriodCorrectionService.create_correction_run!(source_pay_period: run.reload, actor: admin, reason: "Redo with bonus")
      item = certified_calculate!(replacement, worker, bonus: 90)
      # RR = (45 x 17.48 + 90.00) / 45 = 19.48; premium 5 x 9.74 = 48.70; gross 842.85 + 90.00 + 48.70.
      expect(item.gross_pay).to eq(BigDecimal("981.55"))
      expect { certified_approve!(replacement, admin) }.not_to raise_error
    end

    it "still allows a withholding-only replacement of that check" do
      item = PayrollItem.find_by!(pay_period: run, employee: worker)
      company.assign_check_numbers!([ item ]) if item.check_number.blank?
      expect { ReplaceCheckService.preview(payroll_item: item.reload, corrected_inputs: { additional_withholding: 5, bonus: 0 }) }
        .not_to raise_error
    end
  end

  describe "P1-1: ordinary replacements are unchanged" do
    it "replaces an ordinary 45-hour check with a bonus exactly as before" do
      ordinary = create(:employee, company: company, first_name: "Ana", last_name: "Reyes", pay_rate: 15)
      item = certified_calculate!(run, ordinary, hours_worked: 40, overtime_hours: 5)
      certified_commit!(run, admin)
      company.assign_check_numbers!([ item.reload ]) if item.check_number.blank?
      replaced = ReplaceCheckService.replace!(payroll_item: item.reload, corrected_inputs: { bonus: 90 },
        reason: "Missed safety bonus for June", actor: admin)
      # Today's ordinary path: 600.00 + 112.50 + 90.00.
      expect(replaced.gross_pay).to eq(BigDecimal("802.50"))
      expect(replaced.overtime_pay).to eq(BigDecimal("112.5"))
    end
  end

  describe "P1-2: a workweek boundary change" do
    it "blocks certified hours in a week touched by the change (29 CFR 778.301-778.302)" do
      CompanyWorkweek.where(company: company).delete_all
      base = { company: company, starts_at_minutes: 0, source: CompanyWorkweek::SOURCES.first, confirmation_status: "needs_confirmation",
        timezone: "Pacific/Guam" }
      CompanyWorkweek.create!(base.merge(starts_on_weekday: 0, effective_on: Date.new(2026, 1, 1), ends_on: Date.new(2026, 6, 11)))
      CompanyWorkweek.create!(base.merge(starts_on_weekday: 5, effective_on: Date.new(2026, 6, 12)))
      certified_entries!(run, worker, admin, private_hours(7..11, 8) + private_hours([ 12 ], 5))
      item = certified_calculate!(run, worker)
      # The old Sunday week (June 7-13) holds 45 hours: the greater calculation pays 712.50.
      expect(item.gross_pay).to eq(BigDecimal("675.00"))
      expect { certified_approve!(run, admin) }.to raise_error(gate_error,
        "Joaquin Cruz has certified hours in the week of June 7, 2026, and the company's workweek changes during it (on June 12, 2026). " \
        "Overtime across a workweek change isn't calculated yet, so this payroll can't be approved. Move the workweek change to a date " \
        "outside weeks with certified hours, or take these hours off certified payroll.")
    end
  end

  describe "P1-3: an addition on a paycheck with more than one workweek" do
    it "blocks when the paycheck has overtime and an addition whose earning week isn't recorded" do
      biweekly = weekly_run!(company, "2026-06-07", "2026-06-20", "2026-06-26")
      certified_entries!(biweekly, worker, admin, private_hours(8..12, 9) + private_hours(15..19, 7))
      item = certified_calculate!(biweekly, worker, bonus: 90)
      # Bonus earned in week one: RR (675 + 90) / 45 = 17.00, premium 42.50, gross 675 + 525 + 90 + 42.50 = 1,332.50.
      expect(item.gross_pay).not_to eq(BigDecimal("1332.50"))
      expect { certified_approve!(biweekly, admin) }.to raise_error(gate_error,
        "Joaquin Cruz's paycheck on the June 7–20 payroll covers more than one workweek, has overtime, and has a bonus or other " \
        "addition. Certified overtime can't tell which week the addition was earned in yet, so this payroll can't be approved. " \
        "Pay each workweek on its own payroll and put the addition on the week it was earned in.")
    end

    it "keeps a single-workweek paycheck's addition in that week" do
      certified_entries!(run, worker, admin, private_hours(8..12, 9))
      item = certified_calculate!(run, worker, bonus: 90)
      expect(item.gross_pay).to eq(BigDecimal("807.50"))
      expect { certified_approve!(run, admin) }.not_to raise_error
    end
  end

  describe "P1-4: rate in effect needs different kinds of work (29 U.S.C. 207(g)(2))" do
    it "uses the weighted average for one classification at a night and a day rate" do
      night = worker.employee_wage_rates.create!(label: "Night", rate: 20, is_primary: false, active: true)
      day = worker.employee_wage_rates.create!(label: "Day", rate: 15, is_primary: true, active: true)
      lines = (8..11).map { |date| [ format("2026-06-%02d", date), 9, j2.fetch(:project), j2.fetch(:laborer), { wage_rate: night } ] } +
        [ [ "2026-06-12", 9, j2.fetch(:project), j2.fetch(:laborer), { wage_rate: day } ] ]
      certified_entries!(run, worker, admin, lines)
      agreement!
      item = certified_calculate!(run, worker)
      # RR = (36 x 20 + 9 x 15) / 45 = 19.00; premium 5 x 9.50 = 47.50; gross 855.00 + 47.50.
      expect(item.gross_pay).to eq(BigDecimal("902.50"))
      expect(item.certified_lines.pluck(:overtime_method).uniq).to eq([ "weighted_average" ])
    end
  end

  describe "P2-1: agreement freshness" do
    def two_trades!
      certified_entries!(run, worker, admin, carpenter(8..11, 9) + [ [ "2026-06-12", 9, j2.fetch(:project), j2.fetch(:laborer) ] ])
    end

    it "finds the paycheck stale when the agreement it used is replaced after calculation" do
      two_trades!
      first = agreement!
      item = certified_calculate!(run, worker)
      expect(item.certified_lines.pluck(:overtime_method).uniq).to eq([ "rate_in_effect" ])
      first.destroy!
      agreement!
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /changed after this payroll was calculated/)
      certified_calculate!(run, worker)
      expect { certified_approve!(run, admin) }.not_to raise_error
    end

    it "finds the paycheck stale when the agreement's document changes after calculation" do
      two_trades!
      used = agreement!
      certified_calculate!(run, worker)
      used.update!(document_storage_key: "certified_payroll/synthetic/agreement-v2.pdf")
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /changed after this payroll was calculated/)
    end

    it "refuses changing or deleting an agreement an approved payroll used, but allows its note" do
      two_trades!
      used = agreement!
      certified_calculate!(run, worker)
      certified_commit!(run, admin)
      expect { used.reload.update!(ends_on: Date.new(2026, 6, 30)) }.to raise_error(ActiveRecord::StatementInvalid, /used on an approved payroll/)
      expect { used.reload.destroy! }.to raise_error(ActiveRecord::StatementInvalid, /used on an approved payroll/)
      expect { used.reload.update!(note: "Scanned copy filed") }.not_to raise_error
    end
  end

  describe "P2-2: premium hours are units, not hours worked" do
    it "keeps a 45-hour certified week at 45 hours in the QuickBooks breakdown and on the stub rows" do
      certified_entries!(run, worker, admin, carpenter(8..12, 9))
      item = certified_calculate!(run, worker)
      lines = QuickbooksPayrollReportData.new(run.reload).earnings_lines_for(item).reject { |line| line.label == "Gross" }
      expect(lines.sum { |line| line.hours.to_f }).to eq(45.0)
      expect(lines.find { |line| line.label.end_with?("OT premium") }.hours).to be_nil
      # The stub row keeps its units.
      expect(item.payroll_item_earnings.find_by!(category: "overtime").hours).to eq(5)
    end
  end

  describe "P2-2: ordinary paychecks' reports are unchanged" do
    it "keeps an ordinary 45-hour week's QuickBooks breakdown at 40 regular and 5 overtime hours" do
      ordinary = create(:employee, company: company, first_name: "Ana", last_name: "Reyes", pay_rate: 15)
      item = certified_calculate!(run, ordinary, hours_worked: 40, overtime_hours: 5)
      lines = QuickbooksPayrollReportData.new(run.reload).earnings_lines_for(item)
      expect(lines.map { |line| [ line.label, line.hours.to_f, line.amount.to_f ] })
        .to eq([ [ "Gross", 45.0, 712.5 ], [ "Regular Pay", 40.0, 600.0 ], [ "Overtime Pay", 5.0, 112.5 ] ])
      expect(item.payroll_item_earnings.map { |earning| PayrollItemEarning.units_only?(earning, item) }.uniq).to eq([ false ])
    end
  end

  describe "an agreement made the day it takes effect" do
    it "is refused by the model and the database" do
      expect { agreement!(effective_on: "2026-01-01") }.to raise_error(ActiveRecord::RecordInvalid, /must be made before/)
      expect do
        CertifiedPayrollOtAgreement.insert!({ company_id: company.id, employee_id: worker.id, agreed_on: Date.new(2026, 1, 1),
          effective_on: Date.new(2026, 1, 1), document_storage_key: "x", recorded_by_user_id: admin.id,
          created_at: Time.current, updated_at: Time.current })
      end.to raise_error(ActiveRecord::StatementInvalid, /advance_check/)
    end
  end
end
