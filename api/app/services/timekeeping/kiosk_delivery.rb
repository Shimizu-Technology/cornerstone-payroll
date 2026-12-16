# frozen_string_literal: true

module Timekeeping
  # The delivery rules (kiosk spec 8.10): when a late kiosk punch is
  # recorded, what the worker is told at the next sign-in, and the Didn't
  # save entries. The tablet's wall clock is never used: elapsed_ms and
  # queued_ms come from its monotonic clock.
  module KioskDelivery
    # A notice this soon after the count began is trusted to place it.
    TRUSTED_ELAPSED_MS = 10_000
    # The count runs 5 seconds after the notice.
    COUNTDOWN = 5.seconds
    # A commit this soon after the count ended keeps its arrival time.
    ON_TIME_GRACE = 10.seconds
    # Never recorded more than this before it arrived.
    MAX_BACKDATE = 20.minutes
    MAX_QUEUED_MS = 1_200_000
    MAX_ELAPSED_MS = 86_400_000
    # A notice may still close its intent this long after the grant ends.
    NOTICE_GRANT_GRACE = 24.hours
    # The sweep waits this long past the grant before marking unresolved.
    SWEEP_DELAY = 5.minutes
    PROBLEM_LOOKBACK = 7.days
    # Under this the worker is more likely just arriving and should clock in [J].
    LEAVING_REPORT_MIN_AGE = 30.minutes
    UNSAVED_LIST_WINDOW = 30.days

    module_function

    # The recorded time of a commit that arrived at `arrival` (spec 8.10):
    # 1. a trusted notice and an on-time commit keep the arrival time;
    # 2. a trusted notice and a later commit use the count's end;
    # 3. without one, the arrival time, or arrival - queued_ms past 10 s.
    # Never before the session started, never more than 20 minutes before
    # arrival, never after it.
    def recorded_at(arrival:, session_started_at:, intent:, queued_ms:)
      floor = [ session_started_at, arrival - MAX_BACKDATE ].max
      candidate = if intent&.timing_trusted
        return arrival if arrival <= intent.commit_due_at + ON_TIME_GRACE

        intent.commit_due_at
      else
        return arrival if queued_ms <= TRUSTED_ELAPSED_MS

        arrival - Rational(queued_ms, 1000)
      end
      candidate.clamp(floor, arrival).floor(6)
    end

    # Any punch recorded more than the company's late_delivery_review_seconds
    # (p1.08 B5; 120 by default) before it arrived goes to a manager [J]. A
    # normal save lands in a second or two and the tablet's fifth retry is
    # about a minute in, so only a real outage, or a commit held back on
    # purpose, gets here. MAX_BACKDATE caps how late a punch can be recorded,
    # which is why the setting stops at 600.
    def late?(arrival:, recorded_at:, threshold_seconds:)
      (arrival.to_r - recorded_at.to_r) > threshold_seconds
    end

    # The worker's newest intent from the last 7 days, on any tablet, that
    # was neither canceled nor marked handled, and what the worker is told
    # about it (spec 4.15, 8.10). current_session_id is the sign-in asking,
    # which mustn't count as the sign-in that already told them.
    def last_action_problem(company_id:, clock_subject_id:, now:, clocked_out:, current_session_id: nil)
      intent = TimekeepingKioskActionIntent.where(company_id: company_id, clock_subject_id: clock_subject_id)
        .where(received_at: (now - PROBLEM_LOOKBACK)..)
        .where("outcome IS NULL OR outcome <> 'canceled'")
        .unreviewed
        .order(received_at: :desc, id: :desc)
        .first
      return nil unless intent

      state = if intent.problem?
        "not_saved"
      elsif intent.outcome.nil?
        "unknown"
      elsif intent.outcome == "committed" && intent.outcome_attended == false &&
          !told?(intent, excluding_session_id: current_session_id)
        "saved_late"
      end
      return nil unless state

      can_report_leaving = state == "not_saved" && intent.action_kind == "clock_in" &&
        intent.commit_due_at <= now - LEAVING_REPORT_MIN_AGE && clocked_out &&
        !TimekeepingKioskLeavingReport.exists?(company_id: company_id, intent_id: intent.id)
      { intent: intent, state: state, can_report_leaving: can_report_leaving }
    end

    # No intent id: the tablet never names one (spec 8.3).
    def serialize_problem(problem, timezone)
      return nil unless problem

      {
        "state" => problem[:state],
        "action_kind" => problem[:intent].action_kind,
        "at" => problem[:intent].commit_due_at.in_time_zone(timezone).iso8601,
        "can_report_leaving" => problem[:can_report_leaving]
      }
    end

    # Told at sign-in: a later kiosk session of that worker started after
    # the outcome (idx_tk_kiosk_sessions_subject_history).
    def told?(intent, excluding_session_id: nil)
      scope = TimekeepingKioskSession.where(company_id: intent.company_id, clock_subject_id: intent.clock_subject_id)
        .where("started_at > ?", intent.outcome_at)
      scope = scope.where.not(id: excluding_session_id) if excluding_session_id
      scope.exists?
    end

    WORKER_TOLD_AT_SQL = <<~SQL.squish
      (SELECT MIN(s.started_at) FROM timekeeping_kiosk_sessions s
       WHERE s.company_id = timekeeping_kiosk_action_intents.company_id
         AND s.clock_subject_id = timekeeping_kiosk_action_intents.clock_subject_id
         AND s.started_at > timekeeping_kiosk_action_intents.outcome_at) AS worker_told_at
    SQL

    # Payroll › Site kiosks › Didn't save (spec 8.8): the last 30 days of
    # problems, open (no review row) or handled.
    def unsaved_scope(company_id:, state:, now:)
      scope = TimekeepingKioskActionIntent.where(company_id: company_id).problems
        .where(outcome_at: (now - UNSAVED_LIST_WINDOW)..)
      state == "handled" ? scope.reviewed : scope.unreviewed
    end

    def serialize_unsaved(intent, worker_told_at: nil, audience: :staff)
      review = intent.review
      session = intent.kiosk_session
      {
        id: intent.id.to_s,
        worker: { employee_id: intent.employee_id.to_s, display_name: intent.employee.full_name },
        action_kind: intent.action_kind,
        at: intent.commit_due_at.iso8601,
        outcome: intent.outcome,
        outcome_reason: intent.outcome_reason,
        site: session&.site ? { id: session.site_id.to_s, name: session.site.name } : nil,
        tablet: { id: intent.kiosk_device_id.to_s, name: intent.kiosk_device.name },
        worker_told_at: worker_told_at&.iso8601,
        leaving_reported_at: intent.leaving_report&.reported_at&.iso8601,
        handled: review ? {
          by: { id: review.actor_user_id.to_s, name: review.actor_user&.name },
          at: review.created_at.iso8601,
          note: (review.note unless audience == :client && !review.actor_user&.client?)
        } : nil
      }
    end
  end
end
