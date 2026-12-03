# frozen_string_literal: true

module YearEnd
  # The committed payroll rows a year's W-2GUs sum: financially reportable,
  # non-contractor items in reportable committed pay periods paid that year.
  # It is the same population as W2GuAggregator's live items.
  module W2PayrollItems
    TAX_BASE_FIELDS = %w[fit_taxable_wages social_security_taxable_wages social_security_taxable_tips medicare_taxable_wages].freeze
    MISSING_TAX_BASE = TAX_BASE_FIELDS.map { |field| "payroll_items.#{field} IS NULL" }.join(" OR ").freeze

    # Native committed rows before the QuickBooks cutover still qualify if
    # reportable. An explicit legacy disposition excludes a row; the import
    # cutoff date alone does not.
    def self.scope(company_ids, year, include_historical: true)
      range = Date.new(year, 1, 1)..Date.new(year, 12, 31)
      items = PayrollItem
        .joins(:pay_period)
        .where(company_id: company_ids)
        .financially_reportable.reportable
        .where.not(employment_type: "contractor")
        .where(pay_periods: { id: PayPeriod.reportable_committed.where(company_id: company_ids, pay_date: range).select(:id) })

      return items unless include_historical

      duplicate_ids = Array(company_ids).flat_map { |id| duplicate_paycheck_ids(id, year) }
      duplicate_ids.empty? ? items : items.where.not(id: duplicate_ids)
    end

    def self.duplicate_paycheck_ids(company_id, year)
      # Current is reset after each request. The tenant context can vary even
      # within a request that reads several companies.
      cache = Current.w2_duplicate_paycheck_cache
      key = [ Integer(company_id), year, TenantScope.current ]
      return cache[key] if cache&.key?(key)

      ids = PayrollBridgeOverlap.new(company_id: company_id, year: year).resolved.filter_map do |overlap|
        overlap.payroll_item.id if overlap.w2_employee? && overlap.active_decision.disposition == "duplicate"
      end
      cache[key] = ids if cache
      ids
    end
    private_class_method :duplicate_paycheck_ids
  end
end
