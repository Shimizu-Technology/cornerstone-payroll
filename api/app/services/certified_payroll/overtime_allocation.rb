# frozen_string_literal: true

module CertifiedPayroll
  # CWHSSA and FLSA overtime for one employee-workweek of certified lines
  # (docs/certified-payroll/SPEC.md §5.2 steps 1-6; CALCULATION_DESIGN.md §11).
  # Pure: no queries except the threshold and agreement look-ups in the class
  # methods, which WeeklyCalculation and FinalGate share.
  #
  # Steps, for lines already in SPEC §4.2 order
  # (work_date, started_at NULLS LAST, sequence_in_day, pay_period_id, id):
  #
  # 1. Hours. When a daily threshold applies, the hours of each day past it are
  #    overtime (the last hours of that day). The remaining hours count toward
  #    the weekly threshold in order, and every hour past it is overtime. A
  #    daily overtime hour never counts toward the weekly threshold, so nothing
  #    is counted twice: overtime = max(total - weekly, daily excess).
  # 2. Method, per employee workweek: weighted_average (29 CFR 778.115) unless a
  #    recorded advance agreement covers the whole week and the week's work is
  #    of different kinds (rate_in_effect_allowed?), then rate_in_effect
  #    (29 U.S.C. § 207(g)(2)).
  # 3. OT-eligible basic rate per line. Fringe and cash in lieu never enter it
  #    (29 CFR 5.32). include_full_cash_rate: the applied basic rate.
  #    exclude_up_to_wd_fringe (40 U.S.C. § 3142(e)): the applied basic rate
  #    less the excess cash credited toward a WD fringe, never below a WD base.
  # 4. Regular rate (weighted average): (Σ OT-eligible basic × hours +
  #    non-discretionary additions earned in the week) / hours worked in the
  #    week (29 CFR 778.115, 778.208-778.210).
  # 5. Premium per overtime hour on line i: weighted average, 0.5 × the regular
  #    rate, raised to 0.5 × the line's highest WD base when the line's project
  #    uses per_classification_wd_floor; rate in effect, 0.5 × the line's
  #    OT-eligible basic rate plus 0.5 × additions per hour worked
  #    (29 CFR 778.209(a)).
  #
  # Rates and the premium are exact Rationals; WeeklyCalculation rounds the
  # week's premium once and allocates its cents (SPEC §5.2 step 7).
  class OvertimeAllocation
    HALF = Rational(1, 2)
    STATUTORY = BigDecimal("40")
    TIME_AND_A_HALF = BigDecimal("1.5")
    WEIGHTED = "weighted_average"
    RATE_IN_EFFECT = "rate_in_effect"
    PER_CLASSIFICATION = "per_classification_wd_floor"
    EXCLUDE = "exclude_up_to_wd_fringe"
    ZERO = BigDecimal("0")

    # floors: the line's WD-backed regimes as { base:, fringe:, offset: }.
    # kind: the kind of work, the line's classification id (nil for private work).
    Input = Data.define(:work_date, :hours, :applied_basic_rate, :applied_cash_fringe_rate, :plan_credit, :floors,
      :floor_mode, :excess_cash_treatment, :kind) do
      def initialize(kind: nil, **fields) = super
    end
    Split = Data.define(:regular_hours, :overtime_hours, :ot_basic_rate, :premium_rate, :premium)
    Week = Data.define(:method, :agreement_id, :weekly_threshold, :daily_threshold, :hours, :overtime_hours, :additions,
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
    def self.check_multiplier!(regime_dates)
      odd = rule_values(regime_dates, "ot_multiplier").find { |value| value != TIME_AND_A_HALF }
      return unless odd

      raise CalculationError, "An overtime multiplier of #{odd.to_s('F')} isn't supported yet. Certified overtime pays time and a half."
    end

    # [method, agreement] for an employee-workweek (SPEC §5.2 step 2). With
    # inputs, an agreement is used only when rate_in_effect_allowed?.
    def self.method_for(company_id:, employee_id:, week_start:, inputs: nil)
      agreement = CertifiedPayrollOtAgreement.covering_week(company_id: company_id, employee_id: employee_id, week_start: week_start).first
      return [ WEIGHTED, nil ] unless agreement
      return [ WEIGHTED, nil ] if inputs && !rate_in_effect_allowed?(inputs)

      [ RATE_IN_EFFECT, agreement ]
    end

    # 29 U.S.C. § 207(g)(2) covers "two or more kinds of work for which
    # different hourly ... rates have been established". A different rate for
    # the same work (a night or shift differential) is not a different kind of
    # work (29 CFR 778.207(b)), so the rate in effect applies only when the
    # week's lines are of two or more kinds (classifications; private work is
    # one kind) and no kind carries more than one basic rate in the week.
    # Otherwise the weighted average applies whatever the agreement says.
    def self.rate_in_effect_allowed?(inputs)
      rates = inputs.group_by(&:kind).transform_values { |list| list.map { |input| input.applied_basic_rate.to_d }.uniq }
      rates.size >= 2 && rates.values.all?(&:one?)
    end

    def initialize(inputs:, method:, weekly_threshold:, daily_threshold:, additions:, agreement_id: nil)
      raise ArgumentError, "Unknown overtime method #{method}" unless [ WEIGHTED, RATE_IN_EFFECT ].include?(method)

      @inputs = inputs
      @method = method
      @weekly = weekly_threshold
      @daily = daily_threshold
      @additions = additions.to_r
      @agreement_id = agreement_id
    end

    def call
      overtime = overtime_hours
      total = @inputs.sum(ZERO, &:hours)
      basics = @inputs.map { |input| ot_basic_rate(input) }
      regular_rate = (@inputs.zip(basics).sum(Rational(0)) { |input, basic| basic.to_r * input.hours.to_r } + @additions) / total.to_r
      splits = @inputs.each_with_index.map do |input, index|
        hours = overtime[index]
        rate = hours.positive? ? premium_rate(input, basics[index], regular_rate, total) : Rational(0)
        Split.new(regular_hours: input.hours - hours, overtime_hours: hours, ot_basic_rate: basics[index], premium_rate: rate,
          premium: hours.to_r * rate)
      end
      Week.new(method: @method, agreement_id: @agreement_id, weekly_threshold: @weekly, daily_threshold: @daily, hours: total,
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
    def premium_rate(input, basic, regular_rate, total)
      return HALF * basic.to_r + HALF * @additions / total.to_r if @method == RATE_IN_EFFECT

      bases = input.floors.map { |floor| floor[:base] }
      floor = input.floor_mode == PER_CLASSIFICATION && bases.any? ? bases.max.to_r : Rational(0)
      HALF * [ regular_rate, floor ].max
    end
  end
end
