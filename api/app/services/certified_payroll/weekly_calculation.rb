# frozen_string_literal: true

module CertifiedPayroll
  # Straight time and cash fringe for one paycheck's certified entries
  # (docs/certified-payroll/CALCULATION_DESIGN.md §1.2, §1.5, §6; SPEC §5.2).
  # Pure: no writes, no locks, no switch changes. Each entry is priced at the
  # employee's base rate for that work (BaseRate) and resolved against the
  # setup in force on its work date (RateResolver); then, per workweek of this
  # paycheck, each amount is rounded once and its cents allocated back to the
  # lines. It never reads another paycheck's cents.
  #
  # CP-1.3a pays every hour at straight time: regular_hours = hours_worked,
  # overtime 0. regular_rate_additions (per workweek) is empty until CP-1.3b
  # and is recorded in the trace only.
  class WeeklyCalculation
    Result = Data.define(:lines, :weeks) do
      def regular_hours = lines.sum(BigDecimal("0")) { |line| line.regular_hours }
      def overtime_hours = lines.sum(BigDecimal("0")) { |line| line.overtime_hours }
      def st_basic_amount = lines.sum(BigDecimal("0")) { |line| line.st_basic_amount }
      def cash_fringe_amount = lines.sum(BigDecimal("0")) { |line| line.cash_fringe_amount }
      def ot_premium_amount = lines.sum(BigDecimal("0")) { |line| line.ot_premium_amount }
    end
    # Per workweek: hours on this paycheck and the regimes of its covered lines.
    Week = Data.define(:workweek_started_on, :hours, :covered_hours, :regime_keys)

    ZERO = BigDecimal("0")

    def initialize(company:, employee:, payroll_item:, activation:, regular_rate_additions: {})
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
      # The workweek in effect on each work date now, never the week stored at
      # entry: a workweek change after entry regroups the lines, and F1 then
      # finds the saved ones stale (review round 1, GPT 1).
      resolved.group_by { |entry, _| workweek_of(entry) }.sort_by(&:first).each do |_week, rows|
        basic = CentAllocation.allocate(rows.map { |entry, (result, _)| [ ordering_key(entry), result.unrounded_basic_amount ] })
        cash = CentAllocation.allocate(rows.map { |entry, (result, _)| [ ordering_key(entry), result.unrounded_cash_fringe_amount ] })
        rows.each_with_index do |(entry, (result, choice)), index|
          lines << build_line(entry, result, choice, basic[index], cash[index])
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

    def workweek_of(entry)
      @workweeks ||= {}
      @workweeks[entry.work_date] ||= OvertimeWeek.week_start(@payroll_item.pay_period, entry.work_date)
    end

    # SPEC §4.2 order: (work_date, started_at NULLS LAST, sequence_in_day, pay_period_id, id).
    def ordering_key(entry)
      [ entry.work_date, entry.started_at ? 0 : 1, entry.started_at || Time.at(0), entry.sequence_in_day, entry.pay_period_id, entry.id ]
    end

    def build_line(entry, result, choice, basic, cash)
      Line.new(
        company_id: @company.id, pay_period_id: entry.pay_period_id, employee_id: @employee.id,
        company_module_switch_id: @activation.id, time_entry_id: entry.id,
        project_id: entry.project_id, classification_id: entry.classification_id, employee_wage_rate_id: choice.employee_wage_rate_id,
        project_code: entry.project&.code, classification_code: entry.classification&.code, classification_name: entry.classification&.name,
        work_date: entry.work_date, workweek_started_on: workweek_of(entry), started_at: entry.started_at,
        sequence_in_day: entry.sequence_in_day, line_index: nil,
        hours_worked: entry.hours_worked, regular_hours: entry.hours_worked, overtime_hours: ZERO,
        rule_set_versions: result.rule_set_versions.transform_keys(&:to_s),
        regime_floors: result.regime_floors.map { |floor| Line.floor_payload(floor) },
        binding_regime_keys: result.binding_regime_keys.sort,
        employee_base_rate: result.employee_base_rate, applied_basic_rate: result.applied_basic_rate,
        actual_plan_fringe_credit: result.actual_plan_fringe_credit, applied_wd_fringe_credit: result.applied_wd_fringe_credit,
        applied_cash_fringe_rate: result.applied_cash_fringe_rate,
        h2b_ccpwr_floor_rate: nil, parity_floor_rate: nil, ot_basic_rate: nil, ot_premium_rate: nil,
        st_basic_amount: basic, cash_fringe_amount: cash, ot_premium_amount: ZERO,
        overtime_method: nil, weighted_ot_floor_mode: result.weighted_ot_floor_mode,
        excess_cash_fringe_ot_treatment: result.excess_cash_fringe_ot_treatment, ccpwr_offsets_fringe: result.ccpwr_offsets_fringe == true,
        is_apprentice: false, apprentice_ratio_override_to_journeyworker: false, apprentice_level: nil,
        trace: {
          "resolver" => result.trace.to_a,
          "base_rate" => { "source" => choice.source, "employee_wage_rate_id" => choice.employee_wage_rate_id,
            "label" => choice.label, "rate" => Line.decimal4(choice.rate) },
          "exact" => { "st_basic" => result.unrounded_basic_amount.to_s("F"), "cash_fringe" => result.unrounded_cash_fringe_amount.to_s("F") },
          "cents_added" => { "st_basic" => cents_added(result.unrounded_basic_amount, basic),
            "cash_fringe" => cents_added(result.unrounded_cash_fringe_amount, cash) },
          "regular_rate_additions" => @regular_rate_additions.fetch(workweek_of(entry), {}).as_json
        }
      )
    end

    def cents_added(exact, allocated)
      ((allocated * 100) - (exact * 100).floor).to_i
    end

    def weeks(lines)
      lines.group_by(&:workweek_started_on).to_h do |week, rows|
        covered = rows.select(&:covered?)
        [ week, Week.new(workweek_started_on: week, hours: rows.sum(ZERO, &:hours_worked),
          covered_hours: covered.sum(ZERO, &:hours_worked),
          regime_keys: covered.flat_map { |line| line.regime_floors.map { |floor| floor["regime_key"] } }.uniq.sort) ]
      end
    end
  end
end
