# frozen_string_literal: true

module CheckCatchUps
  # Only a single, unambiguous Guam withholding balance can be proposed.
  # A payment's own pay period takes precedence over matching by amount.
  class FitLinks
    START_PPE = Date.new(2026, 6, 30)
    CATEGORY = RemittanceSettlements::FitCheckStatus::FIT_CATEGORY
    AUTHORITY = PayrollLiabilityPostingService::GUAM_DRT

    def initialize(company)
      @company = company
    end

    def for(check)
      allocations = check.payroll_liability_check_allocations.to_a
      unless check.check_type == "tax_deposit"
        return allocations.empty? ? {} : { exclusion: "non_fit_allocation" }
      end
      if pre_tracking?(check)
        return allocations.empty? ? { pre_tracking: true } : { exclusion: "pre_tracking_allocation" }
      end
      return { exclusion: "wrong_recipient" } unless check.payable_to.squish.casecmp?("Treasurer of Guam")

      latest_end = [ PayrollBusinessClock.date_for(check.created_at), check.payment_date ].compact.min
      candidates = balances.select do |period, balance|
        next false if period.end_date > latest_end
        next false if check.pay_period_id && check.pay_period_id != period.id

        if allocations.any?
          allocations.all? { |a| balance[:entry_ids].include?(a.payroll_liability_entry_id) } &&
            allocations.sum(&:amount) == check.amount && !balance[:available].negative?
        else
          balance[:available] == check.amount
        end
      end
      unless candidates.one?
        return { exclusion: allocations.any? ? "invalid_allocation" : "no_unique_fit_balance" }
      end

      period, balance = candidates.first
      if RemittanceSettlement.unresolved_for_period(period, category: CATEGORY, authority: AUTHORITY).exists?
        return { exclusion: "competing_proof" }
      end

      { pay_period_id: period.id, end_date: period.end_date, period_version: period.updated_at.iso8601(6),
        entry_ids: balance[:entry_ids], unreserved: balance[:available], link: allocations.empty? ? "new" : "existing" }
    end

    private

    def pre_tracking?(check)
      return check.pay_period.end_date < START_PPE if check.pay_period

      PayrollBusinessClock.date_for(check.created_at) < START_PPE || (check.payment_date && check.payment_date < START_PPE)
    end

    def balances
      @balances ||= begin
        postings = PayrollLiabilityPosting.source_postings.where(company_id: @company.id)
          .where.not(id: PayrollLiabilityPosting.reversals.select(:source_posting_id))
          .where(pay_period_id: @company.pay_periods.reportable_committed.where(end_date: START_PPE..).select(:id))
        entries = @company.payroll_liability_entries.where(authority: AUTHORITY, category: CATEGORY, payroll_liability_posting_id: postings.select(:id))
          .includes(payroll_liability_posting: :pay_period).order(:id).to_a
        reserved = PayrollLiabilityCheckAllocation.joins(:non_employee_check)
          .where(company_id: @company.id, payroll_liability_entry_id: entries.map(&:id), non_employee_checks: { voided: false })
          .group(:payroll_liability_entry_id).sum(:amount)
        entries.group_by { |entry| entry.payroll_liability_posting.pay_period }.transform_values do |group|
          { entry_ids: group.map(&:id), available: group.sum { |entry| entry.amount - reserved.fetch(entry.id, 0) } }
        end
      end
    end
  end
end
