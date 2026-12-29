# frozen_string_literal: true

class PayrollHistoryQuery
  DEFAULT_PER_PAGE = 50
  MAX_PER_PAGE = 100
  SORT_COLUMNS = {
    "pay_period" => "start_date",
    "pay_date" => "pay_date",
    "processed" => "processed_at",
    "employees" => "employee_count",
    "gross" => "total_gross",
    "net" => "total_net",
    "status" => "status",
    "source" => "source_system"
  }.freeze
  SOURCES = %w[all cornerstone quickbooks prior_provider].freeze
  STATUSES = %w[draft calculated approved committed locked].freeze

  Result = Data.define(:data, :meta)

  def initialize(company_id:, params:, audience: :staff, client_actor: nil, include_client_files_status: false)
    @company_id = Integer(company_id)
    @audience = audience.to_sym
    @client_actor = client_actor
    @include_client_files_status = include_client_files_status && @audience == :staff
    raise ArgumentError, "Unknown payroll history audience" unless @audience.in?(%i[staff client])
    @page = [ params.fetch(:page, 1).to_i, 1 ].max
    @per_page = params.fetch(:per_page, DEFAULT_PER_PAGE).to_i.clamp(1, MAX_PER_PAGE)
    @status = params[:status].to_s.presence
    @year = params[:year].to_s.match?(/\A\d{4}\z/) ? params[:year].to_i : nil
    @search = params[:search].to_s.strip.presence
    @sort = SORT_COLUMNS.key?(params[:sort].to_s) ? params[:sort].to_s : "pay_period"
    @direction = params[:direction].to_s == "asc" ? "ASC" : "DESC"
    @source = SOURCES.include?(params[:source].to_s) ? params[:source].to_s : "all"
    @register_eligible = ActiveModel::Type::Boolean.new.cast(params[:register_eligible]) == true
    @migration_rehearsal = @register_eligible && Company.where(id: @company_id, payroll_environment: "migration_rehearsal").not_demo.exists?
  end

  def call
    result = connection.select_one(result_sql)
    raw_rows = decoded_json(result.fetch("data"), fallback: [])
    native_periods = PayPeriod
      .includes(:company, :company_workweek)
      .where(company_id: @company_id, id: raw_rows.filter_map { |row| row["id"] if row["record_type"] == "native" })
      .index_by(&:id)
    warnings = compliance_warnings(native_periods)
    packages = PayrollReviewPackage.current.where(company_id: @company_id, pay_period_id: native_periods.keys)
      .select(:pay_period_id, :revision, :status, :changes_requested_at, :change_request_withdrawn_at, :superseded_at, :published_at, :generated_by_id,
        :calculation_checksum, :approval_method)
      .index_by(&:pay_period_id)
    files_status = client_files_status(native_periods.values)
    rows = raw_rows.map do |row|
      period = native_periods[row.fetch("id").to_i] if row["record_type"] == "native"
      data = serialize(row, period, packages[period&.id], warnings.fetch(period&.id, []))
      status = files_status[period&.id]
      status ? data.merge(client_files_status: status) : data
    end
    total_count = result.fetch("total_count").to_i

    Result.new(
      data: rows,
      meta: {
        current_page: @page,
        per_page: @per_page,
        total_count: total_count,
        total_pages: (total_count.to_f / @per_page).ceil,
        statuses: decoded_json(result.fetch("statuses"), fallback: {}).transform_values(&:to_i),
        sources: decoded_json(result.fetch("sources"), fallback: {}).transform_values(&:to_i),
        years: decoded_json(result.fetch("years"), fallback: []).map(&:to_i)
      }
    )
  end

  private

  def connection
    ActiveRecord::Base.connection
  end

  def union_sql
    company = connection.quote(@company_id)
    # Rails stores these timestamp columns in UTC. Preserve that instant when
    # PostgreSQL aggregates the history into JSON for browsers in other zones.
    <<~SQL.squish
      SELECT
        ('native:' || pp.id::text) AS key,
        'native'::text AS record_type,
        pp.id,
        pp.company_id,
        pp.start_date,
        pp.end_date,
        pp.pay_date,
        pp.status::text AS status,
        pp.run_purpose::text AS run_purpose,
        pp.includes_base_salary,
        pp.includes_recurring_items,
        pp.correction_status::text AS correction_status,
        pp.notes::text AS notes,
        COUNT(pi.id)::bigint AS employee_count,
        COALESCE(SUM(pi.gross_pay), 0)::numeric AS total_gross,
        COALESCE(SUM(pi.net_pay), 0)::numeric AS total_net,
        pp.committed_at AT TIME ZONE 'UTC' AS processed_at,
        committed_user.name::text AS processed_by_name,
        'cornerstone'::text AS source_system,
        'Cornerstone'::text AS source_label,
        (pp.status = 'committed') AS source_locked,
        COALESCE(pp.test_workspace_role = 'baseline', FALSE) AS practice_history
      FROM pay_periods pp
      LEFT JOIN payroll_items pi ON pi.pay_period_id = pp.id AND pi.payroll_reversed_at IS NULL AND COALESCE(pp.correction_status, '') <> 'voided'
        AND NOT EXISTS (
          SELECT 1 FROM payroll_item_legacy_dispositions disposition
          WHERE disposition.payroll_item_id = pi.id
        )
      LEFT JOIN users committed_user ON committed_user.id = pp.committed_by_id
      WHERE pp.company_id = #{company} AND pp.status != 'retired_history'
        #{client_native_visibility_sql}
      GROUP BY pp.id, committed_user.name
      UNION ALL
      SELECT
        ('imported:' || historical_period.id::text) AS key,
        'imported'::text AS record_type,
        historical_period.id,
        historical_period.company_id,
        historical_period.start_date,
        historical_period.end_date,
        historical_period.pay_date,
        'locked'::text AS status,
        'regular'::text AS run_purpose,
        TRUE AS includes_base_salary,
        TRUE AS includes_recurring_items,
        NULL::text AS correction_status,
        NULL::text AS notes,
        historical_period.paycheck_count::bigint AS employee_count,
        COALESCE(NULLIF(historical_period.totals ->> 'gross_pay', '')::numeric, 0) AS total_gross,
        COALESCE(NULLIF(historical_period.totals ->> 'net_pay', '')::numeric, 0) AS total_net,
        historical_batch.locked_at AT TIME ZONE 'UTC' AS processed_at,
        locked_user.name::text AS processed_by_name,
        historical_batch.source_system::text AS source_system,
        historical_period.source_label::text AS source_label,
        TRUE AS source_locked,
        FALSE AS practice_history
      FROM historical_pay_periods historical_period
      INNER JOIN historical_import_batches historical_batch
        ON historical_batch.id = historical_period.historical_import_batch_id
        AND historical_batch.company_id = historical_period.company_id
        AND historical_batch.status = 'locked'
      LEFT JOIN users locked_user
        ON locked_user.id = historical_batch.locked_by_id
      WHERE historical_period.company_id = #{company}
        AND historical_period.period_type = 'regular'
    SQL
  end

  def filtered_sql(include_status: true)
    clauses = []
    if @register_eligible
      native_statuses = @migration_rehearsal ? "'committed', 'calculated', 'approved'" : "'committed'"
      # Only the client register reads a practice copy's copied history.
      practice_history = @audience == :client ? "practice_history" : "FALSE"
      clauses << <<~SQL.squish
        (record_type = 'imported' OR
          (record_type = 'native' AND (status IN (#{native_statuses}) OR #{practice_history})
            AND COALESCE(correction_status, '') <> 'voided'))
      SQL
    end
    clauses << "status = #{connection.quote(@status)}" if include_status && STATUSES.include?(@status)
    clauses << "EXTRACT(YEAR FROM pay_date)::integer = #{@year}" if @year
    clauses << "source_system = 'cornerstone'" if @source == "cornerstone"
    clauses << "source_system = 'quickbooks_online'" if @source == "quickbooks"
    clauses << "source_system = 'prior_provider'" if @source == "prior_provider"
    if @search
      query = connection.quote("%#{ActiveRecord::Base.sanitize_sql_like(@search)}%")
      clauses << <<~SQL.squish
        (CAST(start_date AS text) ILIKE #{query}
          OR CAST(end_date AS text) ILIKE #{query}
          OR CAST(pay_date AS text) ILIKE #{query}
          OR TO_CHAR(start_date, 'Mon FMDD, YYYY') ILIKE #{query}
          OR TO_CHAR(end_date, 'Mon FMDD, YYYY') ILIKE #{query}
          OR TO_CHAR(pay_date, 'Mon FMDD, YYYY') ILIKE #{query}
          OR (CASE
            WHEN EXTRACT(YEAR FROM start_date) = EXTRACT(YEAR FROM end_date)
              AND EXTRACT(MONTH FROM start_date) = EXTRACT(MONTH FROM end_date)
            THEN TO_CHAR(start_date, 'Mon FMDD') || ' - ' || TO_CHAR(end_date, 'FMDD, YYYY')
            ELSE TO_CHAR(start_date, 'Mon FMDD, YYYY') || ' - ' || TO_CHAR(end_date, 'Mon FMDD, YYYY')
          END) ILIKE #{query}
          OR status ILIKE #{query}
          OR run_purpose ILIKE #{query}
          OR source_label ILIKE #{query}
          OR COALESCE(processed_by_name, '') ILIKE #{query})
      SQL
    end
    clauses.any? ? "WHERE #{clauses.join(' AND ')}" : ""
  end

  def client_native_visibility_sql
    return "" unless @audience == :client

    <<~SQL.squish
      AND (pp.correction_status IS NULL OR pp.correction_status = 'correction')
      AND (
        pp.status = 'committed'
        OR pp.test_workspace_role = 'baseline'
        OR (
          pp.status = 'approved'
          AND (pp.client_approval_retained OR EXISTS (SELECT 1 FROM companies WHERE companies.id = pp.company_id AND companies.client_payroll_approval_required))
          AND EXISTS (
            SELECT 1 FROM payroll_review_packages review_package
            WHERE review_package.pay_period_id = pp.id
              AND review_package.superseded_at IS NULL
              AND review_package.published_at IS NOT NULL
          )
        )
      )
    SQL
  end

  def result_sql
    offset = (@page - 1) * @per_page
    order = "#{SORT_COLUMNS.fetch(@sort)} #{@direction} NULLS LAST, record_type ASC, id DESC"
    order = "(status = 'approved' AND NOT practice_history) DESC, #{order}" if @audience == :client && !@register_eligible
    <<~SQL.squish
      WITH payroll_history AS MATERIALIZED (#{union_sql}),
      filtered_history AS (
        SELECT * FROM payroll_history #{filtered_sql}
      ),
      page_rows AS (
        SELECT * FROM filtered_history ORDER BY #{order} LIMIT #{@per_page} OFFSET #{offset}
      )
      SELECT
        COALESCE((SELECT JSONB_AGG(TO_JSONB(page_rows) ORDER BY #{order}) FROM page_rows), '[]'::jsonb) AS data,
        (SELECT COUNT(*) FROM filtered_history) AS total_count,
        COALESCE((
          SELECT JSONB_OBJECT_AGG(status, count)
          FROM (
            SELECT status, COUNT(*) AS count
            FROM payroll_history #{filtered_sql(include_status: false)}
            GROUP BY status
          ) status_counts
        ), '{}'::jsonb) AS statuses,
        COALESCE((
          SELECT JSONB_OBJECT_AGG(source_system, count)
          FROM (
            SELECT source_system, COUNT(*) AS count
            FROM payroll_history #{filtered_sql}
            GROUP BY source_system
          ) source_counts
        ), '{}'::jsonb) AS sources,
        COALESCE((
          SELECT JSONB_AGG(year ORDER BY year DESC)
          FROM (
            SELECT DISTINCT EXTRACT(YEAR FROM pay_date)::integer AS year
            FROM payroll_history
          ) available_years
        ), '[]'::jsonb) AS years
    SQL
  end

  def decoded_json(value, fallback:)
    return value if value.is_a?(Array) || value.is_a?(Hash)
    return fallback if value.blank?

    JSON.parse(value)
  end

  # Read only the displayed periods. Closed runs need just the flagged
  # snapshots. Draft and calculated runs also show per-check loan warnings.
  def compliance_warnings(periods)
    return {} if periods.empty?

    review_items = PayrollItem.financially_reportable.where(company_id: @company_id, pay_period_id: periods.keys)
      .where("tax_rule_snapshot @> ?", { annual_fica_context: { history_review_open: true } }.to_json)
      .select(:id, :pay_period_id, :employee_id, :tax_rule_snapshot).preload(:employee).group_by(&:pay_period_id)
    editable = periods.values.select { |period| period.draft? || period.calculated? }
    ActiveRecord::Associations::Preloader.new(records: editable, associations: { payroll_items: { employee: :employee_loans } }).call

    # A saved workweek takes precedence. Older runs fall back to the
    # latest one covering the start date, as in CompanyWorkweek.for_date.
    workweeks = CompanyWorkweek.where(company_id: @company_id).order(effective_on: :desc)
    periods.transform_values do |period|
      review = period.annual_fica_review(items: review_items.fetch(period.id, []))
      workweek = period.company_workweek || workweeks.find do |week|
        week.effective_on <= period.start_date && (!week.ends_on || week.ends_on >= period.start_date)
      end
      period.compliance_warnings(fica_review_note: period.annual_fica_review_note(review: review),
        workweek: workweek, deduction_items: period.payroll_items)
    end
  end

  def client_review_fields(period, package)
    return {} unless @audience == :client && period&.approved? && period.client_payroll_approval_required? && package&.published_at

    # While staff must act first, the list says so and offers no Approve, as the pay run page does.
    staff_first = PayrollReview::ClientDecisionStage.staff_step(period, package).present?
    {
      client_review_status: package.change_request_open? ? "changes_requested" : (staff_first ? "preparing" : package.status),
      can_decide_payroll_review: !staff_first && PayrollReview::RevisionService.client_can_decide?(package, @client_actor)
    }
  end

  def client_files_status(periods)
    return {} unless @include_client_files_status

    open_runs = periods.select do |period|
      period.status.in?(FirmPayrollRunBoardQuery::UNCOMMITTED_STATUSES) && period.company.portal_payroll_files_enabled?
    end
    return {} if open_runs.empty?

    # The payrolls that take client files, as on FirmPayrollRunBoardQuery:
    # regular ones and the corrections that replace a voided regular one.
    file_runs = PayPeriod.where(FirmPayrollRunBoardQuery::REGULAR_FAMILY_SUBQUERY, [ @company_id ])
    file_run_ids = file_runs.where(id: open_runs.map(&:id)).pluck(:id).to_set
    open_runs = open_runs.select { |period| file_run_ids.include?(period.id) }
    return {} if open_runs.empty?

    portal_periods = PayrollSubmissionPeriod.where(company_id: @company_id)
    linked = portal_periods.where(pay_period_id: open_runs.map(&:id)).index_by(&:pay_period_id)
    unlinked_runs = open_runs.reject { |period| linked.key?(period.id) }
    matched = {}
    shared_dates = {}
    if unlinked_runs.any?
      dates = unlinked_runs.map { |period| [ period.start_date, period.end_date ] }.uniq
      # The board's rule again: files match a payroll by date
      # only when no other open payroll has those dates. Counted in the
      # database, because the other payroll may be on another page.
      shared_dates = file_runs.where(status: FirmPayrollRunBoardQuery::UNCOMMITTED_STATUSES, [ :start_date, :end_date ] => dates).where("pay_periods.correction_status IS DISTINCT FROM 'voided'")
        .group(:start_date, :end_date).having("COUNT(*) > 1").count
      matched = portal_periods.where([ :start_date, :end_date ] => dates).left_joins(:pay_period)
        .where("pay_periods.id IS NULL OR pay_periods.correction_status = 'voided'")
        .index_by { |period| [ period.start_date, period.end_date ] }
    end
    statuses = PayrollSubmissions::FileStatus.new(linked.values + matched.values)
    open_runs.each_with_object({}) do |period, result|
      dates = [ period.start_date, period.end_date ]
      files = linked[period.id] || matched[dates]
      status = statuses.for(files, pay_period_id: period.id)
      # Files are here but could belong to either payroll: say nothing instead of guessing.
      next if status != "not_sent" && !linked.key?(period.id) && shared_dates.key?(dates)

      result[period.id] = status
    end
  end

  def staff_approval_fields(period, package)
    return {} unless @include_client_files_status && period&.approved? && !period.voided?

    {
      client_payroll_approval_required: period.client_payroll_approval_required?,
      payroll_review: PayrollReview::PackagePresenter.approval_status(package)
    }
  end

  def serialize(row, native_period, current_package, warnings)
    imported = row.fetch("record_type") == "imported"
    parallel_run = !imported && native_period&.parallel_run?
    status = row.fetch("status")
    correction_status = row["correction_status"]
    editable = @audience == :staff && !imported && native_period&.can_edit?
    client_review_ready = !current_package&.change_request_open? &&
      (!native_period&.client_payroll_approval_required? || (current_package&.approved? && current_package.published_at.present?))

    {
      key: row.fetch("key"),
      record_type: row.fetch("record_type"),
      id: row.fetch("id").to_i,
      company_id: row.fetch("company_id").to_i,
      start_date: row.fetch("start_date"),
      end_date: row.fetch("end_date"),
      pay_date: row.fetch("pay_date"),
      status: status,
      cycle: native_period&.cycle,
      run_purpose: row.fetch("run_purpose"),
      includes_base_salary: row.fetch("includes_base_salary"),
      includes_recurring_items: row.fetch("includes_recurring_items"),
      correction_status: correction_status,
      notes: row["notes"],
      compliance_warnings: warnings,
      parallel_run: parallel_run,
      test_workspace_role: native_period&.test_workspace_role,
      employee_count: row.fetch("employee_count").to_i,
      total_gross: row.fetch("total_gross").to_d.to_f,
      total_net: row.fetch("total_net").to_d.to_f,
      processed_at: row["processed_at"],
      processed_by_name: row["processed_by_name"],
      source: {
        system: row.fetch("source_system"),
        label: imported ? (row.fetch("source_system") == "prior_provider" ? "Prior-provider history" : "QuickBooks import") : row.fetch("source_label"),
        detail: row.fetch("source_label"),
        locked: ActiveModel::Type::Boolean.new.cast(row.fetch("source_locked"))
      },
      **client_review_fields(native_period, current_package),
      **staff_approval_fields(native_period, current_package),
      capabilities: {
        view: true,
        edit: editable,
        delete: editable,
        enter_hours: editable && status == "draft",
        run: editable && %w[draft calculated].include?(status),
        approve: @audience == :staff && !imported && status == "calculated" && correction_status != "voided",
        commit: @audience == :staff && !imported && !parallel_run && status == "approved" && correction_status != "voided" && client_review_ready
      }
    }
  end
end
