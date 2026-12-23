# frozen_string_literal: true

module CertifiedPayroll
  # The one money gate (docs/certified-payroll/CALCULATION_DESIGN.md §5.4, D11).
  # It runs inside the locks of every money boundary (approve, commit, void,
  # correction-run creation, correction issue, individual reversal) and checks
  # the state as it is at that moment, however it got there. Per-path checks
  # elsewhere are early, friendly refusals only (§5.6).
  #
  # Scope: every employee on the run with certified evidence (entries, lines,
  # the marker, a certified calculation record, or correction lineage), plus,
  # for the overtime and split-week rules, every employee on the run with
  # certified evidence in a workweek the run overlaps. Everyone else is
  # skipped, so ordinary payroll is unchanged.
  #
  # Order per employee, so each gets the most useful message first:
  # E -> G4 -> F4 -> F5 -> F2 -> F1 -> F6 -> Copeland (CP-1.4b) -> F3.
  #
  # SPEC §5.3's "paid below a regime's floor" needs no check of its own: the
  # resolver pays max(employee base, every floor), and F1 refuses any saved
  # line that differs from a fresh resolution.
  class FinalGate
    KEY = ModuleSwitch::CERTIFIED_PAYROLL_KEY
    ZERO = BigDecimal("0")
    STATUTORY_THRESHOLD = BigDecimal("40")
    CERTIFIED_CATEGORIES = %w[regular overtime prevailing_wage_cash_fringe].freeze
    STALE = "Certified hours, rates or settings changed after this payroll was calculated. Recalculate it, then approve."

    # True when the company has any certified data at all. Ordinary companies
    # stop here, before any other query.
    def self.company_has_certified_data?(company_id)
      CertifiedPayrollTimeEntry.where(company_id: company_id).exists? ||
        PayrollItemCertifiedLine.where(company_id: company_id).exists? ||
        PayrollItem.where(company_id: company_id).where.not(certified_calculated_at: nil).exists?
    end

    # A financially included run: not voided, not retired history, not a parallel run.
    def self.included_runs(company_id)
      PayPeriod.where(company_id: company_id).where("correction_status IS DISTINCT FROM 'voided'")
        .where.not(status: "retired_history").where(parallel_run: false)
    end

    def initialize(pay_period:, error_class:)
      @run = pay_period
      @company = pay_period.company
      @error_class = error_class
      @entitled = {}
    end

    # Approve and commit: E, then F1-F6 for every employee in scope.
    def check!
      return unless self.class.company_has_certified_data?(@run.company_id)

      employees = run_employee_ids
      evidence = employees.select { |employee_id| evidence_on_run?(employee_id) }
      # E (§1.3): only when the switch is open and the run has certified
      # entries or certified pay, so an ordinary run of a company that lost
      # the add-on isn't blocked.
      if activation && employees.any? { |employee_id| certified_pay_on_run?(employee_id) } && !entitled?
        raise @error_class, "Certified payroll isn't part of this company's plan any more, so this payroll's certified pay " \
          "can't be approved. Restore the add-on, or reset certified pay and remove the certified hours."
      end
      blocked = {}
      evidence.each { |employee_id| (message = employee_message(employee_id)) && blocked[employee_id] = message }
      employees.each do |employee_id|
        next if blocked.key?(employee_id)

        message = overtime_message(employee_id, weeks_of(@run))
        blocked[employee_id] = message if message
      end
      raise @error_class, blocked.values.uniq.join(" ") if blocked.any?
    end

    # E for void and reversal: certified pay moves only with the switch open
    # and the company entitled (§3.6 step 0, §5.4).
    # Certified pay here is frozen lines, the marker, a certified record or
    # lineage; entries alone aren't, since with the switch off they pay nothing.
    def require_switch_for_certified_pay!(employee_ids: run_employee_ids, message:)
      return unless self.class.company_has_certified_data?(@run.company_id)
      return unless employee_ids.any? { |employee_id| certified_pay_on_item?(item_for(employee_id)) || lineage_ids.include?(employee_id) }
      return if switch_on?

      raise @error_class, message
    end

    # F3 alone, for the boundaries that change a balance: void (after the
    # void), correction issue (after the correction is written).
    def check_overtime!(employee_ids:, weeks: weeks_of(@run))
      return unless self.class.company_has_certified_data?(@run.company_id)

      messages = employee_ids.filter_map { |employee_id| overtime_message(employee_id, weeks) }
      raise @error_class, messages.uniq.join(" ") if messages.any?
    end

    # F5, F6 and the Copeland check on one corrected paycheck (correction issue).
    def check_corrected_paycheck!(item)
      return unless self.class.company_has_certified_data?(@run.company_id)

      message = lineage_message(item.employee_id) || minimum_wage_message(item.employee_id) || copeland_message(item.employee_id)
      raise @error_class, message if message
    end

    # F2 against a correction run's target dates, before the run exists.
    def self.period_problem(entries, start_date:, end_date:)
      entries.each do |entry|
        unless entry.work_date.between?(start_date, end_date)
          return "Certified hours on #{CertifiedPayroll::LongDate.call(entry.work_date)} fall outside the new dates. " \
            "Keep the original dates or move those hours first."
        end
        next unless entry.project

        problem = TimeEntries.weekly_pay_problems(start_date: start_date, end_date: end_date, project: entry.project, work_date: entry.work_date).first
        return "Certified hours on #{CertifiedPayroll::LongDate.call(entry.work_date)} #{problem}" if problem
      end
      nil
    end

    private

    def activation
      return @activation if defined?(@activation)

      @activation = PaycheckCalculation.activation_for(@company)
    end

    def entitled?
      return @entitled[:value] if @entitled.key?(:value)

      @entitled[:value] = begin
        PlatformEntitlements.require_switch!(@company, KEY)
        true
      rescue PlatformEntitlements::ModuleNotEntitled
        false
      end
    end

    def switch_on?
      activation.present? && entitled?
    end

    def run_employee_ids
      (PayrollItem.where(pay_period_id: @run.id).pluck(:employee_id) +
        CertifiedPayrollTimeEntry.where(pay_period_id: @run.id).distinct.pluck(:employee_id)).uniq.sort
    end

    def item_for(employee_id)
      @items ||= {}
      return @items[employee_id] if @items.key?(employee_id)

      @items[employee_id] = PayrollItem.find_by(pay_period_id: @run.id, employee_id: employee_id)
    end

    def entries_for(employee_id)
      @entries ||= {}
      @entries[employee_id] ||= CertifiedPayrollTimeEntry.where(pay_period_id: @run.id, employee_id: employee_id).in_day_order
        .includes(:project, :classification).to_a
    end

    def lines_for(item)
      return [] unless item

      @lines ||= {}
      @lines[item.id] ||= PayrollItemCertifiedLine.where(payroll_item_id: item.id).in_line_order.to_a
    end

    def lineage_ids
      @lineage_ids ||= Lineage.certified_employee_ids(@run)
    end

    def certified_correction_run?
      lineage_ids.any?
    end

    # Entries count as certified evidence while the switch is open and the
    # company entitled, or on a G7 certified correction run (§5.2).
    def entries_are_evidence?(employee_id)
      entries_for(employee_id).any? && @run.committed_at.nil? && (switch_on? || certified_correction_run?)
    end

    def certified_pay_on_item?(item)
      item && (item.certified_calculated_at.present? || lines_for(item).any? ||
        item.calculation_context_snapshot.to_h.key?(PaycheckCalculation::CONTEXT_KEY))
    end

    def certified_pay_on_run?(employee_id)
      certified_pay_on_item?(item_for(employee_id)) || entries_for(employee_id).any? || lineage_ids.include?(employee_id)
    end

    def evidence_on_run?(employee_id)
      entries_are_evidence?(employee_id) || certified_pay_on_item?(item_for(employee_id)) || lineage_ids.include?(employee_id)
    end

    def employee_message(employee_id)
      pay_basis_message(employee_id) || native_message(employee_id) || lineage_message(employee_id) ||
        period_message(employee_id) || freshness_message(employee_id) || minimum_wage_message(employee_id) ||
        copeland_message(employee_id)
    end

    # CP-1.4b: Copeland Act deductions on a paycheck with covered hours
    # (29 CFR Part 3; SPEC §5.3). The corrected paycheck is the original plus
    # its active supplementals, as for F5.
    def copeland_message(employee_id)
      item = item_for(employee_id)
      return unless item

      CopelandCheck.new(item: item, chain: [ item ] + active_supplementals(item), lines: lines_for(item),
        pay_date: @run.pay_date, name: name(employee_id)).problem
    end

    # G4: certified hours pay hourly workers only (§5.2).
    def pay_basis_message(employee_id)
      return unless entries_are_evidence?(employee_id)

      item = item_for(employee_id)
      employee = Employee.find(employee_id)
      type = if item&.timekeeping_source == "correction_reference"
        item.employment_type
      else
        employee.payroll_compensation_on(@run.end_date).employment_type
      end
      dates_ok = entries_for(employee_id).map(&:work_date).uniq.all? do |date|
        compensation = employee.payroll_compensation_on(date)
        compensation.employment_type == "hourly" && compensation.hourly_pay_basis?
      end
      return if type == "hourly" && dates_ok

      basis = type == "contractor" ? "a contractor" : (type == "hourly" ? "not paid hourly on every day of these hours" : "paid salary")
      "Certified hours are entered for #{employee.full_name}, who is #{basis}. Certified payroll pays hourly workers only for now; " \
        "remove these hours or change the pay type."
    end

    # F4: native clock time and certified pay can't share a paycheck (§1.4 step 7).
    def native_message(employee_id)
      item = item_for(employee_id)
      return unless entries_are_evidence?(employee_id) || certified_pay_on_item?(item)

      native = item && PayrollTimeAllocation.native_clock.where(payroll_item_id: item.id).exists?
      return unless native || Lineage.native?(@run, employee_id)

      "#{name(employee_id)}'s paycheck replaces one paid from native clock time. Native and certified hours can't be combined yet."
    end

    # F5 (G7): a correction never pays lineage employees ordinary wages or
    # salary in place of certified pay (§5.2).
    def lineage_message(employee_id)
      return unless lineage_ids.include?(employee_id)

      item = item_for(employee_id)
      return unless item && included_item?(item) && corrected(item, :gross_pay).nonzero?
      return if lines_for(item).any?

      # A supplemental correction holds deltas, so the corrected paycheck is the
      # original plus its active or pending supplementals, including the one
      # being issued (BUILD_PLAN §1.4; review round 1, Gemini 2). The latest
      # one carries the corrected employment type.
      chain = [ item ] + active_supplementals(item).sort_by(&:id)
      ordinary = corrected_worked_hours(item).positive? || chain.last.employment_type == "salary"
      return if switch_on? && !ordinary

      "#{name(employee_id)}'s pay on this correction replaces certified pay. Turn certified payroll back on and recalculate #{name(employee_id)}."
    end

    # F2: entries inside the run's current dates, and covered entries meeting
    # the weekly-pay rule of every layer in force now (§5.4).
    def period_message(employee_id)
      return unless entries_are_evidence?(employee_id)

      problem = self.class.period_problem(entries_for(employee_id), start_date: @run.start_date, end_date: @run.end_date)
      return unless problem

      problem.sub("fall outside the new dates. Keep the original dates or move those hours first.", "fall outside this payroll's dates.")
        .then { |text| "#{name(employee_id)}: #{text}" }
    end

    # F1: freshness and completeness (§3.4, §5.4).
    def freshness_message(employee_id)
      item = item_for(employee_id)
      entries = entries_for(employee_id)
      if entries.any? && switch_on?
        unless item && included_item?(item)
          return "#{name(employee_id)} has certified hours on this payroll but no paycheck. Add #{name(employee_id)} to the payroll and calculate it."
        end

        problem = rate_problem(item)
        return problem if problem
        return "#{name(employee_id)}: #{STALE}" unless fresh?(item)
      elsif !switch_on?
        if item && (item.certified_calculated_at.present? || lines_for(item).any?)
          return "Turn certified payroll back on, or reset certified pay for #{name(employee_id)}."
        end
      elsif item && (item.certified_calculated_at.present? || lines_for(item).any? ||
          (item.calculation_context_snapshot.to_h.key?(PaycheckCalculation::CONTEXT_KEY) && worked_hours(item).positive?))
        return "#{name(employee_id)}'s certified hours were removed after this paycheck was calculated. " \
          "Reset certified pay, then enter the hours to pay."
      end
      nil
    end

    # CP-1.4 (SPEC §5.3): a worked covered classification with no usable
    # wage determination rate (missing, ambiguous, SF-1444 denied, or no rule
    # set in effect) gets its own message naming the worker, the date, the
    # trade and the fix, instead of the generic recalculate message.
    def rate_problem(item)
      rebuilt_lines(item)
      nil
    rescue RateResolver::MissingRate, RateResolver::AmbiguousRate => e
      "#{e.message}. Fix the rate on the project's wage determination, then recalculate this payroll."
    rescue RateResolver::MissingRule => e
      "#{e.message}. The certified payroll rule library has no version for that date; contact Cornerstone support."
    rescue RateResolver::Error, CalculationError, ArgumentError
      nil
    end

    def rebuilt_lines(item)
      @rebuilt ||= {}
      @rebuilt[item.id] ||= WeeklyCalculation.new(company: @company, employee: item.employee, payroll_item: item, activation: activation).call.lines
    end

    # F1(a): rebuilt lines equal the saved ones, the certified earning rows
    # equal what they produce both ways, and gross and net tie to the rows.
    def fresh?(item)
      return false unless item.certified_calculated_at.present?

      rebuilt = rebuilt_lines(item)
      saved = lines_for(item).map { |row| Line.from_record(row) }
      return false unless rebuilt.map(&:canonical) == saved.map(&:canonical)

      earnings = item.payroll_item_earnings.reload.to_a
      others = earnings.reject { |row| row.category.in?(CERTIFIED_CATEGORIES) }.map(&:label)
      expected = EarningRows.build(rebuilt, other_labels: others).map do |row|
        [ row.category, row.label, format("%.2f", row.hours), format("%.4f", row.rate), format("%.2f", row.amount) ]
      end
      actual = earnings.select { |row| row.category.in?(CERTIFIED_CATEGORIES) }.map do |row|
        [ row.category, row.label, format("%.2f", row.hours.to_d), format("%.4f", row.rate.to_d), format("%.2f", row.amount.to_d) ]
      end
      return false unless expected.sort == actual.sort

      # Gross and net tie to the saved rows for every certified paycheck,
      # whatever its calculation record says (review round 1, GPT 2).
      non_taxable = earnings.select { |row| row.category.in?(PayrollEarningsRounding::NON_TAXABLE_CATEGORIES) }.sum(ZERO) { |row| row.amount.to_d }
      taxable = earnings.reject { |row| row.category.in?(PayrollEarningsRounding::NON_TAXABLE_CATEGORIES) }.sum(ZERO) { |row| row.amount.to_d }
      taxable == item.gross_pay.to_d && item.gross_pay.to_d + non_taxable - item.total_deductions.to_d == item.net_pay.to_d
    rescue RateResolver::Error, CalculationError, ArgumentError
      false
    end

    # F6: every certified line pays at least the higher of the Guam and
    # federal minimum on its work date; an unknown minimum blocks (§5.4).
    def minimum_wage_message(employee_id)
      lines_for(item_for(employee_id)).each do |line|
        floor = PayrollWageWarnings.effective_floor_on(line.work_date)
        unless floor
          return "The minimum wage on #{CertifiedPayroll::LongDate.call(line.work_date)} isn't on file, so #{name(employee_id)}'s certified pay " \
            "can't be checked. Add the minimum wage for that date first."
        end
        next if line.applied_basic_rate.to_d >= floor

        return "#{name(employee_id)}'s pay rate #{EarningRows.rate_text(line.applied_basic_rate)} on #{CertifiedPayroll::LongDate.call(line.work_date)} " \
          "is below the #{format('%.2f', floor)} minimum wage. Choose a different pay rate for these hours."
      end
      nil
    end

    def included_item?(item)
      item.payroll_reversed_at.nil? && self.class.included_runs(@run.company_id).where(id: item.pay_period_id).exists?
    end

    def active_supplementals(item)
      @supplementals ||= {}
      @supplementals[item.id] ||= PayrollItem.where(correction_for_payroll_item_id: item.id, payroll_reversed_at: nil,
        pay_period_id: self.class.included_runs(@run.company_id).select(:id)).to_a
    end

    def corrected(item, field)
      ([ item ] + active_supplementals(item)).sum(ZERO) { |row| BigDecimal(row.public_send(field).to_s) }
    end

    def corrected_worked_hours(item)
      worked_hours(item) + active_supplementals(item).sum(ZERO) { |row| BigDecimal(row.hours_worked.to_s) + BigDecimal(row.overtime_hours.to_s) }
    end

    def worked_hours(item)
      if item.wage_rate_hours.present?
        # Each bucket floored at 0, so a negative bucket can't hide worked hours (review round 2, Gemini).
        item.wage_rate_hours.sum(ZERO) do |entry|
          [ BigDecimal(entry["regular_hours"].to_s), ZERO ].max + [ BigDecimal(entry["overtime_hours"].to_s), ZERO ].max
        end
      else
        BigDecimal(item.hours_worked.to_s) + BigDecimal(item.overtime_hours.to_s)
      end
    end

    def name(employee_id)
      @names ||= {}
      @names[employee_id] ||= Employee.find(employee_id).full_name
    end

    def weeks_of(run)
      OvertimeWeek.weeks_overlapping(run)
    end

    # F3: G5 and G6 for each workweek with certified evidence (§5.2).
    def overtime_message(employee_id, weeks)
      weeks.each do |week|
        message = OvertimeWeek.new(company: @company, employee_id: employee_id, week_start: week, switch_on: switch_on?).problem
        return message if message
      end
      nil
    end
  end
end
