# frozen_string_literal: true

# The rule the final 1099 e-file and 1096 use: the client's "1099s ready"
# sign-off matches the current inputs (Form1099NecFilingState, which the
# official copies and the checklist read too), so all final 1099 output
# shares one sign-off. Read uncached: callers recheck it after generating a
# file in the same request, and the query cache would replay the first read.
class Form1099Readiness
  def self.final?(company:, year:)
    ActiveRecord::Base.uncached { Form1099NecFilingState.call(company: company, year: year).final }
  end

  def self.paycheck_warnings(company:, year:)
    periods = PayPeriod.reportable_committed.where(company_id: company.id).for_year(year)
    company.payroll_items.financially_reportable.where(employment_type: "contractor", pay_period_id: periods.select(:id))
      .includes(:employee, :pay_period, :payroll_item_field_entries, :payroll_item_earnings).order(:id).flat_map do |item|
        amounts = [
          item.non_taxable_pay.to_d + item.non_taxable_payroll_adjustments_total.to_d + item.non_taxable_payroll_field_entries_total.to_d,
          item.payroll_item_earnings.select { |row| row.category.in?(%w[non_taxable reimbursement]) }.sum(0.to_d, &:amount)
        ]
        message = []
        saved_amount = amounts.find(&:nonzero?)
        if saved_amount&.positive?
          amount = ActiveSupport::NumberHelper.number_to_currency(saved_amount)
          message << "This check has #{amount} marked as non-taxable. If it was pay for work, it belongs on the 1099. " \
            "If this was a real reimbursement, there's nothing to do."
        end
        if item.social_security_tax.to_d.nonzero? || item.medicare_tax.to_d.nonzero?
          message << "Social Security or Medicare tax was taken from this contractor's check. Ask your payroll lead to review it."
        end
        next [] if message.empty?

        [ { payroll_item_id: item.id, name: item.employee.full_name, pay_date: (item.check_date || item.pay_period.pay_date).iso8601, messages: message } ]
      end
  end
end
