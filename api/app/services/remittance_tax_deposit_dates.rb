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
    outcome = outcomes.one? ? outcomes.sole : outcomes.find { |result| result[:status] == "needs_lookback_review" }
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
    result = @federal_years.fetch(year) { @federal_years[year] = build_federal_year(year) }
    raise result if result.is_a?(StandardError)

    result
  end

  def build_federal_year(year)
    determination = FederalDepositScheduleDetermination.for_company_year(company: @company, year:)
    prior_year_trigger = false
    if determination&.confirmed?
      raise BusinessCalendar::UnsupportedYearError unless BusinessCalendar.supported_years.include?(year)

      if !determination.prior_year_trigger_on && BusinessCalendar.supported_years.include?(year - 1)
        prior_year_trigger = federal(year - 1).next_day_trigger?
      end
    end

    # An unconfirmed year needs a liability scan for carry-forward, but its
    # own proposal can report the missing determination without that scan.
    FederalRemittanceDepositDates.new(determination:, prior_year_trigger:, as_of: @as_of,
      daily_liabilities: -> { federal_daily_liabilities(year) })
  rescue BusinessCalendar::UnsupportedYearError, ReportValidationError => error
    error
  end

  def federal_daily_liabilities(year)
    form = Form941GuAggregator.new(@company, year, 4)
    form.recorded_daily_liabilities(range: Date.new(year, 1, 1)..Date.new(year, 12, 31))
  rescue BusinessCalendar::UnsupportedYearError, ReportValidationError => error
    @federal_years[year] = error
    raise
  end

  def guam
    @guam ||= GuamRemittanceDepositDates.new(as_of: @as_of, quarter_total: method(:w1_total),
      history_starts_on: earliest_committed_or_locked_payday, quarter_recorded: method(:quarter_recorded?))
  end

  def earliest_committed_or_locked_payday
    committed = @company.pay_periods.reportable_committed.minimum(GuamRemittanceDepositDates::HISTORY_START_BASIS)
    imported = @company.historical_paychecks.joins(:historical_import_batch)
      .where(historical_import_batches: { company_id: @company.id, status: "locked" }).minimum(GuamRemittanceDepositDates::HISTORY_START_BASIS)
    [ committed, imported ].compact.min
  end

  def quarter_recorded?(quarter_start)
    @recorded_quarters ||= {}
    return @recorded_quarters[quarter_start] if @recorded_quarters.key?(quarter_start)

    range = quarter_start..quarter_start.end_of_quarter
    basis = GuamRemittanceDepositDates::HISTORY_START_BASIS
    @recorded_quarters[quarter_start] = @company.pay_periods.reportable_committed.where(basis => range).exists? ||
      @company.historical_paychecks.joins(:historical_import_batch)
        .where(historical_import_batches: { company_id: @company.id, status: "locked" }, basis => range).exists?
  end

  def w1_total(date)
    @w1_totals[date] ||= QuarterlyCompliancePacketBuilder.new(@company, date.year, (date.month + 2) / 3)
      .public_send(GuamRemittanceDepositDates::LOOKBACK_TOTAL)
  end
end
