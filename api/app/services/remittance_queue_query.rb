# frozen_string_literal: true

class RemittanceQueueQuery
  SWITCH_KEY = "payroll.remittance_queue"
  FLAG_COUNTS = %w[paid_after_estimate estimate_passed_no_record delivery_date_unverified payment_date_unverified].freeze
  BATCH_SIZE = 100
  # statement_timeout bounds each query; this bounds the whole firm-wide pass.
  TIME_BUDGET_SECONDS = 15

  class InvalidCursor < ArgumentError; end
  class TimeBudgetExceeded < StandardError; end

  def initialize(user:, cursor: nil, per_page: nil)
    @user = user
    @cursor = cursor
    @per_page = per_page.to_i.positive? ? per_page.to_i.clamp(1, 100) : 25
  end

  def available?
    companies.exists?
  end

  def page
    cursor = decode_cursor
    snapshot = cursor ? Time.iso8601(cursor.fetch("snapshot")) : Time.current
    as_of = PayrollBusinessClock.date_for(snapshot)
    recent_since = as_of - 90
    last_key = cursor&.fetch("key")
    rows = []
    counts = (%w[confirmed_overdue posting_missing] + FLAG_COUNTS).index_with(0)
    coverage = []
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + TIME_BUDGET_SECONDS

    companies.find_each do |company|
      check_budget!(deadline)
      activation = CompanyModuleSwitch.open.find_by(company: company, key: RemittanceEstimateReadiness::KEY)
      next unless activation

      recording = ModuleSwitch.on?(company, RemittanceSettlement::SWITCH_KEY)
      company_coverage = RemittanceEstimateCoverage.new(company:, recent_since:, recent_through: as_of).counts
      coverage << company_coverage.merge(company_id: company.id, company_name: company.name)
      counts["posting_missing"] += company_coverage.fetch(:missing)
      unknown_payers = Set.new
      each_batch(company, activation, as_of:, recent_since:, snapshot:) do |batch|
        check_budget!(deadline)
        batch.each do |row|
          counts["confirmed_overdue"] += 1 if row[:status] == "overdue" && !row[:firm_date_from_draft_drt]
          (row.fetch(:flags) & FLAG_COUNTS).each { |flag| counts[flag] += 1 }
        end
        unknown_payers.merge(unknown_payment_ids(company, batch)) if recording

        candidates = batch.select { |row| !last_key || (sort_key(row) <=> last_key).negative? }
        rows = (rows + candidates).max_by(@per_page + 1) { |row| sort_key(row) }
      end
      if recording
        counts["unapplied_settlements"] = counts.fetch("unapplied_settlements", 0) +
          RemittanceSettlement.current.unapplied.where(company_id: company.id).count
        counts["payer_unknown"] = counts.fetch("payer_unknown", 0) + unknown_payers.size
      end
    end

    result = rows.first(@per_page)
    next_cursor = encode_cursor(snapshot, result.last) if rows.size > @per_page
    meta = { next_cursor:, per_page: @per_page }
    enriched = begin
      with_tax_dates(result, as_of:, deadline:)
    rescue TimeBudgetExceeded, ActiveRecord::QueryCanceled
      meta[:tax_dates_timed_out] = true
      result
    end
    { data: serialize(enriched), counts:, coverage:, meta: }
  end

  private

  def check_budget!(deadline)
    remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
    raise TimeBudgetExceeded unless remaining.positive?

    remaining
  end

  def companies
    open_switches = CompanyModuleSwitch.open
    ClientInboxQuery.new(user: @user).companies.live_payroll
      .where(id: open_switches.where(key: SWITCH_KEY).select(:company_id))
      .where(id: open_switches.where(key: RemittanceEstimateReadiness::KEY).select(:company_id))
  end

  def each_batch(company, activation, as_of:, recent_since:, snapshot:)
    center_service = PayrollLiabilityCenterService.new(company:, include_due_date_provenance: true)
    groups = center_service.estimate_groups(recent_since:, recent_through: as_of, posted_through: snapshot)
    pairs = groups.pluck("pay_periods.id", "payroll_liability_entries.authority")
    recipient_reviews = RemittanceEstimateReadiness.recipient_reviews(activation)

    pairs.each_slice(BATCH_SIZE) do |slice|
      center = center_service.estimate_obligations(slice, as_of:)
      obligations = center.fetch(:obligations).index_by { |row| row.values_at(:pay_period_id, :authority) }
      projected = RemittanceEstimateProjection.new(company:, center:, recipient_reviews:).rows
      batch = projected.filter_map do |row|
        next unless row.fetch(:withheld_amount).positive?

        obligation = obligations.fetch(row.values_at(:pay_period_id, :authority))
        row.merge(company_id: company.id, company_name: company.name,
          **obligation.slice(:status, :paid_amount, :outstanding_amount, :entry_ids))
      end
      yield batch
    end
  end

  def unknown_payment_ids(company, batch)
    entry_ids = batch.flat_map { |row| row.fetch(:entry_ids) }
    return [] if entry_ids.empty?

    paid_checks = NonEmployeeCheck.where(company_id: company.id, voided: false).where.not(paid_at: nil)
      .where(id: PayrollLiabilityCheckAllocation.where(company_id: company.id, payroll_liability_entry_id: entry_ids)
        .select(:non_employee_check_id))
    known_payers = RemittanceSettlementApplication.active.where(company_id: company.id)
      .joins(:settlement).merge(RemittanceSettlement.current.where(company_id: company.id))
      .select(:non_employee_check_id)
    paid_checks.where.not(id: known_payers).pluck(:id)
  end

  def with_tax_dates(rows, as_of:, deadline:)
    company_ids = rows.filter_map { |row| row[:company_id] if row[:authority].in?(RemittanceTaxDepositDates::AUTHORITIES) }
    return rows if company_ids.empty?

    # Keep an interrupted enrichment query from aborting the queue transaction.
    ApplicationRecord.transaction(requires_new: true) do
      activations = CompanyModuleSwitch.open.where(company_id: company_ids, key: RemittanceTaxDepositDates::SWITCH_KEY)
        .index_by(&:company_id)
      next rows if activations.empty?

      remaining = check_budget!(deadline)
      Timeout.timeout(remaining, TimeBudgetExceeded) do
        enriched = enrich_tax_dates(rows, activations, as_of:, deadline:)
        check_budget!(deadline)
        enriched
      end
    end
  end

  def enrich_tax_dates(rows, activations, as_of:, deadline:)
    by_company = rows.group_by { |row| row.fetch(:company_id) }
    proposals = companies.where(id: activations.keys).each_with_object({}) do |company, by_row|
      check_budget!(deadline)
      displayed = by_company.fetch(company.id)
      projector = RemittanceTaxDepositDates.new(company:, activation: activations.fetch(company.id), as_of:)
      projector.enrich(displayed, obligations: displayed).each do |row|
        by_row[row.values_at(:company_id, :pay_period_id, :authority)] = row
      end
    end

    rows.map { |row| proposals.fetch(row.values_at(:company_id, :pay_period_id, :authority), row) }
  end

  def serialize(rows)
    drt = PayrollLiabilityPostingService::GUAM_DRT
    drt_pairs = rows.select { |row| row[:authority] == drt }.map { |row| row.values_at(:company_id, :pay_period_id) }
    filings = if drt_pairs.any?
      Form500Filing.where([ :company_id, :pay_period_id ] => drt_pairs)
        .index_by { |filing| [ filing.company_id, filing.pay_period_id ] }
    else
      {}
    end
    rows.map do |row|
      result = row.except(:entry_ids)
      next result unless row[:authority] == drt

      filing = filings[row.values_at(:company_id, :pay_period_id)]
      result.merge(form_500_comparison: RemittanceForm500Comparison.call(row.fetch(:paid_amount), filing))
    end
  end

  def sort_key(row)
    [ row.fetch(:pay_date).iso8601, row.fetch(:pay_period_id), row.fetch(:authority) ]
  end

  def encode_cursor(snapshot, row)
    verifier.generate({ snapshot: snapshot.iso8601(6), key: sort_key(row) },
      purpose: cursor_purpose, expires_in: 1.hour)
  end

  def decode_cursor
    verifier.verify(@cursor, purpose: cursor_purpose) if @cursor.present?
  rescue ActiveSupport::MessageVerifier::InvalidSignature
    raise InvalidCursor, "Invalid remittance queue cursor"
  end

  def cursor_purpose
    "remittance-queue:#{@user.id}:#{@user.organization_id}"
  end

  def verifier
    Rails.application.message_verifier("remittance-queue")
  end
end
