# frozen_string_literal: true

# The YTD gross and net a paycheck's statement prints, for staff views that
# list many paychecks (the pay run register, a paycheck, a timecard). It reads
# the same population as PayrollStatementYtdSources (the opening balance dated
# on or before the pay date, then earlier and current paychecks paid after it)
# in a few queries per pay run instead of several per paycheck. Saved YTD snapshots are not used: they
# follow payroll calculation, which counts a different population.
class StatementYtdFigures
  # gross is the stub's gross: imported non-taxable reimbursements print as
  # other pay. The rest are PayrollStatementYtdSources#totals.
  Figures = Data.define(:gross, :net, :withholding_tax, :social_security_tax, :medicare_tax, :additional_withholding)
  FIELDS = PayrollStatementYtdSources::TOTAL_FIELDS

  def initialize
    @figures = {}
  end

  # Loads every paycheck's figures at once; call before the per-item lookups.
  def prime(items)
    items.group_by(&:pay_period).each { |period, group| load_period(period, group) }
    self
  end

  def call(item)
    load_period(item.pay_period, [ item ]) unless @figures.key?(item.id)
    @figures.fetch(item.id)
  end

  private

  def load_period(period, items)
    company = period.company
    pay_date = period.pay_date || Date.current
    employee_ids = items.map(&:employee_id).uniq
    balances = opening_balances(company.id, employee_ids, pay_date)
    prior = prior_items(company, employee_ids, period, pay_date)
    # An overlap decision only applies to its matching opening balance.
    # Without one, every earlier reportable check counts.
    if balances.empty?
      decisions = {}
      totals = grouped_totals(prior)
    else
      decisions = PayrollBridgeOverlap.new(company_id: company.id, year: pay_date.year, employee_ids: employee_ids)
        .resolved.group_by { |overlap| overlap.payroll_item.id }
      totals = reviewed_totals(prior, balances, decisions)
    end

    items.each do |item|
      balance = balances[item.employee_id]
      opening = balance&.ytd_aggregate_totals || {}
      earlier = totals.fetch(item.employee_id, {})
      sums = FIELDS.to_h { |key, field| [ key, opening.fetch(field, 0).to_d + earlier.fetch(key, 0).to_d ] }
      if item.payroll_included? && period.correction_status.in?([ nil, "correction" ]) &&
          PayrollStatementYtdSources.counts_item?(pay_date: pay_date, balance: balance, decisions: decisions.fetch(item.id, []))
        FIELDS.each { |key, field| sums[key] += item.public_send(field).to_d }
      end
      sums[:gross] -= balance.non_taxable_pay.to_d if balance
      @figures[item.id] = Figures.new(**sums.transform_values { |amount| amount.round(2) })
    end
  end

  # PayrollStatementYtdSources#historical_balance for each employee.
  def opening_balances(company_id, employee_ids, pay_date)
    HistoricalEmployeeYtdBalance.joins(:historical_ytd_bridge)
      .where(company_id: company_id, employee_id: employee_ids, tax_year: pay_date.year, historical_ytd_bridges: { status: "applied" })
      .where("historical_employee_ytd_balances.through_pay_date <= ?", pay_date)
      .order(:employee_id, through_pay_date: :desc, "historical_ytd_bridges.applied_at" => :desc,
        "historical_ytd_bridges.id" => :desc, id: :desc)
      .to_a.group_by(&:employee_id).transform_values(&:first)
  end

  # PayrollStatementYtdSources#items before the current paycheck, per employee.
  def prior_items(company, employee_ids, period, pay_date)
    periods = PayPeriod.reportable_for_company(company).where(pay_date: Date.new(pay_date.year, 1, 1)..pay_date)
      .where("pay_date < :pay_date OR (pay_date = :pay_date AND id < :period_id)", pay_date: pay_date, period_id: period.id)
    PayrollItem.financially_reportable.reportable
      .where(company_id: company.id, employee_id: employee_ids, pay_period_id: periods.select(:id))
  end

  def grouped_totals(prior)
    sums = FIELDS.values.map { |field| PayrollItem.arel_table[field].sum }
    prior.group(:employee_id).pluck(:employee_id, *sums).to_h do |id, *amounts|
      [ id, FIELDS.keys.zip(amounts).to_h ]
    end
  end

  def reviewed_totals(prior, balances, decisions)
    totals = {}
    prior.joins(:pay_period).pluck(:id, :employee_id, "pay_periods.pay_date", *FIELDS.values).each do |id, employee_id, date, *amounts|
      next unless PayrollStatementYtdSources.counts_item?(pay_date: date, balance: balances[employee_id], decisions: decisions.fetch(id, []))

      sums = totals[employee_id] ||= Hash.new(0.to_d)
      FIELDS.each_key.with_index { |key, i| sums[key] += amounts[i].to_d }
    end
    totals
  end
end
