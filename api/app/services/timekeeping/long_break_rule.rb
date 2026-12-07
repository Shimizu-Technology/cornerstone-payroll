# frozen_string_literal: true

module Timekeeping
  # The long-break pay rule (kiosk spec 4.19, 8.11). A break whose length, at
  # the moment it ends, is over its limit is never saved unpaid: it saves as
  # paid with fully_relieved unknown, and the same transaction writes a
  # long_break_review exception for the manager. Every path that ends a break
  # or creates a completed one calls apply: the kiosk (with and without
  # clock-out), phone end_break, phone recovery of a missed clock-out and phone
  # recovery of an outage shift. A manager's shift correction is the review
  # itself, so it isn't a caller.
  module LongBreakRule
    LIMITS = { "unpaid_meal" => 90.minutes, "on_duty_meal" => 90.minutes, "paid_rest" => 30.minutes }.freeze
    # still_on_break and forgot_break_end are the kiosk check's answers; none
    # is every path that didn't ask (an old client, a crossing, the phone).
    WORKER_ANSWERS = %w[still_on_break forgot_break_end none].freeze

    module_function

    # Exact and unrounded, the arithmetic evaluate_compensation uses, so a
    # meal of 90:00.0 isn't long and one of 90:00.4 is.
    def long?(break_type:, started_at:, ended_at:)
      (ended_at.to_r - started_at.to_r) > LIMITS.fetch(break_type).to_r
    end

    # Call before TimekeepingBreak.evaluate_compensation and pass it the
    # returned fully_relieved. Only breaks strictly over their unrounded limit
    # trigger the long-break pay override, so a client cannot force a short
    # break paid via break_check (spec 8.11).
    def apply(break_type:, started_at:, ended_at:, requested_relief:, worker_answer:, break_id: nil)
      answer = worker_answer.presence || "none"
      raise ArgumentError, "Unknown long-break answer: #{answer}" unless WORKER_ANSWERS.include?(answer)

      unless long?(break_type: break_type, started_at: started_at, ended_at: ended_at)
        return { long: false, fully_relieved: requested_relief, exception: nil }
      end

      {
        long: true,
        fully_relieved: nil,
        exception: {
          break_id: break_id,
          break_type: break_type,
          open_seconds: TimekeepingBreak.actual_interval_seconds(started_at, ended_at),
          threshold_seconds: LIMITS.fetch(break_type).to_i,
          worker_answer: answer,
          worker_said_relieved: requested_relief
        }
      }
    end

    # The session payload's active_break.open_check (spec 8.3). The client
    # never decides from the tablet clock.
    def open_check(brk, at:)
      return { "state" => "ok" } unless long?(break_type: brk.break_type, started_at: brk.started_at, ended_at: at)

      {
        "state" => "long",
        "open_seconds" => TimekeepingBreak.actual_interval_seconds(brk.started_at, at),
        "threshold_seconds" => LIMITS.fetch(brk.break_type).to_i
      }
    end

    # Writes the long_break_review for a completed break. channel holds the
    # capture channel and its actor or kiosk ids.
    def record_review!(brk:, exception:, recorded_at:, client_action_key:, channel:)
      ReviewExceptions.record!(
        company_id: brk.company_id,
        clock_subject_id: brk.clock_subject_id,
        employee_id: brk.employee_id,
        shift_id: brk.shift_id,
        module_switch_id: brk.module_switch_id,
        exception_type: "long_break_review",
        authority_kind: "worker_report",
        recorded_at: recorded_at,
        work_date: brk.start_work_date,
        workweek_started_on: brk.workweek_started_on,
        timezone: brk.timezone,
        reason: review_reason(exception),
        evidence_summary: evidence_summary(exception, brk: brk),
        client_action_key: client_action_key,
        metadata: {
          "break_id" => brk.id.to_s,
          "break_type" => exception[:break_type],
          "open_seconds" => exception[:open_seconds],
          "threshold_seconds" => exception[:threshold_seconds],
          "worker_answer" => exception[:worker_answer],
          "worker_said_relieved" => exception[:worker_said_relieved]
        },
        **channel
      )
    end

    def review_reason(exception)
      answer_note =
        case exception[:worker_answer]
        when "still_on_break" then " Worker's answer: still on break."
        when "forgot_break_end" then " Worker's answer: forgot to end break."
        else ""
        end
      "The break was longer than its limit, so it stays paid until a manager checks it.#{answer_note}"
    end

    def evidence_summary(exception, brk: nil)
      type = exception[:break_type].tr("_", " ")
      interval =
        if brk&.started_at && brk&.ended_at
          tz = ActiveSupport::TimeZone[brk.timezone] || ActiveSupport::TimeZone["Pacific/Guam"]
          " from #{brk.started_at.in_time_zone(tz).strftime('%-I:%M %p')} to #{brk.ended_at.in_time_zone(tz).strftime('%-I:%M %p')}"
        else
          ""
        end
      "#{type.capitalize} open #{duration_words(exception[:open_seconds])}#{interval}; " \
        "limit #{duration_words(exception[:threshold_seconds])}. Worker answer: #{exception[:worker_answer].tr('_', ' ')}."
    end

    def duration_words(seconds)
      hours, rest = seconds.divmod(3600)
      minutes = rest / 60
      hours.positive? ? "#{hours} h #{minutes} min" : "#{minutes} min"
    end
  end
end
