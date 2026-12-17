# frozen_string_literal: true

module CertifiedPayroll
  # Straight time, cash fringe and overtime for one paycheck's certified
  # entries (docs/certified-payroll/CALCULATION_DESIGN.md §1.2, §1.5, §6, §11;
  # SPEC §5.2). Pure: no writes, no locks, no switch changes. Each entry is
  # priced at the employee's base rate for that work (BaseRate) and resolved
  # against the setup in force on its work date (RateResolver). Then, per
  # workweek of this paycheck, OvertimeAllocation splits each line's hours into
  # regular and overtime and works out the half-time premium, and each of the
  # three amounts (straight-time basic on every hour, cash fringe on every
  # hour, premium) is rounded once and its cents allocated back to the lines.
  # It never reads another paycheck's cents or hours: FinalGate (G5) blocks a
  # week over the threshold whose hours aren't all on one certified paycheck.
  #
  # regular_rate_additions: { workweek_started_on => dollars }. When nil (the
  # default, and what FinalGate's rebuild uses) the paycheck's own additions
  # (RegularRateAdditions) go to its workweek (see additions_by_week).
  class WeeklyCalculation
    Result = Data.define(:lines, :weeks) do
      def regular_hours = lines.sum(BigDecimal("0")) { |line| line.regular_hours }
      def overtime_hours = lines.sum(BigDecimal("0")) { |line| line.overtime_hours }
      def st_basic_amount = lines.sum(BigDecimal("0")) { |line| line.st_basic_amount }
      def cash_fringe_amount = lines.sum(BigDecimal("0")) { |line| line.cash_fringe_amount }
      def ot_premium_amount = lines.sum(BigDecimal("0")) { |line| line.ot_premium_amount }
    end
    # Per workweek: hours on this paycheck, its overtime hours and the regimes of its covered lines.
    Week = Data.define(:workweek_started_on, :hours, :covered_hours, :overtime_hours, :regime_keys)

    ZERO = BigDecimal("0")

    def initialize(company:, employee:, payroll_item:, activation:, regular_rate_additions: nil)
      @company = company
      @employee = employee
      @payroll_item = payroll_item
      @activation = activation
      @regular_rate_additions = regular_rate_additions
    end

    def call
      entries = CertifiedPayrollTimeEntry.where(company_id: @company.id, pay_period_id: @payroll_item.pay_period_id,
        employee_id: @employee.id).in_day_order.includes(:project, :classification).to_a
      base = BaseRate.new(@employee)
      resolved = entries.map { |entry| [ entry, resolve(entry, base) ] }

      lines = []
      @agreements = {}
      # The workweek in effect on each work date now, never the week stored at
      # entry: a workweek change after entry regroups the lines, and F1 then
      # finds the saved ones stale (review round 1, GPT 1).
      weeks = resolved.group_by { |entry, _| workweek_of(entry) }.sort_by(&:first)
      additions = additions_by_week(weeks)
      weeks.each do |week, rows|
        rows = rows.sort_by { |entry, _| ordering_key(entry) }
        overtime = overtime_week(week, rows, additions.fetch(week, Rational(0)))
        basic = CentAllocation.allocate(rows.map { |entry, (result, _)| [ ordering_key(entry), result.unrounded_basic_amount ] })
        cash = CentAllocation.allocate(rows.map { |entry, (result, _)| [ ordering_key(entry), result.unrounded_cash_fringe_amount ] })
        premium = CentAllocation.allocate(rows.each_with_index.map { |(entry, _), index| [ ordering_key(entry), overtime.splits[index].premium ] })
        rows.each_with_index do |(entry, (result, choice)), index|
          lines << build_line(entry, result, choice, basic[index], cash[index], overtime, overtime.splits[index], premium[index])
        end
      end
      lines.sort_by! { |line| ordering_key(entries.find { |entry| entry.id == line.time_entry_id }) }
      lines.each_with_index { |line, index| line.line_index = index }

      Result.new(lines: lines.freeze, weeks: weeks(lines))
    end

    private

    def resolve(entry, base)
      choice = base.for(work_date: entry.work_date, employee_wage_rate_id: entry.employee_wage_rate_id)
      result = RateResolver.resolve(company: @company, employee: @employee, project: entry.project,
        classification: entry.classification, work_date: entry.work_date, employee_base_rate: choice.rate, hours: entry.hours_worked)
      [ result, choice ]
    rescue RateResolver::Error => error
      where = [ @employee.full_name, CertifiedPayroll::LongDate.call(entry.work_date), entry.classification&.name ].compact.join(", ")
      raise error.class, "#{where}: #{error.message}"
    end

    # Regular-rate additions per workweek: given, or the paycheck's own spread
    # an equal amount per certified hour worked. A paycheck with one workweek
    # puts them all in that week. With more than one, the spread matters only
    # without overtime (no premium), because FinalGate blocks a multi-week
    # paycheck that has overtime and an addition until the earning week is
    # recorded (CALCULATION_DESIGN.md §11.3, 29 CFR 778.209(a)).
    def additions_by_week(weeks)
      return @regular_rate_additions.transform_values(&:to_r) if @regular_rate_additions

      total = RegularRateAdditions.total(@payroll_item).to_r
      return {} if total.zero?

      hours = weeks.to_h { |week, rows| [ week, rows.sum(Rational(0)) { |entry, _| entry.hours_worked.to_r } ] }
      all = hours.values.sum(Rational(0))
      hours.transform_values { |week_hours| total * week_hours / all }
    end

    # SPEC §5.2 steps 1-6 for one workweek of this paycheck, rows in line order.
    def overtime_week(week, rows, additions)
      regime_dates = rows.flat_map { |entry, (result, _)| result.regime_floors.map { |floor| [ floor.regime_key, entry.work_date ] } }
      OvertimeAllocation.check_multiplier!(regime_dates)
      weekly, daily = OvertimeAllocation.thresholds(company_id: @company.id, week_start: week, regime_dates: regime_dates)
      inputs = rows.map do |entry, (result, _)|
        OvertimeAllocation::Input.new(work_date: entry.work_date, hours: entry.hours_worked.to_d,
          applied_basic_rate: result.applied_basic_rate, applied_cash_fringe_rate: result.applied_cash_fringe_rate,
          plan_credit: result.actual_plan_fringe_credit,
          floors: result.regime_floors.select(&:wage_determination_id).map do |floor|
            { base: floor.base, fringe: floor.fringe, offset: floor.excess_cash_offsets_fringe_allowed }
          end,
          floor_mode: result.weighted_ot_floor_mode, excess_cash_treatment: result.excess_cash_fringe_ot_treatment,
          kind: entry.classification_id)
      end
      method, agreement = OvertimeAllocation.method_for(company_id: @company.id, employee_id: @employee.id, week_start: week, inputs: inputs)
      @agreements[week] = agreement
      OvertimeAllocation.new(inputs: inputs, method: method, weekly_threshold: weekly, daily_threshold: daily,
        additions: additions, agreement_id: agreement&.id).call
    end

    def workweek_of(entry)
      @workweeks ||= {}
      @workweeks[entry.work_date] ||= OvertimeWeek.week_start(@payroll_item.pay_period, entry.work_date)
    end

    # SPEC §4.2 order: (work_date, started_at NULLS LAST, sequence_in_day, pay_period_id, id).
    def ordering_key(entry)
      [ entry.work_date, entry.started_at ? 0 : 1, entry.started_at || Time.at(0), entry.sequence_in_day, entry.pay_period_id, entry.id ]
    end

    def build_line(entry, result, choice, basic, cash, week, split, premium)
      Line.new(
        company_id: @company.id, pay_period_id: entry.pay_period_id, employee_id: @employee.id,
        company_module_switch_id: @activation.id, time_entry_id: entry.id,
        project_id: entry.project_id, classification_id: entry.classification_id, employee_wage_rate_id: choice.employee_wage_rate_id,
        project_code: entry.project&.code, classification_code: entry.classification&.code, classification_name: entry.classification&.name,
        work_date: entry.work_date, workweek_started_on: workweek_of(entry), started_at: entry.started_at,
        sequence_in_day: entry.sequence_in_day, line_index: nil,
        hours_worked: entry.hours_worked, regular_hours: split.regular_hours, overtime_hours: split.overtime_hours,
        rule_set_versions: result.rule_set_versions.transform_keys(&:to_s),
        regime_floors: result.regime_floors.map { |floor| Line.floor_payload(floor) },
        binding_regime_keys: result.binding_regime_keys.sort,
        employee_base_rate: result.employee_base_rate, applied_basic_rate: result.applied_basic_rate,
        actual_plan_fringe_credit: result.actual_plan_fringe_credit, applied_wd_fringe_credit: result.applied_wd_fringe_credit,
        applied_cash_fringe_rate: result.applied_cash_fringe_rate,
        h2b_ccpwr_floor_rate: nil, parity_floor_rate: nil, ot_basic_rate: split.ot_basic_rate,
        ot_premium_rate: split.overtime_hours.positive? ? decimal4(split.premium_rate) : nil,
        st_basic_amount: basic, cash_fringe_amount: cash, ot_premium_amount: premium,
        overtime_method: week.method, ot_agreement_id: @agreements[workweek_of(entry)]&.id,
        ot_agreement_facts: @agreements[workweek_of(entry)]&.facts, weighted_ot_floor_mode: result.weighted_ot_floor_mode,
        excess_cash_fringe_ot_treatment: result.excess_cash_fringe_ot_treatment, ccpwr_offsets_fringe: result.ccpwr_offsets_fringe == true,
        is_apprentice: false, apprentice_ratio_override_to_journeyworker: false, apprentice_level: nil,
        trace: {
          "resolver" => result.trace.to_a,
          "base_rate" => { "source" => choice.source, "employee_wage_rate_id" => choice.employee_wage_rate_id,
            "label" => choice.label, "rate" => Line.decimal4(choice.rate) },
          "exact" => { "st_basic" => result.unrounded_basic_amount.to_s("F"), "cash_fringe" => result.unrounded_cash_fringe_amount.to_s("F"),
            "ot_premium" => fraction(split.premium) },
          "cents_added" => { "st_basic" => cents_added(result.unrounded_basic_amount, basic),
            "cash_fringe" => cents_added(result.unrounded_cash_fringe_amount, cash),
            "ot_premium" => ((premium * 100) - (split.premium * 100).floor).to_i },
          "regular_rate_additions" => fraction(week.additions),
          "overtime" => {
            "method" => week.method, "agreement_id" => week.agreement_id,
            "weekly_threshold" => week.weekly_threshold.to_s("F"), "daily_threshold" => week.daily_threshold&.to_s("F"),
            "week_hours" => week.hours.to_s("F"), "week_overtime_hours" => week.overtime_hours.to_s("F"),
            "regular_rate" => fraction(week.regular_rate), "premium_rate" => fraction(split.premium_rate)
          }
        }
      )
    end

    def decimal4(rational)
      BigDecimal(rational.numerator).div(BigDecimal(rational.denominator), 30).round(4, BigDecimal::ROUND_HALF_UP)
    end

    # An exact amount as its ten-decimal value and its fraction, for the trace.
    def fraction(value)
      value = value.to_r
      { "decimal" => BigDecimal(value.numerator).div(BigDecimal(value.denominator), 30).round(10, BigDecimal::ROUND_HALF_UP).to_s("F"),
        "fraction" => "#{value.numerator}/#{value.denominator}" }
    end

    def cents_added(exact, allocated)
      ((allocated * 100) - (exact * 100).floor).to_i
    end

    def weeks(lines)
      lines.group_by(&:workweek_started_on).to_h do |week, rows|
        covered = rows.select(&:covered?)
        [ week, Week.new(workweek_started_on: week, hours: rows.sum(ZERO, &:hours_worked),
          covered_hours: covered.sum(ZERO, &:hours_worked), overtime_hours: rows.sum(ZERO, &:overtime_hours),
          regime_keys: covered.flat_map { |line| line.regime_floors.map { |floor| floor["regime_key"] } }.uniq.sort) ]
      end
    end
  end
end
