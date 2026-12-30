# frozen_string_literal: true

# A corrective paycheck's Social Security and Additional Medicare are figured
# on top of the whole year as it stood, later corrections included. Voiding an
# earlier correction after a later one moved the wage base or the threshold
# would leave the later one's taxes wrong (p2.33). Before a correction is
# voided, check what remains for each person against the annual rule. When it
# held before and the void would leave more Social Security or Additional
# Medicare taxed than the year's wages allow, refuse and name the later
# payroll to void first; otherwise that tax stays on the year's totals and
# forms until later pay happens to absorb it. A void that leaves too little
# taxed still works as today: the later runs are flagged for review and the
# next paycheck or a repair correction collects the rest. A year this check can't verify
# (legacy bases, or a year that already differs from the rule, such as
# FICA-exempt pay) is also left to work as it does today.
class CorrectionVoidAnnualFicaGuard
  def self.check!(pay_period:, items:, error_class:)
    messages = new(pay_period: pay_period, items: items).messages
    raise error_class, messages.join(" ") if messages.any?
  end

  def initialize(pay_period:, items:)
    @pay_period = pay_period
    @corrections = items.select { |item| item.correction_entry? && item.employment_type != "contractor" }
  end

  def messages
    return [] if @corrections.empty?

    employees = Employee.where(id: @corrections.map(&:employee_id).uniq).order(:id).to_a
    before = EmployeeYearFicaContext.batch(company: company, employees: employees, year: year)
    after = EmployeeYearFicaContext.batch(company: company, employees: employees, year: year, excluding_pay_period_id: @pay_period.id)
    employees.filter_map do |employee|
      rows = @corrections.select { |item| item.employee_id == employee.id }
      next unless breaks_annual_rule?(before.fetch(employee.id), after.fetch(employee.id), rows.first.tax_rule_snapshot.to_h)

      message(employee, rows)
    end
  end

  private

  attr_reader :pay_period

  def company
    @company ||= pay_period.company
  end

  def year
    pay_period.pay_date.year
  end

  def breaks_annual_rule?(before, after, rules)
    return false unless rules.key?("social_security_wage_base")

    before.annual_rule_gap(rules).values.all?(&:zero?) && after.annual_rule_gap(rules).values.any?(&:positive?)
  rescue EmployeeYearFicaContext::UnreconciledLedgerError, KeyError
    false
  end

  def message(employee, rows)
    later = EmployeeYearFicaContext.reportable_items(company: company, employee_ids: [ employee.id ], year: year,
      excluding_pay_period_id: pay_period.id).where("payroll_items.id > ?", rows.map(&:id).max).includes(:pay_period).order(:id).to_a
    # Name the later paychecks whose taxes the wage base or threshold changed;
    # those were figured on top of this correction.
    moved = later.select do |item|
      item.social_security_taxable_wages.to_d + item.social_security_taxable_tips.to_d != item.medicare_taxable_wages.to_d ||
        item.additional_medicare_taxable_wages.to_d.nonzero?
    end
    periods = (moved.presence || later).map(&:pay_period).uniq.sort_by { |period| [ period.pay_date, period.id ] }.reverse
    lead = "Voiding this correction would leave too much #{year} Social Security or Medicare taxed for #{employee.full_name}"
    if periods.empty?
      return "#{lead}. Review the year's paychecks with payroll support before voiding it."
    end

    names = periods.map { |period| label(period) }.to_sentence
    if periods.one?
      "#{lead}, because #{names} was figured on top of it. Void that one first, then void this one."
    else
      "#{lead}, because later paychecks were figured on top of it: #{names}. Void those first, newest first, then void this one."
    end
  end

  def label(period)
    kind = period.supplemental? && period.corrects_pay_period_id.present? ? "the corrective paycheck" : "the payroll"
    "#{kind} paid #{period.pay_date.strftime('%b %-d, %Y')}"
  end
end
