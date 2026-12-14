# frozen_string_literal: true

module CertifiedPayroll
  # The certified side of one paycheck calculation
  # (docs/certified-payroll/CALCULATION_DESIGN.md §1.2-§1.4, §3.5).
  #
  # A live hourly calculation delegates when the switch is open for the company
  # and the paycheck has certified entries. Before building lines it re-reads
  # the entitlement (every calculate! caller holds Company FOR UPDATE) and
  # refuses what it can't pay correctly: imported source hours or native clock
  # time on the same paycheck, and worksheet hours that disagree with the
  # certified total on a first certified calculation.
  #
  # A live calculation that doesn't delegate is refused when the paycheck is
  # marked (only Reset clears the marker) or when it replaces certified pay on
  # a correction run while the switch is off or the company isn't entitled.
  #
  # A historical recalculation never resolves: it reads the paycheck's frozen
  # lines and checks them against the calculation record.
  class PaycheckCalculation
    KEY = ModuleSwitch::CERTIFIED_PAYROLL_KEY
    CONTEXT_KEY = "certified_payroll"
    CONTEXT_VERSION = 1

    # The open switch row, read without locking it (D5): a turn-off waits for
    # the Company FOR UPDATE every calculate! caller holds.
    def self.activation_for(company)
      return unless ModuleSwitch.key_allowed_for_company?(company, KEY)

      CompanyModuleSwitch.open.where(company_id: company.id, key: KEY).order(:id).last
    end

    def self.entries_for(payroll_item)
      CertifiedPayrollTimeEntry.where(company_id: payroll_item.company_id, pay_period_id: payroll_item.pay_period_id,
        employee_id: payroll_item.employee_id)
    end

    def self.round2(value)
      BigDecimal(value.to_s).round(2, BigDecimal::ROUND_HALF_UP)
    end

    def initialize(calculator:, payroll_item:, employee:, historical:)
      @calculator = calculator
      @payroll_item = payroll_item
      @employee = employee
      @historical = historical
    end

    def company
      @company ||= @payroll_item.pay_period.company
    end

    def activation
      return @activation if defined?(@activation)

      @activation = self.class.activation_for(company)
    end

    def entries?
      return @entries if defined?(@entries)

      @entries = @payroll_item.pay_period_id.present? && self.class.entries_for(@payroll_item).exists?
    end

    # D1: live, hourly, switch open and entries. Memoized for both passes.
    def delegates?
      return @delegates if defined?(@delegates)

      @delegates = !@historical && @calculator.is_a?(HourlyPayrollCalculator) && activation.present? && entries?
    end

    def marked?
      @payroll_item.persisted? && @payroll_item.attribute_in_database("certified_calculated_at").present?
    end

    # A live calculation that won't delegate (D2, §1.3).
    def refuse_ordinary_calculation!
      return if @historical || delegates?

      if marked?
        raise CalculationError, "#{name}'s pay on this payroll was calculated from certified hours. " \
          "Reset certified pay for #{name} before paying ordinary hours."
      end
      run = @payroll_item.pay_period
      return unless run.correction_status == "correction"
      return unless Lineage.certified_employee_ids(run).include?(@employee.id)
      return if activation && entitled?

      raise CalculationError, "This correction replaces a certified paycheck. Turn certified payroll back on to calculate it."
    end

    # The delegated build, once per calculator (§1.6).
    def week
      @week ||= begin
        PlatformEntitlements.require_switch!(company, KEY)
        refuse_mixed_sources!
        result = WeeklyCalculation.new(company: company, employee: @employee, payroll_item: @payroll_item, activation: activation).call
        check_worksheet_hours!(result)
        result
      end
    end

    # Worksheet regular plus overtime hours as they are in memory, read once
    # before the calculation writes certified hours (§1.4 step 5).
    def worksheet_hours
      @worksheet_hours ||= if @payroll_item.wage_rate_hours.present?
        @payroll_item.wage_rate_hours.sum(BigDecimal("0")) { |entry| BigDecimal(entry["regular_hours"].to_s) + BigDecimal(entry["overtime_hours"].to_s) }
      else
        BigDecimal(@payroll_item.hours_worked.to_s) + BigDecimal(@payroll_item.overtime_hours.to_s)
      end
    end

    # The calculation record's certified key for a delegated live calculation.
    def context(lines)
      { "version" => CONTEXT_VERSION, "company_module_switch_id" => activation.id, "line_count" => lines.size,
        "lines_sha256" => Line.digest(lines),
        "hours_worked" => format("%.2f", self.class.round2(lines.sum(BigDecimal("0"), &:regular_hours))),
        "overtime_hours" => format("%.2f", self.class.round2(lines.sum(BigDecimal("0"), &:overtime_hours))) }
    end

    # §3.5: the frozen lines a historical recalculation rebuilds from, or nil
    # for a paycheck with no certified record. Inconsistent evidence raises.
    def historical_lines(calculation_context)
      record = calculation_context.to_h[CONTEXT_KEY]
      lines = PayrollItemCertifiedLine.where(company_id: @payroll_item.company_id, pay_period_id: @payroll_item.pay_period_id,
        employee_id: @payroll_item.employee_id).in_line_order.to_a
      return nil if record.nil? && lines.empty?

      built = lines.map { |row| Line.from_record(row) }
      unless record.is_a?(Hash) && lines.any? && record["line_count"] == lines.size && record["lines_sha256"] == Line.digest(built)
        raise CalculationError, "This paycheck's certified evidence doesn't match its calculation record."
      end

      lines
    end

    private

    def entitled?
      PlatformEntitlements.require_switch!(company, KEY)
      true
    rescue PlatformEntitlements::ModuleNotEntitled
      false
    end

    def refuse_mixed_sources!
      if @payroll_item.import_source.to_s.start_with?("time_tracking:") || @payroll_item.tracks_reviewed_hours?
        raise CalculationError, "Certified hours can't be combined with imported source hours on one paycheck."
      end
      native = @payroll_item.persisted? &&
        PayrollTimeAllocation.native_clock.where(payroll_item_id: @payroll_item.id).exists?
      return unless native || Lineage.native?(@payroll_item.pay_period, @employee.id)

      raise CalculationError, "#{name}'s paycheck replaces one paid from native clock time. Native and certified hours can't be combined yet."
    end

    def check_worksheet_hours!(result)
      return if marked?

      total = self.class.round2(result.regular_hours + result.overtime_hours)
      worksheet = self.class.round2(worksheet_hours)
      return if worksheet.zero? || worksheet == total

      raise CalculationError, "Certified hours (#{format('%.2f', total)}) don't match the worksheet hours (#{format('%.2f', worksheet)}) " \
        "for #{name}. Fix the certified hours grid or the worksheet, then calculate again."
    end

    def name
      @employee.full_name
    end
  end
end
