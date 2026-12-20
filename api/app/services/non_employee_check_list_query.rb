# frozen_string_literal: true

# The Payments list on Checks & payments: one company's payments, filtered,
# searched and paged on the server, with the count and total of the whole
# filtered set (never just one page). Its CSV export reads the same set.
#
# Status is the page's one vocabulary, worked out in SQL from the states the
# app already stores, so a filter and a page agree:
#   superseded  linked to the payroll check it duplicated
#   voided
#   cleared     latest reconciliation evidence for its current number
#   replacement_needed
#   paid        marked paid (a catch-up check is "paid", flagged issued_outside_app)
#   printed
#   prepared    in a current check package, not printed yet
#   draft       saved, not prepared, printed or paid (with or without a number)
class NonEmployeeCheckListQuery
  STATUSES = %w[draft prepared printed paid cleared replacement_needed superseded voided].freeze
  DEFAULT_PER_PAGE = 25
  MAX_PER_PAGE = 100
  SEARCH_COLUMNS = %i[payable_to check_number memo description reference_number confirmation_number].freeze

  TYPE_LABELS = {
    "contractor" => "Contractor",
    "tax_deposit" => "FIT / Tax Deposit",
    "grt" => "GRT",
    "estimated_tax" => "Estimated Tax",
    "w1_balance" => "W-1 Balance",
    "swica" => "SWICA",
    "child_support" => "Child Support",
    "garnishment" => "Garnishment",
    "vendor" => "Vendor",
    "reimbursement" => "Reimbursement",
    "other" => "Other"
  }.freeze

  # Latest reconciliation evidence recorded for the check's current number,
  # the same event CheckReconciliationStatus reads.
  LATEST_EVENT_SQL = <<~SQL.squish
    (SELECT events.event_type FROM check_reconciliation_events events
      WHERE events.non_employee_check_id = non_employee_checks.id
        AND events.check_number IS NOT DISTINCT FROM non_employee_checks.check_number
      ORDER BY events.created_at DESC, events.id DESC LIMIT 1)
  SQL

  STATUS_SQL = <<~SQL.squish
    CASE
      WHEN EXISTS (SELECT 1 FROM non_employee_check_supersessions supersessions
        WHERE supersessions.non_employee_check_id = non_employee_checks.id) THEN 'superseded'
      WHEN non_employee_checks.voided THEN 'voided'
      WHEN #{LATEST_EVENT_SQL} = 'cleared' THEN 'cleared'
      WHEN #{LATEST_EVENT_SQL} = 'replacement_required' THEN 'replacement_needed'
      WHEN non_employee_checks.paid_at IS NOT NULL THEN 'paid'
      WHEN non_employee_checks.printed_at IS NOT NULL THEN 'printed'
      WHEN non_employee_checks.prepared_at IS NOT NULL
        AND non_employee_checks.prepared_source_updated_at = non_employee_checks.updated_at THEN 'prepared'
      ELSE 'draft'
    END
  SQL

  ACTIVE_SQL = <<~SQL.squish
    NOT non_employee_checks.voided AND NOT EXISTS (SELECT 1 FROM non_employee_check_supersessions supersessions
      WHERE supersessions.non_employee_check_id = non_employee_checks.id)
  SQL

  # The payment's date for filtering and ordering: its payment date, or the
  # Guam calendar day it was saved on, the same rule as the check register and
  # NonEmployeeCheck#effective_payment_date. created_at is stored in UTC, so a
  # plain DATE(created_at) would put a payment saved before 10 AM in Guam on
  # the previous day.
  LIST_DATE_SQL = <<~SQL.squish
    COALESCE(non_employee_checks.payment_date,
      (non_employee_checks.created_at AT TIME ZONE 'UTC' AT TIME ZONE '#{PayrollBusinessClock::TIME_ZONE}')::date)
  SQL

  attr_reader :page, :per_page

  def initialize(company_id:, params:)
    @company_id = company_id
    @params = params
    @page = positive_integer(params[:page], name: "page") || 1
    @per_page = (positive_integer(params[:per_page], name: "per_page") || DEFAULT_PER_PAGE).clamp(1, MAX_PER_PAGE)
  end

  def paginated?
    @params[:page].present?
  end

  # The filtered set, newest first. Every row carries list_status.
  def scope
    @scope ||= begin
      checks = NonEmployeeCheck.where(company_id: @company_id)
      checks = checks.where(pay_period_id: @params[:pay_period_id]) if @params[:pay_period_id].present?
      checks = checks.standalone if @params[:standalone] == "true"
      checks = checks.where(check_type: @params[:check_type]) if @params[:check_type].present?
      checks = checks.where(payment_period_type: @params[:payment_period_type]) if @params[:payment_period_type].present?
      checks = checks.where(tax_year: @params[:tax_year]) if @params[:tax_year].present?
      checks = checks.where(tax_quarter: @params[:tax_quarter]) if @params[:tax_quarter].present?
      checks = checks.where(tax_month: @params[:tax_month]) if @params[:tax_month].present?
      checks = checks.where("#{LIST_DATE_SQL} >= ?", date_param(:from)) if @params[:from].present?
      checks = checks.where("#{LIST_DATE_SQL} <= ?", date_param(:to)) if @params[:to].present?
      checks = checks.active if @params[:active] == "true"
      checks = checks.where(issued_outside_app: true) if @params[:issued_outside_app] == "true"
      checks = filter_status(checks)
      checks = search(checks)
      checks.order(Arel.sql("#{LIST_DATE_SQL} DESC"),
        created_at: :desc, id: :desc)
    end
  end

  def page_scope
    paginated? ? scope.limit(per_page).offset((page - 1) * per_page) : scope
  end

  # Count and total of the whole filtered set. The amount counts only active
  # payments (voided and linked duplicates are listed, not counted).
  def summary
    count, active_count, active_amount = scope.unscope(:order).pick(
      Arel.sql("COUNT(*)"),
      Arel.sql("COUNT(*) FILTER (WHERE #{ACTIVE_SQL})"),
      Arel.sql("COALESCE(SUM(non_employee_checks.amount) FILTER (WHERE #{ACTIVE_SQL}), 0)")
    )
    { count: count.to_i, active_count: active_count.to_i, active_amount: active_amount.to_d.round(2).to_f }
  end

  def pagination(total_count)
    total_pages = [ (total_count.to_f / per_page).ceil, 1 ].max
    { page:, per_page:, total_count:, total_pages:, next_page: (page + 1 if page < total_pages) }
  end

  # list_status for each id, read in one query.
  # Scoped to the company as well as the ids, so a stray id from another
  # client never reads back.
  def self.statuses_for(ids, company_id:)
    return {} if ids.empty?

    NonEmployeeCheck.where(company_id:, id: ids).pluck(:id, Arel.sql(STATUS_SQL)).to_h
  end

  private

  def filter_status(checks)
    status = @params[:status].to_s.presence
    return checks unless status
    raise ArgumentError, "status must be one of #{STATUSES.join(', ')}" unless STATUSES.include?(status)

    checks.where("(#{STATUS_SQL}) = ?", status)
  end

  # Payee, check number, memo, description, reference, confirmation or type.
  def search(checks)
    term = @params[:q].to_s.strip
    return checks if term.empty?

    like = "%#{ActiveRecord::Base.sanitize_sql_like(term.downcase)}%"
    types = TYPE_LABELS.select { |type, label| label.downcase.include?(term.downcase) || type.include?(term.downcase) }.keys
    # Built with Arel, so no SQL string is assembled: LOWER(COALESCE(col, '')) LIKE :like.
    table = NonEmployeeCheck.arel_table
    condition = SEARCH_COLUMNS.map { |column| lowered(table[column]).matches(like, nil, true) }.reduce(:or)
    condition = condition.or(table[:check_type].in(types)) if types.any?
    # A number typed without its leading zeros (3145) finds #03145.
    digits = term.delete_prefix("#")
    if digits.match?(/\A\d+\z/)
      trimmed = Arel::Nodes::NamedFunction.new("LTRIM", [ table[:check_number], Arel::Nodes.build_quoted("0") ])
      condition = condition.or(trimmed.eq(digits.sub(/\A0+(?=\d)/, "")))
    end
    checks.where(condition)
  end

  def lowered(attribute)
    Arel::Nodes::NamedFunction.new("LOWER", [ Arel::Nodes::NamedFunction.new("COALESCE", [ attribute, Arel::Nodes.build_quoted("") ]) ])
  end

  def date_param(name)
    Date.iso8601(@params[name])
  rescue ArgumentError
    raise ArgumentError, "#{name} must be an ISO-8601 date"
  end

  def positive_integer(value, name:)
    return if value.blank?

    number = Integer(value.to_s, exception: false)
    raise ArgumentError, "#{name} must be a positive whole number" unless number&.positive? && number < 2**31

    number
  end
end
