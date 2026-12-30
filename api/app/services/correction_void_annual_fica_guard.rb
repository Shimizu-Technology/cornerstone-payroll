# frozen_string_literal: true

# A corrective paycheck's Social Security and Additional Medicare are figured
# on top of the whole year as it stood, later corrections included. Voiding an
# earlier correction after a later one moved the wage base or the threshold
# would leave the year's taxes wrong (p2.33). A correction may be voided only
# when each of those taxes, checked on its own, comes out exactly right for
# what remains that year: too much and too little are both refused. A year
# that was already off before this change may still be voided when the void
# leaves each tax's gap the same or smaller. Away from the yearly limits both
# taxes are always exact, so nothing changes there. A year whose bases can't
# be verified (legacy rows without them) is held for every new paycheck
# already, and is left to void as it does today.
#
# Every refusal ends with a step that works: void the newest later correction
# first when it can itself be voided (checked, not assumed), otherwise leave
# this correction in place and issue a new one that puts the pay back.
class CorrectionVoidAnnualFicaGuard
  TAXES = {
    social_security: [ "Social Security", "social_security_rate", "for the employee and the employer" ],
    additional_medicare: [ "Additional Medicare", "additional_medicare_rate", "for the employee" ]
  }.freeze

  def initialize(pay_period:, items:, suggest_next_step: true)
    @pay_period = pay_period
    @corrections = items.select { |item| item.correction_entry? && item.employment_type != "contractor" && item.payroll_reversed_at.nil? }
    @suggest_next_step = suggest_next_step
  end

  def messages
    return [] if @corrections.empty?

    employees = Employee.where(id: @corrections.map(&:employee_id).uniq).order(:id).to_a
    before = EmployeeYearFicaContext.batch(company: company, employees: employees, year: year)
    after = EmployeeYearFicaContext.batch(company: company, employees: employees, year: year, excluding_pay_period_id: pay_period.id)
    employees.filter_map do |employee|
      rows = @corrections.select { |item| item.employee_id == employee.id }
      rules = rows.first.tax_rule_snapshot.to_h
      wrong = worsened_gaps(before.fetch(employee.id), after.fetch(employee.id), rules)
      message(employee, rows, wrong, rules) if wrong.any?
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

  # Each tax on its own: a gap the void creates, or one it makes larger.
  def worsened_gaps(before, after, rules)
    return {} unless rules.key?("social_security_wage_base")

    was = before.annual_rule_gap(rules)
    will = after.annual_rule_gap(rules)
    will.select { |tax, gap| gap.abs > was.fetch(tax).abs }
  rescue EmployeeYearFicaContext::UnreconciledLedgerError, KeyError
    {}
  end

  def message(employee, rows, wrong, rules)
    effects = wrong.map do |tax, gap|
      name, rate, who = TAXES.fetch(tax)
      amount = ActiveSupport::NumberHelper.number_to_currency((gap.abs * rules.fetch(rate).to_d).round(2, BigDecimal::ROUND_HALF_UP))
      "#{name} would be #{amount} too #{gap.positive? ? 'high' : 'low'} #{who}"
    end
    "Voiding this correction would leave #{employee.full_name}'s #{year} taxes wrong: #{effects.to_sentence}. #{next_step(employee, rows)}"
  end

  def next_step(employee, rows)
    newest = newest_later_correction(employee, rows)
    if newest && @suggest_next_step &&
        PayrollRevisionPaymentPreflight.new(pay_period: newest.pay_period, suggest_void_order: false).call[:eligible]
      period = newest.pay_period
      return "Void the corrective paycheck run ##{period.id} paid #{period.pay_date.strftime('%b %-d, %Y')} first, then void this one."
    end

    "Leave this correction in place and issue a new correction that puts the pay back."
  end

  def newest_later_correction(employee, rows)
    EmployeeYearFicaContext.reportable_items(company: company, employee_ids: [ employee.id ], year: year, excluding_pay_period_id: pay_period.id)
      .where.not(correction_for_payroll_item_id: nil).where("payroll_items.id > ?", rows.map(&:id).max)
      .joins(:pay_period).where(pay_periods: { cycle: "supplemental" }).where.not(pay_periods: { corrects_pay_period_id: nil })
      .includes(:pay_period).order(id: :desc).first
  end
end
