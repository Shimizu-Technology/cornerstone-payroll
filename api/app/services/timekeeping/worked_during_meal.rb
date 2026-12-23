# frozen_string_literal: true

module Timekeeping
  # "I worked during lunch" (W-B safety valve, 29 CFR 785.19). With the
  # after-lunch question off, a lunch that met its minimum counts as unpaid by
  # company policy; this is how the worker says it wasn't a real break.
  #
  # Append-only: the report is a worker_report exception
  # (meal_interruption_report) on the shift, one per lunch. It never changes
  # the break and never writes a review decision. Because every exception on a
  # shift is part of its review evidence, a new report also takes back an
  # earlier approval (auto or manual): the shift is pending again until the
  # supervisor marks the lunch paid (ShiftReview correction with
  # worked_meal_break_ids) or approves it as recorded.
  #
  # Allowed until the time is out of the worker's hands: a locked period, a
  # date another time source owns (PeriodOwnershipFence), a saved hours export
  # or a payroll run the hours were applied to each refuse with "ask your
  # manager", the supervisor's path.
  #
  # The caller holds the worker's clock subject (phone worker locks or kiosk
  # session locks) and passes the locked company and activation; this locks
  # the shift and break.
  module WorkedDuringMeal
    TYPE = TimekeepingShiftException::MEAL_INTERRUPTION_REPORT
    NOTE_MAX = 500
    # How far back the kiosk offers the button (W-B2: the post-lunch screen
    # and the next PIN entry).
    KIOSK_LOOKBACK = 36.hours
    REASON = "The worker says they worked during this lunch, so it should be paid. A manager needs to check it."

    Outcome = Data.define(:exception, :replayed)

    module_function

    # channel: { capture_channel: "phone", actor_user:, employee_account_link: }
    #       or { capture_channel: "kiosk", kiosk_device:, kiosk_session: }.
    def file!(company:, activation:, subject:, break_id:, action_key:, note:, channel:, error_class:, now: Time.current.floor(6))
      existing_by_key = TimekeepingShiftException.find_by(company_id: company.id, clock_subject_id: subject.id,
        client_action_key: action_key)
      if existing_by_key
        unless existing_by_key.exception_type == TYPE && existing_by_key.metadata.to_h["break_id"].to_s == break_id.to_s
          raise error_class.new("action_key_conflict", "This action key was already used for a different request.")
        end

        return Outcome.new(exception: existing_by_key, replayed: true)
      end

      # Canonical lock order: the shift, then its break.
      breaks = TimekeepingBreak.where(company_id: company.id, clock_subject_id: subject.id)
      shift_id = breaks.where(id: break_id).pick(:shift_id)
      shift = shift_id && TimekeepingShift.where(company_id: company.id, clock_subject_id: subject.id).lock("FOR UPDATE").find_by(id: shift_id)
      raise error_class.new("break_not_found", "That lunch wasn't found.") unless shift && !shift.undone?

      brk = breaks.where(shift_id: shift.id).lock("FOR UPDATE").find_by(id: break_id)
      raise error_class.new("break_not_found", "That lunch wasn't found.") unless brk

      refusal = refusal_for(brk)
      raise error_class.new(*refusal) if refusal

      already = TimekeepingShiftException.where(company_id: company.id, shift_id: shift.id, exception_type: TYPE)
        .find_by("metadata ->> 'break_id' = ?", brk.id.to_s)
      return Outcome.new(exception: already, replayed: true) if already

      # The effective correction, read under the shift lock: a lunch a
      # manager already marked paid has nothing left to report, and the
      # corrected dates count for every guard below.
      latest_correction = shift.corrections.where(company_id: company.id).latest_first.first
      if ShiftReview.worked_meal_break_ids_from(latest_correction).include?(brk.id)
        raise error_class.new("lunch_already_paid", "A manager already marked this lunch paid, so there's nothing to report.")
      end

      refuse_out_of_reach!(company: company, subject: subject, shift: shift, brk: brk, error_class: error_class,
        correction: latest_correction)

      exception = ReviewExceptions.record!(
        company_id: company.id,
        clock_subject_id: subject.id,
        employee_id: subject.employee_id,
        shift_id: shift.id,
        module_switch_id: activation.id,
        exception_type: TYPE,
        authority_kind: "worker_report",
        recorded_at: now,
        work_date: brk.start_work_date,
        workweek_started_on: brk.workweek_started_on,
        timezone: brk.timezone,
        reason: REASON,
        evidence_summary: evidence_summary(brk, note),
        client_action_key: action_key,
        metadata: {
          "break_id" => brk.id.to_s,
          "break_type" => brk.break_type,
          "break_type_label" => brk.break_type_label,
          "duration_seconds" => brk.duration_seconds,
          "started_at" => brk.started_at.utc.iso8601(6),
          "ended_at" => brk.ended_at.utc.iso8601(6),
          "meal_relief_source" => brk.meal_relief_source,
          "worker_note" => note
        }.compact,
        **channel
      )
      Outcome.new(exception: exception, replayed: false)
    end

    # Why this break can't be reported, as [code, message], or nil.
    def refusal_for(brk)
      return [ "break_not_reportable", "Only a finished lunch can be reported." ] unless brk.completed?
      unless brk.unpaid_meal?
        return [ "break_not_reportable", "Only an unpaid lunch can be reported. Rest breaks and on-duty meals are already paid." ]
      end
      return [ "lunch_already_paid", "This lunch is already paid, so there's nothing to report." ] if brk.paid?

      nil
    end

    def refuse_out_of_reach!(company:, subject:, shift:, brk:, error_class:, correction: nil)
      dates = [ shift.clock_in_work_date, shift.clock_out_work_date, brk.start_work_date, brk.end_work_date,
                correction&.corrected_clock_in_work_date, correction&.corrected_clock_out_work_date ].compact.uniq
      if PeriodLocks.covering_lock(company_id: company.id, from: dates.min, to: dates.max)
        raise error_class.new("period_locked", "This time is already locked for payroll. Ask your manager to mark the lunch paid.")
      end
      if (block = PeriodOwnershipFence.native_block(company: company.id, work_dates: dates, kind: :open))
        raise error_class.new(block.code, "This time is handled outside this time clock. Ask your manager to mark the lunch paid.",
          details: block.details)
      end
      HoursReport::ExportGuard.lock!(company)
      covering = HoursReport::ExportGuard.covering(
        company: company, work_dates: dates, person_key: "employee:#{subject.employee_id}",
        group_id: ShiftReview.resolve_shift_review_group_id(shift: shift, lock: "FOR SHARE")
      )
      if covering.any?
        raise error_class.new("entry_in_saved_export",
          "This shift is already in a saved hours export. Ask your manager to mark the lunch paid.")
      end
      return unless payroll_applied?(company, dates)

      raise error_class.new("payroll_applied", "This time was already sent to payroll. Ask your manager to mark the lunch paid.")
    end

    # Native hours applied to a pay run whose dates cover the lunch.
    def payroll_applied?(company, dates)
      NativeTimePayApplication.joins("INNER JOIN pay_periods ON pay_periods.id = native_time_pay_applications.pay_period_id")
        .where(company_id: company.id)
        .where("pay_periods.start_date <= ? AND pay_periods.end_date >= ?", dates.max, dates.min)
        .exists?
    end

    def evidence_summary(brk, note)
      tz = ActiveSupport::TimeZone[brk.timezone] || ActiveSupport::TimeZone[PayrollBusinessClock::TIME_ZONE]
      label = brk.break_type_label.presence || "Lunch"
      interval = "#{brk.started_at.in_time_zone(tz).strftime('%-I:%M %p')} to #{brk.ended_at.in_time_zone(tz).strftime('%-I:%M %p')}"
      summary = "#{label} #{interval} (#{LongBreakRule.duration_words(brk.duration_seconds.to_i)}) was saved unpaid. " \
        "The worker reported working during it."
      summary += " Worker's note: #{note}" if note.present?
      summary.truncate(1000)
    end

    def normalize_note!(raw, error_class:)
      return nil if raw.nil? || raw == ""
      raise error_class.new("invalid_note", "The note must be text.") unless raw.is_a?(String)

      value = raw.strip
      raise error_class.new("invalid_note", "Keep the note to #{NOTE_MAX} characters.") if value.length > NOTE_MAX

      value.presence
    end

    # The lunches a worker may still report, newest first: completed unpaid
    # meals of these shifts with no report yet, leaving out any lunch the
    # shift's latest correction already marked paid.
    def reportable_breaks(company_id:, shifts:)
      shift_ids = shifts.map(&:id)
      return [] if shift_ids.empty?

      reported = TimekeepingShiftException.where(company_id: company_id, shift_id: shift_ids, exception_type: TYPE)
        .pluck(Arel.sql("metadata ->> 'break_id'")).to_set
      corrected_paid = TimekeepingShiftCorrection.where(company_id: company_id, shift_id: shift_ids).latest_first
        .group_by(&:shift_id).values.flat_map { |corrections| ShiftReview.worked_meal_break_ids_from(corrections.first) }.to_set
      TimekeepingBreak.where(company_id: company_id, shift_id: shift_ids, break_type: "unpaid_meal", status: "completed", paid: false)
        .order(started_at: :desc, id: :desc)
        .reject { |brk| reported.include?(brk.id.to_s) || corrected_paid.include?(brk.id) }
    end

    def serialize(exception)
      data = exception.metadata.to_h
      {
        "id" => exception.id.to_s,
        "shift_id" => exception.shift_id.to_s,
        "break_id" => data["break_id"],
        "recorded_at" => exception.recorded_at.utc.iso8601(6),
        "capture_channel" => exception.capture_channel,
        "status" => "waiting_for_manager"
      }
    end

    def serialize_reportable(brk)
      {
        "break_id" => brk.id.to_s,
        "shift_id" => brk.shift_id.to_s,
        "label" => brk.break_type_label.presence || "Lunch",
        "started_at" => brk.started_at.utc.iso8601(6),
        "ended_at" => brk.ended_at.utc.iso8601(6),
        "duration_seconds" => brk.duration_seconds
      }
    end
  end
end
