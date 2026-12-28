# frozen_string_literal: true

require "digest"
require "json"

module Timekeeping
  # Ordinary-shift auto-approval at phone or kiosk clock-out (p3.09, #882).
  #
  # Off by default. Runs inside the caller's locked clock-out transaction
  # without acquiring conflicting locks. Any exception, overtime, hours alert,
  # schedule/attendance exception, missing required work details, manual
  # recovery / auto-close, locked period, or shift needing a different reviewer
  # remains pending in manager review.
  #
  # Hours a worker typed or changed always wait for a person, whatever this
  # setting says (Dec 22, 2026): Log completed work and Record work
  # (manual_recovery), a recovered missed clock-out, "I stopped earlier",
  # and a change request. So does a shift that crosses into another pay
  # period or overlaps another shift.
  module AutoApproval
    module_function

    def evaluate_and_approve!(company:, activation:, subject:, shift:, occurred_at:, capture_channel:)
      TimekeepingShiftReviewDecision.transaction(requires_new: true) do
        evaluate_and_approve_in_savepoint!(
          company: company,
          activation: activation,
          subject: subject,
          shift: shift,
          occurred_at: occurred_at,
          capture_channel: capture_channel
        )
      end
    rescue Timekeeping::PolicyEvaluator::AmbiguousCrossDateAllocationError
      shift.association(:review_decisions).reset if shift.respond_to?(:association)
      nil
    rescue StandardError => error
      shift.association(:review_decisions).reset if shift.respond_to?(:association)
      Rails.error.report(error, handled: true, context: { company_id: company&.id, shift_id: shift&.id })
      nil
    end

    def evaluate_and_approve_in_savepoint!(company:, activation:, subject:, shift:, occurred_at:, capture_channel:)
      return nil unless ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY)

      rules = Timekeeping::ClockRules.for(company)
      return nil unless rules.auto_approval_on?
      # A real company holds its open clock rules switch until the clock-out commits.
      return nil unless Timekeeping::ClockRules.hold_opt_in?(company)
      return nil unless %w[phone kiosk].include?(capture_channel)
      return nil unless shift.completed? && %w[phone kiosk].include?(shift.entry_source)

      # AIRE's ceiling is the elapsed shift, clock-in to clock-out including
      # every break, not the net worked time: a 7h45m shift with a 30-minute
      # unpaid lunch is 8h15m long and stays in review under an 8h maximum.
      worked_seconds = shift.worked_seconds.to_i
      return nil unless worked_seconds.positive?
      return nil unless shift.clocked_in_at && shift.clocked_out_at

      # Rounded like every other shift interval, so a fraction over the maximum isn't cut off.
      elapsed_seconds = TimekeepingShift.rounded_interval_seconds(shift.clocked_in_at, shift.clocked_out_at)
      return nil unless elapsed_seconds.positive? && elapsed_seconds <= rules.auto_approve_max_minutes * 60

      return nil if TimekeepingShiftAutoClosure.exists?(company_id: company.id, shift_id: shift.id)
      # A flagged long break waits for a person, as ShiftReview refuses to
      # approve it by hand. With no correction yet, every flag is unsettled.
      return nil if TimekeepingShiftException.exists?(company_id: company.id, shift_id: shift.id,
        exception_type: Timekeeping::ShiftReview::LONG_BREAK_REVIEW_TYPE)
      return nil if TimekeepingRecoveryEvent.exists?(company_id: company.id, shift_id: shift.id)
      return nil if TimekeepingPunch.where(company_id: company.id, shift_id: shift.id, capture_channel: "manual_recovery").exists?
      return nil if location_flagged?(company: company, shift: shift)
      return nil if TimekeepingShiftCorrection.exists?(company_id: company.id, shift_id: shift.id)
      return nil if TimekeepingShiftReviewDecision.exists?(company_id: company.id, shift_id: shift.id)
      return nil if worker_stated_time?(company: company, shift: shift)
      return nil if overlaps_another_shift?(company: company, shift: shift)

      breaks = shift.breaks.not_undone.where(company_id: company.id).chronological.to_a
      return nil if breaks.any? { |brk| !brk.completed? || brk.on_duty_meal? }

      from_date, to_date = Timekeeping::PeriodLocks.shift_dates(shift)
      return nil if Timekeeping::PeriodLocks.covering_lock(company_id: company.id, from: from_date, to: to_date).present?
      return nil if crosses_pay_period?(company: company, from_date: from_date, to_date: to_date)

      group_id = Timekeeping::ShiftReview.resolve_shift_review_group_id(shift: shift, lock: "FOR SHARE")
      return nil unless group_id

      review_group = TimekeepingReviewGroup.where(company_id: company.id, id: group_id).lock("FOR SHARE").first
      return nil unless review_group

      return nil if needs_different_reviewer?(company: company, employee_id: subject.employee_id)
      return nil if missing_required_work_details?(company: company, shift: shift)
      return nil if attendance_exception?(company: company, subject: subject, shift: shift, rules: rules)

      snapshot = Timekeeping::ShiftReview.new.effective_review_snapshot_for_shift(
        company: company,
        shift: shift,
        now: occurred_at,
        breaks: breaks
      )
      return nil if compliance_or_policy_exception?(snapshot)

      hours_alert = Timekeeping::HoursAlerts.for_shifts(
        company: company,
        shifts: [ shift ],
        now: occurred_at,
        rules: rules
      )[shift.id]
      return nil if hours_alert&.dig("triggered") == true

      policy_facts = snapshot[:policy_facts]
      effective_calendar = snapshot[:effective_calendar]
      material_fp = snapshot[:material_evidence_fingerprint]
      max_label = format_max_length(rules.auto_approve_max_minutes)
      reason = "Automatically approved as an ordinary shift within the #{max_label} limit."
      action_key = "auto-approve-#{shift.id}"
      fingerprint = Digest::SHA256.hexdigest(
        JSON.generate(
          action: "auto_approve_shift",
          company_id: company.id,
          clock_subject_id: subject.id,
          shift_id: shift.id,
          auto_approve_max_minutes: rules.auto_approve_max_minutes,
          material_evidence_fingerprint: material_fp
        )
      )

      decision = TimekeepingShiftReviewDecision.create!(
        company: company,
        clock_subject: subject,
        employee_id: subject.employee_id,
        shift: shift,
        module_switch: activation,
        review_group: review_group,
        actor_user: nil,
        decision_source: "auto_approval",
        review_batch: nil,
        decision_number: 1,
        supersedes_decision: nil,
        shift_correction: nil,
        target_source_revision: 0,
        review_status: "approved",
        overtime_authorization_status: "not_applicable",
        compensable_worked_seconds: effective_calendar[:worked_seconds],
        reason: reason,
        action_key: action_key,
        request_fingerprint: fingerprint,
        decided_at: occurred_at,
        metadata: {
          "author" => "system",
          "decision_source" => "auto_approval",
          "auto_approved" => true,
          "auto_approve_max_minutes" => rules.auto_approve_max_minutes,
          "capture_channel" => capture_channel,
          "prior_review_status" => "pending",
          "overtime_flagged" => false,
          "weekly_worked_seconds" => policy_facts[:weekly_worked_seconds],
          "weekly_overtime_seconds" => policy_facts[:weekly_overtime_seconds],
          "work_profile_pay_basis" => policy_facts.dig(:work_profile, "pay_basis"),
          "work_profile_overtime_status" => policy_facts.dig(:work_profile, "overtime_status"),
          "workweek_starts_on_weekday" => policy_facts.dig(:workweek, "starts_on_weekday"),
          "material_evidence_fingerprint" => material_fp
        }
      )

      AuditLog.record!(
        actor: AuditActor.system_job("Timekeeping::AutoApproval"),
        user: nil,
        organization_id: company.organization_id,
        company_id: company.id,
        action: "timekeeping_shift_review#auto_approve",
        record_type: "TimekeepingShiftReviewDecision",
        record_id: decision.id,
        metadata: {
          shift_id: shift.id,
          clock_subject_id: subject.id,
          employee_id: subject.employee_id,
          review_group_id: review_group.id,
          decision_number: decision.decision_number,
          review_status: "approved",
          decision_source: "auto_approval",
          capture_channel: capture_channel,
          compensable_worked_seconds: decision.compensable_worked_seconds,
          auto_approve_max_minutes: rules.auto_approve_max_minutes,
          reason: decision.reason
        }
      )

      shift.association(:review_decisions).reset
      decision
    end

    # Times the worker stated rather than punched ("I stopped earlier" on the
    # kiosk), or a change the worker asked for. The callers already skip these;
    # this keeps the rule in one place.
    def worker_stated_time?(company:, shift:)
      TimekeepingPunch.where(company_id: company.id, shift_id: shift.id).not_undone
        .where("metadata ->> 'stopped_earlier' = 'true'").exists? ||
        TimekeepingShiftChangeRequest.exists?(company_id: company.id, shift_id: shift.id)
    end

    # Clocking refuses overlaps, so this only holds a shift some other path let through.
    def overlaps_another_shift?(company:, shift:)
      TimekeepingShift.not_undone.where(company_id: company.id, clock_subject_id: shift.clock_subject_id)
        .where.not(id: shift.id)
        .overlapping_raw_or_effective_interval(shift.clocked_in_at, shift.clocked_out_at)
        .exists?
    end

    # An overnight shift whose first and last Guam days fall in different pay
    # periods waits for a person. Each day is still paid in its own period;
    # the review just confirms the split. Fails closed:
    # - regular pay period rows decide when either day has one (a last day no
    #   period covers yet, while the first day's does, counts as crossing);
    # - with no rows for either day, the company's confirmed pay schedule
    #   decides where its periods break;
    # - with neither, or a hand-entered schedule, any shift over two Guam days waits.
    def crosses_pay_period?(company:, from_date:, to_date:)
      return false if from_date == to_date

      covering = lambda do |date|
        PayPeriod.portal_submission_runs.where(company_id: company.id)
          .where("start_date <= ? AND end_date >= ?", date, date).order(:id).pluck(:id)
      end
      from_ids = covering.call(from_date)
      to_ids = covering.call(to_date)
      return from_ids != to_ids if from_ids.any? || to_ids.any?

      from_period = scheduled_period_containing(company: company, date: from_date)
      to_period = scheduled_period_containing(company: company, date: to_date)
      from_period.nil? || to_period.nil? || from_period != to_period
    end

    # [start_date, end_date] of the confirmed pay schedule's period holding
    # `date`, or nil when there is no confirmed schedule or it is entered by hand.
    def scheduled_period_containing(company:, date:)
      schedule = CompanyPaySchedule.for_date(company.id, date)
      return nil unless schedule&.confirmed?

      periods = CertifiedPayroll::ScheduleAlignment.project(schedule, date)
      periods&.find { |start_date, end_date| date.between?(start_date, end_date) }
    end

    # Workers who also hold reviewer privileges for this company (time
    # supervisor, payroll staff, admin, or active review-group reviewer) cannot
    # self-review and require a different human reviewer.
    def needs_different_reviewer?(company:, employee_id:)
      return false if employee_id.nil?

      linked_user_ids = EmployeeAccountLink.where(company_id: company.id, employee_id: employee_id).distinct.pluck(:user_id)
      return false if linked_user_ids.empty?

      return true if TimekeepingReviewGroupReviewer.active.where(company_id: company.id, user_id: linked_user_ids).exists?

      User.where(id: linked_user_ids).any? do |user|
        Timekeeping::ShiftReview.can_review_company?(user: user, company: company) ||
          Timekeeping::ClientAccess.manager?(user, company)
      end
    end

    def missing_required_work_details?(company:, shift:)
      setting = Timekeeping::WorkLines.settings_for(company)
      return false unless setting.required_from

      attribution = shift.work_attribution
      missing = Timekeeping::WorkLines.missing_details(
        client_id: attribution&.client_choice_id,
        category_id: attribution&.category_choice_id,
        category_source_id: attribution&.category_source_id,
        task_id: attribution&.task_choice_id,
        work_date: shift.clock_in_work_date,
        setting: setting,
        categories_with_tasks: Timekeeping::WorkLines.categories_with_active_tasks(company)
      )
      missing.any?
    end

    # Review lists a flagged location check as an exception (p3.03). A punch with no
    # location check at all is fine; one that has a check without a clean "allowed"
    # decision (flagged, blocked, missing or null) keeps the shift pending.
    def location_flagged?(company:, shift:)
      TimekeepingPunch.where(company_id: company.id, shift_id: shift.id).not_undone
        .where("jsonb_typeof(metadata -> 'location_check') IS NOT NULL AND jsonb_typeof(metadata -> 'location_check') <> 'null'")
        .where("COALESCE(metadata -> 'location_check' ->> 'decision', '') <> 'allowed'")
        .exists?
    end

    def attendance_exception?(company:, subject:, shift:, rules:)
      attendance = shift.attendance
      if attendance
        return true if attendance.unscheduled_review_required?
        return true if attendance.attendance_status == "late"

        return scheduled_window_exception?(
          shift: shift,
          scheduled_starts_at: attendance.scheduled_starts_at,
          scheduled_ends_at: attendance.scheduled_ends_at,
          early_window_minutes: attendance.early_clock_in_minutes,
          clock_out_grace_minutes: rules.clock_out_grace_minutes
        )
      end

      evaluation = Timekeeping::Attendance.evaluate_clock_in(
        company: company,
        clock_subject: subject,
        at: shift.clocked_in_at,
        enforce_window: false,
        rules: rules
      )
      return true if evaluation.unscheduled_review_required?
      return true if evaluation.attendance_status == "late"

      scheduled = evaluation.scheduled_shift
      return false unless scheduled

      scheduled_window_exception?(
        shift: shift,
        scheduled_starts_at: scheduled.starts_at,
        scheduled_ends_at: scheduled.ends_at,
        early_window_minutes: evaluation.early_clock_in_minutes,
        clock_out_grace_minutes: rules.clock_out_grace_minutes
      )
    end

    def scheduled_window_exception?(shift:, scheduled_starts_at:, scheduled_ends_at:, early_window_minutes:, clock_out_grace_minutes: 0)
      return false unless scheduled_starts_at.present? && scheduled_ends_at.present?

      # The early clock-in window only widens the clock-in side. The clock rules'
      # clock-out grace (0 by default) is the only slack at the end: a clock-out
      # more than that before or after the scheduled end needs a review. Grace
      # never excuses overtime, which is judged later on the time actually worked.
      window = [ early_window_minutes.to_i, 0 ].max
      grace = clock_out_grace_minutes.to_i.clamp(0, TimekeepingClockRule::MAX_CLOCK_OUT_GRACE_MINUTES).minutes
      return true if shift.clocked_in_at < scheduled_starts_at - window.minutes
      return true if shift.clocked_out_at < scheduled_ends_at - grace
      return true if shift.clocked_out_at > scheduled_ends_at + grace

      false
    end

    def compliance_or_policy_exception?(snapshot)
      policy_summary = snapshot[:policy_summary]
      policy_facts = snapshot[:policy_facts]

      snapshot[:all_applicable_exceptions].any? ||
        policy_summary["meal_waiver_pending_employer_attestation"] ||
        policy_summary["split_shift_exceeds_14_hours"] ||
        policy_summary["split_shift_emergency_pending_approval"] ||
        (policy_summary["meal_required"] && !policy_summary["qualifying_unpaid_meal_taken"] && !policy_summary["meal_waiver_effective"]) ||
        (policy_summary["meal_waiver_recorded"] && !policy_summary["meal_waiver_effective"]) ||
        policy_summary["minor_break_missing"] ||
        policy_facts[:overtime_flagged] ||
        policy_facts[:midweek_workweek_change]
    end

    def format_max_length(minutes)
      hours = minutes / 60
      rem = minutes % 60
      if rem.zero?
        "#{hours}h"
      elsif hours.zero?
        "#{rem}m"
      else
        "#{hours}h #{rem}m"
      end
    end
  end
end
