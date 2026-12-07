# frozen_string_literal: true

module FirmPayrollRunBoard
  # Statutory federal and Guam tax deposit status for the board, read from the
  # R4/R3 data (payroll_liability_obligation_due_dates and posted liabilities)
  # without recomputing deposit math. Only live payroll companies with the
  # parent payroll.remittance_estimates open and payroll.remittance_tax_dates or
  # payroll.remittance_queue open are active (as RemittanceQueueQuery requires);
  # every other company, demo companies included, is reported inactive.
  class TaxDepositStatus
    SWITCH_KEYS = [ RemittanceTaxDepositDates::SWITCH_KEY, RemittanceQueueQuery::SWITCH_KEY ].freeze
    LOOKBACK_DAYS = 180

    def initialize(companies, today:)
      @companies = companies
      @today = today
    end

    # { company_id => { active: true, status:, overdue_count:, open_count:, undated_count:, next_due_on: } }
    # Companies missing from the hash are inactive.
    def by_company
      eligible = @companies.select(&:live_payroll?)
      return {} if eligible.empty?

      parent_ids = ModuleSwitch.enabled_company_ids(eligible, RemittanceEstimateReadiness::KEY)
      eligible = eligible.select { |company| parent_ids.include?(company.id) }
      return {} if eligible.empty?

      active_ids = SWITCH_KEYS.flat_map { |key| ModuleSwitch.enabled_company_ids(eligible, key) }.uniq
      return {} if active_ids.empty?

      obligations = outstanding_obligations(active_ids).group_by(&:first)
      active_ids.index_with { |company_id| summarize(obligations.fetch(company_id, [])) }
    end

    private

    # [company_id, pay_period_id, authority, due_date, outstanding] for each
    # obligation from a committed run in the lookback window.
    def outstanding_obligations(company_ids)
      reversed_source_ids = PayrollLiabilityPosting.reversals.select(:source_posting_id)
      PayrollLiabilityEntry.where(company_id: company_ids, authority: RemittanceTaxDepositDates::AUTHORITIES)
        .joins(payroll_liability_posting: :pay_period)
        .merge(PayrollLiabilityPosting.source_postings.where.not(id: reversed_source_ids))
        .merge(PayPeriod.reportable_committed)
        .where(pay_periods: { pay_date: (@today - LOOKBACK_DAYS).. })
        .joins(<<~SQL.squish)
          LEFT JOIN payroll_liability_obligation_due_dates board_due_dates
            ON board_due_dates.pay_period_id = pay_periods.id
            AND board_due_dates.authority = payroll_liability_entries.authority
            AND board_due_dates.company_id = payroll_liability_entries.company_id
        SQL
        .group("payroll_liability_entries.company_id", "pay_periods.id", "payroll_liability_entries.authority", "board_due_dates.due_date")
        .pluck(
          "payroll_liability_entries.company_id", "pay_periods.id", "payroll_liability_entries.authority", "board_due_dates.due_date",
          Arel.sql(<<~SQL.squish)
            SUM(payroll_liability_entries.amount - COALESCE((
              SELECT SUM(allocations.amount)
              FROM payroll_liability_check_allocations allocations
              JOIN non_employee_checks checks ON checks.id = allocations.non_employee_check_id
              WHERE allocations.payroll_liability_entry_id = payroll_liability_entries.id
                AND checks.paid_at IS NOT NULL AND NOT checks.voided
            ), 0))
          SQL
        )
    end

    def summarize(rows)
      open = rows.select { |row| row.last.to_d.positive? }
      overdue = open.select { |row| row[3] && row[3] < @today }
      undated = open.select { |row| row[3].nil? }
      next_due_on = open.filter_map { |row| row[3] if row[3] && row[3] >= @today }.min
      status = if overdue.any? then "overdue"
      elsif undated.any? then "needs_date"
      elsif open.any? then "upcoming"
      else "current"
      end
      { active: true, status: status, overdue_count: overdue.size, open_count: open.size,
        undated_count: undated.size, next_due_on: next_due_on&.iso8601 }
    end
  end
end
