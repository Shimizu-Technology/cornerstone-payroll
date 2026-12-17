# frozen_string_literal: true

module CertifiedPayroll
  # CWHSSA and FLSA overtime for one employee-workweek of certified lines
  # (docs/certified-payroll/SPEC.md §5.2 steps 1-6; CALCULATION_DESIGN.md §11).
  # Pure: no queries except the threshold look-up in the class methods, which
  # WeeklyCalculation and FinalGate share.
  #
  # Steps, for lines already in SPEC §4.2 order
  # (work_date, started_at NULLS LAST, sequence_in_day, pay_period_id, id):
  #
  # 1. Hours. When a daily threshold applies, the hours of each day past it are
  #    overtime (the last hours of that day). The remaining hours count toward
  #    the weekly threshold in order, and every hour past it is overtime. A
  #    daily overtime hour never counts toward the weekly threshold, so nothing
  #    is counted twice: overtime = max(total - weekly, daily excess).
  # 2. Method: always weighted_average (29 CFR 778.115). The rate in effect
  #    under an advance agreement (29 U.S.C. § 207(g)(2)) isn't supported; it
  #    needs recorded evidence that the work differs (CALCULATION_DESIGN.md
  #    §11.4, issue #1405).
  # 3. OT-eligible basic rate per line. Fringe and cash in lieu never enter it
  #    (29 CFR 5.32). include_full_cash_rate: the applied basic rate.
  #    exclude_up_to_wd_fringe (40 U.S.C. § 3142(e)): the applied basic rate
  #    less the excess cash credited toward a WD fringe, never below a WD base.
  # 4. Regular rate (weighted average): (Σ OT-eligible basic × hours +
  #    non-discretionary additions earned in the week) / hours worked in the
  #    week (29 CFR 778.115, 778.208-778.210).
  # 5. Premium per overtime hour on line i: 0.5 × the regular rate, raised to
  #    0.5 × the line's highest WD base when the line's project uses
  #    per_classification_wd_floor.
  #
  # Rates and the premium are exact Rationals; WeeklyCalculation rounds the
  # week's premium once and allocates its cents (SPEC §5.2 step 7).
  class OvertimeAllocation
    HALF = Rational(1, 2)
    STATUTORY = BigDecimal("40")
    TIME_AND_A_HALF = BigDecimal("1.5")
    WEIGHTED = "weighted_average"
    PER_CLASSIFICATION = "per_classification_wd_floor"
    EXCLUDE = "exclude_up_to_wd_fringe"
    ZERO = BigDecimal("0")

    # floors: the line's WD-backed regimes as { base:, fringe:, offset: }.
    Input = Data.define(:work_date, :hours, :applied_basic_rate, :applied_cash_fringe_rate, :plan_credit, :floors,
      :floor_mode, :excess_cash_treatment)
    Split = Data.define(:regular_hours, :overtime_hours, :ot_basic_rate, :premium_rate, :premium)
    Week = Data.define(:method, :weekly_threshold, :daily_threshold, :hours, :overtime_hours, :additions,
      :regular_rate, :splits)

    # The thresholds in force for an employee-workweek: the lowest weekly
    # threshold among the statutory 40 (29 U.S.C. § 207(a)(1); 40 U.S.C.
    # § 3702(a); 22 GCA § 3107(a)), the company's workweek policy in effect on
    # the week's first day, and the rule sets of the regimes on the week's
    # covered lines; and the lowest daily threshold any of them sets, or nil.
    # regime_dates: [[regime_key, work_date]].
    def self.thresholds(company_id:, week_start:, regime_dates:)
      workweek = CompanyWorkweek.for_date(company_id, week_start)
      weekly = [ STATUTORY, workweek&.weekly_overtime_threshold_hours&.to_d, *rule_values(regime_dates, "weekly_ot_threshold_hours") ].compact.min
      daily = [ workweek&.daily_overtime_threshold_hours&.to_d, *rule_values(regime_dates, "daily_ot_threshold_hours") ].compact.min
      [ weekly, daily ]
    end

    def self.rule_values(regime_dates, param)
      regime_dates.uniq.filter_map do |regime_key, date|
        value = Rules.for(regime_key, on: date).params[param]
        BigDecimal(value.to_s) unless value.nil?
      rescue Rules::NotFound
        nil
      end
    end

    # Every rule set in force sets 1.5 today. A different multiplier isn't
    # supported yet, so it stops the calculation instead of paying 1.5.
    # name and week_start: the worker and workweek the message names (round 2, fix 5).
    def self.check_multiplier!(regime_dates, name:, week_start:)
      odd = rule_values(regime_dates, "ot_multiplier").find { |value| value != TIME_AND_A_HALF }
      return unless odd

      raise CalculationError, "#{name}'s certified hours in the week of #{CertifiedPayroll::LongDate.call(week_start)} fall under a " \
        "rule set with an overtime multiplier of #{odd.to_s('F')}. Certified payroll pays only time and a half today, so it can't " \
        "calculate this week. Contact Cornerstone support to pay it."
    end

    def initialize(inputs:, weekly_threshold:, daily_threshold:, additions:)
      @inputs = inputs
      @weekly = weekly_threshold
      @daily = daily_threshold
      @additions = additions.to_r
    end

    def call
      overtime = overtime_hours
      total = @inputs.sum(ZERO, &:hours)
      basics = @inputs.map { |input| ot_basic_rate(input) }
      regular_rate = (@inputs.zip(basics).sum(Rational(0)) { |input, basic| basic.to_r * input.hours.to_r } + @additions) / total.to_r
      splits = @inputs.each_with_index.map do |input, index|
        hours = overtime[index]
        rate = hours.positive? ? premium_rate(input, regular_rate) : Rational(0)
        Split.new(regular_hours: input.hours - hours, overtime_hours: hours, ot_basic_rate: basics[index], premium_rate: rate,
          premium: hours.to_r * rate)
      end
      Week.new(method: WEIGHTED, weekly_threshold: @weekly, daily_threshold: @daily, hours: total,
        overtime_hours: overtime.sum(ZERO), additions: @additions, regular_rate: regular_rate, splits: splits)
    end

    private

    # Step 1, in line order.
    def overtime_hours
      day_hours = Hash.new(ZERO)
      straight = ZERO
      @inputs.map do |input|
        daily = ZERO
        if @daily
          daily = (day_hours[input.work_date] + input.hours - @daily).clamp(ZERO, input.hours)
          day_hours[input.work_date] += input.hours
        end
        rest = input.hours - daily
        weekly = (straight + rest - @weekly).clamp(ZERO, rest)
        straight += rest
        daily + weekly
      end
    end

    # Step 3 (SPEC §5.2 step 3). Only regimes that allow excess cash to offset
    # fringe count. With no CCPWR or parity floor B_offsettable is B.
    def ot_basic_rate(input)
      basic = input.applied_basic_rate
      bases = input.floors.map { |floor| floor[:base] }
      return basic if bases.empty? || input.excess_cash_treatment != EXCLUDE

      offset = input.floors.select { |floor| floor[:offset] }.map do |floor|
        [ [ basic - floor[:base], ZERO ].max, [ floor[:fringe] - input.plan_credit - input.applied_cash_fringe_rate, ZERO ].max ].min
      end.max || ZERO
      [ basic - offset, *bases ].max
    end

    # Steps 4 and 5.
    def premium_rate(input, regular_rate)
      bases = input.floors.map { |floor| floor[:base] }
      floor = input.floor_mode == PER_CLASSIFICATION && bases.any? ? bases.max.to_r : Rational(0)
      HALF * [ regular_rate, floor ].max
    end
  end
end
