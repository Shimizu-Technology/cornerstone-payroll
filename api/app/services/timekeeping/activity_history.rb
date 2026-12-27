# frozen_string_literal: true

require "base64"
require "csv"
require "json"

module Timekeeping
  # The searchable timekeeping activity log (#883): punches, breaks, shift
  # corrections, review decisions, exception reports and attestations and
  # shift recoveries, read straight from their append-only tables, plus (for
  # staff) kiosk lock events, review group and reviewer changes, and worker
  # assignments, and every hours or activity download recorded in AuditLog.
  #
  # One UNION ALL query projects every source onto the same columns, so the
  # filters, free-text search and keyset pagination run in the database and
  # a page never loads per-row records. Shift events are limited to shifts
  # whose review group (resolved as shift review resolves it) is in the
  # scope, and an exception whose paired shift is outside the scope is left
  # out. Staff read the whole company (every review group, plus shifts with
  # no review group). A time supervisor sees shift events in its assigned
  # groups and only its own downloads that covered nothing outside them, read
  # fresh against its current assignments, so a revoked group's downloads
  # drop out of its history. No source exposes pay rates, pay basis, wages or identifiers. Callers
  # run it inside the company's tenant scope.
  class ActivityHistory
    MAX_RANGE_DAYS = 92
    PAGE_SIZE = 50
    CSV_LIMIT = 5000
    MAX_QUERY_LENGTH = 100
    CURSOR_MAX_LENGTH = 256

    CATEGORIES = %w[punch break correction review exception recovery kiosk access export].freeze
    SUPERVISOR_CATEGORIES = %w[punch break correction review exception recovery export].freeze
    CATEGORY_LABELS = {
      "punch" => "Clock in and out",
      "break" => "Breaks",
      "correction" => "Shift corrections",
      "review" => "Review decisions",
      "exception" => "Exceptions and attestations",
      "recovery" => "Shift recoveries",
      "kiosk" => "Kiosk locks",
      "access" => "Review groups and access",
      "export" => "Downloads"
    }.freeze

    EXPORT_ACTIONS = %w[timekeeping_workforce_exports#download timekeeping_activity_history#export].freeze
    ACTION_LABELS = {
      "clock_in" => "Clocked in",
      "clock_out" => "Clocked out",
      "action_undone" => "Kiosk punch undone",
      "break_started" => "Break started",
      "break_ended" => "Break ended",
      "shift_corrected" => "Shift corrected",
      "review_approved" => "Shift approved",
      "review_denied" => "Shift denied",
      "review_needs_correction" => "Correction requested",
      # A reviewer's own shift (Timekeeping::SelfApproval).
      "shift_corrected_own_time" => Timekeeping::SelfApproval::LABELS.fetch("correction"),
      "review_approved_own_time" => Timekeeping::SelfApproval::LABELS.fetch("approved"),
      "review_denied_own_time" => Timekeeping::SelfApproval::LABELS.fetch("denied"),
      "review_needs_correction_own_time" => Timekeeping::SelfApproval::LABELS.fetch("needs_correction"),
      "review_pending_own_time" => Timekeeping::SelfApproval::LABELS.fetch("pending"),
      "meal_waiver:worker_report" => "Meal waiver reported by worker",
      "meal_waiver:employer_attestation" => "Meal waiver attested by employer",
      "split_shift_emergency:worker_report" => "Split-shift emergency reported by worker",
      "split_shift_emergency:employer_attestation" => "Split-shift emergency attested by employer",
      "outage_shift" => "Shift recovered after an outage",
      "missed_clock_out" => "Missed clock-out recovered",
      "kiosk_failure" => "Kiosk code failures locked",
      "kiosk_device_pause" => "Kiosk paused",
      "kiosk_company_pause" => "All kiosks paused",
      "kiosk_unlock" => "Kiosk unlocked",
      "reviewer_assigned" => "Reviewer added",
      "reviewer_revoked" => "Reviewer removed",
      "worker_assigned" => "Worker assigned to review group",
      "review_group_created" => "Review group created",
      "review_group_archived" => "Review group archived",
      "timekeeping_workforce_exports#download" => "Hours export downloaded",
      "timekeeping_activity_history#export" => "Activity history downloaded"
    }.freeze
    CHANNEL_LABELS = {
      "phone" => "Phone",
      "kiosk" => "Kiosk",
      "manual_recovery" => "Recovery",
      "employer_review" => "Employer review",
      "system" => "System"
    }.freeze

    def initialize(access:, filters:)
      @access = access
      @company = access.company
      @supervisor = access.supervisor?
      @filters = filters
      @from_date, @to_date = WorkforceAccess.parse_range!(filters[:from_date], filters[:to_date], max_days: MAX_RANGE_DAYS)
      @category = parse_category(filters[:category])
      @actor_id = WorkforceAccess.parse_optional_id(filters[:actor_user_id], code: "invalid_actor", message: "Invalid actor.")
      @employee_id = WorkforceAccess.parse_optional_id(filters[:employee_id], code: "invalid_employee", message: "Invalid worker.")
      @query = filters[:q].to_s.strip
      raise ShiftReview::ValidationError.new("invalid_query", "Search for #{MAX_QUERY_LENGTH} characters or fewer.") if @query.length > MAX_QUERY_LENGTH
    end

    def categories
      @supervisor ? SUPERVISOR_CATEGORIES : CATEGORIES
    end

    def page(cursor: nil)
      rows = fetch(limit: PAGE_SIZE + 1, cursor: parse_cursor(cursor))
      has_more = rows.size > PAGE_SIZE
      rows = rows.first(PAGE_SIZE)
      {
        "company_id" => @company.id,
        "timezone" => PayrollBusinessClock::TIME_ZONE,
        "audience" => @access.audience.to_s,
        # Load-more pages reuse the first page's filter options.
        "filters" => cursor.present? ? nil : filter_options,
        "events" => rows.map { |row| serialize(row) },
        "pagination" => { "next_cursor" => has_more && rows.any? ? encode_cursor(rows.last) : nil }
      }
    end

    def csv_rows
      rows = fetch(limit: CSV_LIMIT + 1)
      if rows.size > CSV_LIMIT
        raise ShiftReview::ValidationError.new("export_too_large", "This view has more than #{CSV_LIMIT} events. Narrow the dates or filters.")
      end

      rows.map { |row| serialize(row) }
    end

    def csv(events)
      CSV.generate do |csv|
        csv << [ "Timekeeping activity history" ]
        csv << [ "Company", text(@company.name) ]
        csv << [ "Dates", @from_date.iso8601, @to_date.iso8601 ]
        csv << [ "Review groups", text(review_group_label) ]
        csv << [ "Filters", text(filter_summary) ]
        csv << [ "Time zone", PayrollBusinessClock::TIME_ZONE ]
        csv << []
        csv << [ "When", "Category", "Action", "Actor", "Worker", "Review group", "Details", "Channel", "Shift reference", "Event reference" ]
        events.each do |event|
          csv << [
            Time.iso8601(event["occurred_at"]).strftime("%Y-%m-%d %H:%M:%S"), event["category_label"], text(event["action_label"]),
            text(event.dig("actor", "name")), text(event.dig("worker", "name")), text(event.dig("review_group", "name")),
            text(event["detail"]), text(event["channel_label"]), event["shift_id"], event["id"]
          ]
        end
      end
    end

    def csv_filename
      "timekeeping-activity-#{@from_date.iso8601}-to-#{@to_date.iso8601}.csv"
    end

    def filter_summary
      parts = []
      parts << "Category: #{CATEGORY_LABELS.fetch(@category)}" if @category
      parts << "Review group: #{@access.review_groups.map(&:name).join(', ')}" if review_group_filtered?
      parts << "Actor ID: #{@actor_id}" if @actor_id
      parts << "Worker ID: #{@employee_id}" if @employee_id
      parts << "Search: #{@query}" if @query.present?
      parts.empty? ? "None" : parts.join("; ")
    end

    private

    def text(value)
      WorkforceAccess.csv_text(value)
    end

    def parse_category(raw)
      value = raw.to_s.strip
      return nil if value.empty? || value == "all"
      raise ShiftReview::ValidationError.new("invalid_category", "Choose a listed category.") unless categories.include?(value)

      value
    end

    def review_group_filtered?
      @filters[:review_group_id].present?
    end

    def review_group_label
      names = @access.review_groups.map(&:name)
      names << WorkforceHoursExport::NO_GROUP_NAME if @access.include_unassigned
      names.join("; ")
    end

    def sql(fragment, binds = {})
      ActiveRecord::Base.sanitize_sql_array([ fragment, binds ])
    end

    def binds
      @binds ||= {
        company_id: @company.id, group_ids: @access.group_ids, actor_user_id: @access.actor.id,
        allowed_group_ids: JSON.generate(@access.available_group_ids),
        selected_group_ids: JSON.generate(@access.group_ids), selected_group_id: @access.group_ids.first
      }
    end

    GROUP_SQL = "(CASE WHEN wcr.id IS NOT NULL THEN wcr.review_group_id ELSE hist_wa.review_group_id END)"

    # Shifts in the scope's groups (and, for a company-wide staff scope, the
    # shifts with no group). bounded: only shifts worked during the range.
    def scoped_shifts_cte(bounded: false)
      group_clause = "#{GROUP_SQL} IN (:group_ids)"
      group_clause = "(#{group_clause} OR #{GROUP_SQL} IS NULL)" if @access.include_unassigned
      range_clause = ""
      if bounded
        from_start, = PolicyEvaluator.guam_day_bounds(@from_date)
        _, to_end = PolicyEvaluator.guam_day_bounds(@to_date)
        range_clause = sql("AND s.clocked_in_at < :to AND (s.clocked_out_at IS NULL OR s.clocked_out_at >= :from)", from: from_start, to: to_end)
      end
      sql(<<~SQL.squish, binds)
        SELECT s.id, cs.employee_id, #{GROUP_SQL} AS review_group_id
        FROM timekeeping_shifts s
        JOIN timekeeping_clock_subjects cs ON cs.id = s.clock_subject_id AND cs.company_id = s.company_id
        LEFT JOIN timekeeping_work_choice_records wcr ON wcr.shift_id = s.id AND wcr.company_id = s.company_id
        LEFT JOIN LATERAL (
          SELECT wa.review_group_id FROM timekeeping_worker_assignments wa
          WHERE wa.company_id = s.company_id AND wa.clock_subject_id = s.clock_subject_id
            AND wa.assigned_at <= s.clocked_in_at AND (wa.superseded_at IS NULL OR wa.superseded_at > s.clocked_in_at)
          ORDER BY wa.version DESC, wa.assigned_at DESC, wa.id DESC LIMIT 1
        ) hist_wa ON TRUE
        WHERE s.company_id = :company_id AND #{group_clause} #{range_clause}
      SQL
    end

    # Every source as (occurred_at, source, source_id, category, action,
    # actor_user_id, employee_id, shift_id, review_group_id, subject_user_id,
    # kiosk_device_id, channel, detail).
    def sources
      list = [
        <<~SQL,
          SELECT p.occurred_at, 'punch'::text, p.id, 'punch'::text, p.punch_type::text, p.actor_user_id, ws.employee_id, p.shift_id,
            ws.review_group_id, NULL::bigint, p.kiosk_device_id, p.capture_channel::text,
            CASE WHEN p.undone_at IS NOT NULL THEN 'Undone at kiosk' ELSE NULL END::text
          FROM timekeeping_punches p JOIN ws ON ws.id = p.shift_id WHERE p.company_id = :company_id
        SQL
        <<~SQL,
          SELECT b.started_at, 'break_start'::text, b.id, 'break'::text, 'break_started'::text, b.actor_user_id, ws.employee_id, b.shift_id,
            ws.review_group_id, NULL::bigint, b.kiosk_device_id, b.capture_channel::text,
            concat_ws(' ', replace(b.break_type, '_', ' '), CASE WHEN b.status = 'undone' THEN '(undone at kiosk)' WHEN b.paid THEN '(paid)' ELSE '(unpaid)' END, b.notes)
          FROM timekeeping_breaks b JOIN ws ON ws.id = b.shift_id WHERE b.company_id = :company_id
        SQL
        <<~SQL,
          SELECT b.ended_at, 'break_end'::text, b.id, 'break'::text, 'break_ended'::text,
            CASE WHEN end_ca.id IS NOT NULL THEN end_ca.actor_user_id ELSE b.actor_user_id END, ws.employee_id, b.shift_id,
            ws.review_group_id, NULL::bigint,
            CASE WHEN end_ca.id IS NOT NULL THEN end_ca.kiosk_device_id ELSE b.kiosk_device_id END,
            COALESCE(b.end_capture_channel, b.capture_channel)::text,
            concat_ws(' ', replace(b.break_type, '_', ' '), CASE WHEN b.paid THEN '(paid)' ELSE '(unpaid)' END)
          FROM timekeeping_breaks b
          JOIN ws ON ws.id = b.shift_id
          LEFT JOIN timekeeping_clock_actions end_ca
            ON end_ca.company_id = b.company_id
            AND end_ca.clock_subject_id = b.clock_subject_id
            AND end_ca.action_key = b.end_action_key
            AND end_ca.action_type = 'break_end'
            AND end_ca.outcome_kind = 'succeeded'
            AND end_ca.shift_id = b.shift_id
          WHERE b.company_id = :company_id AND b.ended_at IS NOT NULL AND b.status <> 'undone'
        SQL
        <<~SQL,
          SELECT a.created_at, 'kiosk_undo'::text, a.id,
            CASE WHEN (a.metadata ->> 'original_action_type') LIKE 'break_%' THEN 'break' ELSE 'punch' END::text,
            'action_undone'::text, a.user_id, ws.employee_id, ws.id, ws.review_group_id, NULL::bigint,
            NULLIF(a.metadata ->> 'kiosk_device_id', '')::bigint, 'kiosk'::text,
            concat_ws(' ', 'Undid', replace(COALESCE(a.metadata ->> 'original_action_type', 'punch'), '_', ' '),
              CASE WHEN a.metadata ? 'elapsed_since_action_seconds' THEN concat('after ', a.metadata ->> 'elapsed_since_action_seconds', 's') END)
          FROM audit_logs a
          JOIN ws ON ws.id = a.record_id
          WHERE a.company_id = :company_id
            AND a.action = 'timekeeping_kiosk#action_undone'
            AND a.record_type = 'TimekeepingShift'
        SQL
        <<~SQL,
          SELECT c.recorded_at, 'correction'::text, c.id, 'correction'::text,
            (CASE WHEN c.metadata -> 'self_review' = 'true'::jsonb THEN 'shift_corrected_own_time' ELSE 'shift_corrected' END)::text, c.actor_user_id, ws.employee_id, c.shift_id,
            ws.review_group_id, NULL::bigint, NULL::bigint, NULL::text, concat('Revision ', c.revision_number, ': ', c.reason)
          FROM timekeeping_shift_corrections c JOIN ws ON ws.id = c.shift_id WHERE c.company_id = :company_id
        SQL
        <<~SQL,
          SELECT d.decided_at, 'decision'::text, d.id, 'review'::text,
            ('review_' || d.review_status || CASE WHEN d.metadata -> 'self_review' = 'true'::jsonb THEN '_own_time' ELSE '' END)::text,
            d.actor_user_id, ws.employee_id,
            d.shift_id, ws.review_group_id, NULL::bigint, NULL::bigint, NULL::text, d.reason::text
          FROM timekeeping_shift_review_decisions d JOIN ws ON ws.id = d.shift_id WHERE d.company_id = :company_id
        SQL
        <<~SQL,
          SELECT e.recorded_at, 'exception'::text, e.id, 'exception'::text, (e.exception_type || ':' || e.authority_kind)::text, e.actor_user_id,
            ws.employee_id, e.shift_id, ws.review_group_id, NULL::bigint, NULL::bigint, e.capture_channel::text, e.reason::text
          FROM timekeeping_shift_exceptions e JOIN ws ON ws.id = e.shift_id
          WHERE e.company_id = :company_id AND (e.related_shift_id IS NULL OR e.related_shift_id IN (SELECT id FROM ws))
        SQL
        <<~SQL,
          SELECT r.occurred_at, 'recovery'::text, r.id, 'recovery'::text, r.recovery_kind::text, r.actor_user_id, ws.employee_id, r.shift_id,
            ws.review_group_id, NULL::bigint, NULL::bigint, r.recovery_source::text, r.reason::text
          FROM timekeeping_recovery_events r JOIN ws ON ws.id = r.shift_id WHERE r.company_id = :company_id
        SQL
        export_source
      ]
      list.concat(company_sources) unless @supervisor
      list.concat(reviewer_sources) if @access.audience == :staff
      list.map { |fragment| sql(fragment.squish, binds) }
    end

    # Downloads recorded in AuditLog. Staff read the company's. A supervisor
    # sees only its own, and only those whose recorded review groups are a
    # non-empty subset of the groups it is assigned to right now. With a
    # review group filter, only downloads that covered that group (shown
    # under it).
    def export_source
      conditions = [ "a.company_id = :company_id", "a.action IN (#{EXPORT_ACTIONS.map { |action| ActiveRecord::Base.connection.quote(action) }.join(', ')})" ]
      groups = "(a.metadata -> 'review_group_ids')"
      if @supervisor
        conditions << "a.user_id = :actor_user_id"
        conditions << "jsonb_typeof(#{groups}) = 'array' AND jsonb_array_length(#{groups}) > 0 AND #{groups} <@ CAST(:allowed_group_ids AS jsonb)"
      end
      selected = "NULL::bigint"
      if review_group_filtered?
        conditions << "jsonb_typeof(#{groups}) = 'array' AND #{groups} @> CAST(:selected_group_ids AS jsonb)"
        selected = ":selected_group_id::bigint"
      end
      <<~SQL
        SELECT a.created_at, 'download'::text, a.id, 'export'::text, a.action::text, a.user_id, NULL::bigint, NULL::bigint,
          #{selected}, NULL::bigint, NULL::bigint, NULL::text, (a.metadata ->> 'summary')::text
        FROM audit_logs a
        WHERE #{conditions.join(' AND ')}
      SQL
    end

    def reviewer_sources
      [
        <<~SQL,
          SELECT rr.assigned_at, 'reviewer_on'::text, rr.id, 'access'::text, 'reviewer_assigned'::text, rr.assigned_by_user_id, NULL::bigint,
            NULL::bigint, rr.review_group_id, rr.user_id, NULL::bigint, NULL::text, NULL::text
          FROM timekeeping_review_group_reviewers rr WHERE rr.company_id = :company_id AND rr.review_group_id IN (:group_ids)
        SQL
        <<~SQL
          SELECT rr.revoked_at, 'reviewer_off'::text, rr.id, 'access'::text, 'reviewer_revoked'::text, rr.revoked_by_user_id, NULL::bigint,
            NULL::bigint, rr.review_group_id, rr.user_id, NULL::bigint, NULL::text, NULL::text
          FROM timekeeping_review_group_reviewers rr
          WHERE rr.company_id = :company_id AND rr.review_group_id IN (:group_ids) AND rr.revoked_at IS NOT NULL
        SQL
      ]
    end

    # Both group events use the same catalog IDs as the filter options.
    # The internal group for unassigned shifts never generated a user action.
    def company_sources
      [
        <<~SQL,
          SELECT k.occurred_at, 'kiosk_lock'::text, k.id, 'kiosk'::text, ('kiosk_' || k.kind)::text, k.actor_user_id, NULL::bigint, NULL::bigint,
            NULL::bigint, NULL::bigint, k.kiosk_device_id, NULL::text,
            concat_ws(' ', 'Scope:', replace(k.scope, '_', ' '), CASE WHEN k.trigger IS NOT NULL THEN concat('(', replace(k.trigger, '_', ' '), ')') END)
          FROM timekeeping_kiosk_lock_events k WHERE k.company_id = :company_id
        SQL
        <<~SQL,
          SELECT wa.assigned_at, 'assignment'::text, wa.id, 'access'::text, 'worker_assigned'::text, wa.assigned_by_user_id, wa.employee_id,
            NULL::bigint, wa.review_group_id, NULL::bigint, NULL::bigint, NULL::text, concat('Assignment version ', wa.version)
          FROM timekeeping_worker_assignments wa WHERE wa.company_id = :company_id AND wa.review_group_id IN (:group_ids)
        SQL
        <<~SQL,
          SELECT g.created_at, 'group_created'::text, g.id, 'access'::text, 'review_group_created'::text, g.created_by_user_id, NULL::bigint,
            NULL::bigint, g.id, NULL::bigint, NULL::bigint, NULL::text, NULL::text
          FROM timekeeping_review_groups g WHERE g.company_id = :company_id AND g.id IN (:group_ids)
        SQL
        <<~SQL
          SELECT g.archived_at, 'group_archived'::text, g.id, 'access'::text, 'review_group_archived'::text, g.archived_by_user_id, NULL::bigint,
            NULL::bigint, g.id, NULL::bigint, NULL::bigint, NULL::text, NULL::text
          FROM timekeeping_review_groups g WHERE g.company_id = :company_id AND g.id IN (:group_ids) AND g.archived_at IS NOT NULL
        SQL
      ]
    end

    UNION_COLUMNS = "occurred_at, source, source_id, category, action, actor_user_id, employee_id, shift_id, " \
                    "review_group_id, subject_user_id, kiosk_device_id, channel, detail"

    def base_sql
      from_start, = PolicyEvaluator.guam_day_bounds(@from_date)
      _, to_end = PolicyEvaluator.guam_day_bounds(@to_date)
      conditions = [ sql("u.occurred_at >= :from AND u.occurred_at < :to", from: from_start, to: to_end) ]
      conditions << sql("u.category = :category", category: @category) if @category
      conditions << sql("u.actor_user_id = :actor", actor: @actor_id) if @actor_id
      conditions << sql("u.employee_id = :employee", employee: @employee_id) if @employee_id
      conditions << sql("u.review_group_id IN (:groups)", groups: @access.group_ids) if review_group_filtered?
      conditions << search_condition if @query.present?
      <<~SQL.squish
        WITH ws AS (#{scoped_shifts_cte}),
        u (#{UNION_COLUMNS}) AS (#{sources.join(' UNION ALL ')})
        SELECT u.*, au.name AS actor_name, su.name AS subject_user_name, kd.name AS kiosk_name, rg.name AS review_group_name,
          em.first_name AS employee_first_name, em.middle_name AS employee_middle_name, em.last_name AS employee_last_name
        FROM u
        LEFT JOIN users au ON au.id = u.actor_user_id
        LEFT JOIN users su ON su.id = u.subject_user_id
        LEFT JOIN timekeeping_kiosk_devices kd ON kd.id = u.kiosk_device_id AND kd.company_id = #{@company.id.to_i}
        LEFT JOIN timekeeping_review_groups rg ON rg.id = u.review_group_id AND rg.company_id = #{@company.id.to_i}
        LEFT JOIN employees em ON em.id = u.employee_id AND em.company_id = #{@company.id.to_i}
        WHERE #{conditions.join(' AND ')}
      SQL
    end

    # Free text over the actor, worker, reviewer, kiosk and review group
    # names, the details text, and the action labels it matches.
    def search_condition
      pattern = "%#{ActiveRecord::Base.sanitize_sql_like(@query)}%"
      actions = ACTION_LABELS.select { |_key, label| label.downcase.include?(@query.downcase) }.keys
      clauses = [
        "au.name ILIKE :pattern", "su.name ILIKE :pattern", "kd.name ILIKE :pattern", "rg.name ILIKE :pattern", "u.detail ILIKE :pattern",
        "concat_ws(' ', em.first_name, em.middle_name, em.last_name) ILIKE :pattern", "concat_ws(' ', em.first_name, em.last_name) ILIKE :pattern"
      ]
      clauses << "u.action IN (:actions)" if actions.any?
      sql("(#{clauses.join(' OR ')})", pattern: pattern, actions: actions)
    end

    def fetch(limit:, cursor: nil)
      query = "SELECT * FROM (#{base_sql}) history"
      if cursor
        query += " WHERE " + sql("(history.occurred_at, history.source, history.source_id) < (:at, :source, :id)",
          at: cursor[:at], source: cursor[:source], id: cursor[:id])
      end
      query += " ORDER BY history.occurred_at DESC, history.source DESC, history.source_id DESC LIMIT #{limit.to_i}"
      ActiveRecord::Base.connection.select_all(Arel.sql(query)).to_a
    end

    def filter_options
      @filter_options ||= {
        "categories" => categories.map { |key| { "key" => key, "label" => CATEGORY_LABELS.fetch(key) } },
        "review_groups" => @access.available_groups.map { |group| { "id" => group.id, "name" => group.name } },
        "actors" => actor_options,
        "workers" => worker_options
      }
    end

    # People who acted during the requested dates, so a filter option never
    # scans all-time history.
    def actor_options
      from_start, = PolicyEvaluator.guam_day_bounds(@from_date)
      _, to_end = PolicyEvaluator.guam_day_bounds(@to_date)
      query = <<~SQL.squish
        WITH ws AS (#{scoped_shifts_cte}), u (#{UNION_COLUMNS}) AS (#{sources.join(' UNION ALL ')})
        SELECT DISTINCT au.id, au.name FROM u JOIN users au ON au.id = u.actor_user_id
        WHERE #{sql('u.occurred_at >= :from AND u.occurred_at < :to', from: from_start, to: to_end)}
        ORDER BY au.name, au.id LIMIT 200
      SQL
      ActiveRecord::Base.connection.select_all(Arel.sql(query)).to_a.map { |row| { "id" => row["id"], "name" => row["name"] } }
    end

    # Workers with shift time during the requested dates.
    def worker_options
      query = <<~SQL.squish
        WITH ws AS (#{scoped_shifts_cte(bounded: true)})
        SELECT DISTINCT em.id, em.first_name, em.middle_name, em.last_name FROM ws
        JOIN employees em ON em.id = ws.employee_id AND em.company_id = #{@company.id.to_i}
        ORDER BY em.last_name, em.first_name, em.id LIMIT 500
      SQL
      ActiveRecord::Base.connection.select_all(Arel.sql(query)).to_a.map do |row|
        { "id" => row["id"], "name" => [ row["first_name"], row["middle_name"], row["last_name"] ].compact_blank.join(" ") }
      end
    end

    def parse_time(value)
      value.is_a?(String) ? Time.find_zone!("UTC").parse(value) : value
    end

    def serialize(row)
      occurred_at = parse_time(row["occurred_at"])
      worker_name = [ row["employee_first_name"], row["employee_middle_name"], row["employee_last_name"] ].compact_blank.join(" ")
      actor_name = row["actor_name"].presence ||
        (row["kiosk_device_id"] ? "Kiosk #{row['kiosk_name']}".strip : "System")
      detail = row["detail"]
      if row["action"].in?(%w[reviewer_assigned reviewer_revoked]) && row["subject_user_name"].present?
        detail = "Reviewer: #{row['subject_user_name']}"
      end
      {
        "id" => "#{row['source']}:#{row['source_id']}",
        "occurred_at" => occurred_at.in_time_zone(PayrollBusinessClock::TIME_ZONE).iso8601,
        "category" => row["category"],
        "category_label" => CATEGORY_LABELS.fetch(row["category"]),
        "action" => row["action"],
        "action_label" => ACTION_LABELS.fetch(row["action"], row["action"].to_s.humanize),
        "actor" => { "id" => row["actor_user_id"], "name" => actor_name },
        "worker" => row["employee_id"] ? { "id" => row["employee_id"], "name" => worker_name } : nil,
        "review_group" => row["review_group_id"] ? { "id" => row["review_group_id"], "name" => row["review_group_name"] } : nil,
        "shift_id" => row["shift_id"],
        "channel" => row["channel"],
        "channel_label" => CHANNEL_LABELS[row["channel"]],
        "detail" => detail
      }
    end

    def encode_cursor(row)
      payload = JSON.generate("at" => parse_time(row["occurred_at"]).utc.iso8601(6), "source" => row["source"], "id" => row["source_id"])
      Base64.urlsafe_encode64(payload, padding: false)
    end

    def parse_cursor(raw)
      return nil if raw.blank?

      invalid = ShiftReview::ValidationError.new("invalid_cursor", "This page link has expired. Reload the activity history.")
      raise invalid unless raw.is_a?(String) && raw.length <= CURSOR_MAX_LENGTH

      decoded = JSON.parse(Base64.urlsafe_decode64(raw))
      raise invalid unless decoded.is_a?(Hash)
      at = Time.iso8601(decoded["at"].to_s)
      source = decoded["source"].to_s
      id = decoded["id"]
      raise invalid unless source.match?(/\A[a-z_]{1,32}\z/) && id.is_a?(Integer) && id.positive?

      { at: at.utc, source: source, id: id }
    rescue ArgumentError, JSON::ParserError
      raise invalid
    end
  end
end
