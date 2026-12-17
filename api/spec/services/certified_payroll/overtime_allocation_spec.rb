# frozen_string_literal: true

require "rails_helper"

# CertifiedPayroll::OvertimeAllocation (docs/certified-payroll/SPEC.md §5.2,
# CALCULATION_DESIGN.md §11). Pure cases, each computed by hand in the
# comment beside it, then BUILD_PLAN §6.2 invariants 2-4 and 6 over seeded
# generated weeks.
RSpec.describe CertifiedPayroll::OvertimeAllocation do
  def input(date, hours, basic, cash: "0", floors: [], floor_mode: nil, excess: nil, credit: "0", kind: nil)
    described_class::Input.new(work_date: Date.iso8601(date), hours: BigDecimal(hours.to_s), applied_basic_rate: BigDecimal(basic.to_s),
      applied_cash_fringe_rate: BigDecimal(cash.to_s), plan_credit: BigDecimal(credit.to_s),
      floors: floors.map { |base, fringe, offset| { base: BigDecimal(base.to_s), fringe: BigDecimal(fringe.to_s), offset: offset } },
      floor_mode: floor_mode, excess_cash_treatment: excess, kind: kind)
  end

  def allocate(inputs, weekly: "40", daily: nil, method: "weighted_average", additions: 0)
    described_class.new(inputs: inputs, method: method, weekly_threshold: BigDecimal(weekly), daily_threshold: daily && BigDecimal(daily),
      additions: additions).call
  end

  def overtime(week) = week.splits.map { |split| split.overtime_hours.to_s("F") }

  describe "hours" do
    it "counts the last hours of the week past the threshold, in line order" do
      week = allocate([ input("2026-06-08", 10, 15), input("2026-06-09", 10, 15), input("2026-06-10", 10, 15),
        input("2026-06-11", 10, 15), input("2026-06-12", 5, 15) ])
      expect(overtime(week)).to eq(%w[0.0 0.0 0.0 0.0 5.0])
    end

    it "splits a line that crosses the threshold, and treats exactly 40 as no overtime" do
      expect(overtime(allocate([ input("2026-06-08", 38, 15), input("2026-06-09", 4, 15) ]))).to eq(%w[0.0 2.0])
      expect(overtime(allocate([ input("2026-06-08", 20, 15), input("2026-06-09", 20, 15) ]))).to eq(%w[0.0 0.0])
    end

    # Daily 8, weekly 40. Mon 10 and Tue 10 (2 daily OT each), Wed-Fri 8, Sat 6: 50 hours.
    # Daily OT hours never count toward 40, so straight hours reach 40 by Friday and Saturday's 6 are weekly OT.
    it "pays a day's excess over a daily threshold without counting it toward the weekly threshold" do
      week = allocate([ input("2026-06-08", 10, 15), input("2026-06-09", 10, 15), input("2026-06-10", 8, 15),
        input("2026-06-11", 8, 15), input("2026-06-12", 8, 15), input("2026-06-13", 6, 15) ], daily: "8")
      # Straight hours Mon-Fri: 8 x 5 = 40, so Saturday's 6 are weekly overtime. Daily 2 + 2. Total 10 of 50.
      expect(overtime(week)).to eq(%w[2.0 2.0 0.0 0.0 0.0 6.0])
      expect(week.overtime_hours).to eq(10)
      # Invariant 6.2 #4: max(50 - 40, 4) = 10.
      expect(week.overtime_hours).to eq([ week.hours - 40, BigDecimal("4") ].max)
    end

    it "takes the later of two same-day lines as the day's excess" do
      # Mon seq 1: 6 h, seq 2: 4 h, daily 8: the second line's last 2 hours.
      expect(overtime(allocate([ input("2026-06-08", 6, 15), input("2026-06-08", 4, 20) ], daily: "8"))).to eq(%w[0.0 2.0])
    end
  end

  describe "rates" do
    # Private 30 h at 12.00 and covered 15 h at base 30.00: RR = (360 + 450) / 45 = 18.00.
    # Last 5 h on the covered line: per-classification 0.5 x max(18, 30) = 15.00; weekly only 9.00.
    it "floors the premium at half the line's WD base only under per_classification_wd_floor" do
      lines = ->(mode) { [ input("2026-06-08", 30, 12), input("2026-06-12", 15, 30, floors: [ [ 30, 0, true ] ], floor_mode: mode) ] }
      per = allocate(lines.call("per_classification_wd_floor"))
      weekly = allocate(lines.call("weekly_weighted_only"))
      expect(per.regular_rate).to eq(18)
      expect(per.splits.last.premium).to eq(75)
      expect(weekly.splits.last.premium).to eq(45)
    end

    # Base 18.00 against WD 17.48 + 1.25 with C = 0.73: offset 0.52, OT-eligible 17.48 (40 U.S.C. § 3142(e)).
    # With a plan credit of 0.50: C = 0.23, fringe left = 1.25 - 0.50 - 0.23 = 0.52, offset still 0.52.
    # With a plan credit of 1.25: nothing left to offset, OT-eligible 18.00.
    it "excludes excess cash up to the WD fringe not otherwise met, only under exclude_up_to_wd_fringe" do
      floors = [ [ "17.48", "1.25", true ] ]
      rate = ->(excess, cash, credit) { allocate([ input("2026-06-08", 41, 18, cash: cash, credit: credit, floors: floors, excess: excess) ]).splits.first.ot_basic_rate }
      expect(rate.call("exclude_up_to_wd_fringe", "0.73", "0")).to eq(BigDecimal("17.48"))
      expect(rate.call("exclude_up_to_wd_fringe", "0.23", "0.50")).to eq(BigDecimal("17.48"))
      expect(rate.call("exclude_up_to_wd_fringe", "0", "1.25")).to eq(BigDecimal("18"))
      expect(rate.call("include_full_cash_rate", "0.73", "0")).to eq(BigDecimal("18"))
      # A regime that doesn't allow offset (29 CFR 4.170(a)) is never counted.
      no_offset = allocate([ input("2026-06-08", 41, 18, cash: "1.25", floors: [ [ "17.48", "1.25", false ] ], excess: "exclude_up_to_wd_fringe") ])
      expect(no_offset.splits.first.ot_basic_rate).to eq(BigDecimal("18"))
    end

    # Rate in effect: 0.5 x the line's rate, plus 0.5 x additions per hour (29 CFR 778.209(a)).
    # 45 h at 15.00 with 90.00 of additions: 0.5 x 15 + 0.5 x 90 / 45 = 7.50 + 1.00 = 8.50.
    it "pays rate in effect as half the line's rate plus half the additions per hour" do
      week = allocate([ input("2026-06-08", 40, 15), input("2026-06-12", 5, 20) ], method: "rate_in_effect", additions: 90)
      expect(week.splits.last.premium_rate).to eq(11) # 0.5 x 20.00 + 0.5 x 90 / 45 = 10.00 + 1.00
      expect(week.splits.last.premium).to eq(55)
    end

    it "carries the regular rate as an exact fraction" do
      week = allocate([ input("2026-06-08", 40, 15), input("2026-06-09", 6, "17.48") ])
      expect(week.regular_rate).to eq(Rational(70488, 4600)) # (600 + 104.88) / 46
    end
  end

  describe "thresholds and method" do
    let(:company) { create(:company) }

    before { load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb") }

    it "uses 40, a lower company workweek threshold and a company daily threshold" do
      expect(described_class.thresholds(company_id: company.id, week_start: Date.new(2026, 6, 7), regime_dates: [])).to eq([ 40, nil ])
      CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, source: CompanyWorkweek::SOURCES.first,
        confirmation_status: "needs_confirmation", timezone: "Pacific/Guam", effective_on: Date.new(2026, 1, 1),
        weekly_overtime_threshold_hours: 38, daily_overtime_threshold_hours: 10)
      expect(described_class.thresholds(company_id: company.id, week_start: Date.new(2026, 6, 7),
        regime_dates: [ [ "federal_dbra", Date.new(2026, 6, 8) ] ])).to eq([ 38, 10 ])
    end

    # 29 U.S.C. § 207(g)(2): two or more kinds of work, each at its own established rate.
    it "allows the rate in effect only for two or more kinds of work with one rate each" do
      two_kinds = [ input("2026-06-08", 36, 20, kind: 1), input("2026-06-12", 9, 15, kind: 2) ]
      differential = [ input("2026-06-08", 36, 20, kind: 1), input("2026-06-12", 9, 15, kind: 1) ]
      one_kind = [ input("2026-06-08", 36, 20, kind: 1), input("2026-06-12", 9, 20, kind: 1) ]
      private_and_covered = [ input("2026-06-08", 36, 20, kind: 1), input("2026-06-12", 9, 15) ]
      two_private_rates = [ input("2026-06-08", 36, 20, kind: 1), input("2026-06-11", 4, 15), input("2026-06-12", 5, 16) ]
      expect(described_class.rate_in_effect_allowed?(two_kinds)).to be(true)
      expect(described_class.rate_in_effect_allowed?(private_and_covered)).to be(true)
      expect(described_class.rate_in_effect_allowed?(differential)).to be(false)
      expect(described_class.rate_in_effect_allowed?(one_kind)).to be(false)
      expect(described_class.rate_in_effect_allowed?(two_private_rates)).to be(false)
    end

    it "uses rate in effect only when an agreement covers the whole week" do
      employee = create(:employee, company: company)
      user = create(:user, company: company)
      CertifiedPayrollOtAgreement.create!(company: company, employee: employee, agreed_on: Date.new(2026, 6, 1),
        effective_on: Date.new(2026, 6, 9), document_storage_key: "certified_payroll/synthetic/a.pdf", recorded_by: user)
      partial = described_class.method_for(company_id: company.id, employee_id: employee.id, week_start: Date.new(2026, 6, 7))
      whole = described_class.method_for(company_id: company.id, employee_id: employee.id, week_start: Date.new(2026, 6, 14))
      expect(partial).to eq([ "weighted_average", nil ])
      expect(whole.first).to eq("rate_in_effect")
      one_kind = [ input("2026-06-15", 36, 20, kind: 1), input("2026-06-19", 9, 15, kind: 1) ]
      expect(described_class.method_for(company_id: company.id, employee_id: employee.id, week_start: Date.new(2026, 6, 14),
        inputs: one_kind)).to eq([ "weighted_average", nil ])
    end

    it "refuses an agreement made after it takes effect" do
      employee = create(:employee, company: company)
      user = create(:user, company: company)
      agreement = CertifiedPayrollOtAgreement.new(company: company, employee: employee, agreed_on: Date.new(2026, 6, 10),
        effective_on: Date.new(2026, 6, 9), document_storage_key: "certified_payroll/synthetic/a.pdf", recorded_by: user)
      expect(agreement).not_to be_valid
      expect { agreement.save!(validate: false) }.to raise_error(ActiveRecord::StatementInvalid, /advance_check/)
    end

    it "stops on a rule set whose multiplier isn't 1.5" do
      v1 = CertifiedPayrollRuleSet.find_by!(regime_key: "federal_dbra", version: 1)
      v1.update!(effective_to: Date.new(2026, 6, 1))
      CertifiedPayrollRuleSet.create!(regime_key: "federal_dbra", version: 2, effective_from: Date.new(2026, 6, 2),
        params: v1.params.merge("ot_multiplier" => "2.0"), source_citations: v1.source_citations, review_refs: v1.review_refs,
        approved_at: Time.current)
      expect { described_class.check_multiplier!([ [ "federal_dbra", Date.new(2026, 6, 8) ] ]) }
        .to raise_error(CertifiedPayroll::CalculationError, /multiplier of 2.0 isn't supported/)
      expect { described_class.check_multiplier!([ [ "federal_dbra", Date.new(2026, 5, 8) ] ]) }.not_to raise_error
    end
  end

  # BUILD_PLAN §6.2 over seeded generated weeks: 2 (cash fringe never enters
  # the premium: the premium doesn't change with cash), 3 (per-classification
  # floor), 4 (overtime hours), 6 (determinism), plus the cent allocation
  # summing to the week's rounded total.
  describe "invariants over generated weeks" do
    ZERO = BigDecimal("0")

    def generated_week(random)
      count = random.rand(1..9)
      dates = (8..13).map { |day| format("2026-06-%02d", day) }
      inputs = Array.new(count) do
        covered = random.rand < 0.7
        base = BigDecimal(random.rand(1000..4000).to_s) / 100
        basic = covered ? [ base, BigDecimal(random.rand(925..3500).to_s) / 100 ].max : BigDecimal(random.rand(925..3500).to_s) / 100
        fringe = covered ? BigDecimal(random.rand(0..600).to_s) / 100 : ZERO
        cash = covered ? [ base + fringe - basic, ZERO ].max : ZERO
        input(dates.sample(random: random), BigDecimal(random.rand(1..48).to_s) / 4, basic, cash: cash,
          floors: covered ? [ [ base, fringe, true ] ] : [],
          floor_mode: covered ? %w[per_classification_wd_floor weekly_weighted_only].sample(random: random) : nil,
          excess: covered ? %w[include_full_cash_rate exclude_up_to_wd_fringe].sample(random: random) : nil)
      end
      inputs.sort_by(&:work_date)
    end

    it "holds for 500 seeded weeks" do
      random = Random.new(20261218)
      500.times do |trial|
        inputs = generated_week(random)
        daily = random.rand < 0.3 ? BigDecimal("8") : nil
        method = random.rand < 0.2 ? "rate_in_effect" : "weighted_average"
        additions = random.rand < 0.3 ? BigDecimal(random.rand(0..20000).to_s) / 100 : 0
        week = allocate(inputs, daily: daily&.to_s, method: method, additions: additions)
        context = "trial #{trial}"

        # 4: overtime hours = max(total - 40, daily excess, 0).
        daily_excess = daily ? inputs.group_by(&:work_date).sum(ZERO) { |_, day| [ day.sum(ZERO, &:hours) - daily, ZERO ].max } : ZERO
        expect(week.overtime_hours).to eq([ week.hours - 40, daily_excess, ZERO ].max), context
        week.splits.zip(inputs).each do |split, line|
          expect(split.regular_hours + split.overtime_hours).to eq(line.hours), context
          expect(split.overtime_hours).to be >= 0, context
          # 3: with per_classification_wd_floor each OT hour's premium >= 0.5 x the line's highest base.
          if split.overtime_hours.positive? && method == "weighted_average" && line.floor_mode == "per_classification_wd_floor"
            expect(split.premium_rate).to be >= Rational(1, 2) * line.floors.map { |floor| floor[:base] }.max.to_r, context
          end
          # The OT-eligible rate never drops below a WD base or exceeds the applied basic rate.
          expect(split.ot_basic_rate).to be <= line.applied_basic_rate, context
          line.floors.each { |floor| expect(split.ot_basic_rate).to be >= floor[:base], context }
        end

        # 2: cash in lieu never enters the premium when no excess cash is excluded.
        no_cash = inputs.map { |line| line.with(applied_cash_fringe_rate: ZERO, excess_cash_treatment: "include_full_cash_rate") }
        with_cash = inputs.map { |line| line.with(excess_cash_treatment: "include_full_cash_rate") }
        expect(allocate(with_cash, daily: daily&.to_s, method: method, additions: additions).splits.map(&:premium))
          .to eq(allocate(no_cash, daily: daily&.to_s, method: method, additions: additions).splits.map(&:premium)), context

        # 6: same inputs, same result.
        expect(allocate(inputs, daily: daily&.to_s, method: method, additions: additions)).to eq(week), context

        # Step 7: the week's premium is rounded once and its cents allocated back exactly.
        cents = CertifiedPayroll::CentAllocation.allocate(week.splits.each_with_index.map { |split, index| [ [ index ], split.premium ] })
        expect(cents.sum(ZERO) * 100).to eq((week.splits.sum(Rational(0), &:premium) * 100).round(half: :up)), context
        cents.zip(week.splits).each { |amount, split| expect((amount - split.premium.to_d(30)).abs).to be < BigDecimal("0.01"), context }
      end
    end
  end
end
