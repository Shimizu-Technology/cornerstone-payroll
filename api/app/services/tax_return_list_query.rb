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
# - late: open, still to be filed (TaxReturn#late?), with a due date before
#   today in Guam. A return that is already filed is never late.
# - due soon: open, still to be filed, due from today through the next 7 days
#   in Guam (three weeks: the next 21; month: the next 30).
# - waiting for my review: in the stage returns are reviewed in, with this
#   person as the reviewer and nobody's approval yet.
# - unpaid: the client still owes something on the return's bill, its linked
#   invoice included (TaxReturns::BillSql).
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
  THREE_WEEKS_DAYS = 21
  MONTH_DAYS = 30
  ENUM_FILTERS = {
    return_type: TaxReturn::RETURN_TYPES, jurisdiction: TaxReturn::JURISDICTIONS, priority: TaxReturn::PRIORITIES,
    filing_status: TaxReturn::FILING_STATUSES, signature_status: TaxReturn::SIGNATURE_STATUSES,
    payment_status: TaxReturn::PAYMENT_STATUSES, notice_category: TaxReturn::NOTICE_CATEGORIES
  }.freeze
  # "none" finds returns with nobody in that role.
  PERSON_FILTERS = %i[assigned_to_id reviewed_by_id].freeze
  ID_FILTERS = %i[tax_client_id tax_workflow_stage_id].freeze
  STATES = %w[open finished all].freeze
  DUE_FILTERS = { "late" => :late, "week" => :due_soon, "three_weeks" => :due_three_weeks, "month" => :due_thirty_days }.freeze
  QUICK_FILTERS = %w[in_review ready_for_pickup].freeze
  FILTER_KEYS = (ENUM_FILTERS.keys + PERSON_FILTERS + ID_FILTERS + %i[tax_year state due balance quick review]).freeze

  # The chips above the list: what each one replaces when it is picked.
  CHIP_KEYS = %i[due assigned_to_id review balance tax_workflow_stage_id quick state].freeze
  STAGE_CHIP_KEYS = %i[tax_workflow_stage_id quick state].freeze
  # due_three_weeks is for a page opened before the chip became 30 days.
  CHIPS = { open: :open, late: :late, due_thirty_days: :due_thirty_days, due_three_weeks: :due_three_weeks, mine: :mine,
            to_review: :waiting_for_my_review, nobody: :nobody, unpaid: :unpaid, finished: :finished }.freeze

  UNPAID_SQL = "(#{TaxReturns::BillSql::BALANCE_CENTS} > 0)".freeze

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

      # The status each row shows is its bill's, which an invoice can change.
      scope = key == :payment_status ? scope.where("#{TaxReturns::BillSql::PAYMENT_STATUS} = ?", value) : scope.where(key => value)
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
    scope = apply_choice(scope, params, :due, DUE_FILTERS.keys) { |value, current| only(current, DUE_FILTERS.fetch(value)) }
    scope = apply_choice(scope, params, :quick, QUICK_FILTERS) { |value, current| current.where(tax_workflow_stage_id: stage_ids(value)) }
    scope = apply_choice(scope, params, :balance, %w[unpaid]) { |_value, current| unpaid(current) }
    scope = apply_choice(scope, params, :review, %w[me]) { |_value, current| waiting_for_my_review(current) }
    scope
  end

  # Open returns come in the order they need work: late first, then by due
  # date, with no date last. Everything else is newest first.
  def ordered(scope, params)
    params = params.respond_to?(:to_unsafe_h) ? params.to_unsafe_h : params.to_h
    params = params.with_indifferent_access
    return scope.ordered unless params[:due].present? || params[:state].to_s == "open"

    late_first = Arel::Nodes::Case.new.when(Arel.sql(condition(:late))).then(0).else(1)
    scope.order(late_first, Arel.sql("tax_returns.due_on ASC NULLS LAST, tax_returns.id ASC"))
  end

  # What each chip above the list would show. Every count is the total of the
  # list that chip opens: the other filters in params stay, and a stage chip
  # narrows the chip already picked. open_only: the Board has no finished
  # returns, so its "Owes us" counts only open ones.
  def chip_counts(params, open_only: false)
    params = params.respond_to?(:to_unsafe_h) ? params.to_unsafe_h : params.to_h
    params = params.with_indifferent_access
    chips = open_only ? CHIPS.merge(unpaid: :open_unpaid) : CHIPS
    counts = count_each(filtered(params.except(*CHIP_KEYS)), chips)
    by_stage = filtered(params.except(*STAGE_CHIP_KEYS)).group(:tax_workflow_stage_id).count
    counts.merge(by_stage: stage_rows(by_stage))
  end

  def applied_filters(params)
    FILTER_KEYS.select { |key| params[key].present? }.map(&:to_s)
  end

  # Every Tax Home count in two queries: one row of FILTER counts and one
  # GROUP BY stage.
  def counts
    count_each(base, total: :all, open: :open, finished: :finished, late: :late, due_soon: :due_soon, due_thirty_days: :due_thirty_days, in_review: :in_review,
      ready_for_pickup: :ready_for_pickup, unpaid: :unpaid, mine: :mine, nobody: :nobody, waiting_for_my_review: :waiting_for_my_review)
      .merge(by_stage: stage_rows(base.group(:tax_workflow_stage_id).count))
  end

  def state(scope, value)
    value == "all" ? scope : only(scope, value)
  end

  def late(scope)
    only(scope, :late)
  end

  def unpaid(scope)
    only(scope, :unpaid)
  end

  def waiting_for_my_review(scope)
    only(scope, :waiting_for_my_review)
  end

  # Every named set of returns, as SQL over tax_returns. The list filters and
  # every count read it here, so a count always matches the list it opens.
  def condition(name)
    @conditions ||= begin
      open = open_condition(stage_ids(:terminal))
      to_file = "#{open} AND #{TaxReturn::STILL_TO_FILE_SQL}"
      in_stage = ->(kind) { in_list("tax_returns.tax_workflow_stage_id", stage_ids(kind)) }
      to_review = "#{in_stage.call(:review_queue)} AND tax_returns.reviewed_by_id = :user_id AND tax_returns.review_approval_event_id IS NULL"
      {
        all: "TRUE", open: open, finished: "NOT #{open}", unpaid: UNPAID_SQL,
        late: "#{to_file} AND tax_returns.due_on < :today",
        due_soon: "#{to_file} AND tax_returns.due_on BETWEEN :today AND :soon",
        due_three_weeks: "#{to_file} AND tax_returns.due_on BETWEEN :today AND :three_weeks",
        due_thirty_days: "#{to_file} AND tax_returns.due_on BETWEEN :today AND :month",
        in_review: "#{open} AND #{in_stage.call('in_review')}",
        ready_for_pickup: "#{open} AND #{in_stage.call('ready_for_pickup')}",
        mine: "#{open} AND tax_returns.assigned_to_id = :user_id",
        nobody: "#{open} AND tax_returns.assigned_to_id IS NULL",
        waiting_for_my_review: "#{open} AND #{to_review}",
        open_unpaid: "#{open} AND #{UNPAID_SQL}",
        # Theirs to do: one they have, or are asked to review. One of theirs that is with a reviewer isn't,
        # but a letter stays theirs to answer whoever checks it, as on Tax Home.
        waiting_on_me: "#{open} AND ((tax_returns.assigned_to_id = :user_id " \
          "AND (COALESCE(NOT #{in_stage.call(:review_queue)}, TRUE) " \
          "OR tax_returns.return_type = 'notice')) OR (#{to_review}))"
      }.transform_values do |sql|
        ActiveRecord::Base.sanitize_sql_array([ "(#{sql})", { today: today, soon: today + DUE_SOON_DAYS,
          three_weeks: today + THREE_WEEKS_DAYS, month: today + MONTH_DAYS, user_id: user_id.to_i } ])
      end
    end
    @conditions.fetch(name.to_sym)
  end

  # The organization's stages, read once per query object.
  def stages
    @stages ||= TaxWorkflowStage.for_organization(organization).to_a
  end

  # The organization's stage IDs of one kind: :terminal, "in_review",
  # "ready_for_pickup" or :review_queue, the in-review stages plus the stage
  # returns are approved in when that is one of the firm's own.
  def stage_ids(kind)
    @stage_ids ||= begin
      in_review = stages.select { |stage| [ stage.slug, stage.platform_default_key ].include?("in_review") || named?(stage.name, "in review") }
      pickup = stages.select do |stage|
        [ stage.slug, stage.platform_default_key, stage.portal_action_kind ].include?("ready_for_pickup") || named?(stage.name, "ready for pickup")
      end
      {
        terminal: stages.select(&:is_terminal), "in_review" => in_review, "ready_for_pickup" => pickup,
        review_queue: in_review | [ TaxReturns::NextStep.review_queue_stage(stages) ].compact
      }.transform_values { |list| list.map(&:id) }
    end
    @stage_ids.fetch(kind)
  end

  private

  def only(scope, name)
    scope.where(Arel.sql(condition(name)))
  end

  # { name => condition name } counted in one row of FILTER counts.
  def count_each(scope, names)
    select = names.map { |name, key| "COUNT(*) FILTER (WHERE #{condition(key)}) AS #{name}" }.join(", ")
    row = scope.unscope(:order).select(Arel.sql(select)).take
    names.keys.index_with { |name| row[name].to_i }
  end

  def stage_rows(by_stage)
    by_stage.map { |stage_id, count| { stage_id: stage_id, count: count } }.sort_by { |entry| entry[:stage_id] || 0 }
  end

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
