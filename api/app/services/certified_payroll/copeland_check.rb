# frozen_string_literal: true

module CertifiedPayroll
  # The Copeland Act deduction guard (docs/certified-payroll/BUILD_PLAN.md
  # CP-1.4b, SPEC.md §5.3; 29 CFR Part 3, 29 CFR 5.5(a)(1)(i)). FinalGate runs
  # it for every paycheck with certified evidence; it answers only for one with
  # covered hours (a frozen line with at least one regime floor), so private
  # certified hours and ordinary payroll are unaffected.
  #
  # Fail closed. Every employee deduction on the corrected paycheck (the
  # paycheck plus its active supplementals; net amounts per deduction type)
  # must be:
  # - statutory (court-ordered garnishments and support; taxes are not
  #   deduction types and always pass);
  # - permitted_3_5, with the worker's written authorization on file by the pay
  #   date when the type requires one (29 CFR 3.5);
  # - dol_approved_3_6 with a DOL approval that is current on the pay date
  #   (29 CFR 3.6);
  # - restricted (items mainly for the employer's benefit: tools, uniforms,
  #   required equipment, on-the-job housing) only with a current DOL approval,
  #   and never more than the covered pay above the required wage (29 CFR 3.5,
  #   29 CFR 531.35).
  # Unclassified types block. A loan or advance repayment must show no
  # interest, fee or other profit to the employer (29 CFR 3.5(b)): it must be
  # a balance-tracked loan whose opening balance is no more than the amount
  # lent and whose balance no adjustment has raised. Deduction amounts that
  # aren't tied to a deduction type at all (built-in retirement, a worksheet
  # loan amount, payroll adjustments, custom deductions, the legacy insurance
  # amount) can't be classified, so they block too.
  class CopelandCheck
    ZERO = BigDecimal("0")
    EMPLOYEE_CATEGORIES = %w[pre_tax post_tax].freeze

    def initialize(item:, chain:, lines:, pay_date:, name:)
      @item = item
      @chain = chain
      @lines = lines
      @pay_date = pay_date
      @name = name
    end

    def covered?
      @lines.any? { |line| Array(line.regime_floors).any? && line.hours_worked.to_d.positive? }
    end

    # nil, or one message listing every problem.
    def problem
      return unless covered?

      problems = untyped_problems + typed_problems
      problems.any? ? problems.uniq.join(" ") : nil
    end

    # Covered cash pay above the required wage, which is all a DOL-approved
    # restricted deduction may take (29 CFR 3.5, 531.35). The required cash per
    # hour is the least the resolver could pay and still meet every layer at
    # once (SPEC §5.1; 29 CFR 5.31; 29 CFR 4.177(a)(1)), with credit = the
    # plan credit applied to the line, counted against each floor's fringe
    # only up to that fringe:
    #   min_basic   = max(every floor base, the higher of the Guam and federal minimum wage)
    #   no_offset   = max over floors that don't let excess cash offset fringe of max(fringe - credit, 0)
    #   offset_each = for floors that do, base + max(fringe - credit, 0)
    #   required    = max(min_basic + no_offset, *offset_each)
    # Basic above min_basic counts toward an offset floor's fringe but never a
    # no-offset floor's, so the no-offset fringe stacks on min_basic. The room
    # per hour is (applied basic + cash fringe) - required, times regular
    # hours only (a deduction can't reach overtime pay, 29 CFR 531.37), summed
    # and floored to the cent. A line with a floor that carries no base (the
    # H-2B layer until CP-4.3) or a work date with no minimum wage on file adds
    # nothing, so this never overstates the room.
    def restricted_headroom
      @lines.sum(ZERO) do |line|
        required = required_cash_rate(line)
        next ZERO unless required

        excess = line.applied_basic_rate.to_d + line.applied_cash_fringe_rate.to_d - required
        excess.positive? ? excess * line.regular_hours.to_d : ZERO
      end.floor(2)
    end

    def required_cash_rate(line)
      floors = Array(line.regime_floors)
      return if floors.empty? || floors.any? { |floor| floor["base"].nil? || floor["fringe"].nil? }

      minimum = PayrollWageWarnings.effective_floor_on(line.work_date)
      return unless minimum

      credit = line.applied_wd_fringe_credit.to_d
      net_fringe = ->(floor) { [ BigDecimal(floor["fringe"].to_s) - credit, ZERO ].max }
      min_basic = ([ minimum ] + floors.map { |floor| BigDecimal(floor["base"].to_s) }).max
      offset, no_offset = floors.partition { |floor| floor["excess_cash_offsets_fringe_allowed"] == true }
      stacked = min_basic + (no_offset.map(&net_fringe).max || ZERO)
      ([ stacked ] + offset.map { |floor| BigDecimal(floor["base"].to_s) + net_fringe.call(floor) }).max
    end

    private

    UNTYPED = [
      [ "built-in retirement", ->(item) { item.retirement_payment.to_d + item.roth_retirement_payment.to_d } ],
      [ "worksheet loan amount", ->(item) { item.loan_deduction.to_d } ],
      [ "payroll adjustment deduction", ->(item) { item.pre_tax_payroll_adjustments_total.to_d + item.post_tax_payroll_adjustments_total.to_d } ],
      [ "custom deduction", ->(item) { item.custom_deductions_total.to_d } ],
      [ "insurance amount", ->(item) { item.payroll_item_deductions.any? ? ZERO : item.insurance_payment.to_d } ],
      # With no itemized rows the calculator deducts loan_payment as a lump
      # (PayrollCalculator#calculate_totals); the worksheet amount is listed above.
      [ "loan payment", ->(item) { item.payroll_item_deductions.any? ? ZERO : [ item.loan_payment.to_d - item.loan_deduction.to_d, ZERO ].max } ]
    ].freeze
    private_constant :UNTYPED

    def untyped_problems
      UNTYPED.filter_map do |label, amount|
        next unless @chain.sum(ZERO) { |item| amount.call(item) }.positive?

        "#{@name}'s paycheck has a #{label} that isn't a deduction type, so Payroll can't show it is allowed under the " \
          "Copeland Act (29 CFR 3.5). Set it up as a deduction type and classify it, or remove it from this paycheck."
      end
    end

    def deduction_rows
      @deduction_rows ||= PayrollItemDeduction.where(payroll_item_id: @chain.map(&:id), category: EMPLOYEE_CATEGORIES)
        .includes(:deduction_type, :employee_loan).order(:id).to_a
    end

    # The pay date of each paycheck in the chain. A supplemental correction
    # pays its delta on its own run's pay date, so a DOL approval or written
    # authorization must cover that date, not only the original's (review:
    # CodeRabbit on #1493). The original keeps the date this check was given.
    def pay_date_of(row)
      @pay_dates ||= PayrollItem.where(id: @chain.map(&:id)).joins(:pay_period).pluck("payroll_items.id", "pay_periods.pay_date").to_h
      row.payroll_item_id == @item&.id ? @pay_date : (@pay_dates[row.payroll_item_id] || @pay_date)
    end

    # Pay dates on which the rows actually deduct money (a positive amount), in order.
    def deduction_dates(rows)
      raise ArgumentError, "pay_date is required" if @pay_date.nil?

      rows.select { |row| row.amount.to_d.positive? }.map { |row| pay_date_of(row) }.uniq.sort.presence || [ @pay_date ]
    end

    def lapsed_on(type, rows)
      deduction_dates(rows).find { |date| !type.dol_approval_current_on?(date) }
    end

    def typed_problems
      restricted_total = ZERO
      problems = []
      deduction_rows.group_by(&:deduction_type_id).each_value do |rows|
        type = rows.first.deduction_type
        next unless rows.sum(ZERO) { |row| row.amount.to_d }.positive?

        label = type.name
        case type.copeland_category
        when "statutory"
          nil
        when "permitted_3_5"
          problems << authorization_problem(type, label, deduction_dates(rows).first) if type.written_authorization_required
        when "dol_approved_3_6"
          lapsed = lapsed_on(type, rows)
          problems << approval_problem(label, "DOL-approved", lapsed) if lapsed
        when "restricted"
          lapsed = lapsed_on(type, rows)
          if lapsed
            problems << "#{@name}: #{label} is a deduction for items mainly for the employer's benefit (tools, uniforms, " \
              "equipment or on-the-job housing) with no DOL approval current on #{LongDate.call(lapsed)}, so it can't come out of covered pay " \
              "(29 CFR 3.5, 3.6). Remove it from this paycheck or record the DOL approval."
          else
            restricted_total += rows.sum(ZERO) { |row| row.amount.to_d }
          end
        else
          problems << "#{@name}: the #{label} deduction isn't classified for the Copeland Act. Classify it on the " \
            "certified payroll Deductions page before approving pay for covered hours (29 CFR 3.5, 3.6)."
        end
        problems.concat(loan_problems(type, rows)) unless type.copeland_category == "unclassified"
      end
      problems.compact!
      headroom = restricted_headroom
      if restricted_total > headroom
        problems << "#{@name}: deductions for items mainly for the employer's benefit total #{money(restricted_total)}, " \
          "more than the #{money(headroom)} of covered pay above the required wage, so they would take pay below " \
          "the prevailing wage (29 CFR 3.5, 531.35). Lower them on this paycheck."
      end
      problems
    end

    # first_date: the earliest pay date on which the chain deducts it.
    def authorization_problem(type, label, first_date)
      deduction = EmployeeDeduction.where(employee_id: @item.employee_id, deduction_type_id: type.id).first
      on_file = deduction&.written_authorization_on_file_on
      return if on_file && on_file <= first_date

      unless deduction
        # A payroll-field deduction has no employee deduction row to record the
        # date on yet (follow-up), so it can't pass.
        return "#{@name}: #{label} needs the worker's written authorization on file (29 CFR 3.5), but it comes from a " \
          "payroll field, where Payroll can't record that date yet. Set it up as an employee deduction, or remove it from this paycheck."
      end

      "#{@name}: #{label} needs the worker's written authorization on file before it can come out of covered pay " \
        "(29 CFR 3.5). Record the date it was signed on the certified payroll Deductions page."
    end

    def approval_problem(label, kind, date)
      "#{@name}: #{label} is #{kind} but its DOL approval is missing or expired on #{LongDate.call(date)} " \
        "(29 CFR 3.6). Record a current approval, or remove it from this paycheck."
    end

    # 29 CFR 3.5(b): a loan or advance repayment carries no interest, fee or
    # other profit to the employer. Every row of a loan type needs a tracked
    # loan Payroll can check.
    def loan_problems(type, rows)
      rows = rows.select { |row| type.loan? || row.employee_loan_id }
      return [] if rows.empty?

      rows.group_by(&:employee_loan_id).filter_map do |loan_id, loan_rows|
        next unless loan_rows.sum(ZERO) { |row| row.amount.to_d }.positive?

        loan = loan_rows.first.employee_loan
        label = loan&.name || type.name
        loan_problem(loan, label)
      end
    end

    def loan_problem(loan, label)
      prefix = "#{@name}: #{label}"
      if loan.nil? || !loan.balance_tracked?
        return "#{prefix} is a loan repayment without a tracked balance, so Payroll can't show it carries no interest " \
          "or fees (29 CFR 3.5(b)). Record it as a loan with the amount lent and its balance."
      end
      if loan.opening_balance.to_d > loan.original_amount.to_d
        return "#{prefix}'s opening balance #{money(loan.opening_balance)} is more than the #{money(loan.original_amount)} lent, " \
          "which would collect interest or fees from covered pay (29 CFR 3.5(b)). Correct the loan before approving."
      end
      # Reversing a payment restores the same amount to the same loan without
      # lending new money, whether the payment was made manually or in payroll.
      reversed = LoanTransaction.where(employee_loan_id: loan.id).where.not(reverses_transaction_id: nil).select(:reverses_transaction_id)
      raised = LoanTransaction.where(employee_loan_id: loan.id, transaction_type: "adjustment")
        .where("balance_after > balance_before").where.not(id: reversed).to_a
        .reject { |adjustment| loan_payment_reversal?(adjustment) }
      return if raised.empty?

      "#{prefix}'s balance was raised by an adjustment, which would collect interest or fees from covered pay " \
        "(29 CFR 3.5(b)). Reverse the adjustment, or record added money lent as an addition."
    end

    def loan_payment_reversal?(adjustment)
      payment = adjustment.reverses_transaction
      return false unless payment && payment.employee_loan_id == adjustment.employee_loan_id && payment.transaction_type == "payment" &&
        payment.source == adjustment.source && payment.amount == adjustment.amount
      return true if payment.source == "payroll"

      payment.source == "manual" && payment.balance_before == payment.amount && payment.balance_after&.zero? &&
        adjustment.balance_before&.zero? && adjustment.balance_after == adjustment.amount
    end

    def money(amount)
      format("%.2f", amount.to_d)
    end
  end
end
