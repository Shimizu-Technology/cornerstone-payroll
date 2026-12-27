# frozen_string_literal: true

# Read-only totals for one pay run, for the screens a client uses to look a
# payroll over before and after it is final. They are the same numbers
# PayrollRunReceipts::Generator writes into the commit receipt (its
# build_totals), worked out the same way over the same pay lines, so the draft
# a client approves and the receipt they get afterwards agree. The receipt
# generator runs at commit and stays as it is for now; when it is next
# changed it should call this class instead of keeping its own copy
# (spec/services/payroll_run_totals_spec.rb holds the two together).
#
# On top of the receipt's numbers it adds what a client asks while checking a
# payroll: how many people get no pay this time, the tips in pay before taxes,
# and the part of those tips paid in the check (the rest was already paid out
# in cash). It writes nothing and takes no locks.
class PayrollRunTotals
  RECEIPT_KEYS = %w[
    paycheck_count gross_pay non_taxable_pay employee_taxes other_employee_deductions loan_repayments
    tips_paid_out net_pay check_count check_disbursement_total direct_deposit_count
    direct_deposit_disbursement_total non_disbursed_adjustment employer_taxes employer_contributions
    total_payroll_cost
  ].freeze

  def self.call(pay_period)
    new(pay_period).call
  end

  # How one person is paid on this run, by the receipt's rule: only net pay
  # over $0 becomes a paper check or a bank deposit. Net pay under $0 is a
  # correction that takes back an overpayment; nothing is paid out for it.
  def self.payment_method(item)
    return "correction" if item.net_pay.to_d.negative?
    return "none" if item.net_pay.to_d.zero?

    item.effective_payment_delivery_method == "direct_deposit" ? "direct_deposit" : "paper_check"
  end

  def self.employee_taxes(item)
    item.withholding_tax.to_d + item.additional_withholding.to_d + item.social_security_tax.to_d + item.medicare_tax.to_d
  end

  def initialize(pay_period)
    @pay_period = pay_period
  end

  def call
    gross = sum_items(&:gross_pay)
    non_taxable = sum_items { |item| non_taxable_pay(item) }
    emp_taxes = sum_items { |item| self.class.employee_taxes(item) }
    tips_out = sum_items(&:tips_paid_out)
    loans = sum_items { |item| employee_loan_repayments(item) }
    other_deductions = sum_items(&:total_deductions) - emp_taxes - tips_out - loans
    net = sum_items(&:net_pay)

    methods = items.to_h { |item| [ item, self.class.payment_method(item) ] }
    dd_items = items.select { |item| methods[item] == "direct_deposit" }
    check_items = items.select { |item| methods[item] == "paper_check" }

    check_total = check_items.sum(0.to_d) { |item| item.net_pay.to_d }
    dd_total = dd_items.sum(0.to_d) { |item| item.net_pay.to_d }
    non_disbursed = net - check_total - dd_total

    er_taxes = sum_items { |item| employer_taxes(item) }
    er_contributions = sum_items { |item| PayrollEmployerContributions.total(item) }
    total_cost = gross + non_taxable + er_taxes + er_contributions
    tips = sum_items(&:reported_tips)

    {
      "paycheck_count" => items.length,
      "gross_pay" => money(gross),
      "non_taxable_pay" => money(non_taxable),
      "employee_taxes" => money(emp_taxes),
      "other_employee_deductions" => money(other_deductions),
      "loan_repayments" => money(loans),
      "tips_paid_out" => money(tips_out),
      "net_pay" => money(net),
      "check_count" => check_items.length,
      "check_disbursement_total" => money(check_total),
      "direct_deposit_count" => dd_items.length,
      "direct_deposit_disbursement_total" => money(dd_total),
      "non_disbursed_adjustment" => money(non_disbursed),
      "employer_taxes" => money(er_taxes),
      "employer_contributions" => money(er_contributions),
      "total_payroll_cost" => money(total_cost),
      "no_pay_count" => methods.values.count("none"),
      "reported_tips" => money(tips),
      "tips_in_checks" => money(tips - tips_out)
    }
  end

  # The pay lines the receipt counts, in the receipt's order.
  def items
    @items ||= @pay_period.payroll_items.financially_reportable.reportable.includes(
      :employee,
      :payroll_item_field_entries,
      payroll_item_deductions: :deduction_type
    ).order(:employee_id, :id).to_a
  end

  private

  def employer_taxes(item)
    item.employer_social_security_tax.to_d + item.employer_medicare_tax.to_d
  end

  def employee_loan_repayments(item)
    deductions = item.payroll_item_deductions.select do |deduction|
      deduction.post_tax? && (deduction.employee_loan_id.present? || deduction.deduction_type&.loan?)
    end
    return item.loan_deduction.to_d + deductions.sum(0.to_d) { |deduction| deduction.amount.to_d } if deductions.any?

    item.loan_deduction.to_d.nonzero? || item.loan_payment.to_d
  end

  def non_taxable_pay(item)
    return item.net_pay.to_d - item.gross_pay.to_d + item.total_deductions.to_d if item.correction_entry?

    item.non_taxable_pay.to_d + item.non_taxable_payroll_adjustments_total.to_d + item.non_taxable_payroll_field_entries_total.to_d
  end

  def sum_items(&)
    items.sum(0.to_d) { |item| yield(item).to_d }
  end

  def money(value)
    rounded = value.to_d.round(2)
    rounded = 0.to_d if rounded.zero?
    format("%.2f", rounded)
  end
end
