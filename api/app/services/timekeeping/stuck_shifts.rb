# frozen_string_literal: true

module Timekeeping
  # Stuck time (p2.09): a shift left open 12 hours without a clock-out closes
  # into manager review, with the system recorded as its author.
  #
  # The shift keeps its original clock-in and closes at the 12-hour mark (or
  # the start of a break still open after it), never at the time the sweep
  # noticed, so it doesn't claim hours nobody recorded. It stays pending review
  # and is never approved here; the reviewer corrects it to the actual end
  # time. A TimekeepingShiftAutoClosure row and an audit log entry record the
  # close. Work dated on or after the required-details date that misses its
  # client, category or task shows in Unassigned like any other completed
  # session, and the record notes it.
  #
  # Exactly one clock-out survives a race with the worker, a kiosk or a
  # reviewer: every path takes the worker's TimekeepingClockSubject and then
  # the shift FOR UPDATE and re-reads the shift, so whichever commits second
  # sees a completed shift (this close skips it; a worker clock-out is told
  # they're no longer clocked in). The unique shift index on the close record
  # backs this up.
  #
  # Lock order matches PhoneClock and ShiftReview:
  #   Organization (FOR SHARE) -> Company (FOR SHARE)
  #     -> CompanyModuleSwitch (FOR SHARE via ModuleSwitch.with_open!)
  #     -> Employee (FOR SHARE) -> TimekeepingClockSubject (FOR UPDATE)
  #     -> TimekeepingShift (FOR UPDATE) -> open break (FOR UPDATE)
  class StuckShifts
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    THRESHOLD = 12.hours
    BATCH_LIMIT = 500
    REASON = "Open 12 hours without a clock-out, so the system closed it at the 12-hour mark for review. " \
      "Correct it to the time the worker actually stopped."

    # Companies with Phone clock on and live, then each overdue shift in its
    # own transaction under that company's scope. Returns how many it closed.
    def sweep!(now: Time.current, threshold: THRESHOLD)
      now = now.floor(6)
      closed = 0
      eligible_company_ids(now, threshold).each do |company_id|
        TenantScope.with_company(company_id) do
          company = Company.find_by(id: company_id)
          next unless company

          overdue_scope(company_id, now, threshold).order(:clocked_in_at, :id).limit(BATCH_LIMIT).pluck(:id).each do |shift_id|
            closed += 1 if close_overdue!(company: company, shift_id: shift_id, now: now, threshold: threshold)
          rescue ModuleSwitch::Off
            break
          rescue ActiveRecord::ActiveRecordError, Timekeeping::TimeOnly::Error => error
            Rails.logger.error("[StuckShifts] company=#{company_id} shift=#{shift_id} #{error.class}: #{error.message}")
          end
        end
      end
      closed
    end

    # Returns the close record, or nil when the shift is no longer open and
    # overdue (a clock-out committed first) or Phone clock is off.
    def close_overdue!(company:, shift_id:, now: Time.current, threshold: THRESHOLD)
      now = now.floor(6)
      threshold_seconds = threshold.to_i
      TimekeepingShift.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_company = Timekeeping::TimeOnly.lock_company!(company)
            ModuleSwitch.with_open_or_skip(locked_company, SWITCH_KEY) do |activation|
              next nil unless activation

              close_locked!(locked_company, shift_id, now, threshold_seconds)
            end
          end
        end
      end
    rescue Timekeeping::TimeOnly::AuthorizationError
      nil
    end

    private

    def eligible_company_ids(now, threshold)
      TenantScope.as_system(reason: "Find companies with Phone clock on that have shifts open past the overdue threshold") do
        ids = TimekeepingShift.active.where("clocked_in_at <= ?", now - threshold).distinct.order(:company_id).pluck(:company_id)
        Company.where(id: ids).order(:id).select do |company|
          company.active? && company.operating? && !company.practice_copy? && ModuleSwitch.on?(company, SWITCH_KEY)
        end.map(&:id)
      end
    end

    def overdue_scope(company_id, now, threshold)
      TimekeepingShift.where(company_id: company_id).active.where("clocked_in_at <= ?", now - threshold)
    end

    def close_locked!(company, shift_id, now, threshold_seconds)
      subject_id, employee_id = TimekeepingShift.where(company_id: company.id).joins(:clock_subject).where(id: shift_id)
        .pick(:clock_subject_id, "timekeeping_clock_subjects.employee_id")
      return nil unless subject_id

      Employee.lock("FOR SHARE").find_by(id: employee_id, company_id: company.id) if employee_id
      subject = TimekeepingClockSubject.lock("FOR UPDATE").find_by(id: subject_id, company_id: company.id)
      return nil unless subject

      shift = TimekeepingShift.where(company_id: company.id, clock_subject_id: subject.id).lock("FOR UPDATE").find_by(id: shift_id)
      return nil unless shift&.active?

      mark = shift.clocked_in_at + threshold_seconds
      return nil if mark > now

      prior_status = shift.status
      # A break or work category switch committed after this sweep's `now`
      # (before the shift lock) waits for the next sweep, so the close never
      # lands before something recorded on the shift.
      earliest = Timekeeping::ShiftClosure.earliest_close_at(shift)
      return nil if earliest > now

      closed_at = [ mark, earliest ].max
      # Left open and listed as stuck in review; closing it would overlap.
      if (overlapping = Timekeeping::ShiftClosure.overlapping_shift(shift, closed_at))
        Rails.logger.warn("[StuckShifts] company=#{company.id} shift=#{shift.id} overlaps shift=#{overlapping.id}; left open")
        return nil
      end

      # A lunch left open past the company's limit gets a long-break review with nobody on record,
      # so the reviewer settles it (the Long break badge and the real break time form).
      closed = Timekeeping::ShiftClosure.close!(shift: shift, clocked_out_at: closed_at, break_end_key: "auto-close/break/#{shift.id}",
        policy: Timekeeping::PolicySettings.for(company), review_channel: { capture_channel: TimekeepingShiftException::SYSTEM_CHANNEL })
      missing = missing_details(company, shift)
      lock = Timekeeping::PeriodLocks.covering_lock(company_id: company.id, from: shift.clock_in_work_date, to: shift.clock_out_work_date)

      closure = TimekeepingShiftAutoClosure.create!(
        company: company,
        clock_subject: subject,
        shift: shift,
        closed_break: closed[:closed_break],
        prior_status: prior_status,
        threshold_seconds: threshold_seconds,
        original_clocked_in_at: shift.clocked_in_at,
        closed_at: closed_at,
        detected_at: now,
        worked_seconds: shift.worked_seconds,
        required_details_missing: missing.any?,
        period_locked: lock.present?,
        reason: REASON,
        metadata: {
          "author" => "system",
          "missing_details" => missing,
          "locked_period_id" => lock&.id&.to_s,
          "closed_break_id" => closed[:closed_break]&.id&.to_s
        }
      )

      AuditLog.record!(
        actor: AuditActor.system_job(self.class.name),
        user: nil,
        organization_id: company.organization_id,
        company_id: company.id,
        action: "timekeeping_shift#auto_close",
        record_type: "TimekeepingShift",
        record_id: shift.id,
        metadata: {
          shift_id: shift.id,
          clock_subject_id: subject.id,
          employee_id: subject.employee_id,
          auto_closure_id: closure.id,
          prior_status: prior_status,
          clocked_in_at: shift.clocked_in_at.iso8601(6),
          closed_at: closed_at.iso8601(6),
          threshold_seconds: threshold_seconds,
          worked_seconds: shift.worked_seconds,
          required_details_missing: missing.any?,
          period_locked: lock.present?
        }
      )
      closure
    end

    # What the clock-in work choice leaves out under the required-details
    # rule, the way Unassigned (WorkLines::Review) reads a session never split.
    def missing_details(company, shift)
      setting = Timekeeping::WorkLines.settings_for(company)
      return [] unless setting.required_from

      attribution = shift.work_attribution
      Timekeeping::WorkLines.missing_details(
        client_id: attribution&.client_choice_id, category_id: attribution&.category_choice_id,
        category_source_id: attribution&.category_source_id, task_id: attribution&.task_choice_id,
        work_date: shift.clock_in_work_date, setting: setting,
        categories_with_tasks: Timekeeping::WorkLines.categories_with_active_tasks(company)
      )
    end
  end
end
