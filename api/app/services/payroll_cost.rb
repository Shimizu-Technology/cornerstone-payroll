# frozen_string_literal: true

# Cost of a saved payroll line. Callers choose the reportable lines for their
# view, then sum the same amount per paycheck.
class PayrollCost
  Components = Data.define(:gross_pay, :non_taxable_pay, :employer_taxes, :employer_contributions) do
    def total
      gross_pay + non_taxable_pay + employer_taxes + employer_contributions
    end
  end

  def self.for_item(item, employer_contributions: PayrollEmployerContributions.total(item))
    Components.new(
      gross_pay: item.gross_pay.to_d,
      non_taxable_pay: non_taxable_pay(item),
      employer_taxes: item.employer_social_security_tax.to_d + item.employer_medicare_tax.to_d,
      employer_contributions: employer_contributions
    )
  end

  def self.non_taxable_pay(item)
    return item.net_pay.to_d - item.gross_pay.to_d + item.total_deductions.to_d if item.correction_entry?

    item.non_taxable_pay.to_d + item.non_taxable_payroll_adjustments_total.to_d + item.non_taxable_payroll_field_entries_total.to_d
  end
  private_class_method :non_taxable_pay
end
