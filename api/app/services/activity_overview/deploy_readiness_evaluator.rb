# frozen_string_literal: true

module ActivityOverview
  # Evaluates whether it is quiet enough to deploy or run maintenance,
  # producing a plain-language verdict, structured blocking/advisory reasons,
  # and AIRE quiet-hours awareness in Guam local time (ChST, UTC+10).
  class DeployReadinessEvaluator
    ACTIVE_BLOCKING_WINDOW = 15.minutes
    RECENT_CAUTION_WINDOW = 30.minutes
    RECENT_DRAFT_WINDOW = 30.minutes
    RECENT_SUBMISSION_WINDOW = 60.minutes
    # AIRE field staff clock-ins occur mostly between 05:00 and 20:00 Guam time.
    AIRE_ACTIVE_START_HOUR = 5
    AIRE_ACTIVE_END_HOUR = 20

    def initialize(
      now: Time.current,
      active_users_15m:,
      active_users_30m:,
      last_other_activity_at:,
      only_current_user_active:,
      in_flight_pay_runs:,
      running_jobs_count:,
      queued_jobs_count:,
      active_check_prints:,
      active_work_hour_imports_count:,
      processing_timecards_count:,
      recent_pending_submissions_count:,
      aire_sources:,
      counts:,
      excluded_current_user: true
    )
      @now = now
      @active_users_15m = active_users_15m
      @active_users_30m = active_users_30m
      @last_other_activity_at = last_other_activity_at
      @only_current_user_active = only_current_user_active
      @in_flight_pay_runs = in_flight_pay_runs
      @running_jobs_count = running_jobs_count
      @queued_jobs_count = queued_jobs_count
      @active_check_prints = active_check_prints
      @active_work_hour_imports_count = active_work_hour_imports_count
      @processing_timecards_count = processing_timecards_count
      @recent_pending_submissions_count = recent_pending_submissions_count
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
        excluded_current_user: @excluded_current_user,
        only_current_user_active: @only_current_user_active,
        blocking_reasons: blocking_reasons,
        advisory_reasons: advisory_reasons,
        quiet_signals: quiet_signals,
        aire: aire,
        counts: @counts
      }
    end

    private

    def build_blocking_reasons
      reasons = []

      if @active_users_15m.any?
        count = @active_users_15m.size
        reasons << "#{count} #{count == 1 ? 'person' : 'people'} active in the last 15 minutes"
      end

      @in_flight_pay_runs.each do |run|
        label = "#{run[:company_name]} #{run[:short_period_label]}"
        case run[:status]
        when "calculated"
          reasons << "#{label} is calculated (not committed)"
        when "approved"
          reasons << "#{label} is approved (not committed)"
        when "draft"
          reasons << "#{label} draft was edited in the last 30 minutes"
        end
      end

      if @active_check_prints.any?
        count = @active_check_prints.size
        reasons << "#{count} check print #{count == 1 ? 'batch is' : 'batches are'} currently generating"
      end

      if @running_jobs_count.positive?
        reasons << "#{@running_jobs_count} background #{@running_jobs_count == 1 ? 'job' : 'jobs'} running"
      end

      if @queued_jobs_count.positive?
        reasons << "#{@queued_jobs_count} background #{@queued_jobs_count == 1 ? 'job' : 'jobs'} queued"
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

      if @active_users_15m.empty? && @active_users_30m.any?
        mins = minutes_since(@last_other_activity_at)
        count = @active_users_30m.size
        reasons << "#{count} #{count == 1 ? 'person was' : 'people were'} active #{mins} minutes ago"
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

      if @active_users_15m.empty?
        mins = minutes_since(@last_other_activity_at)
        if mins.nil?
          signals << (@only_current_user_active ? "only you are active right now" : "no recent user activity")
        elsif @only_current_user_active
          signals << "only you are active (no one else for #{format_duration(mins)})"
        else
          signals << "no one active for #{format_duration(mins)}"
        end
      end

      if @in_flight_pay_runs.empty?
        signals << "no runs mid-calculation"
      end

      if @running_jobs_count.zero? && @queued_jobs_count.zero? && @active_check_prints.empty?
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
