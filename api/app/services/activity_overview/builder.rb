# frozen_string_literal: true

module ActivityOverview
  # Assembles the admin Activity overview and script-friendly deploy-readiness check.
  # Caller must already be authorized (:view_system_activity) and inside TenantScope.as_system.
  class Builder
    PRESENCE_WINDOWS = [ 5, 15, 60 ].freeze
    ANALYTICS_DAYS = 30
    ACTIVE_PAY_RUN_STATUSES = %w[draft calculated approved].freeze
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
      data = collect_operational_snapshot
      evaluate_readiness(data)
    end

    def overview
      data = collect_operational_snapshot
      readiness = evaluate_readiness(data)
      analytics = build_usage_analytics

      {
        deploy_readiness: readiness,
        online_now: build_online_now(data[:active_users_60m]),
        work_in_progress: {
          pay_runs: data[:open_pay_runs],
          pending_reviews: data[:pending_reviews].map { |item| item.except(:updated_at_time) },
          background_jobs: data[:background_jobs],
          mid_flight_tasks: data[:mid_flight_tasks]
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
      scope = User.active.where.not(role: %w[employee portal_employee])
      scope = scope.where(organization_id: @organization_id) unless @platform_scope
      scope
    end

    def collect_operational_snapshot
      active_users_60m = load_active_users(60.minutes)
      last_other_activity_at = find_last_other_activity_at
      open_pay_runs = load_open_pay_runs
      pending_reviews = load_pending_reviews
      background_jobs = load_background_jobs
      mid_flight_tasks = load_mid_flight_tasks
      aire_sources = load_aire_sources

      {
        active_users_60m: active_users_60m,
        last_other_activity_at: last_other_activity_at,
        open_pay_runs: open_pay_runs,
        pending_reviews: pending_reviews,
        background_jobs: background_jobs,
        mid_flight_tasks: mid_flight_tasks,
        aire_sources: aire_sources
      }
    end

    def evaluate_readiness(data)
      cutoff_15 = @now - DeployReadinessEvaluator::ACTIVE_BLOCKING_WINDOW
      cutoff_30 = @now - DeployReadinessEvaluator::RECENT_CAUTION_WINDOW
      cutoff_5 = @now - 5.minutes

      all_15m = data[:active_users_60m].select { |u| u[:last_active_at_time] >= cutoff_15 }
      all_5m = data[:active_users_60m].select { |u| u[:last_active_at_time] >= cutoff_5 }
      counted_users = @exclude_self ? data[:active_users_60m].reject { |u| u[:id] == @viewer.id } : data[:active_users_60m]
      active_15m = counted_users.select { |u| u[:last_active_at_time] >= cutoff_15 }
      active_30m = counted_users.select { |u| u[:last_active_at_time] >= cutoff_30 }
      only_current_user_active = @exclude_self && active_15m.empty? && all_15m.any? { |u| u[:id] == @viewer.id }

      in_flight_pay_runs = data[:open_pay_runs].select { |run| run[:blocks_deploy] }
      recent_sub_cutoff = @now - DeployReadinessEvaluator::RECENT_SUBMISSION_WINDOW
      recent_pending_submissions = data[:pending_reviews].count do |item|
        item[:kind] == "portal_submission" && item[:updated_at_time] && item[:updated_at_time] >= recent_sub_cutoff
      end

      active_check_prints = data[:mid_flight_tasks].select { |t| t[:kind] == "check_print_generation" }
      active_work_hour_imports = data[:mid_flight_tasks].count { |t| t[:kind] == "work_hour_import" }
      processing_timecards = data[:mid_flight_tasks].count { |t| t[:kind] == "timecard_ocr" }

      counts = {
        active_users_5m: all_5m.size,
        active_users_15m: all_15m.size,
        active_users_60m: data[:active_users_60m].size,
        other_active_users_15m: active_15m.size,
        open_pay_runs: data[:open_pay_runs].size,
        in_flight_pay_runs: in_flight_pay_runs.size,
        running_jobs: data[:background_jobs][:running_count],
        queued_jobs: data[:background_jobs][:queued_count],
        failed_jobs_24h: data[:background_jobs][:failed_24h_count],
        active_check_prints: active_check_prints.size,
        pending_reviews: data[:pending_reviews].size
      }

      DeployReadinessEvaluator.new(
        now: @now,
        active_users_15m: active_15m,
        active_users_30m: active_30m,
        last_other_activity_at: data[:last_other_activity_at],
        only_current_user_active: only_current_user_active,
        in_flight_pay_runs: in_flight_pay_runs,
        running_jobs_count: data[:background_jobs][:running_count],
        queued_jobs_count: data[:background_jobs][:queued_count],
        active_check_prints: active_check_prints,
        active_work_hour_imports_count: active_work_hour_imports,
        processing_timecards_count: processing_timecards,
        recent_pending_submissions_count: recent_pending_submissions,
        aire_sources: data[:aire_sources],
        counts: counts,
        excluded_current_user: @exclude_self
      ).call
    end

    def load_active_users(window)
      since = @now - window
      users = scoped_users
        .where("last_active_at >= ?", since)
        .includes(:organization, :company, :last_active_company, :last_active_pay_period)
        .order(last_active_at: :desc)
        .limit(100)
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

    def build_online_now(users_60m)
      cutoff_5 = @now - 5.minutes
      cutoff_15 = @now - 15.minutes

      serialized = users_60m.map { |entry| entry.except(:last_active_at_time) }
      count_5 = users_60m.count { |u| u[:last_active_at_time] >= cutoff_5 }
      count_15 = users_60m.count { |u| u[:last_active_at_time] >= cutoff_15 }

      {
        counts: {
          last_5m: count_5,
          last_15m: count_15,
          last_60m: users_60m.size,
          staff_15m: users_60m.count { |u| u[:last_active_at_time] >= cutoff_15 && u[:role_group] == "staff" },
          client_15m: users_60m.count { |u| u[:last_active_at_time] >= cutoff_15 && u[:role_group] == "client" }
        },
        users: serialized
      }
    end

    def load_open_pay_runs
      return [] if live_company_ids.empty?

      periods = PayPeriod
        .where(company_id: live_company_ids, status: ACTIVE_PAY_RUN_STATUSES)
        .where("correction_status IS NULL OR correction_status <> ?", "voided")
        .includes(:company, :created_by)
        .order(updated_at: :desc)
        .limit(50)
        .to_a

      return [] if periods.empty?

      actor_ids = periods.flat_map { |p| [ p.approved_by_id, p.calculated_by_id, p.created_by_id ] }.compact.uniq
      actors_by_id = actor_ids.any? ? User.where(id: actor_ids).pluck(:id, :name).to_h : {}

      draft_recent_cutoff = @now - DeployReadinessEvaluator::RECENT_DRAFT_WINDOW

      periods.map do |period|
        last_touched_at = [ period.updated_at, period.approved_at, period.calculated_at ].compact.max
        actor_id = case period.status
        when "approved" then period.approved_by_id || period.calculated_by_id || period.created_by_id
        when "calculated" then period.calculated_by_id || period.created_by_id
        else period.created_by_id
        end
        last_touched_by = actors_by_id[actor_id]
        recently_touched = last_touched_at.present? && last_touched_at >= draft_recent_cutoff
        blocks_deploy = period.status.in?(%w[calculated approved]) || (period.status == "draft" && recently_touched)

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
          blocks_deploy: blocks_deploy
        }
      end
    end

    def load_pending_reviews
      return [] if live_company_ids.empty?

      items = []

      # 1. Client portal payroll submissions awaiting staff review
      submissions = PayrollSubmissionPeriod
        .where(company_id: live_company_ids, status: PENDING_SUBMISSION_STATUSES)
        .includes(:company, :status_changed_by)
        .order(updated_at: :desc)
        .limit(25)
        .to_a

      submissions.each do |sub|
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

      # 2. Unapplied payroll intake sessions on open pay periods
      intake_sessions = PayrollIntakeSession.current
        .joins(:pay_period)
        .where(company_id: live_company_ids, status: PENDING_INTAKE_STATUSES)
        .where(pay_periods: { status: ACTIVE_PAY_RUN_STATUSES })
        .includes(:company, :pay_period, :created_by, :reviewed_by)
        .order(updated_at: :desc)
        .limit(20)
        .to_a

      intake_sessions.each do |session|
        period_str = ActivityPresence::Areas.format_period_range(session.pay_period.start_date, session.pay_period.end_date)
        items << {
          id: "intake-#{session.id}",
          kind: "payroll_intake",
          kind_label: "Payroll import",
          company_id: session.company_id,
          company_name: session.company.name,
          label: "#{session.source_label.presence || session.source_type.humanize} (#{period_str})",
          status: session.status,
          status_label: session.status.humanize,
          updated_at: session.updated_at.iso8601,
          updated_at_time: session.updated_at,
          by_name: session.reviewed_by&.name || session.created_by&.name,
          href: "/companies/#{session.company_id}/pay-runs/#{session.pay_period_id}"
        }
      end

      # 3. Previewed (unapplied) time tracking imports on open pay periods
      tt_imports = TimeTrackingImport
        .joins(:pay_period)
        .where(company_id: live_company_ids, status: "previewed")
        .where(pay_periods: { status: ACTIVE_PAY_RUN_STATUSES })
        .includes({ pay_period: :company }, :time_tracking_source)
        .order(updated_at: :desc)
        .limit(15)
        .to_a

      tt_imports.each do |imp|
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

      # 4. Unreviewed OCR timecards (completed OCR, not yet reviewed or applied, last 30 days)
      ocr_groups = Timecard
        .where(company_id: live_company_ids, ocr_status: :complete, applied_to_payroll_at: nil)
        .where("created_at >= ?", @now - 30.days)
        .group(:company_id)
        .pluck(:company_id, Arel.sql("COUNT(*)"), Arel.sql("MAX(updated_at)"))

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

      # 5. Pending AIRE payroll events
      pending_aire_events = AirePayrollEvent
        .joins(:time_tracking_source)
        .where(time_tracking_sources: { company_id: live_company_ids }, verification_status: "pending")
        .includes(time_tracking_source: :company)
        .order(occurred_at: :desc)
        .limit(10)
        .to_a

      pending_aire_events.each do |evt|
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

      items
        .sort_by { |item| item[:updated_at_time] || Time.zone.at(0) }
        .reverse
    end

    def load_mid_flight_tasks
      tasks = []

      if live_company_ids.any?
        # Active check print generations (queued or processing)
        CheckPrintGeneration.active
          .where(company_id: live_company_ids)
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

        # Timecards actively running OCR right now
        Timecard
          .where(company_id: live_company_ids, ocr_status: %i[pending processing])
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

        # Active AIRE history operations
        AireHistoryOperation
          .where(company_id: live_company_ids, status: ACTIVE_AIRE_OP_STATUSES)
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

      # Active WorkHourImport (Cornerstone Tax hours refresh)
      wh_scope = WorkHourImport.active.where("lease_expires_at IS NULL OR lease_expires_at > ?", @now)
      wh_scope = wh_scope.where(organization_id: @organization_id) unless @platform_scope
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

      tasks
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

      running_count = SolidQueue::ClaimedExecution.count
      queued_count = SolidQueue::ReadyExecution.count
      blocked_count = SolidQueue::BlockedExecution.count
      failed_24h_count = SolidQueue::FailedExecution.where("created_at >= ?", @now - 24.hours).count
      worker_online = SolidQueue::Process.where(
        kind: "Worker",
        last_heartbeat_at: (@now - DependencyHealth::WORKER_HEARTBEAT_WINDOW)..
      ).exists?

      # Never expose SolidQueue::Job#arguments (could contain IDs/emails).
      # Only super_admin receives the detailed global job class list; org admins receive counts + worker status.
      jobs = if @platform_scope
        running.map { |exec| serialize_queue_job(exec.job, state: "running", timestamp: exec.created_at) } +
          queued.map { |exec| serialize_queue_job(exec.job, state: "queued", timestamp: exec.created_at) }
      else
        []
      end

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
      start_date = today - (ANALYTICS_DAYS - 1).days
      dates = (start_date..today).to_a

      # 1. Daily active users: union distinct user_ids per Guam date from both
      #    user_daily_activities (heartbeats) and audit_logs (mutations/sign-ins).
      daily_staff = Hash.new { |h, k| h[k] = Set.new }
      daily_client = Hash.new { |h, k| h[k] = Set.new }

      uda_scope = UserDailyActivity.where(activity_date: start_date..today, role_group: %w[staff client])
      uda_scope = uda_scope.where(organization_id: @organization_id) unless @platform_scope

      uda_scope.distinct.pluck(:activity_date, :role_group, :user_id).each do |date, role_group, user_id|
        (role_group == "client" ? daily_client : daily_staff)[date] << user_id
      end

      start_utc = start_date.in_time_zone(PayrollBusinessClock::TIME_ZONE).beginning_of_day.utc
      audit_scope = AuditLog
        .joins(:user)
        .where("audit_logs.created_at >= ?", start_utc)
        .where.not(users: { role: %w[employee portal_employee] })
      audit_scope = audit_scope.where(users: { organization_id: @organization_id }) unless @platform_scope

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
