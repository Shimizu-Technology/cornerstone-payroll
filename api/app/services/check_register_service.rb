# frozen_string_literal: true

class CheckRegisterService
  STATUSES = (CheckReconciliationStatus::STATUSES + %w[not_reconcilable]).freeze

  SOURCES = %w[payroll_item non_employee_check].freeze
  MAX_PER_PAGE = 100

  # q: payee or check number. source: payroll_item (paychecks) or
  # non_employee_check (other payments). page/per_page: one page of the
  # filtered rows; the summary and pagination always describe every row the
  # filters match. Without page, every row (the CSV export).
  def initialize(company:, from:, to:, status: nil, q: nil, source: nil, page: nil, per_page: nil)
    @company = company
    @from = Date.iso8601(from.to_s)
    @to = Date.iso8601(to.to_s)
    @status = status.to_s.presence
    @query = q.to_s.strip.downcase.presence
    @source = source.to_s.presence
    @page = whole_number(page, "page")
    @per_page = (whole_number(per_page, "per_page") || 25).clamp(1, MAX_PER_PAGE)
    raise ReportValidationError, "Check source is invalid" if @source && !SOURCES.include?(@source)
    raise ReportValidationError, "End date must be on or after start date" if @to < @from
    if @status && !STATUSES.include?(@status)
      raise ReportValidationError, "Check status is invalid"
    end
  rescue Date::Error
    raise ReportValidationError, "Use valid start and end dates"
  end

  def call
    rows = (source == "non_employee_check" ? [] : employee_rows) + (source == "payroll_item" ? [] : non_employee_rows)
    rows.select! { |row| row[:status] == status } if status
    rows.select! { |row| matches_query?(row) } if query
    # Newest first: latest register date, then the highest check number.
    rows.sort_by! { |row| [ row[:register_date], (row.dig(:number_release, :number) || row[:check_number]).to_i, row[:source_type], row[:source_id] ] }
    rows.reverse!

    total_pages = [ (rows.size.to_f / per_page).ceil, 1 ].max
    {
      from: from,
      to: to,
      rows: page ? with_payment_holds(rows.slice((page - 1) * per_page, per_page) || []) : rows,
      summary: summary(rows),
      pagination: page && { page:, per_page:, total_count: rows.size, total_pages:, next_page: (page + 1 if page < total_pages) }
    }.compact
  end

  private

  attr_reader :company, :from, :to, :status, :query, :source, :page, :per_page

  def matches_query?(row)
    term = query.delete_prefix("#")
    return true if row[:payee].to_s.downcase.include?(term)

    numbers = [ row[:check_number], row.dig(:number_release, :number), *row[:previous_check_numbers] ].compact.map(&:to_s)
    numbers.any? { |number| number.include?(term) || (term.match?(/\A\d+\z/) && number.sub(/\A0+(?=\d)/, "") == term.sub(/\A0+(?=\d)/, "")) }
  end

  # With the payment hold rule on, a check not handed out yet says its
  # payroll is on hold (payment_hold_code), so the page doesn't tell someone
  # to print what can't print. With it off, no row carries the field. Only
  # the page on screen is checked, once per payroll.
  def with_payment_holds(rows)
    return rows unless PayrollSourceFreshness.rule_on?

    waiting = rows.select { |row| row[:pay_period_id] && row[:issue_state] != "issued" && row[:status].in?(%w[unprepared prepared]) }
    holds = PayPeriod.where(company_id: company.id, id: waiting.pluck(:pay_period_id).uniq).to_h do |period|
      [ period.id, PayrollSourceFreshness.release_hold(period)&.fetch(:code) ]
    end
    waiting.each { |row| row[:payment_hold_code] = holds[row[:pay_period_id]] if holds[row[:pay_period_id]] }
    rows
  end

  def whole_number(value, name)
    return if value.blank?

    number = Integer(value.to_s, exception: false)
    raise ReportValidationError, "#{name} must be a positive whole number" unless number&.positive? && number < 2**31

    number
  end

  def employee_rows
    scope = PayrollItem.where(company_id: company.id)
    items = CheckNumberReleaseHistory.with_check_history(scope)
      .joins(:pay_period)
      .where(pay_periods: { pay_date: from..to })
      .includes(:employee, :pay_period, { check_events: :user }, { check_reconciliation_events: :recorded_by })
      .to_a
    histories = CheckNumberReleaseHistory.for_items(items, company_id: company.id)
    rows = items.filter_map do |item|
      history = histories[item.id]
      next if item.check_number.in?([ nil, "" ]) && !history

      row = build_employee_row(item)
      if row && history
        row[:previous_check_numbers].delete(history[:number])
        row.merge!(number_release: history, status: "voided", reconciliation_status: "reconciled")
      end
      row
    end
    status.nil? || status == "unprepared" ? mark_recorded_exposure(rows, items) : rows
  end

  # An unprepared paycheck whose number was printed or saved for printing
  # before may have paper somewhere, so the page never calls it unprinted.
  def mark_recorded_exposure(rows, items)
    unprepared = rows.select { |row| row[:status] == "unprepared" }
    return rows if unprepared.empty?

    checks = items.index_by(&:id).slice(*unprepared.pluck(:source_id))
    packaged_numbers = CheckExposureHistory.packaged_numbers(company_id: company.id, checks: checks.values)
    unprepared.each do |row|
      row[:check_exposure_recorded] = CheckExposureHistory.paycheck_recorded?(checks.fetch(row[:source_id]), packaged_numbers:)
    end
    rows
  end

  def non_employee_rows
    NonEmployeeCheck
      .where(company_id: company.id, payment_method: "check")
      .without_externally_paid_remittances
      .where.not(id: NonEmployeeCheckSupersession.select(:non_employee_check_id))
      .where("NULLIF(btrim(check_number), '') IS NOT NULL OR id IN (?)",
        CheckCatchUp.current.where(company_id: company.id).select(:non_employee_check_id))
      .where(<<~SQL.squish, from, to)
        COALESCE(
          payment_date,
          (created_at AT TIME ZONE 'UTC' AT TIME ZONE 'Pacific/Guam')::date
        ) BETWEEN ? AND ?
      SQL
      .includes(:pay_period, :paid_by, :current_catch_up, { check_reconciliation_events: :recorded_by })
      .map { |check| build_non_employee_row(check) }
  end

  def build_employee_row(item)
    return if item.net_pay.to_d <= 0

    issued_event = item.check_events
      .select { |event| event.event_type == "delivered" && event.check_number == item.check_number }
      .max_by { |event| [ event.created_at, event.id ] }
    build_row(
      source: item,
      source_type: "payroll_item",
      payee: item.employee.legal_name,
      amount: item.net_pay,
      register_date: item.pay_period.pay_date,
      planned_on: item.pay_period.pay_date,
      printed_on: (printed_at = printed_at_for_current_number(item)) && PayrollBusinessClock.date_for(printed_at),
      issued_on: issued_event&.effective_on,
      issued_by: issued_event&.user&.name,
      issuance_method: issued_event&.evidence_type,
      issuance_reference: issued_event&.evidence_reference,
      previous_check_numbers: item.check_events.reject { |event| event.event_type == "number_released" }.map(&:check_number).compact.uniq - [ item.check_number ]
    ).merge(committed_payroll: item.pay_period.committed?)
  end

  # When this paycheck was printed under its current number. A correction can
  # renumber a printed, unissued paycheck to match the stock, and
  # check_printed_at stays from the old number; only a print event recorded
  # for the current number makes the register say Printed. A paycheck with no
  # print events at all (recorded before they existed) keeps check_printed_at
  # only while its history shows no other number: once it was renumbered (a
  # check event, such as the correction's "renumbered" event, recorded a
  # different number), that timestamp belongs to an earlier number.
  def printed_at_for_current_number(item)
    prints = item.check_events.select { |event| event.event_type == "printed" }
    return (item.check_printed_at unless renumbered?(item)) if prints.empty?

    current = prints.select { |event| event.check_number.to_s == item.check_number.to_s }
    return if current.empty?
    # Every print was of this number, so check_printed_at is its first print
    # (unless it was set under an earlier, unevented number).
    return item.check_printed_at if current.size == prints.size && !renumbered?(item)

    current.map(&:created_at).min
  end

  def renumbered?(item)
    item.check_events.any? do |event|
      event.event_type == "renumbered" || (event.check_number.present? && event.check_number.to_s != item.check_number.to_s)
    end
  end

  # A non-paycheck payment is issued when it is marked paid; until then its
  # payment date is only the planned date, so it shows as planned (or
  # printed, once printed), never as issued.
  def build_non_employee_row(check)
    paid = check.paid_at.present?
    build_row(
      source: check,
      source_type: "non_employee_check",
      payee: check.payable_to,
      amount: check.amount,
      register_date: check.payment_date || check.pay_period&.pay_date || PayrollBusinessClock.date_for(check.created_at),
      planned_on: check.payment_date || check.pay_period&.pay_date || PayrollBusinessClock.date_for(check.created_at),
      printed_on: check.printed_at && PayrollBusinessClock.date_for(check.printed_at),
      issued_on: paid ? check.payment_date : nil,
      issued_by: check.paid_by&.name,
      issuance_method: check.caught_up? ? "catch_up" : "payment_confirmation",
      issuance_reference: paid ? check.confirmation_number : nil,
      previous_check_numbers: [],
      issued_outside_app: check.issued_outside_app?,
      check_type: check.check_type
    )
  end

  def build_row(source:, source_type:, payee:, amount:, register_date:, planned_on:, printed_on:, issued_on:, issued_by:, issuance_method:, issuance_reference:, previous_check_numbers:, issued_outside_app: false, check_type: nil)
    reconciliation_event = source.check_reconciliation_events
      .select { |event| event.check_number == source.check_number }
      .max_by { |event| [ event.created_at, event.id ] }
    payment_status = CheckReconciliationStatus.for(source)
    payment_status = "not_reconcilable" if source.check_number.blank? && payment_status != "voided"

    {
      source_type: source_type,
      source_id: source.id,
      # The other payment's type (grt, vendor, ...), so the register can say
      # "GRT" rather than "Other payment"; nil for a paycheck.
      check_type: check_type,
      pay_period_id: source.pay_period_id,
      check_number: source.check_number,
      previous_check_numbers: previous_check_numbers,
      payee: payee,
      amount: amount.to_d.round(2),
      register_date: register_date,
      status: payment_status,
      reconciliation_status: reconciliation_status(payment_status),
      **issue_state(issued_on, printed_on, planned_on),
      issued_on: issued_on,
      issued_by: issued_by,
      issuance_method: issuance_method,
      issuance_reference: issuance_reference,
      # Recorded as paid through Catch up past payments, never printed here.
      issued_outside_app: issued_outside_app,
      latest_reconciliation_event: reconciliation_event && event_payload(reconciliation_event)
    }
  end

  # "Issued <date>" only once the check is issued; before that "Printed
  # <date>" for a printed check, else "Planned <date>".
  def issue_state(issued_on, printed_on, planned_on)
    if issued_on then { issue_state: "issued", issue_state_on: issued_on }
    elsif printed_on then { issue_state: "printed", issue_state_on: printed_on }
    else { issue_state: "planned", issue_state_on: planned_on }
    end
  end

  def event_payload(event)
    {
      id: event.id,
      event_type: event.event_type,
      effective_on: event.effective_on,
      evidence_type: event.evidence_type,
      evidence_reference: event.evidence_reference,
      reason: event.reason,
      recorded_by: event.recorded_by.name,
      created_at: event.created_at
    }
  end

  def reconciliation_status(payment_status)
    return "not_reconcilable" if payment_status == "not_reconcilable"
    return "reconciled" if payment_status.in?(%w[cleared voided])
    return "action_required" if payment_status == "replacement_required"

    "outstanding"
  end

  def summary(rows)
    statuses = rows.group_by { |row| row[:status] }
    {
      count: rows.size,
      amount: rows.sum { |row| row[:amount] },
      # The total the page shows: every check except voided ones, so a
      # voided check and the check that replaced it are not both counted.
      # Planned, printed, issued and needs-replacement checks are included.
      active_amount: rows.reject { |row| row[:status] == "voided" }.sum { |row| row[:amount] },
      voided_count: rows.count { |row| row[:status] == "voided" },
      # Cleared checks only: a voided check is settled for reconciliation,
      # but it never cleared the bank, and voided_count already counts it.
      reconciled_count: rows.count { |row| row[:status] == "cleared" },
      outstanding_count: rows.count { |row| row[:reconciliation_status] == "outstanding" },
      action_required_count: rows.count { |row| row[:reconciliation_status] == "action_required" },
      by_status: STATUSES.to_h do |key|
        values = statuses.fetch(key, [])
        [ key, { count: values.size, amount: values.sum { |row| row[:amount] } } ]
      end
    }
  end
end
