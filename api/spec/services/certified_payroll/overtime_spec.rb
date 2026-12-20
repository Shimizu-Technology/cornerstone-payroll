# frozen_string_literal: true

require "rails_helper"

# CP-1.3b through the real calculator and lifecycle (docs/certified-payroll/
# BUILD_PLAN.md CP-1.3b acceptance 3, 4 and 6; CALCULATION_DESIGN.md §11):
# BUILD_PLAN §6.2 invariants over generated weeks, ordinary hourly workers
# in the same pay period untouched, the narrowed G5 rules, YTD overtime and
# historical recalculation.
RSpec.describe "Certified payroll overtime (CP-1.3b)" do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) }
  let(:gate_error) { PayPeriodLifecycleService::InvalidTransitionError }
  let(:rollback) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }
  let(:zero) { BigDecimal("0") }

  before { open_certified_switch!(company, admin) }

  def carpenter(days, hours) = days.map { |day| [ format("2026-06-%02d", day), hours, j2.fetch(:project), j2.fetch(:carpenter) ] }
  def laborer(days, hours) = days.map { |day| [ format("2026-06-%02d", day), hours, j2.fetch(:project), j2.fetch(:laborer) ] }
  def private_hours(days, hours) = days.map { |day| [ format("2026-06-%02d", day), hours, nil, nil ] }

  describe "BUILD_PLAN §6.2 invariants over generated weeks" do
    # 1 (every covered hour meets its regime's floors), 2 (cash in lieu on
    # every hour, never in the premium), 3 (per-classification floor), 4
    # (overtime hours), 5 (lines tie to the paycheck's rows and gross) and 6
    # (byte-identical lines on recalculation, including same-day splits).
    it "holds for seeded weeks of covered and private lines" do
      random = Random.new(1_312_026)
      choices = [ [ j2.fetch(:project), j2.fetch(:carpenter) ], [ j2.fetch(:project), j2.fetch(:laborer) ], [ nil, nil ] ]
      employees = []
      8.times do |trial|
        employee = create(:employee, company: company, first_name: "Worker", last_name: "Trial #{trial}", pay_rate: [ 12, 15, 18, 22 ].sample(random: random))
        employees << employee
        project = j2.fetch(:project)
        project.update!(weighted_ot_floor_mode: %w[per_classification_wd_floor weekly_weighted_only].sample(random: random),
          excess_cash_fringe_ot_treatment: %w[include_full_cash_rate exclude_up_to_wd_fringe].sample(random: random))
        lines = (8..13).flat_map do |day|
          Array.new(random.rand(1..3)) do |index|
            target, classification = choices.sample(random: random)
            [ format("2026-06-%02d", day), BigDecimal(random.rand(4..40).to_s) / 4, target, classification, { sequence_in_day: index + 1 } ]
          end
        end
        certified_entries!(run, employee, admin, lines)
        item = certified_calculate!(run, employee)
        saved = item.certified_lines.in_line_order.to_a
        context = "trial #{trial}"
        total = saved.sum(zero, &:hours_worked)

        # 4: overtime hours = max(total - 40, 0), the last hours in line order.
        expect(saved.sum(zero, &:overtime_hours)).to eq([ total - 40, zero ].max), context
        running = zero
        saved.each do |line|
          expect(line.overtime_hours).to eq((running + line.hours_worked - 40).clamp(zero, line.hours_worked)), context
          running += line.hours_worked
        end

        saved.each do |line|
          floor = line.regime_floors.first
          if floor
            base = BigDecimal(floor.fetch("base"))
            fringe = BigDecimal(floor.fetch("fringe"))
            # 1: basic at least the base; basic + cash at least base + fringe (federal_dbra allows offset).
            expect(line.applied_basic_rate).to be >= base, context
            expect(line.applied_basic_rate + line.applied_cash_fringe_rate).to be >= base + fringe, context
            # 3: with the per-classification floor, the premium per OT hour is at least half the base.
            if line.overtime_hours.positive? && line.weighted_ot_floor_mode == "per_classification_wd_floor"
              expect(line.ot_premium_amount).to be >= (line.overtime_hours * base / 2).floor(2), context
            end
          end
          # 2: cash in lieu on every hour worked, ST and OT.
          exact_cash = line.hours_worked * line.applied_cash_fringe_rate
          expect((line.cash_fringe_amount - exact_cash).abs).to be < BigDecimal("0.01"), context
        end

        # 2: the premium uses only OT-eligible basic rates: recompute the weighted rate by hand from the lines.
        if saved.any? { |line| line.overtime_hours.positive? }
          regular_rate = saved.sum(Rational(0)) { |line| line.ot_basic_rate.to_r * line.hours_worked.to_r } / total.to_r
          saved.select { |line| line.overtime_hours.positive? }.each do |line|
            floor = line.weighted_ot_floor_mode == "per_classification_wd_floor" && line.regime_floors.any? ? BigDecimal(line.regime_floors.first.fetch("base")).to_r : 0
            rate = Rational(1, 2) * [ regular_rate, floor ].max
            expect(line.ot_premium_rate).to eq(BigDecimal(rate.numerator).div(BigDecimal(rate.denominator), 30).round(4, BigDecimal::ROUND_HALF_UP)), context
          end
          exact = saved.sum(Rational(0)) do |line|
            floor = line.weighted_ot_floor_mode == "per_classification_wd_floor" && line.regime_floors.any? ? BigDecimal(line.regime_floors.first.fetch("base")).to_r : 0
            line.overtime_hours.to_r * Rational(1, 2) * [ regular_rate, floor ].max
          end
          expect(saved.sum(zero, &:ot_premium_amount) * 100).to eq((exact * 100).round(half: :up)), context
        end

        # 5: rows sum to the lines, and gross is the sum of the rows.
        rows = item.payroll_item_earnings.reload
        expect(rows.select { |row| row.category == "regular" }.sum(zero, &:amount)).to eq(saved.sum(zero, &:st_basic_amount)), context
        expect(rows.select { |row| row.category == "overtime" }.sum(zero, &:amount)).to eq(saved.sum(zero, &:ot_premium_amount)), context
        expect(rows.select { |row| row.category == "prevailing_wage_cash_fringe" }.sum(zero, &:amount)).to eq(saved.sum(zero, &:cash_fringe_amount)), context
        expect(rows.sum(zero, &:amount)).to eq(item.gross_pay), context
        expect(item.hours_worked + item.overtime_hours).to eq(total.round(2)), context

        # 6: recalculating writes byte-identical lines.
        before = CertifiedPayroll::Lines.saved(item).map(&:canonical)
        again = certified_calculate!(run, employee)
        expect(CertifiedPayroll::Lines.saved(again).map(&:canonical)).to eq(before), context
      end
      # Each trial changes the project's settings, so earlier paychecks are stale (F1) until recalculated.
      employees.each { |employee| certified_calculate!(run, employee) }
      expect { certified_approve!(run, admin) }.not_to raise_error
    end
  end

  describe "ordinary hourly workers in the same pay period (acceptance 4)" do
    def snapshot(item)
      item.reload
      { gross: item.gross_pay.to_d, net: item.net_pay.to_d, taxes: [ item.withholding_tax, item.social_security_tax, item.medicare_tax ].map(&:to_d),
        hours: [ item.hours_worked, item.overtime_hours ].map(&:to_d), overtime_pay: item.overtime_pay.to_d,
        rows: item.payroll_item_earnings.order(:id).map { |row| [ row.category, row.label, row.hours&.to_d, row.rate&.to_d, row.amount.to_d ] },
        certified: [ item.certified_calculated_at, item.certified_lines.count ] }
    end

    it "pays an ordinary 45-hour week exactly as before, alongside a certified worker with overtime" do
      ordinary = create(:employee, company: company, first_name: "Ana", last_name: "Reyes", pay_rate: 15)
      before = snapshot(certified_calculate!(run, ordinary, hours_worked: 40, overtime_hours: 5))
      # Today's code: 40 x 15.00 + 5 x 15.00 x 1.5 = 600.00 + 112.50.
      expect(before.fetch(:gross)).to eq(BigDecimal("712.50"))
      expect(before.fetch(:rows)).to eq([ [ "regular", "Regular Pay", 40, 15, BigDecimal("600") ],
        [ "overtime", "Overtime Pay", 5, BigDecimal("22.5"), BigDecimal("112.5") ] ])
      expect(before.fetch(:overtime_pay)).to eq(BigDecimal("112.5"))
      expect(before.fetch(:certified)).to eq([ nil, 0 ])

      certified_entries!(run, worker, admin, carpenter(8..12, 9))
      certified_item = certified_calculate!(run, worker)
      expect(certified_item.overtime_hours).to eq(5)

      expect(snapshot(certified_calculate!(run, ordinary, hours_worked: 40, overtime_hours: 5))).to eq(before)
      certified_commit!(run, admin)
      expect(snapshot(PayrollItem.find_by!(pay_period: run, employee: ordinary))).to eq(before)
    end
  end

  describe "G5 after CP-1.3b (acceptance 6)" do
    it "blocks a certified overtime week when a bonus sits on another payroll in that week" do
      certified_entries!(run, worker, admin, private_hours(8..12, 9))
      certified_calculate!(run, worker)
      bonus_run = weekly_run!(company, "2026-06-12", "2026-06-13", "2026-06-19", run_purpose: "bonus")
      certified_calculate!(bonus_run, worker, bonus: 100)
      message = "Joaquin Cruz has overtime in the week of June 7, 2026 and a bonus or other addition on the June 12–13 (off-cycle) payroll. " \
        "Certified overtime includes such pay in the regular rate only when it is on the same payroll as the hours, so this payroll can't be approved. " \
        "Move the addition to the June 7–13 payroll with the hours."
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, message)
      expect { certified_approve!(bonus_run, admin) }.to raise_error(gate_error, message)

      # Without overtime, the bonus elsewhere changes nothing that was calculated.
      CertifiedPayrollTimeEntry.where(pay_period: run, employee: worker, work_date: Date.new(2026, 6, 12)).delete_all
      certified_calculate!(run, worker)
      expect { certified_approve!(run, admin) }.not_to raise_error
    end

    it "blocks a certified overtime paycheck that carries a recurring payroll field" do
      certified_entries!(run, worker, admin, private_hours(8..12, 9))
      item = certified_calculate!(run, worker)
      item.payroll_item_field_entries.create!(label: "Tool allowance", kind: "addition", tax_treatment: "taxable_addition",
        category: "other", amount: 25, source: "manual")
      certified_calculate!(run, worker)
      expect { certified_approve!(run, admin) }.to raise_error(gate_error,
        "Joaquin Cruz's paycheck on the June 7–13 payroll has overtime and a recurring payroll field (Tool allowance). Certified overtime " \
        "can't include recurring payroll fields in the regular rate yet; remove it from this payroll, or enter it as a bonus or custom earning.")
    end

    it "keeps blocking a week over 40 that mixes certified and ordinary paychecks" do
      certified_entries!(run, worker, admin, carpenter(8..12, 7))
      certified_calculate!(run, worker)
      ordinary = weekly_run!(company, "2026-06-12", "2026-06-13", "2026-06-19", run_purpose: "bonus")
      certified_calculate!(ordinary, worker, hours_worked: 10)
      expect { certified_approve!(run, admin) }.to raise_error(gate_error,
        "Joaquin Cruz worked 45.00 hours in the week of June 7, 2026. Overtime on certified payroll is paid only when all of the week's " \
        "hours are certified hours on one payroll, so this payroll can't be approved.")
    end

    it "uses a lower company workweek threshold in the calculation" do
      CompanyWorkweek.where(company: company).delete_all
      CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, source: "operator_confirmed",
        confirmation_status: "needs_confirmation", timezone: "Pacific/Guam", effective_on: Date.new(2026, 1, 1),
        weekly_overtime_threshold_hours: 38)
      certified_entries!(run, worker, admin, private_hours(8..12, 8))
      item = certified_calculate!(run, worker)
      # 40 hours at 15.00 against a 38-hour threshold: 2 OT hours, premium 2 x 7.50 = 15.00.
      expect([ item.hours_worked, item.overtime_hours, item.gross_pay ]).to eq([ 38, 2, BigDecimal("615") ])
      expect { certified_approve!(run, admin) }.not_to raise_error
    end
  end

  describe "YTD overtime and historical recalculation" do
    it "adds the premium to YTD overtime on commit, takes it off on void, and rebuilds it from frozen lines" do
      certified_entries!(run, worker, admin, carpenter(8..12, 9))
      item = certified_calculate!(run, worker)
      # Carpenter 45 h: premium 5 x 0.5 x 17.48 = 43.70.
      expect(item.overtime_pay).to eq(BigDecimal("43.70"))
      certified_commit!(run, admin)
      ytd = EmployeeYtdTotal.find_by!(employee: worker, year: 2026)
      expect(ytd.overtime_pay.to_d).to eq(BigDecimal("43.70"))

      temp = item.reload.dup
      temp.id = item.id
      temp.pay_period = item.pay_period
      temp.employee = item.employee
      expect(CertifiedPayroll::WeeklyCalculation).not_to receive(:new)
      PayrollCalculator.for(worker, temp, employment_type: item.employment_type, calculation_context: item.calculation_context_snapshot).calculate
      expect(temp.gross_pay).to eq(item.gross_pay)
      expect([ temp.hours_worked, temp.overtime_hours ]).to eq([ 40, 5 ])
      expect(temp.payroll_item_earnings.map { |row| [ row.category, row.amount.to_d ] }).to include([ "overtime", BigDecimal("43.70") ])

      PayPeriodCorrectionService.void!(authorization: rollback, pay_period: run.reload, actor: admin, reason: "Synthetic void",
        acknowledge_later_runs: true)
      expect(ytd.reload.overtime_pay.to_d).to eq(0)
    end
  end
end
