# frozen_string_literal: true

require "rails_helper"

# CP-1.3b money review, round 2 (CALCULATION_DESIGN.md §11.11): each finding
# reproduced through the real services, then fixed. Synthetic data only.
RSpec.describe "Certified overtime money review, round 2 (CP-1.3b)" do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:gate_error) { PayPeriodLifecycleService::InvalidTransitionError }
  let(:rollback) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }
  let(:workweek_base) do
    { company: company, starts_at_minutes: 0, source: CompanyWorkweek::SOURCES.first, confirmation_status: "needs_confirmation",
      timezone: "Pacific/Guam" }
  end

  before { open_certified_switch!(company, admin) }

  def private_hours(days, hours) = days.map { |day| [ format("2026-06-%02d", day), hours, nil, nil ] }
  def carpenter(days, hours) = days.map { |day| [ format("2026-06-%02d", day), hours, j2.fetch(:project), j2.fetch(:carpenter) ] }

  describe "fix 1: a workweek change only in a week without certified hours" do
    it "approves a June 7-20 paycheck whose 45 certified hours are all in the week of June 7" do
      CompanyWorkweek.where(company: company).delete_all
      CompanyWorkweek.create!(workweek_base.merge(starts_on_weekday: 0, effective_on: Date.new(2026, 1, 1), ends_on: Date.new(2026, 6, 18)))
      CompanyWorkweek.create!(workweek_base.merge(starts_on_weekday: 5, effective_on: Date.new(2026, 6, 19)))
      biweekly = weekly_run!(company, "2026-06-07", "2026-06-20", "2026-06-26")
      certified_entries!(biweekly, worker, admin, private_hours(8..12, 9))
      item = certified_calculate!(biweekly, worker)
      # 45 x 15.00 + 5 x 7.50 = 675.00 + 37.50.
      expect(item.gross_pay).to eq(BigDecimal("712.50"))
      expect { certified_approve!(biweekly, admin) }.not_to raise_error
    end
  end

  describe "fix 2: the first workweek definition" do
    it "treats dates before the first workweek row as the Sunday default, not the run's pinned definition" do
      CompanyWorkweek.where(company: company).delete_all
      friday = CompanyWorkweek.create!(workweek_base.merge(starts_on_weekday: 5, effective_on: Date.new(2026, 6, 12)))
      later = weekly_run!(company, "2026-06-12", "2026-06-18", "2026-06-24")
      expect(later.company_workweek).to eq(friday)
      certified_entries!(later, worker, admin, private_hours(12..16, 9))
      certified_calculate!(later, worker)
      # The Friday week of June 12 overlaps the default Sunday week of June 7-13.
      expect { certified_approve!(later, admin) }.to raise_error(gate_error,
        "Joaquin Cruz has certified hours in the week of June 12, 2026, which overlaps a change to the company's workweek on " \
        "June 12, 2026. Overtime across a workweek change isn't calculated yet, so this payroll can't be approved. Move the " \
        "workweek change to a date outside weeks with certified hours, or take these hours off certified payroll.")
    end

    it "blocks hours the calculation grouped by the pinned definition on dates no workweek row covers" do
      CompanyWorkweek.where(company: company).delete_all
      CompanyWorkweek.create!(workweek_base.merge(starts_on_weekday: 5, effective_on: Date.new(2026, 1, 1), ends_on: Date.new(2026, 6, 5)))
      monthly = weekly_run!(company, "2026-06-01", "2026-06-30", "2026-07-03")
      expect(monthly.company_workweek&.starts_on_weekday).to eq(5)
      certified_entries!(monthly, worker, admin, private_hours(22..26, 8))
      certified_calculate!(monthly, worker)
      expect { certified_approve!(monthly, admin) }.to raise_error(gate_error,
        "Joaquin Cruz's certified hours on June 22, 2026 are grouped by a workweek that wasn't in effect that day. Overtime " \
        "across a workweek change isn't calculated yet, so this payroll can't be approved. Move the workweek change to a date " \
        "outside weeks with certified hours, or take these hours off certified payroll.")
    end

    it "still approves when the first row starts on the default Sunday" do
      CompanyWorkweek.where(company: company).delete_all
      CompanyWorkweek.create!(workweek_base.merge(starts_on_weekday: 0, effective_on: Date.new(2026, 6, 14)))
      later = weekly_run!(company, "2026-06-14", "2026-06-20", "2026-06-26")
      certified_entries!(later, worker, admin, private_hours(15..19, 9))
      certified_calculate!(later, worker)
      expect { certified_approve!(later, admin) }.not_to raise_error
    end
  end

  describe "fix 3: a custom earning amount that isn't a plain number" do
    it "puts what the paycheck pays for \"500abc\" in the regular rate" do
      run = weekly_run!(company)
      certified_entries!(run, worker, admin, private_hours(8..12, 9))
      item = certified_calculate!(run, worker, custom_earnings: [ { "label" => "Bonus", "amount" => "500abc" } ])
      # The paycheck pays 500.00 (PayrollEarningsRounding.line_amount). RR = (675.00 + 500.00) / 45 = 26.1111;
      # premium 5 x 13.0556 = 65.28; gross 675.00 + 500.00 + 65.28.
      expect(item.payroll_item_earnings.find_by!(category: "other").amount).to eq(BigDecimal("500"))
      expect(item.gross_pay).to eq(BigDecimal("1240.28"))
      expect { certified_approve!(run, admin) }.not_to raise_error
    end
  end

  describe "fix 4: a missed addition on a committed two-week certified check with overtime" do
    let(:biweekly) { weekly_run!(company, "2026-06-07", "2026-06-20", "2026-06-26") }
    let(:message) do
      "Joaquin Cruz's certified paycheck on the June 7–20 payroll covers more than one workweek and has overtime, so a bonus or " \
        "other addition can't be added to it yet: certified overtime can't tell which week it was earned in. Don't void the " \
        "payroll for this, because a correction run would be blocked too. Contact Cornerstone support to pay the addition."
    end

    before do
      certified_entries!(biweekly, worker, admin, private_hours(8..12, 9) + private_hours(15..19, 7))
      certified_calculate!(biweekly, worker)
      certified_commit!(biweekly, admin)
    end

    it "says there's no route yet before anyone voids, for a replacement and a corrective paycheck" do
      item = PayrollItem.find_by!(pay_period: biweekly, employee: worker)
      company.assign_check_numbers!([ item ]) if item.check_number.blank?
      expect do
        ReplaceCheckService.replace!(payroll_item: item.reload, corrected_inputs: { bonus: 90 }, reason: "Missed bonus", actor: admin)
      end.to raise_error(ReplaceCheckService::InvalidInputError, message)
      expect do
        IssueCorrectivePaycheckService.issue!(original_pay_period: biweekly, employee: worker, corrected_inputs: { bonus: 90 },
          pay_date: Date.new(2026, 7, 3), reason: "Missed bonus", actor: admin)
      end.to raise_error(IssueCorrectivePaycheckService::UnsupportedEmployeeError, message)
    end

    it "blocks the correction run with advice that works there" do
      PayPeriodCorrectionService.void!(authorization: rollback, pay_period: biweekly.reload, actor: admin, reason: "Synthetic void",
        acknowledge_later_runs: true)
      redo_run = PayPeriodCorrectionService.create_correction_run!(source_pay_period: biweekly.reload, actor: admin, reason: "Redo with bonus")
      certified_calculate!(redo_run, worker, bonus: 90)
      expect { certified_approve!(redo_run, admin) }.to raise_error(gate_error,
        "Joaquin Cruz's paycheck on the June 7–20 payroll covers more than one workweek, has overtime, and has a bonus or other " \
        "addition. Certified overtime can't tell which week the addition was earned in yet, so this payroll can't be approved. " \
        "A correction run must hold the whole original pay period, so take the addition off it and contact Cornerstone support " \
        "to pay the addition.")
      certified_calculate!(redo_run, worker, bonus: 0)
      expect { certified_approve!(redo_run, admin) }.not_to raise_error
    end
  end

  describe "fix 4: the draft route the multi-week message gives" do
    it "pays each workweek on its own payroll with the addition on the week it was earned in" do
      biweekly = weekly_run!(company, "2026-06-07", "2026-06-20", "2026-06-26")
      certified_entries!(biweekly, worker, admin, private_hours(8..12, 9) + private_hours(15..19, 7))
      certified_calculate!(biweekly, worker, bonus: 90)
      expect { certified_approve!(biweekly, admin) }.to raise_error(gate_error, /Pay each workweek on its own payroll/)

      # Discard the draft's certified hours and delete the draft as the pay periods endpoint does, then run one
      # payroll per workweek.
      CertifiedPayroll::TimeEntries.discard!(pay_period: biweekly, employee_ids: [ worker.id ], actor: admin,
        reason: "Paying each workweek on its own payroll")
      biweekly.reload.with_lock do
        biweekly.ensure_deletable!
        biweekly.destroy!
      end
      week_one = weekly_run!(company, "2026-06-07", "2026-06-13", "2026-06-19")
      week_two = weekly_run!(company, "2026-06-14", "2026-06-20", "2026-06-26")
      certified_entries!(week_one, worker, admin, private_hours(8..12, 9))
      certified_entries!(week_two, worker, admin, private_hours(15..19, 7))
      # Week one: RR (675.00 + 90.00) / 45 = 17.00, premium 5 x 8.50 = 42.50, gross 675.00 + 90.00 + 42.50.
      expect(certified_calculate!(week_one, worker, bonus: 90).gross_pay).to eq(BigDecimal("807.50"))
      expect { certified_commit!(week_one, admin) }.not_to raise_error
      # Week two is calculated after week one commits, as year-to-date taxes need.
      expect(certified_calculate!(week_two, worker).gross_pay).to eq(BigDecimal("525.00"))
      expect { certified_commit!(week_two, admin) }.not_to raise_error
    end
  end

  describe "fix 5: messages name the worker and the next step" do
    it "names the worker and says to contact support for an unsupported multiplier" do
      v1 = CertifiedPayrollRuleSet.find_by!(regime_key: "federal_dbra", version: 1)
      v1.update!(effective_to: Date.new(2026, 6, 1))
      CertifiedPayrollRuleSet.create!(regime_key: "federal_dbra", version: 2, effective_from: Date.new(2026, 6, 2),
        params: v1.params.merge("ot_multiplier" => "2.0"), source_citations: v1.source_citations, review_refs: v1.review_refs,
        approved_at: Time.current)
      run = weekly_run!(company)
      certified_entries!(run, worker, admin, carpenter(8..12, 9))
      expect { certified_calculate!(run, worker) }.to raise_error(CertifiedPayroll::CalculationError,
        "Joaquin Cruz's certified hours in the week of June 7, 2026 fall under a rule set with an overtime multiplier of 2.0. " \
        "Certified payroll pays only time and a half today, so it can't calculate this week. Contact Cornerstone support to pay it.")
    end

    it "says to move an addition on another payroll to the payroll with the hours" do
      run = weekly_run!(company)
      certified_entries!(run, worker, admin, private_hours(8..12, 9))
      certified_calculate!(run, worker)
      bonus_run = weekly_run!(company, "2026-06-12", "2026-06-13", "2026-06-19", run_purpose: "bonus")
      certified_calculate!(bonus_run, worker, bonus: 100)
      expect { certified_approve!(run, admin) }.to raise_error(gate_error,
        "Joaquin Cruz has overtime in the week of June 7, 2026 and a bonus or other addition on the June 12–13 (off-cycle) payroll. " \
        "Certified overtime includes such pay in the regular rate only when it is on the same payroll as the hours, so this payroll " \
        "can't be approved. Move the addition to the June 7–13 payroll with the hours.")
    end
  end

  # Checks committed before this PR saved CP-1.3a lines: ot_basic_rate and
  # overtime_method empty, no overtime. Their calculation record's digest must
  # still match, or every later correction of them raises.
  describe "the line digest for checks committed before this PR" do
    it "is byte-identical to main's" do
      line = CertifiedPayroll::Line.new(
        company_id: 1, pay_period_id: 2, employee_id: 3, company_module_switch_id: 4, time_entry_id: 5,
        project_id: 6, classification_id: 7, employee_wage_rate_id: nil, project_code: "PROJ-A", classification_code: "CARP",
        classification_name: "Carpenter (Form Work Only)", work_date: Date.new(2026, 6, 8), workweek_started_on: Date.new(2026, 6, 7),
        started_at: nil, sequence_in_day: 1, line_index: 0, hours_worked: BigDecimal("8"), regular_hours: BigDecimal("8"),
        overtime_hours: BigDecimal("0"), rule_set_versions: { "federal_dbra" => 1 },
        regime_floors: [ { "regime_key" => "federal_dbra", "base" => "17.48", "fringe" => "1.25", "cash_fringe_required" => "1.25" } ],
        binding_regime_keys: [ "federal_dbra" ], employee_base_rate: BigDecimal("15"), applied_basic_rate: BigDecimal("17.48"),
        actual_plan_fringe_credit: BigDecimal("0"), applied_wd_fringe_credit: BigDecimal("0"), applied_cash_fringe_rate: BigDecimal("1.25"),
        h2b_ccpwr_floor_rate: nil, parity_floor_rate: nil, ot_basic_rate: nil, ot_premium_rate: nil,
        st_basic_amount: BigDecimal("139.84"), cash_fringe_amount: BigDecimal("10"), ot_premium_amount: BigDecimal("0"),
        overtime_method: nil, weighted_ot_floor_mode: "per_classification_wd_floor", excess_cash_fringe_ot_treatment: "exclude_excess_cash",
        ccpwr_offsets_fringe: false, is_apprentice: false, apprentice_ratio_override_to_journeyworker: false, apprentice_level: nil,
        trace: { "overtime" => { "method" => "weighted_average" } })
      # Computed from origin/main's line.rb before this PR (the trace isn't digested).
      expect(CertifiedPayroll::Line.digest([ line ])).to eq("f9dd3e173992651619b8dafcbeb57126a113bb271c94c160aa8e3dbcec850cd6")
      expect(line.canonical.keys).to eq(CertifiedPayroll::Line::COMPARED.map(&:to_s).sort)
    end

    context "with a check committed by the CP-1.3a calculation" do
      let(:run) { weekly_run!(company) }
      let(:item) { PayrollItem.find_by!(pay_period: run, employee: worker) }

      before do
        main_shaped = true
        allow_any_instance_of(CertifiedPayroll::WeeklyCalculation).to receive(:call).and_wrap_original do |original, *args|
          result = original.call(*args)
          next result unless main_shaped

          result.with(lines: result.lines.map { |line| line.dup.tap { |copy| copy.ot_basic_rate = nil; copy.overtime_method = nil } }.freeze)
        end
        certified_entries!(run, worker, admin, carpenter(8..12, 8))
        certified_calculate!(run, worker)
        certified_commit!(run, admin)
        expect(item.certified_lines.pluck(:ot_basic_rate, :overtime_method).uniq).to eq([ [ nil, nil ] ])
        main_shaped = false
        company.assign_check_numbers!([ item ]) if item.check_number.blank?
      end

      it "still allows a withholding-only replacement" do
        gross = item.reload.gross_pay
        net = item.net_pay
        replaced = ReplaceCheckService.replace!(payroll_item: item, corrected_inputs: { additional_withholding_override: 25 },
          reason: "Employee asked for extra withholding", actor: admin)
        expect(replaced.gross_pay).to eq(gross)
        expect(replaced.net_pay).to be < net
      end

      it "still allows a PTO supplemental" do
        corrective = IssueCorrectivePaycheckService.issue!(original_pay_period: run, employee: worker, corrected_inputs: { pto_hours: 8 },
          pay_date: Date.new(2026, 6, 26), reason: "Missed PTO day", actor: admin)
        expect(corrective).to be_present
      end
    end
  end
end
