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
    # restricted deduction may take (29 CFR 3.5, 531.35). Per covered line and
    # each of its floors: (applied basic + cash fringe) - (WD base + WD fringe
    # - plan credit applied), per hour; the line's room is the smallest of
    # those, times hours worked; the total is floored to the cent. Straight
    # time only, and a line with a floor that carries no base (the H-2B layer
    # until CP-4.3) adds nothing, so this never overstates the room.
    def restricted_headroom
      @lines.sum(ZERO) do |line|
        floors = Array(line.regime_floors)
        next ZERO if floors.empty? || floors.any? { |floor| floor["base"].nil? }

        paid = line.applied_basic_rate.to_d + line.applied_cash_fringe_rate.to_d
        credit = line.applied_wd_fringe_credit.to_d
        excess = floors.map { |floor| paid - (BigDecimal(floor["base"].to_s) + BigDecimal(floor["fringe"].to_s) - credit) }.min
        excess.positive? ? excess * line.hours_worked.to_d : ZERO
      end.floor(2)
    end

    private

    UNTYPED = [
      [ "built-in retirement", ->(item) { item.retirement_payment.to_d + item.roth_retirement_payment.to_d } ],
      [ "worksheet loan amount", ->(item) { item.loan_deduction.to_d } ],
      [ "payroll adjustment deduction", ->(item) { item.pre_tax_payroll_adjustments_total.to_d + item.post_tax_payroll_adjustments_total.to_d } ],
      [ "custom deduction", ->(item) { item.custom_deductions_total.to_d } ],
      [ "insurance amount", ->(item) { item.payroll_item_deductions.any? ? ZERO : item.insurance_payment.to_d } ]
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
          problems << authorization_problem(type, label) if type.written_authorization_required
        when "dol_approved_3_6"
          problems << approval_problem(label, "DOL-approved") unless type.dol_approval_current_on?(@pay_date)
        when "restricted"
          if type.dol_approval_current_on?(@pay_date)
            restricted_total += rows.sum(ZERO) { |row| row.amount.to_d }
          else
            problems << "#{@name}: #{label} is a deduction for items mainly for the employer's benefit (tools, uniforms, " \
              "equipment or on-the-job housing) with no current DOL approval, so it can't come out of covered pay " \
              "(29 CFR 3.5, 3.6). Remove it from this paycheck or record the DOL approval."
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

    def authorization_problem(type, label)
      on_file = EmployeeDeduction.where(employee_id: @item.employee_id, deduction_type_id: type.id)
        .pick(:written_authorization_on_file_on)
      return if on_file && on_file <= @pay_date

      "#{@name}: #{label} needs the worker's written authorization on file before it can come out of covered pay " \
        "(29 CFR 3.5). Record the date it was signed on the certified payroll Deductions page."
    end

    def approval_problem(label, kind)
      "#{@name}: #{label} is #{kind} but its DOL approval is missing or expired on #{LongDate.call(@pay_date)} " \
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
      raised = LoanTransaction.where(employee_loan_id: loan.id, transaction_type: "adjustment")
        .where("balance_after > balance_before")
        .where.not(id: LoanTransaction.where.not(reverses_transaction_id: nil).select(:reverses_transaction_id))
      return unless raised.exists?

      "#{prefix}'s balance was raised by an adjustment, which would collect interest or fees from covered pay " \
        "(29 CFR 3.5(b)). Reverse the adjustment, or record added money lent as an addition."
    end

    def money(amount)
      format("%.2f", amount.to_d)
    end
  end
end
