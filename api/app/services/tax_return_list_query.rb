# frozen_string_literal: true

# The Tax returns list, its filters and the Tax Home counts, all in SQL so
# the staff screens stay correct and fast past 1,000 returns. Call it inside
# the Tax staff scope (RLS limits every query to the organization's rows).
#
# What "open", "in review" and "ready for pickup" mean matches the web app:
#
# - open: no stage yet, or a stage that isn't terminal.
# - in review: a stage whose slug or platform_default_key is in_review, or
#   named "In Review".
# - ready for pickup: a stage whose slug, platform_default_key or
#   portal_action_kind is ready_for_pickup, or named "Ready for Pickup".
# - late: open, with a due date before today in Guam.
# - due soon: open, due from today through the next 7 days in Guam.
# - unpaid: a balance due (final fee minus payments) and the fee not waived.
#
# Stage kinds are resolved to stage IDs first (an organization has at most
# 100 stages), so every filter is a plain indexed condition on tax_returns.
class TaxReturnListQuery
  class InvalidFilter < StandardError
    attr_reader :key

    def initialize(key)
      @key = key.to_s
      super("Unknown #{key} filter")
    end
  end

  TIME_ZONE = "Pacific/Guam"
  DUE_SOON_DAYS = 7
  ENUM_FILTERS = {
    return_type: TaxReturn::RETURN_TYPES, jurisdiction: TaxReturn::JURISDICTIONS, priority: TaxReturn::PRIORITIES,
    filing_status: TaxReturn::FILING_STATUSES, signature_status: TaxReturn::SIGNATURE_STATUSES,
    payment_status: TaxReturn::PAYMENT_STATUSES, notice_category: TaxReturn::NOTICE_CATEGORIES
  }.freeze
  # "none" finds returns with nobody in that role.
  PERSON_FILTERS = %i[assigned_to_id reviewed_by_id].freeze
  ID_FILTERS = %i[tax_client_id tax_workflow_stage_id].freeze
  STATES = %w[open finished all].freeze
  DUE_FILTERS = %w[late week].freeze
  QUICK_FILTERS = %w[in_review ready_for_pickup].freeze
  FILTER_KEYS = (ENUM_FILTERS.keys + PERSON_FILTERS + ID_FILTERS + %i[tax_year state due balance quick review]).freeze

  # The fee after line items and discount, never below zero, as stored. The
  # tax_returns_fee_line_items_check constraint keeps every amount_cents a
  # whole, non-negative number.
  FINAL_FEE_SQL = <<~SQL.squish.freeze
    GREATEST(tax_returns.base_fee_cents + COALESCE((SELECT SUM((item ->> 'amount_cents')::numeric)
      FROM jsonb_array_elements(tax_returns.fee_line_items) AS item), 0) - tax_returns.discount_amount_cents, 0)
  SQL
  UNPAID_SQL = "(tax_returns.payment_status <> 'waived' AND #{FINAL_FEE_SQL} > tax_returns.amount_paid_cents)".freeze

  def self.guam_today
    Time.current.in_time_zone(TIME_ZONE).to_date
  end

  attr_reader :organization, :user_id, :today

  def initialize(organization:, user_id:, today: self.class.guam_today)
    @organization = organization
    @user_id = user_id
    @today = today
  end

  def base
    TaxReturn.for_organization(organization)
  end

  # The filtered scope for params (an ActionController::Parameters or Hash).
  # Raises InvalidFilter for a value the list doesn't offer.
  def filtered(params)
    params = params.respond_to?(:to_unsafe_h) ? params.to_unsafe_h : params.to_h
    params = params.with_indifferent_access
    scope = base.search(params[:q])
    ENUM_FILTERS.each do |key, allowed|
      value = params[key].presence
      next unless value
      raise InvalidFilter, key unless allowed.include?(value)

      scope = scope.where(key => value)
    end
    PERSON_FILTERS.each do |key|
      value = params[key].presence
      next unless value

      scope = value.to_s == "none" ? scope.where(key => nil) : scope.where(key => record_id!(key, value))
    end
    ID_FILTERS.each do |key|
      scope = scope.where(key => record_id!(key, params[key])) if params[key].present?
    end
    if params[:tax_year].present?
      year = Integer(params[:tax_year].to_s, 10, exception: false)
      raise InvalidFilter, :tax_year unless year&.between?(1990, 2100)

      scope = scope.where(tax_year: year)
    end
    scope = apply_choice(scope, params, :state, STATES) { |value, current| state(current, value) }
    scope = apply_choice(scope, params, :due, DUE_FILTERS) { |value, current| value == "late" ? late(current) : due_soon(current) }
    scope = apply_choice(scope, params, :quick, QUICK_FILTERS) { |value, current| current.where(tax_workflow_stage_id: stage_ids(value)) }
    scope = apply_choice(scope, params, :balance, %w[unpaid]) { |_value, current| unpaid(current) }
    scope = apply_choice(scope, params, :review, %w[me]) { |_value, current| waiting_for_my_review(current) }
    scope
  end

  # Late returns come oldest due date first; everything else newest first.
  def ordered(scope, params)
    params = params.respond_to?(:to_unsafe_h) ? params.to_unsafe_h : params.to_h
    return scope.ordered unless params.with_indifferent_access[:due].to_s == "late"

    scope.order(due_on: :asc, id: :asc)
  end

  def applied_filters(params)
    FILTER_KEYS.select { |key| params[key].present? }.map(&:to_s)
  end

  # Every Tax Home count in two queries: one row of FILTER counts and one
  # GROUP BY stage.
  def counts
    terminal = stage_ids(:terminal)
    open_sql = open_condition(terminal)
    late_sql = "(#{open_sql} AND tax_returns.due_on < :today)"
    due_soon_sql = "(#{open_sql} AND tax_returns.due_on BETWEEN :today AND :soon)"
    in_review_sql = "(#{open_sql} AND #{in_list('tax_returns.tax_workflow_stage_id', stage_ids('in_review'))})"
    pickup_sql = "(#{open_sql} AND #{in_list('tax_returns.tax_workflow_stage_id', stage_ids('ready_for_pickup'))})"
    columns = {
      total: "TRUE", open: open_sql, finished: "NOT #{open_sql}", late: late_sql, due_soon: due_soon_sql,
      in_review: in_review_sql, ready_for_pickup: pickup_sql, unpaid: UNPAID_SQL,
      mine: "(#{open_sql} AND tax_returns.assigned_to_id = :user_id)",
      waiting_for_my_review: "(#{in_review_sql} AND tax_returns.reviewed_by_id = :user_id)"
    }
    select = columns.map { |name, condition| "COUNT(*) FILTER (WHERE #{condition}) AS #{name}" }.join(", ")
    sql = ActiveRecord::Base.sanitize_sql_array([ select, { today: today, soon: today + DUE_SOON_DAYS, user_id: user_id.to_i } ])
    row = base.unscope(:order).select(Arel.sql(sql)).take
    values = columns.keys.index_with { |name| row[name].to_i }
    by_stage = base.group(:tax_workflow_stage_id).count.map { |stage_id, count| { stage_id: stage_id, count: count } }
    values.merge(by_stage: by_stage.sort_by { |entry| entry[:stage_id] || 0 })
  end

  def state(scope, value)
    terminal = stage_ids(:terminal)
    case value
    when "open" then scope.where(Arel.sql(open_condition(terminal)))
    when "finished" then scope.where(tax_workflow_stage_id: terminal)
    else scope
    end
  end

  def late(scope)
    state(scope, "open").where(due_on: ...today)
  end

  def due_soon(scope)
    state(scope, "open").where(due_on: today..(today + DUE_SOON_DAYS))
  end

  def unpaid(scope)
    scope.where(Arel.sql(UNPAID_SQL))
  end

  def waiting_for_my_review(scope)
    state(scope, "open").where(tax_workflow_stage_id: stage_ids("in_review"), reviewed_by_id: user_id.to_i)
  end

  # The organization's stage IDs of one kind: :terminal, "in_review" or
  # "ready_for_pickup". Read once per query object.
  def stage_ids(kind)
    @stage_ids ||= begin
      stages = TaxWorkflowStage.for_organization(organization)
        .pluck(:id, :slug, :platform_default_key, :portal_action_kind, :name, :is_terminal)
      {
        terminal: stages.select(&:last).map(&:first),
        "in_review" => stages.select { |_id, slug, key, _kind, name, _t| [ slug, key ].include?("in_review") || named?(name, "in review") }.map(&:first),
        "ready_for_pickup" => stages.select do |_id, slug, key, action, name, _t|
          [ slug, key, action ].include?("ready_for_pickup") || named?(name, "ready for pickup")
        end.map(&:first)
      }
    end
    @stage_ids.fetch(kind.is_a?(Symbol) ? kind : kind.to_s)
  end

  private

  def named?(name, wanted)
    name.to_s.strip.downcase == wanted
  end

  def open_condition(terminal_ids)
    return "TRUE" if terminal_ids.empty?

    "(tax_returns.tax_workflow_stage_id IS NULL OR #{in_list('tax_returns.tax_workflow_stage_id', terminal_ids, negate: true)})"
  end

  # IDs are integers read from the database, so they're safe to inline.
  def in_list(column, ids, negate: false)
    return (negate ? "TRUE" : "FALSE") if ids.empty?

    "#{column} #{negate ? 'NOT IN' : 'IN'} (#{ids.map { |id| Integer(id) }.join(', ')})"
  end

  def apply_choice(scope, params, key, allowed)
    value = params[key].presence
    return scope unless value
    raise InvalidFilter, key unless allowed.include?(value.to_s)

    yield value.to_s, scope
  end

  def record_id!(key, value)
    id = value.to_s
    raise InvalidFilter, key unless id.match?(TenantScope::POSITIVE_ID) && id.to_i <= 2**63 - 1

    id.to_i
  end
end
