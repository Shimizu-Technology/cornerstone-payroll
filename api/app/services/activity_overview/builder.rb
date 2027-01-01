# frozen_string_literal: true

module ActivityOverview
  # Assembles the admin Activity overview and script-friendly deploy-readiness check.
  # Caller must already be authorized (:view_system_activity for overview;
  # :view_deploy_readiness / super_admin for deploy_readiness) and inside TenantScope.as_system.
  #
  # LEAD decisions reflected here:
  # - Deploy readiness and platform Solid Queue job inspection are super_admin only.
  #   org_admin/admin receive organization-scoped presence, work in progress, and usage only.
  # - Blocking pay runs and all operational counts use uncapped SQL queries; only
  #   displayed example lists are capped.
  # - In-progress payroll calculation runs synchronously inside a staff HTTP request,
  #   so the 15-minute active-user guard captures it without a separate DB marker.
  class Builder
    PRESENCE_WINDOWS = [ 5, 15, 60 ].freeze
    ANALYTICS_DAYS = 30
    ANALYTICS_CACHE_TTL = 10.minutes
    ONLINE_USERS_DISPLAY_LIMIT = 100
    OPEN_PAY_RUNS_DISPLAY_LIMIT = 50
    DORMANT_PAY_RUNS_DISPLAY_LIMIT = 20
    BLOCKING_PAY_RUNS_DISPLAY_LIMIT = 15
    ACTIVE_PAY_RUN_STATUSES = %w[draft calculated approved].freeze
    LAST_TOUCHED_PAY_RUN_SQL = "GREATEST(updated_at, COALESCE(calculated_at, updated_at), COALESCE(approved_at, updated_at))"
    PENDING_SUBMISSION_STATUSES = %w[submitted received in_review changes_requested].freeze
    PENDING_INTAKE_STATUSES = %w[draft previewed reviewed].freeze
    ACTIVE_AIRE_OP_STATUSES = %w[queued pending running processing].freeze

    def initialize(viewer:, exclude_self: true, now: Time.current)
      @viewer = viewer
      @exclude_self = exclude_self
      @now = now
      @platform_scope = viewer.super_admin?
      @organization_id = viewer.organization_id
    end

    def deploy_readiness
      raise ArgumentError, "Deploy readiness requires super_admin" unless @platform_scope

      data = collect_operational_snapshot(include_display_lists: false)
      evaluate_readiness(data)
    end

    def overview
      data = collect_operational_snapshot(include_display_lists: true)
      readiness = @platform_scope ? evaluate_readiness(data) : nil
      analytics = build_usage_analytics

      {
        deploy_readiness: readiness,
        online_now: build_online_now(data[:active_users_60m], data[:active_user_counts]),
        work_in_progress: {
          pay_runs: data[:open_pay_runs],
          dormant_pay_runs: data[:dormant_pay_runs],
          pending_reviews: data[:pending_reviews].map { |item| item.except(:updated_at_time) },
          background_jobs: @platform_scope ? data[:background_jobs] : nil,
          mid_flight_tasks: data[:mid_flight_tasks],
          counts: {
            open_pay_runs: data[:open_pay_runs_count],
            in_flight_pay_runs: data[:blocking_pay_runs_count],
            dormant_pay_runs: data[:dormant_pay_runs_count],
            pending_reviews: data[:pending_reviews_count],
            active_check_prints: data[:active_check_prints_count],
            mid_flight_tasks: data[:mid_flight_tasks_count]
          }
        },
        analytics: analytics,
        meta: {
          scope: @platform_scope ? "platform" : "organization",
          organization_name: @platform_scope ? "All organizations" : @viewer.organization&.name,
          generated_at: @now.iso8601,
          guam_time: @now.in_time_zone(PayrollBusinessClock::TIME_ZONE).strftime("%-I:%M %p ChST"),
          windows_minutes: PRESENCE_WINDOWS,
          analytics_days: ANALYTICS_DAYS
        }
      }
    end

    private

    def scoped_companies
      scope = Company.all
      scope = scope.where(organization_id: @organization_id) unless @platform_scope
      scope
    end

    def live_company_ids
      @live_company_ids ||= scoped_companies.live_payroll.active.pluck(:id)
    end

    def scoped_users
      scope = User.active.where.not(role: %w[employee portal_employee tax_client])
      scope = scope.where(organization_id: @organization_id) unless @platform_scope
      scope
    end

    def open_pay_runs_scope
      PayPeriod
        .where(company_id: live_company_ids, status: ACTIVE_PAY_RUN_STATUSES)
        .where("correction_status IS NULL OR correction_status <> ?", "voided")
    end

    def active_check_print_pay_period_ids
      @active_check_print_pay_period_ids ||= if live_company_ids.empty?
        []
      else
        CheckPrintGeneration.active.where(company_id: live_company_ids).distinct.pluck(:pay_period_id).compact
      end
    end

    def blocking_pay_runs_sql
      pay_run_cutoff = @now - DeployReadinessEvaluator::RECENT_PAY_RUN_WINDOW
      draft_cutoff = @now - DeployReadinessEvaluator::RECENT_DRAFT_WINDOW
      active_print_ids = active_check_print_pay_period_ids

      clauses = [
        "(status IN ('calculated', 'approved') AND #{LAST_TOUCHED_PAY_RUN_SQL} >= :pay_run_cutoff)",
        "(status = 'draft' AND #{LAST_TOUCHED_PAY_RUN_SQL} >= :draft_cutoff)"
      ]
      binds = { pay_run_cutoff: pay_run_cutoff, draft_cutoff: draft_cutoff }

      if active_print_ids.any?
        clauses << "(id IN (:active_print_ids))"
        binds[:active_print_ids] = active_print_ids
      end

      PayPeriod.sanitize_sql_array([ clauses.join(" OR "), binds ])
    end

    def blocking_pay_runs_scope
      open_pay_runs_scope.where(Arel.sql(blocking_pay_runs_sql))
    end

    def dormant_pay_runs_scope
      open_pay_runs_scope.where.not(id: blocking_pay_runs_scope.select(:id))
    end

    def load_pay_run_metrics
      if live_company_ids.empty?
        return {
          open_count: 0,
          blocking_count: 0,
          blocking_company_count: 0,
          newest_blocking_activity_at: nil,
          dormant_count: 0,
          dormant_company_count: 0,
          newest_dormant_activity_at: nil
        }
      end

      # Two small reads keep the bound blocking predicate out of string-built SQL.
      blocking_count, blocking_company_count, newest_blocking = pay_run_summary(blocking_pay_runs_scope)
      dormant_count, dormant_company_count, newest_dormant = pay_run_summary(dormant_pay_runs_scope)
      open_count = blocking_count.to_i + dormant_count.to_i

      {
        open_count: open_count.to_i,
        blocking_count: blocking_count.to_i,
        blocking_company_count: blocking_company_count.to_i,
        newest_blocking_activity_at: parse_db_timestamp(newest_blocking),
        dormant_count: dormant_count.to_i,
        dormant_company_count: dormant_company_count.to_i,
        newest_dormant_activity_at: parse_db_timestamp(newest_dormant)
      }
    end

    def pay_run_summary(scope)
      scope.pick(Arel.sql("COUNT(*)"), Arel.sql("COUNT(DISTINCT company_id)"), Arel.sql("MAX(#{LAST_TOUCHED_PAY_RUN_SQL})"))
    end

    def parse_db_timestamp(value)
      return nil if value.blank?
      return value if value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone)

      PayPeriod.type_for_attribute("updated_at").deserialize(value)
    end

    def collect_operational_snapshot(include_display_lists:)
      active_user_counts = load_active_user_counts
      active_users_60m = include_display_lists ? load_active_users(60.minutes) : []
      last_other_activity_at = @platform_scope ? find_last_other_activity_at : nil

      pay_run_metrics = load_pay_run_metrics
      open_pay_runs = include_display_lists ? load_open_pay_runs : []
      dormant_pay_runs = include_display_lists ? load_dormant_pay_runs : []
      blocking_pay_run_examples = @platform_scope ? load_blocking_pay_run_examples : []

      pending_reviews_data = load_pending_reviews(include_items: include_display_lists)
      background_jobs = @platform_scope ? load_background_jobs : nil
      mid_flight_data = load_mid_flight_tasks(include_items: include_display_lists)
      aire_sources = @platform_scope ? load_aire_sources : []

      {
        active_user_counts: active_user_counts,
        active_users_60m: active_users_60m,
        last_other_activity_at: last_other_activity_at,
        open_pay_runs: open_pay_runs,
        open_pay_runs_count: pay_run_metrics[:open_count],
        dormant_pay_runs: dormant_pay_runs,
        blocking_pay_runs: blocking_pay_run_examples,
        blocking_pay_runs_count: pay_run_metrics[:blocking_count],
        blocking_pay_run_companies_count: pay_run_metrics[:blocking_company_count],
        newest_in_flight_activity_at: pay_run_metrics[:newest_blocking_activity_at],
        dormant_pay_runs_count: pay_run_metrics[:dormant_count],
        dormant_pay_run_companies_count: pay_run_metrics[:dormant_company_count],
        newest_dormant_activity_at: pay_run_metrics[:newest_dormant_activity_at],
        pending_reviews: pending_reviews_data[:items],
        pending_reviews_count: pending_reviews_data[:total_count],
        recent_pending_submissions_count: pending_reviews_data[:recent_submissions_count],
        background_jobs: background_jobs,
        mid_flight_tasks: mid_flight_data[:tasks],
        mid_flight_tasks_count: mid_flight_data[:total_count],
        active_check_prints_count: mid_flight_data[:active_check_prints_count],
        active_work_hour_imports_count: mid_flight_data[:active_work_hour_imports_count],
        processing_timecards_count: mid_flight_data[:processing_timecards_count],
        aire_sources: aire_sources
      }
    end

    def evaluate_readiness(data)
      user_counts = data[:active_user_counts]
      active_15m_count = @exclude_self ? user_counts[:other_15m] : user_counts[:last_15m]
      active_30m_count = @exclude_self ? user_counts[:other_30m] : user_counts[:last_30m]
      only_current_user_active = @exclude_self && active_15m_count.zero? && user_counts[:viewer_15m]

      # Authenticated requests update users.last_active_at (fallback when no
      # heartbeat has arrived yet), so any recorded last_active_at among counted
      # users establishes presence coverage; nil means coverage is unknown.
      presence_coverage_known = data[:last_other_activity_at].present?

      jobs = data[:background_jobs]
      counts = {
        active_users_5m: user_counts[:last_5m],
        active_users_15m: user_counts[:last_15m],
        active_users_60m: user_counts[:last_60m],
        other_active_users_15m: active_15m_count,
        open_pay_runs: data[:open_pay_runs_count],
        in_flight_pay_runs: data[:blocking_pay_runs_count],
        in_flight_pay_run_companies: data[:blocking_pay_run_companies_count],
        dormant_pay_runs: data[:dormant_pay_runs_count],
        dormant_pay_run_companies: data[:dormant_pay_run_companies_count],
        running_jobs: jobs[:running_count],
        queued_jobs: jobs[:queued_count],
        blocked_jobs: jobs[:blocked_count],
        failed_jobs_24h: jobs[:failed_24h_count],
        active_check_prints: data[:active_check_prints_count],
        pending_reviews: data[:pending_reviews_count]
      }

      DeployReadinessEvaluator.new(
        now: @now,
        active_users_15m_count: active_15m_count,
        active_users_30m_count: active_30m_count,
        last_other_activity_at: data[:last_other_activity_at],
        presence_coverage_known: presence_coverage_known,
        only_current_user_active: only_current_user_active,
        in_flight_pay_runs: data[:blocking_pay_runs],
        in_flight_pay_runs_count: data[:blocking_pay_runs_count],
        in_flight_pay_run_companies_count: data[:blocking_pay_run_companies_count],
        newest_in_flight_activity_at: data[:newest_in_flight_activity_at],
        dormant_pay_runs_count: data[:dormant_pay_runs_count],
        dormant_pay_run_companies_count: data[:dormant_pay_run_companies_count],
        newest_dormant_activity_at: data[:newest_dormant_activity_at],
        queue_available: jobs[:available],
        running_jobs_count: jobs[:running_count],
        queued_jobs_count: jobs[:queued_count],
        blocked_jobs_count: jobs[:blocked_count],
        active_check_prints_count: data[:active_check_prints_count],
        active_work_hour_imports_count: data[:active_work_hour_imports_count],
        processing_timecards_count: data[:processing_timecards_count],
        recent_pending_submissions_count: data[:recent_pending_submissions_count],
        aire_sources: data[:aire_sources],
        counts: counts,
        excluded_current_user: @exclude_self
      ).call
    end

    def load_active_user_counts
      cutoff_5 = @now - 5.minutes
      cutoff_15 = @now - DeployReadinessEvaluator::ACTIVE_BLOCKING_WINDOW
      cutoff_30 = @now - DeployReadinessEvaluator::RECENT_CAUTION_WINDOW
      cutoff_60 = @now - 60.minutes
      client_role = User.roles.fetch("client")

      sql = User.sanitize_sql_array([
        <<~SQL.squish,
          COUNT(*) FILTER (WHERE last_active_at >= ?),
          COUNT(*) FILTER (WHERE last_active_at >= ?),
          COUNT(*) FILTER (WHERE last_active_at >= ?),
          COUNT(*),
          COUNT(*) FILTER (WHERE last_active_at >= ? AND role <> ?),
          COUNT(*) FILTER (WHERE last_active_at >= ? AND role = ?),
          COUNT(*) FILTER (WHERE last_active_at >= ? AND id <> ?),
          COUNT(*) FILTER (WHERE last_active_at >= ? AND id <> ?),
          BOOL_OR(last_active_at >= ? AND id = ?)
        SQL
        cutoff_5,
        cutoff_15,
        cutoff_30,
        cutoff_15, client_role,
        cutoff_15, client_role,
        cutoff_15, @viewer.id,
        cutoff_30, @viewer.id,
        cutoff_15, @viewer.id
      ])

      row = scoped_users.where("last_active_at >= ?", cutoff_60).pick(Arel.sql(sql))
      last_5m, last_15m, last_30m, last_60m, staff_15m, client_15m, other_15m, other_30m, viewer_15m = row

      {
        last_5m: last_5m.to_i,
        last_15m: last_15m.to_i,
        last_30m: last_30m.to_i,
        last_60m: last_60m.to_i,
        staff_15m: staff_15m.to_i,
        client_15m: client_15m.to_i,
        other_15m: other_15m.to_i,
        other_30m: other_30m.to_i,
        viewer_15m: ActiveModel::Type::Boolean.new.cast(viewer_15m) == true
      }
    end

    def load_active_users(window)
      since = @now - window
      users = scoped_users
        .where("last_active_at >= ?", since)
        .includes(:organization, :company, :last_active_company, :last_active_pay_period)
        .order(last_active_at: :desc)
        .limit(ONLINE_USERS_DISPLAY_LIMIT)
        .to_a

      users.map do |user|
        company = user.last_active_company || (user.client? ? user.company : nil)
        pay_period = user.last_active_pay_period
        area_key = user.last_active_area.presence || (user.client? ? "client_portal_home" : "dashboard")
        area_description = ActivityPresence::Areas.describe(
          area: area_key,
          company_name: company&.name,
          pay_period: pay_period,
          client: user.client?
        )

        {
          id: user.id,
          name: user.name,
          role: user.role,
          role_group: user.client? ? "client" : "staff",
          is_current_user: user.id == @viewer.id,
          organization_name: user.organization&.name,
          company_id: company&.id,
          company_name: company&.name,
          area: area_key,
          area_label: area_description,
          pay_period_id: pay_period&.id,
          last_active_at: user.last_active_at.iso8601,
          last_active_at_time: user.last_active_at,
          seconds_ago: [ (@now - user.last_active_at).to_i, 0 ].max
        }
      end
    end

    def find_last_other_activity_at
      scope = scoped_users.where.not(last_active_at: nil)
      scope = scope.where.not(id: @viewer.id) if @exclude_self
      scope.maximum(:last_active_at)
    end

    def build_online_now(users_60m, user_counts)
      serialized = users_60m.map { |entry| entry.except(:last_active_at_time) }

      {
        counts: {
          last_5m: user_counts[:last_5m],
          last_15m: user_counts[:last_15m],
          last_60m: user_counts[:last_60m],
          staff_15m: user_counts[:staff_15m],
          client_15m: user_counts[:client_15m]
        },
        users: serialized
      }
    end

    def load_open_pay_runs
      return [] if live_company_ids.empty?

      blocking_sql = blocking_pay_runs_sql
      periods = open_pay_runs_scope
        .includes(:company, :created_by)
        .order(
          Arel.sql("CASE WHEN COALESCE((#{blocking_sql}), FALSE) THEN 0 ELSE 1 END ASC"),
          Arel.sql("CASE WHEN status IN ('calculated', 'approved') THEN 0 ELSE 1 END ASC"),
          updated_at: :desc
        )
        .limit(OPEN_PAY_RUNS_DISPLAY_LIMIT)
        .to_a

      serialize_pay_periods(periods)
    end

    def load_dormant_pay_runs
      return [] if live_company_ids.empty?

      periods = dormant_pay_runs_scope
        .includes(:company, :created_by)
        .order(Arel.sql("CASE WHEN status IN ('calculated', 'approved') THEN 0 ELSE 1 END ASC"), updated_at: :desc)
        .limit(DORMANT_PAY_RUNS_DISPLAY_LIMIT)
        .to_a

      serialize_pay_periods(periods)
    end

    def load_blocking_pay_run_examples
      return [] if live_company_ids.empty?

      periods = blocking_pay_runs_scope
        .includes(:company, :created_by)
        .order(Arel.sql("CASE WHEN status IN ('calculated', 'approved') THEN 0 ELSE 1 END ASC"), updated_at: :desc)
        .limit(BLOCKING_PAY_RUNS_DISPLAY_LIMIT)
        .to_a

      serialize_pay_periods(periods)
    end

    def serialize_pay_periods(periods)
      return [] if periods.empty?

      actor_ids = periods.flat_map { |p| [ p.approved_by_id, p.calculated_by_id, p.created_by_id ] }.compact.uniq
      actors_by_id = actor_ids.any? ? User.where(id: actor_ids).pluck(:id, :name).to_h : {}

      pay_run_recent_cutoff = @now - DeployReadinessEvaluator::RECENT_PAY_RUN_WINDOW
      draft_recent_cutoff = @now - DeployReadinessEvaluator::RECENT_DRAFT_WINDOW
      active_print_ids = active_check_print_pay_period_ids.to_set

      periods.map do |period|
        last_touched_at = [ period.updated_at, period.approved_at, period.calculated_at ].compact.max
        actor_id = case period.status
        when "approved" then period.approved_by_id || period.calculated_by_id || period.created_by_id
        when "calculated" then period.calculated_by_id || period.created_by_id
        else period.created_by_id
        end
        last_touched_by = actors_by_id[actor_id]
        recent_cutoff = period.status == "draft" ? draft_recent_cutoff : pay_run_recent_cutoff
        recently_touched = last_touched_at.present? && last_touched_at >= recent_cutoff
        active_check_print = active_print_ids.include?(period.id)
        blocks_deploy = recently_touched || active_check_print

        {
          id: period.id,
          company_id: period.company_id,
          company_name: period.company.name,
          period_label: "#{period.start_date.strftime('%b %-d')} – #{period.end_date.strftime('%b %-d, %Y')}",
          short_period_label: ActivityPresence::Areas.format_period_range(period.start_date, period.end_date),
          pay_date: period.pay_date.iso8601,
          status: period.status,
          cycle: period.cycle,
          run_purpose: period.run_purpose,
          last_touched_at: last_touched_at&.iso8601,
          last_touched_by: last_touched_by,
          recently_touched: recently_touched,
          active_check_print: active_check_print,
          blocks_deploy: blocks_deploy
        }
      end
    end

    def load_pending_reviews(include_items:)
      if live_company_ids.empty?
        return { items: [], total_count: 0, recent_submissions_count: 0 }
      end

      recent_sub_cutoff = @now - DeployReadinessEvaluator::RECENT_SUBMISSION_WINDOW

      # 1. Client portal payroll submissions awaiting staff review
      submissions_scope = PayrollSubmissionPeriod
        .where(company_id: live_company_ids, status: PENDING_SUBMISSION_STATUSES)
      submissions_count = submissions_scope.count
      recent_submissions_count = submissions_scope.where("COALESCE(status_changed_at, updated_at) >= ?", recent_sub_cutoff).count

      # 2. Unapplied payroll intake sessions on open pay periods
      intake_scope = PayrollIntakeSession.current
        .joins(:pay_period)
        .where(company_id: live_company_ids, status: PENDING_INTAKE_STATUSES)
        .where(pay_periods: { status: ACTIVE_PAY_RUN_STATUSES })
      intake_count = intake_scope.count

      # 3. Previewed (unapplied) time tracking imports on open pay periods
      tt_scope = TimeTrackingImport
        .joins(:pay_period)
        .where(company_id: live_company_ids, status: "previewed")
        .where(pay_periods: { status: ACTIVE_PAY_RUN_STATUSES })
      tt_count = tt_scope.count

      # 4. Unreviewed OCR timecards (grouped per company, last 30 days)
      ocr_groups = Timecard
        .where(company_id: live_company_ids, ocr_status: :complete, applied_to_payroll_at: nil)
        .where("created_at >= ?", @now - 30.days)
        .group(:company_id)
        .pluck(:company_id, Arel.sql("COUNT(*)"), Arel.sql("MAX(updated_at)"))
      ocr_count = ocr_groups.size

      # 5. Pending AIRE payroll events
      aire_events_scope = AirePayrollEvent
        .joins(:time_tracking_source)
        .where(time_tracking_sources: { company_id: live_company_ids }, verification_status: "pending")
      aire_events_count = aire_events_scope.count

      total_count = submissions_count + intake_count + tt_count + ocr_count + aire_events_count
      return { items: [], total_count: total_count, recent_submissions_count: recent_submissions_count } unless include_items

      items = []

      submissions_scope
        .includes(:company, :status_changed_by)
        .order(updated_at: :desc)
        .limit(25)
        .each do |sub|
          items << {
            id: "submission-#{sub.id}",
            kind: "portal_submission",
            kind_label: "Payroll submission",
            company_id: sub.company_id,
            company_name: sub.company.name,
            label: sub.label,
            status: sub.status,
            status_label: sub.status_label,
            updated_at: (sub.status_changed_at || sub.updated_at).iso8601,
            updated_at_time: sub.status_changed_at || sub.updated_at,
            by_name: sub.status_changed_by&.name,
            href: "/companies/#{sub.company_id}/payroll-submissions/#{sub.ref}"
          }
        end

      intake_scope
        .includes(:company, :pay_period, :created_by, :reviewed_by)
        .order(updated_at: :desc)
        .limit(20)
        .each do |session|
          period_str = ActivityPresence::Areas.format_period_range(session.pay_period.start_date, session.pay_period.end_date)
          items << {
            id: "intake-#{session.id}",
            kind: "payroll_intake",
            kind_label: "Payroll import",
            company_id: session.company_id,
            company_name: session.company.name,
            label: "#{session.source_label.presence || PayrollIntake::Registry.label_for(session.source_type) || session.source_type.humanize} (#{period_str})",
            status: session.status,
            status_label: session.status.humanize,
            updated_at: session.updated_at.iso8601,
            updated_at_time: session.updated_at,
            by_name: session.reviewed_by&.name || session.created_by&.name,
            href: "/companies/#{session.company_id}/pay-runs/#{session.pay_period_id}"
          }
        end

      tt_scope
        .includes({ pay_period: :company }, :time_tracking_source)
        .order(updated_at: :desc)
        .limit(15)
        .each do |imp|
          period_str = ActivityPresence::Areas.format_period_range(imp.start_date, imp.end_date)
          items << {
            id: "tt-import-#{imp.id}",
            kind: "time_tracking_import",
            kind_label: "Time tracking import",
            company_id: imp.company_id,
            company_name: imp.pay_period.company.name,
            label: "#{imp.time_tracking_source&.name || 'Time tracking'} (#{period_str})",
            status: imp.status,
            status_label: "Previewed (not applied)",
            updated_at: imp.updated_at.iso8601,
            updated_at_time: imp.updated_at,
            by_name: nil,
            href: "/companies/#{imp.company_id}/pay-runs/#{imp.pay_period_id}"
          }
        end

      if ocr_groups.any?
        company_names = Company.where(id: ocr_groups.map(&:first)).pluck(:id, :name).to_h
        ocr_groups.each do |company_id, count, latest_at|
          items << {
            id: "timecards-#{company_id}",
            kind: "timecard_ocr_review",
            kind_label: "Timecard OCR",
            company_id: company_id,
            company_name: company_names[company_id] || "Client ##{company_id}",
            label: "#{count} #{'timecard'.pluralize(count)} awaiting review",
            status: "complete",
            status_label: "Ready for review",
            updated_at: latest_at&.iso8601,
            updated_at_time: latest_at,
            by_name: nil,
            href: "/tools/timecard-ocr"
          }
        end
      end

      aire_events_scope
        .includes(time_tracking_source: :company)
        .order(occurred_at: :desc)
        .limit(10)
        .each do |evt|
          company = evt.time_tracking_source.company
          items << {
            id: "aire-event-#{evt.id}",
            kind: "aire_event",
            kind_label: "AIRE batch event",
            company_id: company.id,
            company_name: company.name,
            label: "Finalized time batch awaiting verification",
            status: evt.verification_status,
            status_label: "Pending verification",
            updated_at: evt.occurred_at.iso8601,
            updated_at_time: evt.occurred_at,
            by_name: nil,
            href: "/companies/#{company.id}/pay-runs"
          }
        end

      sorted = items.sort_by { |item| item[:updated_at_time] || Time.zone.at(0) }.reverse
      {
        items: sorted,
        total_count: total_count,
        recent_submissions_count: recent_submissions_count
      }
    end

    def load_mid_flight_tasks(include_items:)
      tasks = []

      if live_company_ids.any?
        check_prints_scope = CheckPrintGeneration.active.where(company_id: live_company_ids)
        active_check_prints_count = check_prints_scope.count

        timecards_scope = Timecard.where(company_id: live_company_ids, ocr_status: %i[pending processing])
        processing_timecards_count = timecards_scope.count

        aire_ops_scope = AireHistoryOperation.where(company_id: live_company_ids, status: ACTIVE_AIRE_OP_STATUSES)
        active_aire_ops_count = aire_ops_scope.count

        if include_items
          check_prints_scope
            .includes(:company, :pay_period, :requested_by)
            .order(created_at: :desc)
            .limit(20)
            .each do |gen|
              period_str = ActivityPresence::Areas.format_period_range(gen.pay_period.start_date, gen.pay_period.end_date)
              tasks << {
                id: "check-print-#{gen.id}",
                kind: "check_print_generation",
                kind_label: "Check print PDF",
                company_name: gen.company.name,
                label: "#{period_str} (#{gen.completed_items}/#{gen.total_items} checks · #{gen.phase})",
                status: gen.status,
                started_at: (gen.started_at || gen.created_at).iso8601,
                by_name: gen.requested_by&.name
              }
            end

          timecards_scope
            .includes(:company)
            .order(updated_at: :desc)
            .limit(15)
            .each do |card|
              tasks << {
                id: "timecard-ocr-#{card.id}",
                kind: "timecard_ocr",
                kind_label: "Timecard OCR",
                company_name: card.company.name,
                label: "Processing scanned timecard",
                status: card.ocr_status,
                started_at: card.updated_at.iso8601,
                by_name: nil
              }
            end

          aire_ops_scope
            .includes(:company, :actor)
            .order(updated_at: :desc)
            .limit(10)
            .each do |op|
              tasks << {
                id: "aire-op-#{op.id}",
                kind: "aire_history_operation",
                kind_label: "AIRE history sync",
                company_name: op.company.name,
                label: "AIRE historical approval operation",
                status: op.status,
                started_at: op.updated_at.iso8601,
                by_name: op.actor&.name
              }
            end
        end
      else
        active_check_prints_count = 0
        processing_timecards_count = 0
        active_aire_ops_count = 0
      end

      wh_scope = WorkHourImport.active.where("lease_expires_at IS NULL OR lease_expires_at > ?", @now)
      wh_scope = wh_scope.where(organization_id: @organization_id) unless @platform_scope
      active_work_hour_imports_count = wh_scope.count

      if include_items
        wh_scope.includes(:organization, :requested_by).limit(10).each do |imp|
          tasks << {
            id: "work-hours-#{imp.id}",
            kind: "work_hour_import",
            kind_label: "Work hours refresh",
            company_name: imp.organization&.name || "Organization",
            label: "#{imp.range_start.strftime('%b %Y')} – #{imp.range_end.strftime('%b %Y')} (#{imp.trigger})",
            status: imp.status,
            started_at: (imp.started_at || imp.created_at).iso8601,
            by_name: imp.requested_by&.name
          }
        end
      end

      {
        tasks: tasks,
        total_count: active_check_prints_count + processing_timecards_count + active_aire_ops_count + active_work_hour_imports_count,
        active_check_prints_count: active_check_prints_count,
        active_work_hour_imports_count: active_work_hour_imports_count,
        processing_timecards_count: processing_timecards_count
      }
    end

    def load_background_jobs
      running = SolidQueue::ClaimedExecution
        .joins(:job)
        .includes(:job)
        .order(created_at: :asc)
        .limit(25)
        .to_a

      queued = SolidQueue::ReadyExecution
        .joins(:job)
        .includes(:job)
        .order(created_at: :asc)
        .limit(25)
        .to_a

      # Count all execution states in one snapshot so a job moving from ready
      # to claimed cannot fall between two reads and yield a false safe window.
      running_count, queued_count, blocked_count = SolidQueue::Record.with_connection do |connection|
        connection.select_rows(<<~SQL, "Activity queue counts").first
          SELECT
            (SELECT COUNT(*) FROM solid_queue_claimed_executions),
            (SELECT COUNT(*) FROM solid_queue_ready_executions),
            (SELECT COUNT(*) FROM solid_queue_blocked_executions)
        SQL
      end
      failed_24h_count = SolidQueue::FailedExecution.where("created_at >= ?", @now - 24.hours).count
      worker_online = SolidQueue::Process.where(
        kind: "Worker",
        last_heartbeat_at: (@now - DependencyHealth::WORKER_HEARTBEAT_WINDOW)..
      ).exists?

      # Never expose SolidQueue::Job#arguments (could contain IDs/emails).
      jobs = running.map { |exec| serialize_queue_job(exec.job, state: "running", timestamp: exec.created_at) } +
        queued.map { |exec| serialize_queue_job(exec.job, state: "queued", timestamp: exec.created_at) }

      {
        available: true,
        worker_online: worker_online,
        running_count: running_count,
        queued_count: queued_count,
        blocked_count: blocked_count,
        failed_24h_count: failed_24h_count,
        jobs: jobs
      }
    rescue ActiveRecord::ActiveRecordError, NameError => e
      Rails.logger.warn("[ActivityOverview] Queue inspection unavailable: #{e.message}")
      {
        available: false,
        worker_online: nil,
        running_count: 0,
        queued_count: 0,
        blocked_count: 0,
        failed_24h_count: 0,
        jobs: []
      }
    end

    def serialize_queue_job(job, state:, timestamp:)
      {
        id: job.id,
        class_name: job.class_name,
        queue_name: job.queue_name,
        state: state,
        at: timestamp&.iso8601
      }
    end

    def load_aire_sources
      return [] if live_company_ids.empty?

      TimeTrackingSource.active
        .where(company_id: live_company_ids, source_type: "aire_services")
        .pluck(:id, :company_id, :name, :last_synced_at)
        .map do |id, company_id, name, last_synced_at|
          { id: id, company_id: company_id, name: name, last_synced_at: last_synced_at }
        end
    end

    def build_usage_analytics
      today = PayrollBusinessClock.date_for(@now)
      scope_key = @platform_scope ? "platform" : "org:#{@organization_id}"
      cache_key = "activity_overview/usage_analytics/v1/#{scope_key}/#{today.iso8601}"

      Rails.cache.fetch(cache_key, expires_in: ANALYTICS_CACHE_TTL) do
        compute_usage_analytics(today)
      end
    end

    def compute_usage_analytics(today)
      start_date = today - (ANALYTICS_DAYS - 1).days
      dates = (start_date..today).to_a

      # 1. Daily active users: union distinct user_ids per Guam date from both
      #    user_daily_activities (heartbeats) and audit_logs (mutations/sign-ins).
      daily_staff = Hash.new { |h, k| h[k] = Set.new }
      daily_client = Hash.new { |h, k| h[k] = Set.new }

      uda_base = @platform_scope ? UserDailyActivity.for_platform(viewer: @viewer) : UserDailyActivity.for_organization(@organization_id)
      uda_scope = uda_base.where(activity_date: start_date..today, role_group: %w[staff client])

      uda_scope.distinct.pluck(:activity_date, :role_group, :user_id).each do |date, role_group, user_id|
        (role_group == "client" ? daily_client : daily_staff)[date] << user_id
      end

      start_utc = start_date.in_time_zone(PayrollBusinessClock::TIME_ZONE).beginning_of_day.utc
      # Filter on audit_logs.organization_id + audit_logs.created_at so PostgreSQL
      # uses idx_audit_logs_org_history (org scope) or index_audit_logs_on_created_at (platform).
      audit_scope = AuditLog
        .joins(:user)
        .where("audit_logs.created_at >= ?", start_utc)
        .where.not(users: { role: %w[employee portal_employee tax_client] })
      unless @platform_scope
        audit_scope = audit_scope
          .where(audit_logs: { organization_id: @organization_id })
          .where(users: { organization_id: @organization_id })
      end

      guam_date_sql = Arel.sql("(audit_logs.created_at AT TIME ZONE 'UTC' AT TIME ZONE 'Pacific/Guam')::date")
      audit_scope.distinct.pluck(guam_date_sql, "users.role", "audit_logs.user_id").each do |raw_date, role, user_id|
        date = raw_date.is_a?(Date) ? raw_date : Date.parse(raw_date.to_s)
        next unless date.between?(start_date, today)

        role_name = role.is_a?(Integer) ? User.roles.key(role) : role.to_s
        if role_name == "client"
          daily_client[date] << user_id
        else
          daily_staff[date] << user_id
        end
      end

      all_staff_ids = Set.new
      all_client_ids = Set.new
      daily_series = dates.map do |date|
        staff_set = daily_staff[date]
        client_set = daily_client[date]
        all_staff_ids.merge(staff_set)
        all_client_ids.merge(client_set)
        {
          date: date.iso8601,
          label: date.strftime("%b %-d"),
          staff: staff_set.size,
          client: client_set.size,
          total: staff_set.size + client_set.size
        }
      end

      peak = daily_series.max_by { |d| d[:total] }
      avg_daily = (daily_series.sum { |d| d[:total] }.to_f / ANALYTICS_DAYS).round(1)

      # 2. Most-used areas over last 30 days from user_daily_activities
      area_rows = uda_scope
        .group(:area)
        .pluck(
          :area,
          Arel.sql("SUM(hit_count)"),
          Arel.sql("COUNT(DISTINCT user_id)"),
          Arel.sql("COUNT(DISTINCT CASE WHEN role_group = 'staff' THEN user_id END)"),
          Arel.sql("COUNT(DISTINCT CASE WHEN role_group = 'client' THEN user_id END)")
        )
        .sort_by { |_, hits, users, _, _| [ -hits.to_i, -users.to_i ] }
        .first(10)

      top_areas = area_rows.map do |area, hits, unique_users, staff_users, client_users|
        {
          area: area,
          label: ActivityPresence::Areas.label_for(area),
          visits: hits.to_i,
          unique_users: unique_users.to_i,
          staff_users: staff_users.to_i,
          client_users: client_users.to_i
        }
      end

      {
        days: ANALYTICS_DAYS,
        daily_active_users: daily_series,
        summary: {
          unique_staff: all_staff_ids.size,
          unique_clients: all_client_ids.size,
          avg_daily_active: avg_daily,
          peak_day: peak && peak[:total].positive? ? { date: peak[:date], label: peak[:label], total: peak[:total] } : nil
        },
        top_areas: top_areas
      }
    end
  end
end
