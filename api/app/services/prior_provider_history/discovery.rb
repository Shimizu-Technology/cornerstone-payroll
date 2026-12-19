# frozen_string_literal: true

module PriorProviderHistory
  # A suggestion, not an assertion that an unfinished run was already paid.
  # Conversion still checks every source and requires paid register evidence.
  class Discovery
    # tax_year limits the suggestions to one pay-date year.
    def self.candidates(company, tax_year: nil)
      scope = company.pay_periods.calculated.where(committed_at: nil, cycle: "regular", run_purpose: "regular",
        parallel_run: false, correction_status: nil, corrects_pay_period_id: nil)
        .where("pay_date < ?", PayrollBusinessClock.today)
      tax_year ? scope.where(pay_date: TaxYearScope.year_range(tax_year)) : scope
    end

    def self.available?(company, period: nil)
      return false if period && (!period.calculated? || period.committed_at.present? || period.pay_date >= PayrollBusinessClock.today ||
        !period.regular_cycle? || period.run_purpose != "regular" || period.parallel_run? ||
        period.correction_status.present? || period.corrects_pay_period_id.present?)
      return false if company.practice_copy?

      scope = candidates(company)
      scope = scope.where(id: period.id) if period
      committed = company.pay_periods.where("status = 'committed' OR committed_at IS NOT NULL")
      if TaxYearScope.switch_on?(company)
        # Only a commitment in the run's own tax year rules it out.
        years = committed.distinct.pluck(Arel.sql("EXTRACT(YEAR FROM pay_date)::integer")).compact
        scope = scope.where.not("EXTRACT(YEAR FROM pay_date)::integer IN (?)", years) if years.any?
        return scope.exists?
      end
      return false if committed.exists?

      scope.distinct.pluck(Arel.sql("EXTRACT(YEAR FROM pay_date)::integer"))
        .any? { |year| !TaxYearScope.other_year_activity?(company, year) }
    end
  end
end
