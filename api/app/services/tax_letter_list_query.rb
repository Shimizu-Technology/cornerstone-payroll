# frozen_string_literal: true

# The two tables have mutually exclusive RLS scopes. Read only the authorized
# payroll candidates for this page and pass them as a bound value into the Tax
# query. SQL counts each source and orders the combined page. A cursor keeps
# candidates bounded to one page per source, even at the end of a long list.
class TaxLetterListQuery
  class InvalidCursor < StandardError; end

  TABS = %w[to_answer mine answered].freeze
  ORDER = Arel.sql("due_key ASC NULLS FIRST, kind ASC, id ASC")
  PAYROLL_CANDIDATES = <<~SQL.squish.freeze
    jsonb_to_recordset(?::jsonb) AS payroll_candidates(
      kind text, id bigint, client_name text, agency text, number text,
      subject text, assigned_to_id bigint, assignee_name text, due_on date, answered boolean, due_key integer
    )
  SQL
  EMPTY_COUNTS = TABS.index_with(0).freeze

  def initialize(organization:, user:, params:, client_id:)
    @organization = organization
    @user = user
    @tab = TABS.include?(params[:tab]) ? params[:tab] : "to_answer"
    @limit = (params[:per_page].to_i.nonzero? || 50).clamp(1, 100)
    @search = params[:q].to_s.strip.first(100)
    @client_id = client_id
    @cursor = decode_cursor(params[:after])
  end

  def payroll_snapshot
    return if AgencyNotices::QueueQuery.access_denial(@user, organization_id: @organization.id, deactivate_closed_practice: false)

    TenantScope.as_system(reason: "Agency letters for authorized staff companies") do
      AgencyNotices::QueueQuery.new(user: @user).with_authorized_snapshot do |companies, _records, enabled_ids|
        # A Tax-client filter is a Tax Client Master ID, never a Payroll company ID.
        notices = @client_id ? AgencyNotice.none : AgencyNotice.where(company_id: companies.select(:id))
        source = notices.joins(:company).left_joins(:assigned_to).select(<<~SQL.squish)
          'payroll'::text AS kind, agency_notices.id, companies.name AS client_name,
          agency_notices.agency, agency_notices.notice_code AS number, agency_notices.title AS subject,
          agency_notices.assigned_to_id, users.name AS assignee_name, CASE WHEN isfinite(agency_notices.response_due_on) THEN agency_notices.response_due_on END AS due_on,
          agency_notices.status IN ('response_sent', 'resolved', 'closed_no_action') AS answered,
          CASE WHEN isfinite(agency_notices.response_due_on) THEN agency_notices.response_due_on - DATE '2000-01-01' END AS due_key
        SQL
        filtered = searched(source, AgencyNotice)
        { counts: counts(filtered), rows: page(filtered).to_a, can_log: enabled_ids.any? }
      end
    end
  rescue AgencyNotices::QueueQuery::UnauthorizedError
    nil
  end

  # Run in the Tax staff scope, after the payroll scope has been released.
  def tax_page(payroll)
    AgencyNotices::QueueQuery.with_consistent_read_snapshot do
      filtered = searched(tax_source, TaxReturn)
      tax_counts = counts(filtered)
      tax_rows = page(filtered)
      rows = combined_page(tax_rows, payroll&.fetch(:rows))
      last = rows.first(@limit).last
      payload = {
        letters: rows.first(@limit).map { |row| row.except("due_key") },
        counts: tax_counts.merge(payroll ? payroll.fetch(:counts) : EMPTY_COUNTS) { |_tab, tax, wages| tax + wages },
        meta: {
          today: PayrollBusinessClock.today.iso8601,
          after: (encode_cursor(last) if rows.size > @limit),
          can_open_payroll: !payroll.nil?,
          can_log_payroll: payroll&.fetch(:can_log) == true
        }
      }
      [ payload, tax_counts.fetch(@tab) ]
    end
  end

  private

  def tax_source
    scope = TaxReturn.for_organization(@organization).where(return_type: "notice")
    scope = scope.where(tax_client_id: @client_id) if @client_id
    scope.joins(:tax_client).left_joins(:stage, :assigned_to)
      .select(<<~SQL.squish)
        'tax'::text AS kind, tax_returns.id,
        CASE WHEN tax_clients.client_type = 'business' THEN tax_clients.business_name
             ELSE concat_ws(' ', tax_clients.first_name, tax_clients.last_name) END AS client_name,
        COALESCE(tax_returns.letter_agency, tax_returns.jurisdiction) AS agency, tax_returns.notice_number AS number,
        #{TaxReturn::LETTER_SUBJECT_SQL} AS subject,
        tax_returns.assigned_to_id, users.name AS assignee_name,
        CASE WHEN isfinite(tax_returns.due_on) THEN tax_returns.due_on END AS due_on,
        COALESCE(tax_workflow_stages.is_terminal, FALSE) AS answered,
        CASE WHEN isfinite(tax_returns.due_on) THEN tax_returns.due_on - DATE '2000-01-01' END AS due_key
      SQL
  end

  def searched(source, model)
    rows = model.from(source, :letters)
    return rows if @search.empty?

    words = @search.tr(",", " ").split.presence || [ @search ]
    names = words.reduce(rows) { |scope, word| scope.where("client_name ILIKE ?", pattern(word)) }
    names.or(rows.where("number ILIKE :term OR subject ILIKE :term", term: pattern(@search)))
  end

  def pattern(term)
    "%#{ApplicationRecord.sanitize_sql_like(term)}%"
  end

  def counts(filtered)
    open, mine, answered = filtered.pick(
      Arel.sql("COUNT(*) FILTER (WHERE NOT answered)"),
      Arel.sql("COUNT(*) FILTER (WHERE NOT answered AND assigned_to_id = ?)", @user.id),
      Arel.sql("COUNT(*) FILTER (WHERE answered)")
    )
    TABS.zip([ open, mine, answered ]).to_h
  end

  def page(filtered)
    rows = filtered.where("answered = ?", @tab == "answered")
    rows = rows.where("assigned_to_id = ?", @user.id) if @tab == "mine"
    if @cursor
      due_key, kind, id = @cursor
      rows = rows.where("(COALESCE(due_key, -2147483648), kind, id) > (COALESCE(?::integer, -2147483648), ?, ?)",
        due_key, kind, id)
    end
    rows.select("letters.*").order(ORDER).limit(@limit + 1)
  end

  def combined_page(tax_rows, payroll_rows)
    return tax_rows.to_a.map(&:attributes) if payroll_rows.blank?

    # The projections have the same column order. Use a bound value for the
    # payroll candidates already authorized by the separate payroll snapshot.
    tax = Arel::SelectManager.new(tax_rows.arel.as("tax_candidates")).project(Arel.star)
    payroll_source = Arel.sql(PAYROLL_CANDIDATES, payroll_rows.map(&:attributes).to_json)
    payroll = Arel::SelectManager.new(payroll_source).project(Arel.star)
    union = Arel::Nodes::TableAlias.new(tax.union(:all, payroll), "letter_page")
    combined = Arel::SelectManager.new(union).project(Arel.star).order(ORDER).take(@limit + 1)
    ApplicationRecord.connection.select_all(combined, "Tax letters page").to_a
  end

  def encode_cursor(row)
    Base64.urlsafe_encode64([ row.fetch("due_key"), row.fetch("kind"), row.fetch("id") ].join("/"), padding: false)
  end

  def decode_cursor(raw)
    return if raw.blank?
    raise InvalidCursor unless raw.is_a?(String) && raw.bytesize <= 80

    date, kind, id, extra = Base64.urlsafe_decode64(raw).split("/", -1)
    raise InvalidCursor if extra || !%w[tax payroll].include?(kind) || !id&.match?(TenantScope::POSITIVE_ID) || id.to_i > 2**63 - 1

    if date.present?
      raise InvalidCursor unless date.match?(/\A-?\d{1,10}\z/) && date.to_i.between?(-2_147_483_647, 2_147_483_647)
    end

    [ (date.to_i if date.present?), kind, id.to_i ]
  rescue ArgumentError
    raise InvalidCursor
  end
end
