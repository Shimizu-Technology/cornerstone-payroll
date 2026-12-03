# frozen_string_literal: true

module ActivityOverview
  # Evaluates whether it is quiet enough to deploy or run maintenance,
  # producing a plain-language verdict, structured blocking/advisory reasons,
  # and AIRE quiet-hours awareness in Guam local time (ChST, UTC+10).
  #
  # LEAD decision on in-progress payroll calculations:
  # Pay period calculation runs synchronously inside a staff HTTP request, so
  # the operator running it is captured by the 15-minute active-user guard
  # (any non-requester staff or client active within 15 minutes => not_safe)
  # rather than introducing a separate DB in-calculation marker.
  class DeployReadinessEvaluator
    ACTIVE_BLOCKING_WINDOW = 15.minutes
    RECENT_CAUTION_WINDOW = 30.minutes
    RECENT_DRAFT_WINDOW = 30.minutes
    # Calculated and approved pay runs only block deploys when touched recently
    # (within 2 hours) or while a check-print generation/job is active.
    # Review-to-commit work routinely spans 30–90 minutes, whereas runs left
    # untouched for hours or days (e.g. overnight or historical imports) are
    # dormant and should not hold deploys indefinitely.
    RECENT_PAY_RUN_WINDOW = 2.hours
    RECENT_SUBMISSION_WINDOW = 60.minutes
    # AIRE field staff clock-ins occur mostly between 05:00 and 20:00 Guam time.
    AIRE_ACTIVE_START_HOUR = 5
    AIRE_ACTIVE_END_HOUR = 20

    def initialize(
      now: Time.current,
      active_users_15m: [],
      active_users_15m_count: nil,
      active_users_30m: [],
      active_users_30m_count: nil,
      last_other_activity_at:,
      presence_coverage_known: nil,
      only_current_user_active:,
      in_flight_pay_runs: [],
      in_flight_pay_runs_count: nil,
      in_flight_pay_run_companies_count: nil,
      newest_in_flight_activity_at: nil,
      dormant_pay_runs_count: 0,
      dormant_pay_run_companies_count: 0,
      newest_dormant_activity_at: nil,
      queue_available: true,
      running_jobs_count:,
      queued_jobs_count:,
      blocked_jobs_count: 0,
      active_check_prints: [],
      active_check_prints_count: nil,
      active_work_hour_imports_count:,
      processing_timecards_count:,
      recent_pending_submissions_count:,
      aire_sources:,
      counts:,
      excluded_current_user: true
    )
      @now = now
      @active_users_15m_count = (active_users_15m_count.nil? ? active_users_15m.size : active_users_15m_count).to_i
      @active_users_30m_count = (active_users_30m_count.nil? ? active_users_30m.size : active_users_30m_count).to_i
      @last_other_activity_at = last_other_activity_at
      @presence_coverage_known = presence_coverage_known.nil? ? @last_other_activity_at.present? : !!presence_coverage_known
      @only_current_user_active = only_current_user_active
      @in_flight_pay_runs = in_flight_pay_runs
      @in_flight_pay_runs_count = (in_flight_pay_runs_count.nil? ? in_flight_pay_runs.size : in_flight_pay_runs_count).to_i
      @in_flight_pay_run_companies_count = if in_flight_pay_run_companies_count.nil?
        in_flight_pay_runs.filter_map { |run| run[:company_id] || run[:company_name] }.uniq.size
      else
        in_flight_pay_run_companies_count.to_i
      end
      @newest_in_flight_activity_at = newest_in_flight_activity_at
      @dormant_pay_runs_count = dormant_pay_runs_count.to_i
      @dormant_pay_run_companies_count = dormant_pay_run_companies_count.to_i
      @newest_dormant_activity_at = newest_dormant_activity_at
      @queue_available = !!queue_available
      @running_jobs_count = running_jobs_count.to_i
      @queued_jobs_count = queued_jobs_count.to_i
      @blocked_jobs_count = blocked_jobs_count.to_i
      @active_check_prints_count = (active_check_prints_count.nil? ? active_check_prints.size : active_check_prints_count).to_i
      @active_work_hour_imports_count = active_work_hour_imports_count.to_i
      @processing_timecards_count = processing_timecards_count.to_i
      @recent_pending_submissions_count = recent_pending_submissions_count.to_i
      @aire_sources = aire_sources
      @counts = counts
      @excluded_current_user = excluded_current_user
    end

    def call
      guam_now = @now.in_time_zone(PayrollBusinessClock::TIME_ZONE)
      aire = build_aire_status(guam_now)

      blocking_reasons = build_blocking_reasons
      advisory_reasons = build_advisory_reasons(aire)
      quiet_signals = build_quiet_signals(aire)

      status, headline = if blocking_reasons.any?
        [ "not_safe", "Not yet" ]
      elsif advisory_reasons.any?
        [ "caution", "Use caution" ]
      else
        [ "safe", "Looks quiet" ]
      end

      summary = build_summary(headline, blocking_reasons, advisory_reasons, quiet_signals)

      {
        status: status,
        safe_to_deploy: status == "safe",
        headline: headline,
        summary: summary,
        checked_at: @now.iso8601,
        guam_time: guam_now.strftime("%-I:%M %p ChST"),
        minutes_since_last_activity: minutes_since(@last_other_activity_at),
        presence_coverage_known: @presence_coverage_known,
        queue_available: @queue_available,
        excluded_current_user: @excluded_current_user,
        only_current_user_active: @only_current_user_active,
        blocking_reasons: blocking_reasons,
        advisory_reasons: advisory_reasons,
        quiet_signals: quiet_signals,
        pay_run_activity: build_pay_run_activity,
        aire: aire,
        counts: @counts
      }
    end

    private

    def build_blocking_reasons
      reasons = []

      # Synchronous payroll calculations run inside staff HTTP requests, so any
      # non-requester user active within 15 minutes forces not_safe even if no
      # uncommitted pay run is visible yet.
      if @active_users_15m_count.positive?
        reasons << "#{@active_users_15m_count} #{@active_users_15m_count == 1 ? 'person' : 'people'} active in the last 15 minutes"
      end

      @in_flight_pay_runs.each do |run|
        label = "#{run[:company_name]} #{run[:short_period_label]}"
        if run[:active_check_print] && run[:recently_touched] == false
          reasons << "#{label} has a check print batch generating"
          next
        end

        case run[:status]
        when "calculated"
          reasons << "#{label} is calculated (not committed)"
        when "approved"
          reasons << "#{label} is approved (not committed)"
        when "draft"
          reasons << "#{label} draft was edited in the last 30 minutes"
        end
      end

      if @in_flight_pay_runs_count > @in_flight_pay_runs.size
        remaining = @in_flight_pay_runs_count - @in_flight_pay_runs.size
        reasons << if @in_flight_pay_runs.any?
          "#{remaining} more uncommitted pay #{'run'.pluralize(remaining)} in progress"
        else
          "#{@in_flight_pay_runs_count} uncommitted pay #{'run'.pluralize(@in_flight_pay_runs_count)} in progress"
        end
      end

      unless @queue_available
        reasons << "Background job queue could not be checked"
      end

      if @active_check_prints_count.positive?
        reasons << "#{@active_check_prints_count} check print #{@active_check_prints_count == 1 ? 'batch is' : 'batches are'} currently generating"
      end

      if @queue_available && @running_jobs_count.positive?
        reasons << "#{@running_jobs_count} background #{@running_jobs_count == 1 ? 'job' : 'jobs'} running"
      end

      if @queue_available && @queued_jobs_count.positive?
        reasons << "#{@queued_jobs_count} background #{@queued_jobs_count == 1 ? 'job' : 'jobs'} queued"
      end

      if @queue_available && @blocked_jobs_count.positive?
        reasons << "#{@blocked_jobs_count} background #{@blocked_jobs_count == 1 ? 'job' : 'jobs'} waiting on a lock"
      end

      if @active_work_hour_imports_count.positive?
        reasons << "#{@active_work_hour_imports_count} Cornerstone Tax hours #{@active_work_hour_imports_count == 1 ? 'refresh is' : 'refreshes are'} in progress"
      end

      if @processing_timecards_count.positive?
        reasons << "#{@processing_timecards_count} OCR #{@processing_timecards_count == 1 ? 'timecard is' : 'timecards are'} processing"
      end

      reasons
    end

    def build_advisory_reasons(aire)
      reasons = []

      if @active_users_15m_count.zero? && @active_users_30m_count.positive?
        mins = minutes_since(@last_other_activity_at)
        reasons << "#{@active_users_30m_count} #{@active_users_30m_count == 1 ? 'person was' : 'people were'} active #{mins} minutes ago"
      elsif @active_users_15m_count.zero? && !@presence_coverage_known
        # Unknown coverage (no heartbeat and no authenticated-request last_active_at
        # recorded for other users) must not be mistaken for observed inactivity.
        reasons << if @excluded_current_user
          "User presence data is unavailable (no activity recorded yet for other users)"
        else
          "User presence data is unavailable (no user activity recorded yet)"
        end
      end

      if aire[:connected] && !aire[:in_quiet_hours]
        reasons << "AIRE clock-in hours are active (#{aire[:active_window_label]})"
      end

      if @recent_pending_submissions_count.positive?
        count = @recent_pending_submissions_count
        reasons << "#{count} client payroll #{count == 1 ? 'submission was' : 'submissions were'} updated in the last hour"
      end

      reasons
    end

    def build_quiet_signals(aire)
      signals = []

      if @active_users_15m_count.zero? && @presence_coverage_known
        mins = minutes_since(@last_other_activity_at)
        if mins.present?
          if @only_current_user_active
            signals << "only you are active (no one else for #{format_duration(mins)})"
          else
            signals << "no one active for #{format_duration(mins)}"
          end
        end
      end

      if @in_flight_pay_runs_count.zero?
        signals << "no runs mid-calculation"
      end

      if @dormant_pay_runs_count.positive?
        company_note = if @dormant_pay_run_companies_count.positive?
          " across #{@dormant_pay_run_companies_count} #{'company'.pluralize(@dormant_pay_run_companies_count)}"
        else
          ""
        end
        age_note = if (dormant_mins = minutes_since(@newest_dormant_activity_at)).present?
          " (newest touched #{format_duration(dormant_mins)} ago)"
        else
          ""
        end
        signals << "#{@dormant_pay_runs_count} dormant open #{'run'.pluralize(@dormant_pay_runs_count)}#{company_note} ignored#{age_note}"
      end

      if @queue_available && @running_jobs_count.zero? && @queued_jobs_count.zero? && @blocked_jobs_count.zero? && @active_check_prints_count.zero?
        signals << "no jobs running"
      end

      if aire[:connected] && aire[:in_quiet_hours]
        signals << "AIRE is in quiet hours"
      end

      signals
    end

    def build_summary(headline, blocking_reasons, advisory_reasons, quiet_signals)
      if blocking_reasons.any?
        "#{headline}: #{blocking_reasons.join('; ')}."
      elsif advisory_reasons.any?
        "#{headline}: #{advisory_reasons.join('; ')}."
      else
        "#{headline}: #{quiet_signals.join(', ')}."
      end
    end

    def build_pay_run_activity
      {
        active_window_minutes: (RECENT_PAY_RUN_WINDOW / 60).to_i,
        draft_window_minutes: (RECENT_DRAFT_WINDOW / 60).to_i,
        blocking_count: @in_flight_pay_runs_count,
        blocking_company_count: @in_flight_pay_run_companies_count,
        newest_blocking_activity_at: @newest_in_flight_activity_at&.iso8601,
        dormant_count: @dormant_pay_runs_count,
        dormant_company_count: @dormant_pay_run_companies_count,
        newest_dormant_activity_at: @newest_dormant_activity_at&.iso8601
      }
    end

    def build_aire_status(guam_now)
      connected = @aire_sources.any?
      hour = guam_now.hour
      in_quiet_hours = hour < AIRE_ACTIVE_START_HOUR || hour >= AIRE_ACTIVE_END_HOUR
      last_synced_at = @aire_sources.filter_map { |s| s[:last_synced_at] }.max

      note = if !connected
        "No active AIRE time-tracking connections in this scope."
      elsif in_quiet_hours
        "AIRE is in quiet hours (#{guam_now.strftime('%-I:%M %p ChST')}; clock-ins are mostly 5:00 AM–8:00 PM Guam)."
      else
        "AIRE is in active clock-in hours (#{guam_now.strftime('%-I:%M %p ChST')}; clock-ins are mostly 5:00 AM–8:00 PM Guam). Quiet window starts at 8:00 PM ChST."
      end

      {
        connected: connected,
        active_source_count: @aire_sources.size,
        in_quiet_hours: in_quiet_hours,
        guam_hour: hour,
        quiet_window_label: "8:00 PM – 5:00 AM Guam (ChST)",
        active_window_label: "5:00 AM – 8:00 PM Guam (ChST)",
        last_synced_at: last_synced_at&.iso8601,
        note: note
      }
    end

    def minutes_since(timestamp)
      return nil if timestamp.blank?

      [ ((@now - timestamp) / 60.0).floor, 0 ].max
    end

    def format_duration(minutes)
      return "less than a minute" if minutes < 1
      return "#{minutes} #{'minute'.pluralize(minutes)}" if minutes < 120

      hours = minutes / 60
      return "#{hours} #{'hour'.pluralize(hours)}" if hours < 48

      days = hours / 24
      "#{days} #{'day'.pluralize(days)}"
    end
  end
end
