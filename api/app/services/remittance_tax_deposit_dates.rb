# frozen_string_literal: true

class RemittanceTaxDepositDates
  SWITCH_KEY = "payroll.remittance_tax_dates"
  FEDERAL = PayrollLiabilityPostingService::US_TREASURY
  GUAM = PayrollLiabilityPostingService::GUAM_DRT
  AUTHORITIES = [ FEDERAL, GUAM ].freeze
  TAX_CATEGORIES = RemittanceEstimateProjection::TAX

  class StaleProposal < StandardError; end
  class ProposalUnavailable < StandardError; end

  def initialize(company:, activation:, as_of: PayrollBusinessClock.today)
    @company = company
    @activation = activation
    @as_of = as_of
    @federal_years = {}
    @w1_totals = {}
  end

  def self.activation_for(company)
    return unless company.live_payroll? && !Current.view_as_grant

    CompanyModuleSwitch.open.find_by(company:, key: SWITCH_KEY)
  end

  def enrich(rows, obligations:)
    candidates = rows.select { |row| row.fetch(:authority).in?(AUTHORITIES) }
    return rows if candidates.empty?

    pairs = candidates.map { |row| row.values_at(:pay_period_id, :authority) }
    by_pair = obligations.index_by { |row| row.values_at(:pay_period_id, :authority) }
    entries = candidates.flat_map { |row| by_pair.fetch(row.values_at(:pay_period_id, :authority)).fetch(:entry_ids) }
    dates = wage_payment_dates(entries)
    proposals = pairs.index_with { |pair| proposal(pair.last, dates.fetch(pair, [])) }

    rows.map do |row|
      tax_date = proposals[row.values_at(:pay_period_id, :authority)]
      next row unless tax_date

      row.merge(tax_deposit_date: tax_date,
        review_reasons: row.fetch(:review_reasons) - [ "tax_deposits_out_of_scope" ])
    end
  end

  def proposal_for(obligation)
    pair = obligation.values_at(:pay_period_id, :authority)
    return unless pair.last.in?(AUTHORITIES)

    proposal(pair.last, wage_payment_dates(obligation.fetch(:entry_ids)).fetch(pair, []))
  end

  private

  def wage_payment_dates(entry_ids)
    # Match the filing source's individual check date when recorded. Otherwise
    # use the active posting date (including pay-date restatements).
    @company.payroll_liability_entries.where(id: entry_ids, category: TAX_CATEGORIES)
      .where("payroll_liability_entries.amount > 0")
      .joins(:payroll_liability_posting).left_joins(:payroll_item)
      .distinct.pluck("payroll_liability_postings.pay_period_id", :authority,
        Arel.sql("COALESCE(payroll_items.check_date, payroll_liability_postings.liability_date)"))
      .group_by { |period_id, authority, _| [ period_id, authority ] }
      .transform_values { |rows| rows.map(&:last) }
  end

  def proposal(authority, dates)
    draft = authority == GUAM
    outcomes = dates.map { |date| deadline(date, draft:) }.uniq
    # One firm date can safely represent multiple checks only when their
    # deposit dates agree. Keep manual review available for split obligations.
    outcome = outcomes.sole if outcomes.one?
    (outcome || { status: dates.any? ? "needs_split_review" : "needs_liability_review" })
      .merge(draft:, activation_id: @activation.id)
  end

  def deadline(date, draft:)
    if draft
      return { status: "needs_calendar" } unless BusinessCalendar.supported_years.include?(date.year)

      guam.deadline(date)
    else
      federal(date.year).deadline(date)
    end
  rescue BusinessCalendar::UnsupportedYearError
    { status: "needs_calendar" }
  rescue ReportValidationError
    { status: "needs_liability_review" }
  end

  def federal(year)
    @federal_years[year] ||= begin
      determination = FederalDepositScheduleDetermination.for_company_year(company: @company, year:)
      daily = {}
      prior_year_trigger = false
      if determination&.confirmed?
        raise BusinessCalendar::UnsupportedYearError unless BusinessCalendar.supported_years.include?(year)

        form = Form941GuAggregator.new(@company, year, 4)
        daily = form.recorded_daily_liabilities(range: Date.new(year, 1, 1)..Date.new(year, 12, 31))
        if !determination.prior_year_trigger_on && BusinessCalendar.supported_years.include?(year - 1)
          prior_year_trigger = federal(year - 1).next_day_trigger?
        end
      end

      FederalRemittanceDepositDates.new(determination:, daily_liabilities: daily, as_of: @as_of, prior_year_trigger:)
    end
  end

  def guam
    @guam ||= GuamRemittanceDepositDates.new(as_of: @as_of, quarter_total: method(:w1_total))
  end

  def w1_total(date)
    @w1_totals[date] ||= QuarterlyCompliancePacketBuilder.new(@company, date.year, (date.month + 2) / 3)
      .public_send(GuamRemittanceDepositDates::LOOKBACK_TOTAL)
  end
end
