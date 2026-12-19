# frozen_string_literal: true

class PayrollLiabilityCenterService
  ESTIMATE_PAGE_SIZE = 50

  def initialize(company:, pay_period_id: nil, include_payments: true, include_due_date_provenance: false)
    @company = company
    @pay_period_id = pay_period_id
    @include_payments = include_payments
    @include_due_date_provenance = include_due_date_provenance
  end

  def estimate_page(page:)
    as_of = PayrollBusinessClock.today
    groups = estimate_groups(recent_since: as_of << 6)
      .order("pay_periods.pay_date DESC, pay_periods.id DESC, payroll_liability_entries.authority ASC")
      .limit(ESTIMATE_PAGE_SIZE + 1).offset((page - 1) * ESTIMATE_PAGE_SIZE)
      .pluck("pay_periods.id", "payroll_liability_entries.authority")
    more = groups.size > ESTIMATE_PAGE_SIZE
    { **estimate_obligations(groups.first(ESTIMATE_PAGE_SIZE), as_of:),
      pagination: { page:, next_page: (page + 1 if more) } }
  end

  def estimate_groups(recent_since:, recent_through: nil, posted_through: nil)
    committed_periods = company.pay_periods.reportable_committed
    entries = active_entries
    entries = entries.where(payroll_liability_postings: { created_at: ..posted_through }) if posted_through
    entries.joins(payroll_liability_posting: :pay_period)
      .where(payroll_liability_postings: { pay_period_id: committed_periods.select(:id) })
      .group("pay_periods.id", "payroll_liability_entries.authority")
      .having(<<~SQL.squish, recent_since, recent_through)
        (pay_periods.pay_date >= ? AND pay_periods.pay_date <= COALESCE(?::date, pay_periods.pay_date))
        OR SUM(payroll_liability_entries.amount - COALESCE((
          SELECT SUM(allocations.amount)
          FROM payroll_liability_check_allocations allocations
          JOIN non_employee_checks checks ON checks.id = allocations.non_employee_check_id
          WHERE allocations.payroll_liability_entry_id = payroll_liability_entries.id
            AND checks.paid_at IS NOT NULL AND NOT checks.voided
        ), 0)) > 0
      SQL
  end

  def estimate_obligations(pairs, as_of: PayrollBusinessClock.today)
    { obligations: obligations_for_pairs(pairs, as_of:), as_of: }
  end

  def call
    due_date_scope = company.payroll_liability_obligation_due_dates
    due_date_scope = due_date_scope.where(pay_period_id:) if pay_period_id
    obligations = obligations_for(active_entries, due_date_scope)
      .sort_by { |row| [ row[:due_date]&.iso8601 || "9999-12-31", row[:liability_date].iso8601, row[:authority] ] }

    payments = if include_payments
      liability_payments.includes(:paid_by, :created_by, :payroll_liability_check_allocations, :remittance_settlement_applications)
        .order(Arel.sql("COALESCE(payment_date, DATE(non_employee_checks.created_at)) DESC"), created_at: :desc)
        .map { |payment| payment_json(payment) }
    else
      []
    end

    {
      company_id: company.id,
      as_of: PayrollBusinessClock.today,
      totals: totals(obligations),
      obligations:,
      payments:
    }
  end

  private

  attr_reader :company, :pay_period_id, :include_payments

  def obligations_for_pairs(pairs, as_of: PayrollBusinessClock.today)
    return [] if pairs.empty?

    entries = active_entries.where([ "payroll_liability_postings.pay_period_id", :authority ] => pairs)
    rows = obligations_for(entries, company.payroll_liability_obligation_due_dates.where([ :pay_period_id, :authority ] => pairs), as_of:)
    by_pair = rows.index_by { |row| row.values_at(:pay_period_id, :authority) }
    pairs.filter_map { |pair| by_pair[pair] }
  end

  def obligations_for(scope, due_date_scope, as_of: PayrollBusinessClock.today)
    entries = scope.includes(
      payroll_liability_check_allocations: { non_employee_check: :non_employee_check_supersession },
      payroll_liability_posting: :pay_period
    ).to_a
    due_dates = due_date_scope.index_by do |record|
      [ record.pay_period_id, record.authority ]
    end
    # Linked payments use the Payments tab's status words, read in one query.
    @payment_statuses = NonEmployeeCheckListQuery.statuses_for(
      entries.flat_map { |entry| entry.payroll_liability_check_allocations.map(&:non_employee_check_id) }.uniq,
      company_id: company.id
    )
    draft_drt_ids = if @include_due_date_provenance
      PayrollLiabilityObligationDueDate.draft_drt_ids(company:, records: due_dates.values)
    else
      Set.new
    end
    entries.group_by do |entry|
      [ entry.payroll_liability_posting.pay_period_id, entry.authority ]
    end.filter_map do |(pay_period_id, authority), group|
      due_date = due_dates[[ pay_period_id, authority ]]
      row = obligation_json(pay_period_id, authority, group, due_date, as_of:)
      row[:firm_date_from_draft_drt] = true if row && draft_drt_ids.include?(due_date&.id)
      row
    end
  end

  def active_entries
    reversed_source_ids = PayrollLiabilityPosting.reversals.select(:source_posting_id)
    scope = company.payroll_liability_entries.joins(:payroll_liability_posting)
      .merge(PayrollLiabilityPosting.source_postings.where.not(id: reversed_source_ids))
    pay_period_id ? scope.where(payroll_liability_postings: { pay_period_id: }) : scope
  end

  def liability_payments
    NonEmployeeCheck.where(company_id: company.id)
      .where(id: PayrollLiabilityCheckAllocation.select(:non_employee_check_id))
  end

  def obligation_json(pay_period_id, authority, entries, due_date_record, as_of: PayrollBusinessClock.today)
    period = entries.first.payroll_liability_posting.pay_period
    calculated = money(entries.sum { |entry| entry.amount.to_d })
    allocations = entries.flat_map(&:payroll_liability_check_allocations)
      .select { |allocation| !allocation.non_employee_check.voided? }
    prepared = money(allocations.sum { |allocation| allocation.amount.to_d })
    paid = money(allocations.select { |allocation| allocation.non_employee_check.paid_at.present? }
      .sum { |allocation| allocation.amount.to_d })
    return if calculated.zero? && prepared.zero? && paid.zero?

    outstanding = money(calculated - paid)
    unreserved = money(calculated - prepared)
    due_date = due_date_record&.due_date

    allocations_by_entry = allocations.group_by(&:payroll_liability_entry_id)
    {
      key: "#{pay_period_id}:#{authority}",
      pay_period_id:,
      authority:,
      liability_date: entries.map { |entry| entry.payroll_liability_posting.liability_date }.max,
      period_start: period.start_date,
      period_end: period.end_date,
      pay_date: period.pay_date,
      due_date:,
      calculated_amount: calculated.to_f,
      prepared_amount: prepared.to_f,
      paid_amount: paid.to_f,
      outstanding_amount: outstanding.to_f,
      unreserved_amount: unreserved.to_f,
      status: status_for(outstanding:, unreserved:, paid:, prepared:, due_date:, as_of:),
      entry_ids: entries.map(&:id),
      # The payments prepared or paid against it (not voided), each opening
      # its row on the Payments tab.
      payments: allocations.group_by(&:non_employee_check).map do |payment, payment_allocations|
        {
          id: payment.id,
          payable_to: payment.payable_to,
          check_number: payment.check_number,
          payment_method: payment.payment_method,
          payment_date: payment.payment_date,
          paid_at: payment.paid_at,
          status: @payment_statuses.fetch(payment.id, "draft"),
          amount: money(payment_allocations.sum { |allocation| allocation.amount.to_d }).to_f
        }
      end.sort_by { |row| [ row[:payment_date].to_s, row[:id] ] },
      categories: entries.group_by(&:category).map do |category, category_entries|
        category_allocations = category_entries.flat_map { |entry| allocations_by_entry.fetch(entry.id, []) }
        amount = money(category_entries.sum { |entry| entry.amount.to_d })
        {
          category:, amount: amount.to_f,
          outstanding_amount: money(amount - category_allocations.select { |allocation| allocation.non_employee_check.paid_at.present? }.sum(&:amount)).to_f,
          unreserved_amount: money(amount - category_allocations.sum(&:amount)).to_f
        }
      end.reject { |row| row[:amount].zero? }.sort_by { |row| row[:category] }
    }
  end

  def status_for(outstanding:, unreserved:, paid:, prepared:, due_date:, as_of: PayrollBusinessClock.today)
    return "credit" if outstanding.negative?
    return "paid" if outstanding.zero?
    return "overdue" if due_date.present? && due_date < as_of
    return "partially_paid" if paid.positive?
    return "prepared" if unreserved <= 0
    return "partially_prepared" if prepared.positive?

    "unpaid"
  end

  def totals(obligations)
    calculated = money(obligations.sum { |row| row[:calculated_amount].to_d })
    prepared = money(obligations.sum { |row| row[:prepared_amount].to_d })
    paid = money(obligations.sum { |row| row[:paid_amount].to_d })
    {
      calculated_amount: calculated.to_f,
      prepared_amount: prepared.to_f,
      paid_amount: paid.to_f,
      outstanding_amount: money(calculated - paid).to_f,
      unreserved_amount: money(calculated - prepared).to_f,
      overdue_count: obligations.count { |row| row[:status] == "overdue" }
    }
  end

  def payment_json(payment)
    {
      id: payment.id,
      payable_to: payment.payable_to,
      amount: payment.amount.to_f,
      payment_method: payment.payment_method,
      payment_date: payment.payment_date,
      confirmation_number: payment.confirmation_number,
      check_number: payment.check_number,
      status: payment.check_status,
      printed_at: payment.printed_at,
      prepared_at: payment.prepared_at,
      paid_at: payment.paid_at,
      paid_by_name: payment.paid_by&.name,
      created_by_name: payment.created_by&.name,
      voided: payment.voided?,
      void_reason: payment.void_reason,
      has_remittance_proof: payment.remittance_settlement_applications.any? { |application| application.state == "active" },
      allocated_amount: payment.payroll_liability_check_allocations.sum { |allocation| allocation.amount.to_d }.round(2).to_f
    }
  end

  def money(value)
    value.to_d.round(2)
  end
end
