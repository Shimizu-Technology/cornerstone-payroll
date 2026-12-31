# frozen_string_literal: true

# When each person was last paid, and who hasn't been paid lately, for the
# firm's and the client portal's employee lists.
#
# The paychecks that count are the ones pay history and year-to-date count:
# committed, not in a voided payroll, not reversed. A paper check that was
# voided to be written again still counts, because the pay itself stands.
# Locked imported paychecks count too, so someone paid by an earlier provider
# last month isn't "Not paid yet". A paycheck of zero is not being paid, and
# neither is a correction that takes pay back; one whose deductions used up
# the whole paycheck is.
class EmployeeLastPaid
  NOT_PAID_DAYS = 60

  # An imported paycheck's amounts with its recorded adjustments, so one voided
  # later isn't a payday.
  IMPORTED_GROSS, IMPORTED_NET = %w[gross_pay net_pay].map do |field|
    "(historical_paychecks.#{field} + COALESCE((SELECT SUM(adjustments.#{field}) FROM historical_paycheck_adjustments adjustments " \
      "WHERE adjustments.historical_paycheck_id = historical_paychecks.id), 0))".freeze
  end
  IMPORTED_PAID = "#{IMPORTED_NET} > 0 OR (#{IMPORTED_GROSS} > 0 AND #{IMPORTED_NET} = 0)".freeze

  class << self
    # { employee_id => Date } in one query. People never paid are left out.
    def dates(company_id:, employee_ids:)
      return {} if employee_ids.empty?

      ActiveRecord::Base.connection.select_rows(last_paid_sql(company_id, employee_ids)).to_h do |employee_id, paid_on|
        [ employee_id.to_i, paid_on.to_date ]
      end
    end

    def on(employee)
      dates(company_id: employee.company_id, employee_ids: [ employee.id ])[employee.id]
    end

    # Active people whose last paid date is more than NOT_PAID_DAYS days before
    # today in Guam. Someone never paid goes by their hire date, or by the day
    # their record was added when there is no hire date.
    def not_paid_recently(employees, company_id:)
      cutoff = PayrollBusinessClock.today - NOT_PAID_DAYS
      with_last_paid(employees, company_id: company_id).active.not_w9_intake
        .where("COALESCE(employee_last_paid.paid_on, employees.hire_date, " \
          "(employees.created_at AT TIME ZONE 'UTC' AT TIME ZONE :zone)::date) < :cutoff",
          zone: PayrollBusinessClock::TIME_ZONE, cutoff: cutoff)
    end

    # Longest without pay first when ascending, so never paid leads.
    def order(employees, direction, company_id:)
      with_last_paid(employees, company_id: company_id)
        .order(Arel.sql(direction.to_sym == :desc ? "employee_last_paid.paid_on DESC NULLS LAST" : "employee_last_paid.paid_on ASC NULLS FIRST"))
    end

    private

    # The same text each time, so filtering and sorting together join once.
    def with_last_paid(employees, company_id:)
      employees.with(employee_last_paid: Arel.sql(last_paid_sql(company_id)))
        .joins("LEFT JOIN employee_last_paid ON employee_last_paid.employee_id = employees.id")
    end

    def last_paid_sql(company_id, employee_ids = nil)
      sources = [ payroll_paychecks(company_id), imported_paychecks(company_id) ].map do |paychecks|
        (employee_ids ? paychecks.where(employee_id: employee_ids) : paychecks).to_sql
      end
      "SELECT paid.employee_id, MAX(paid.paid_on) AS paid_on FROM (#{sources.join(' UNION ALL ')}) paid GROUP BY paid.employee_id"
    end

    def payroll_paychecks(company_id)
      PayrollItem.joins(:pay_period).financially_reportable.reportable
        .where(company_id: company_id, pay_period_id: PayPeriod.client_finished.where(company_id: company_id).select(:id))
        .where("payroll_items.net_pay > 0 OR (payroll_items.gross_pay > 0 AND payroll_items.net_pay = 0)")
        .select("payroll_items.employee_id", "#{PayrollItem::PAID_ON_SQL} AS paid_on")
    end

    # A prior provider's opening summary is a year-to-date total, not a payday.
    def imported_paychecks(company_id)
      HistoricalPaycheck.joins(:historical_import_batch, :historical_pay_period)
        .where(company_id: company_id, historical_import_batches: { company_id: company_id, status: "locked" })
        .where(historical_pay_periods: { period_type: "regular" })
        .where.not(employee_id: nil)
        .where(IMPORTED_PAID)
        .select("historical_paychecks.employee_id", "historical_paychecks.pay_date AS paid_on")
    end
  end
end
