# frozen_string_literal: true

require "rails_helper"

# Regression specs for the money review round 1 blockers on #1293 at 791b419
# that live in FinalGate and OvertimeWeek (docs/certified-payroll/
# CALCULATION_DESIGN.md §5.2 and §5.4). Each one passed on 791b419.
RSpec.describe "Certified payroll money review round 1 (CP-1.3a)" do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) }
  let(:gate_error) { PayPeriodLifecycleService::InvalidTransitionError }
  let(:stale) { "Joaquin Cruz: Certified hours, rates or settings changed after this payroll was calculated. Recalculate it, then approve." }

  def week(days, hours, project: j2.fetch(:project), classification: j2.fetch(:carpenter))
    days.map { |day| [ format("2026-06-%02d", day), hours, project, classification ] }
  end

  def off_cycle_run!(start_date, end_date = (Date.iso8601(start_date) + 1).iso8601)
    weekly_run!(company, start_date, end_date, "2026-06-19", run_purpose: "bonus")
  end

  def week_problem(week_start, switch_on: true)
    CertifiedPayroll::OvertimeWeek.new(company: company, employee_id: worker.id, week_start: week_start, switch_on: switch_on).problem
  end

  before { open_certified_switch!(company, admin) }

  it "GPT 1: a workweek change regroups certified hours, so F1 finds saved lines stale and G5 counts the new week" do
    certified_entries!(run, worker, admin, week(8..12, 8))
    certified_calculate!(run, worker)
    later = weekly_run!(company, "2026-06-14", "2026-06-20", "2026-06-26")
    certified_entries!(later, worker, admin, week([ 14 ], 5))
    certified_calculate!(later, worker)

    CompanyWorkweek.create!(company: company, starts_on_weekday: 1, starts_at_minutes: 0, timezone: "Pacific/Guam",
      effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
      confirmed_by: admin, confirmed_at: Time.current, notes: "Confirmed Monday workweek")
    expect { certified_approve!(run, admin) }.to raise_error(gate_error, include(stale))

    expect(certified_calculate!(run, worker).certified_lines.pluck(:workweek_started_on).uniq).to eq([ Date.new(2026, 6, 8) ])
    certified_calculate!(later, worker)
    expect(week_problem(Date.new(2026, 6, 8))).to start_with("Joaquin Cruz worked 45.00 hours in the week of June 8, 2026.")
    expect { certified_approve!(run, admin) }.to raise_error(gate_error, /worked 45.00 hours in the week of June 8, 2026/)
  end

  describe "Gemini 1: a certified paycheck on an uncommitted run keeps its hours after switch-off" do
    before do
      certified_entries!(run, worker, admin, week(8..12, 7))
      certified_calculate!(run, worker)
      certified_approve!(run, admin)
    end

    it "counts the saved certified hours toward G5" do
      close_certified_switch!(company, admin)
      ordinary = off_cycle_run!("2026-06-12")
      certified_calculate!(ordinary, worker, hours_worked: 10)
      expect(week_problem(Date.new(2026, 6, 7), switch_on: false)).to start_with("Joaquin Cruz worked 45.00 hours")
      expect { certified_approve!(ordinary, admin) }.to raise_error(gate_error, /worked 45.00 hours/)
    end

    it "keeps the certified paycheck a covered G6 member" do
      close_certified_switch!(company, admin)
      ordinary = off_cycle_run!("2026-06-12")
      certified_calculate!(ordinary, worker, hours_worked: 2)
      expect { certified_approve!(ordinary, admin) }.to raise_error(gate_error, /week of June 7, 2026 is on two payrolls/)
    end
  end

  it "GPT 2: F1 reconciles gross and net to the saved rows even without the earnings rounding record" do
    certified_entries!(run, worker, admin, week(8..12, 8))
    item = certified_calculate!(run, worker)
    item.update_columns(gross_pay: item.gross_pay - 49.20, net_pay: item.net_pay - 49.20,
      calculation_context_snapshot: item.calculation_context_snapshot.except("earnings_rounding"))
    expect { certified_approve!(run, admin) }.to raise_error(gate_error, include(stale))
  end

  it "GPT 3: negative regular hours on a paycheck chain can't offset its overtime or certified hours" do
    certified_entries!(run, worker, admin, week(8..12, 7))
    certified_calculate!(run, worker)
    ordinary = off_cycle_run!("2026-06-12")
    item = certified_calculate!(ordinary, worker, hours_worked: 1)
    # Regular -9 and overtime +10 net to 1 hour, which the week has room for.
    item.update_columns(hours_worked: -9, overtime_hours: 10)
    expect(week_problem(Date.new(2026, 6, 7))).to eq(
      "Joaquin Cruz has negative hours on the June 12–13 payroll. Negative hours can't offset hours worked on another payroll."
    )
  end

  # CP-1.3b: the calculation now pays a daily threshold's overtime when the
  # day is on one certified paycheck; a day split across payrolls still blocks.
  it "GPT 4: a rule set with a daily overtime threshold pays the day's excess, and blocks a day split across payrolls" do
    v1 = CertifiedPayrollRuleSet.find_by!(regime_key: "federal_dbra", version: 1)
    v1.update!(effective_to: Date.new(2026, 6, 1))
    CertifiedPayrollRuleSet.create!(regime_key: "federal_dbra", version: 2, effective_from: Date.new(2026, 6, 2),
      params: v1.params.merge("daily_ot_threshold_hours" => 8), source_citations: v1.source_citations, review_refs: v1.review_refs,
      approved_at: Time.current)
    certified_entries!(run, worker, admin, week([ 8 ], 9) + week(9..12, 7))
    item = certified_calculate!(run, worker)
    # 37 hours, Monday 9: one daily overtime hour. Carpenter only, so RR = 17.48 and the premium is 0.5 x 17.48 = 8.74.
    expect(item.certified_lines.in_line_order.map { |line| line.overtime_hours.to_s("F") }).to eq(%w[1.0 0.0 0.0 0.0 0.0])
    expect(item.overtime_hours).to eq(1)
    expect(item.certified_lines.sum(:ot_premium_amount)).to eq(BigDecimal("8.74"))
    expect { certified_approve!(run, admin) }.not_to raise_error

    other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes", pay_rate: 15)
    second = weekly_run!(company, "2026-06-14", "2026-06-20", "2026-06-26")
    certified_entries!(second, other, admin, week([ 15 ], 5))
    certified_calculate!(second, other)
    extra = weekly_run!(company, "2026-06-15", "2026-06-16", "2026-06-26", run_purpose: "bonus")
    certified_entries!(extra, other, admin, week([ 15 ], 4))
    certified_calculate!(extra, other)
    expect { certified_approve!(second, admin) }.to raise_error(gate_error,
      "Ana Reyes worked 9.00 hours on June 15, 2026, over the 8.00-hour daily overtime threshold. " \
      "Overtime on certified payroll is paid only when all of the week's hours are certified hours on one payroll, so this payroll can't be approved.")
  end

  it "Gemini 2: F5 at correction issue counts the corrective paycheck's hours with the original's" do
    certified_entries!(run, worker, admin, week(8..12, 8))
    certified_calculate!(run, worker)
    certified_commit!(run, admin)
    PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: run.reload,
      actor: admin, reason: "Synthetic void", acknowledge_later_runs: true)
    replacement = PayPeriodCorrectionService.create_correction_run!(source_pay_period: run.reload, actor: admin, reason: "Redo the week")
    CertifiedPayrollTimeEntry.where(pay_period: replacement, employee: worker).delete_all
    original = certified_calculate!(replacement, worker, bonus: 100) # A bonus-only replacement: no hours, no lines.
    certified_commit!(replacement, admin)

    gate = CertifiedPayroll::FinalGate.new(pay_period: replacement.reload, error_class: gate_error)
    expect { gate.check_corrected_paycheck!(original) }.not_to raise_error

    # The corrective paycheck being issued adds 40 ordinary hours as a delta.
    supplemental = weekly_run!(company, "2026-06-07", "2026-06-13", "2026-06-26", run_purpose: "bonus")
    corrective = create(:payroll_item, company: company, employee: worker, pay_period: supplemental, hours_worked: 0, gross_pay: 0)
    corrective.update_columns(correction_for_payroll_item_id: original.id, hours_worked: 40, gross_pay: 600)
    gate = CertifiedPayroll::FinalGate.new(pay_period: replacement.reload, error_class: gate_error)
    expect { gate.check_corrected_paycheck!(original) }.to raise_error(gate_error,
      "Joaquin Cruz's pay on this correction replaces certified pay. Turn certified payroll back on and recalculate Joaquin Cruz.")
  end
end
