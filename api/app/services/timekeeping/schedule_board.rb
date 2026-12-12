# frozen_string_literal: true

module Timekeeping
  # Weekly schedule board: reusable shift presets, dated scheduled shifts
  # (bulk-created from a preset across workers and days), clearing one shift
  # or a whole test/draft week, and the worker's own My Schedule and My
  # Upcoming Shifts.
  #
  # Writes use the operator lock from Timekeeping::Assignments
  # (Organization FOR SHARE -> Company FOR UPDATE -> CompanyModuleSwitch FOR
  # SHARE -> actor revalidation -> clock subjects and scheduled shifts FOR
  # UPDATE), so a board write never interleaves with a clock action in the
  # same company. Shifts that already have recorded work (an attendance row,
  # or any clock shift for the worker overlapping the scheduled window) are
  # never cleared; a database trigger enforces the same rule.
  class ScheduleBoard < Assignments
    MAX_BULK_WORKERS = 100
    MAX_BULK_DAYS = 14
    MAX_BULK_SHIFTS = 500
    MAX_DATE_DISTANCE_DAYS = 366
    MAX_CLEAR_REASON_LENGTH = 500
    UPCOMING_LIMIT = 10
    UPCOMING_DAYS = 30
    DATE_PATTERN = /\A\d{4}-\d{2}-\d{2}\z/
    OPEN_SHIFT_COVERAGE = 24.hours

    def board_payload(company:, week_start: nil)
      require_module_on!(company)
      week = resolve_week(company, week_start)

      presets = TimekeepingSchedulePreset.where(company_id: company.id).ordered.to_a
      shifts = TimekeepingScheduledShift.scheduled
        .where(company_id: company.id, work_date: week[:days].first..week[:days].last)
        .includes(:preset)
        .ordered
        .to_a
      worked_ids = worked_scheduled_shift_ids(company, shifts)
      flexible_by_employee = TimekeepingWorkerAssignment.active.where(company_id: company.id).pluck(:employee_id, :flexible_hours).to_h

      scheduled_employee_ids = shifts.map(&:employee_id).to_set
      employees = Employee.where(company_id: company.id)
        .where("status <> 'terminated' OR id IN (?)", scheduled_employee_ids.to_a.presence || [ 0 ])
        .order(Arel.sql("lower(last_name) ASC, lower(first_name) ASC, id ASC"))
        .to_a
      shifts_by_employee = shifts.group_by(&:employee_id)

      {
        company_id: company.id,
        timezone: PayrollBusinessClock::TIME_ZONE,
        week_start: week[:days].first.iso8601,
        week_end: week[:days].last.iso8601,
        previous_week_start: (week[:days].first - 7).iso8601,
        next_week_start: (week[:days].first + 7).iso8601,
        today: PayrollBusinessClock.today.iso8601,
        workweek_starts_on_weekday: week[:start_weekday],
        days: week[:days].map(&:iso8601),
        presets: presets.map { |preset| serialize_preset(preset) },
        workers: employees.map do |employee|
          {
            employee_id: employee.id,
            full_name: employee.full_name,
            status: employee.status,
            flexible_hours: flexible_by_employee[employee.id] == true,
            shifts: (shifts_by_employee[employee.id] || []).map { |shift| serialize_board_shift(shift, worked: worked_ids.include?(shift.id)) }
          }
        end,
        summary: {
          scheduled_count: shifts.length,
          scheduled_seconds: shifts.sum(&:duration_seconds),
          worked_count: worked_ids.size,
          clearable_shift_ids: shifts.reject { |shift| worked_ids.include?(shift.id) }.map(&:id).sort
        }
      }
    end

    def create_preset!(company:, params:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        preset = TimekeepingSchedulePreset.new(
          company: locked_company,
          name: params[:name],
          start_time_minutes: params[:start_time_minutes],
          end_time_minutes: params[:end_time_minutes],
          crosses_midnight: ActiveModel::Type::Boolean.new.cast(params[:crosses_midnight]) || false,
          early_clock_in_minutes: params[:early_clock_in_minutes].nil? ? 5 : params[:early_clock_in_minutes],
          status: "active",
          created_by_user: locked_actor
        )
        save_catalog_record!(preset, "preset")
        audit_catalog!(locked_company, locked_actor, preset, action: "timekeeping_schedule_preset#create")
        serialize_preset(preset)
      end
    end

    # Edits an active preset's name, times or early window. Shifts already
    # scheduled from it keep their own times.
    def update_preset!(company:, id:, params:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        preset = find_catalog_record!(TimekeepingSchedulePreset, locked_company, id, "preset")
        raise ValidationError.new("preset_archived", "Archived presets cannot be edited.") if preset.archived?

        before = serialize_preset(preset)
        preset.name = params[:name] if params.key?(:name)
        preset.start_time_minutes = params[:start_time_minutes] if params.key?(:start_time_minutes)
        preset.end_time_minutes = params[:end_time_minutes] if params.key?(:end_time_minutes)
        preset.crosses_midnight = ActiveModel::Type::Boolean.new.cast(params[:crosses_midnight]) || false if params.key?(:crosses_midnight)
        preset.early_clock_in_minutes = params[:early_clock_in_minutes] if params.key?(:early_clock_in_minutes)
        next before unless preset.changed?

        save_catalog_record!(preset, "preset")
        after = serialize_preset(preset)
        audit!(locked_company, locked_actor,
          action: "timekeeping_schedule_preset#update", record_type: "TimekeepingSchedulePreset", record_id: preset.id,
          metadata: { before: before.except(:archived_at), after: after.except(:archived_at) })
        after
      end
    end

    def archive_preset!(company:, id:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        preset = find_catalog_record!(TimekeepingSchedulePreset, locked_company, id, "preset")
        archive_catalog_record!(preset, locked_company, locked_actor, action: "timekeeping_schedule_preset#archive")
        serialize_preset(preset)
      end
    end

    # Creates one shift per selected worker and day, all or nothing. A preset
    # supplies the times; without one the request supplies them directly.
    def create_shifts!(company:, params:, authorize:)
      employee_ids = parse_id_list!(params[:employee_ids], code: "invalid_employee", message: "Choose at least one worker.", max: MAX_BULK_WORKERS)
      work_dates = parse_date_list!(params[:work_dates])
      if employee_ids.length * work_dates.length > MAX_BULK_SHIFTS
        raise ValidationError.new("too_many_shifts", "Schedule at most #{MAX_BULK_SHIFTS} shifts at a time.")
      end

      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        template = resolve_shift_template!(locked_company, params)
        employees = Employee.where(company_id: locked_company.id, id: employee_ids).order(:id).lock("FOR SHARE").index_by(&:id)
        missing = employee_ids - employees.keys
        raise ValidationError.new("employee_not_found", "One or more selected workers are not in this company.") if missing.any?

        subjects = employee_ids.sort.to_h { |id| [ id, find_or_create_clock_subject!(locked_company, employees.fetch(id)) ] }
        planned = employee_ids.flat_map do |employee_id|
          employee = employees.fetch(employee_id)
          work_dates.map do |date|
            if employee.termination_date && employee.termination_date <= date
              raise ValidationError.new("employee_terminated", "#{employee.full_name} is not employed on #{date.iso8601}.")
            end

            starts_at, ends_at = shift_bounds(date, template)
            { employee: employee, subject: subjects.fetch(employee_id), work_date: date, starts_at: starts_at, ends_at: ends_at }
          end
        end

        conflicts = find_conflicts(locked_company, planned)
        if conflicts.any?
          raise ConflictError.new(
            "scheduled_shift_overlap",
            "Some workers already have a shift at that time. Clear or change those shifts first.",
            details: { "conflicts" => conflicts }
          )
        end

        now = Time.current.floor(6)
        created = planned.map do |plan|
          TimekeepingScheduledShift.create!(
            company: locked_company,
            clock_subject: plan[:subject],
            employee: plan[:employee],
            preset: template[:preset],
            work_date: plan[:work_date],
            timezone: PayrollBusinessClock::TIME_ZONE,
            starts_at: plan[:starts_at],
            ends_at: plan[:ends_at],
            early_clock_in_minutes: template[:early_clock_in_minutes],
            status: "scheduled",
            created_by_user: locked_actor,
            created_at: now,
            updated_at: now
          )
        end

        audit!(locked_company, locked_actor,
          action: "timekeeping_scheduled_shift#bulk_create",
          record_type: "TimekeepingScheduledShift",
          record_id: created.first.id,
          metadata: {
            scheduled_shift_ids: created.map(&:id),
            employee_ids: employee_ids,
            work_dates: work_dates.map(&:iso8601),
            preset_id: template[:preset]&.id,
            start_time_minutes: template[:start_time_minutes],
            end_time_minutes: template[:end_time_minutes],
            crosses_midnight: template[:crosses_midnight],
            early_clock_in_minutes: template[:early_clock_in_minutes]
          }
        )

        { scheduled_shifts: created.map { |shift| serialize_board_shift(shift, worked: false) } }
      end
    rescue ActiveRecord::RecordInvalid => error
      raise ValidationError.new("invalid_shift_times", error.record.errors.full_messages.to_sentence)
    rescue ActiveRecord::StatementInvalid => error
      if error.cause.is_a?(PG::CheckViolation)
        raise ValidationError.new("invalid_shift_times", "A shift must end after it starts and last at most 24 hours.")
      end
      raise unless error.cause.is_a?(PG::ExclusionViolation)

      raise ConflictError.new("scheduled_shift_overlap", "Some workers already have a shift at that time. Clear or change those shifts first.")
    end

    def clear_shift!(company:, id:, reason:, authorize:)
      normalized_reason = normalize_clear_reason!(reason)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        shift = find_scheduled_shift!(locked_company, id)
        next serialize_board_shift(shift, worked: false) if shift.cleared?

        if worked_scheduled_shift_ids(locked_company, [ shift ]).any?
          raise ConflictError.new(
            "scheduled_shift_has_work",
            "This shift has recorded work and cannot be cleared. Correct the worked time in review instead."
          )
        end

        shift.update!(status: "cleared", cleared_at: Time.current.floor(6), cleared_by_user: locked_actor, clear_reason: normalized_reason)
        audit!(locked_company, locked_actor,
          action: "timekeeping_scheduled_shift#clear",
          record_type: "TimekeepingScheduledShift",
          record_id: shift.id,
          metadata: { employee_id: shift.employee_id, work_date: shift.work_date.iso8601, reason: normalized_reason }
        )
        serialize_board_shift(shift, worked: false)
      end
    end

    # Clears every scheduled shift in one board week (optionally one worker)
    # that has no recorded work. The caller confirms both the count and the
    # exact sorted clearable shift IDs it showed the user; if the week changed
    # since (including replacing shift A with shift B), nothing is cleared.
    def clear_week!(company:, params:, authorize:)
      normalized_reason = normalize_clear_reason!(params[:reason])
      expected_count = parse_non_negative_count!(params[:expected_count])
      expected_ids = parse_expected_clearable_shift_ids!(params[:expected_clearable_shift_ids], expected_count: expected_count)
      employee_id = params[:employee_id].present? ? self.class.parse_positive_id(params[:employee_id], code: "invalid_employee", message: "Invalid worker ID.") : nil

      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        week = resolve_week(locked_company, params[:week_start], require_exact: true)
        scope = TimekeepingScheduledShift.scheduled
          .where(company_id: locked_company.id, work_date: week[:days].first..week[:days].last)
        scope = scope.where(employee_id: employee_id) if employee_id
        candidates = scope.order(:id).lock("FOR UPDATE").to_a
        worked_ids = worked_scheduled_shift_ids(locked_company, candidates)
        clearable = candidates.reject { |shift| worked_ids.include?(shift.id) }
        kept = candidates.select { |shift| worked_ids.include?(shift.id) }
        actual_clearable_ids = clearable.map(&:id).sort

        if clearable.length != expected_count || actual_clearable_ids != expected_ids
          raise ConflictError.new(
            "clear_week_changed",
            "The week changed since you reviewed it. Review the shifts again before clearing.",
            details: {
              "clearable_count" => clearable.length,
              "clearable_shift_ids" => actual_clearable_ids,
              "kept_worked_count" => kept.length
            }
          )
        end

        now = Time.current.floor(6)
        clearable.each do |shift|
          shift.update!(status: "cleared", cleared_at: now, cleared_by_user: locked_actor, clear_reason: normalized_reason)
        end

        audit!(locked_company, locked_actor,
          action: "timekeeping_scheduled_shift#clear_week",
          record_type: "TimekeepingScheduledShift",
          record_id: clearable.first&.id,
          metadata: {
            week_start: week[:days].first.iso8601,
            employee_id: employee_id,
            reason: normalized_reason,
            cleared_scheduled_shift_ids: clearable.map(&:id),
            kept_worked_scheduled_shift_ids: kept.map(&:id)
          }
        )

        {
          week_start: week[:days].first.iso8601,
          cleared_count: clearable.length,
          kept_worked_count: kept.length,
          kept_worked_shifts: kept.map { |shift| serialize_board_shift(shift, worked: true) }
        }
      end
    end

    # The worker's own My Schedule week and My Upcoming Shifts. Only this
    # worker's clock subject is read.
    def worker_shifts_payload(company:, employee:, week_start: nil)
      week = resolve_week(company, week_start)
      subject = TimekeepingClockSubject.find_by(company_id: company.id, subject_kind: "employee", employee_id: employee.id)
      now = Time.current
      today = PayrollBusinessClock.today

      week_rows = []
      upcoming_rows = []
      attendance_by_scheduled = {}
      if subject
        base = TimekeepingScheduledShift.scheduled.where(company_id: company.id, clock_subject_id: subject.id)
        week_rows = base.where(work_date: week[:days].first..week[:days].last).ordered.to_a
        upcoming_rows = base.where(work_date: (today - 1)..(today + UPCOMING_DAYS)).where("ends_at > ?", now)
          .ordered.limit(UPCOMING_LIMIT).to_a
        ids = (week_rows + upcoming_rows).map(&:id).uniq
        attendance_by_scheduled = TimekeepingShiftAttendance.where(company_id: company.id, clock_subject_id: subject.id, scheduled_shift_id: ids)
          .order(:clocked_in_at, :id)
          .group_by(&:scheduled_shift_id)
          .transform_values(&:first)
      end

      {
        my_schedule: {
          week_start: week[:days].first.iso8601,
          week_end: week[:days].last.iso8601,
          previous_week_start: (week[:days].first - 7).iso8601,
          next_week_start: (week[:days].first + 7).iso8601,
          today: today.iso8601,
          days: week[:days].map do |day|
            {
              date: day.iso8601,
              shifts: week_rows.select { |row| row.work_date == day }.map { |row| serialize_worker_shift(row, attendance_by_scheduled[row.id], now) }
            }
          end
        },
        upcoming_shifts: upcoming_rows.map { |row| serialize_worker_shift(row, attendance_by_scheduled[row.id], now) }
      }
    end

    private

    def resolve_week(company, raw, require_exact: false)
      date = if raw.blank?
        raise ValidationError.new("invalid_week_start", "Choose the week to clear.") if require_exact

        PayrollBusinessClock.today
      else
        parse_date!(raw, code: "invalid_week_start", message: "Week start must be a date (YYYY-MM-DD).")
      end
      workweek = CompanyWorkweek.for_date(company.id, date)
      start_weekday = workweek&.starts_on_weekday || 0
      week_start = date - ((date.wday - start_weekday) % 7)
      if require_exact && week_start != date
        raise ValidationError.new("invalid_week_start", "Week start must be the first day of the board week.")
      end

      { days: (0..6).map { |offset| week_start + offset }, start_weekday: start_weekday }
    end

    def resolve_shift_template!(company, params)
      if params[:preset_id].present?
        preset = find_catalog_record!(TimekeepingSchedulePreset, company, params[:preset_id], "preset")
        raise ValidationError.new("preset_archived", "Archived presets cannot be used for new shifts.") if preset.archived?

        return {
          preset: preset,
          start_time_minutes: preset.start_time_minutes,
          end_time_minutes: preset.end_time_minutes,
          crosses_midnight: preset.crosses_midnight?,
          early_clock_in_minutes: preset.early_clock_in_minutes
        }
      end

      probe = TimekeepingSchedulePreset.new(
        company: company,
        name: "Custom shift",
        start_time_minutes: params[:start_time_minutes],
        end_time_minutes: params[:end_time_minutes],
        crosses_midnight: ActiveModel::Type::Boolean.new.cast(params[:crosses_midnight]) || false,
        early_clock_in_minutes: params[:early_clock_in_minutes].nil? ? 5 : params[:early_clock_in_minutes],
        status: "active"
      )
      probe.validate
      time_error = %i[start_time_minutes end_time_minutes early_clock_in_minutes].find { |attribute| probe.errors.include?(attribute) }
      if time_error
        raise ValidationError.new("invalid_shift_times", probe.errors.full_messages_for(time_error).first)
      end

      {
        preset: nil,
        start_time_minutes: probe.start_time_minutes,
        end_time_minutes: probe.end_time_minutes,
        crosses_midnight: probe.crosses_midnight?,
        early_clock_in_minutes: probe.early_clock_in_minutes
      }
    end

    def shift_bounds(date, template)
      zone = ActiveSupport::TimeZone[PayrollBusinessClock::TIME_ZONE]
      midnight = zone.local(date.year, date.month, date.day)
      starts_at = midnight + template[:start_time_minutes].minutes
      end_day = template[:crosses_midnight] ? midnight + 1.day : midnight
      [ starts_at.utc, (end_day + template[:end_time_minutes].minutes).utc ]
    end

    def find_conflicts(company, planned)
      subject_ids = planned.map { |plan| plan[:subject].id }.uniq
      existing = TimekeepingScheduledShift.scheduled
        .where(company_id: company.id, clock_subject_id: subject_ids)
        .where("starts_at < ? AND ends_at > ?", planned.map { |plan| plan[:ends_at] }.max, planned.map { |plan| plan[:starts_at] }.min)
        .to_a
        .group_by(&:clock_subject_id)

      planned.filter_map do |plan|
        clash = (existing[plan[:subject].id] || []).find { |row| row.starts_at < plan[:ends_at] && row.ends_at > plan[:starts_at] }
        next unless clash

        { "employee_id" => plan[:employee].id, "full_name" => plan[:employee].full_name, "work_date" => plan[:work_date].iso8601,
          "existing_scheduled_shift_id" => clash.id }
      end
    end

    # A scheduled shift counts as worked when attendance matched it, or when
    # any clock shift for the worker (phone, worker recovery, staff-assisted
    # or kiosk) overlaps its window, even without an attendance row. A shift
    # still open counts for at most 24 hours from its clock-in, matching the
    # database trigger.
    def worked_scheduled_shift_ids(company, scheduled)
      return Set.new if scheduled.empty?

      worked = TimekeepingShiftAttendance.where(company_id: company.id, scheduled_shift_id: scheduled.map(&:id))
        .distinct.pluck(:scheduled_shift_id).to_set
      remaining = scheduled.reject { |row| worked.include?(row.id) }
      return worked if remaining.empty?

      clock_shifts = TimekeepingShift.where(company_id: company.id, clock_subject_id: remaining.map(&:clock_subject_id).uniq)
        .where("clocked_in_at < ? AND COALESCE(clocked_out_at, clocked_in_at + interval '24 hours') > ?",
          remaining.map(&:ends_at).max, remaining.map(&:starts_at).min)
        .pluck(:clock_subject_id, :clocked_in_at, :clocked_out_at)
        .group_by(&:first)
      remaining.each do |row|
        overlaps = (clock_shifts[row.clock_subject_id] || []).any? do |(_, clocked_in_at, clocked_out_at)|
          clocked_in_at < row.ends_at && (clocked_out_at || clocked_in_at + OPEN_SHIFT_COVERAGE) > row.starts_at
        end
        worked << row.id if overlaps
      end
      worked
    end

    def audit!(company, actor, action:, record_type:, record_id:, metadata:)
      AuditLog.record!(
        user: actor,
        organization_id: company.organization_id,
        company_id: company.id,
        action: action,
        record_type: record_type,
        record_id: record_id,
        metadata: metadata
      )
    end

    def audit_catalog!(company, actor, record, action:)
      audit!(company, actor, action: action, record_type: record.class.name, record_id: record.id,
        metadata: { name: record.name, status: record.status })
    end

    def find_scheduled_shift!(company, raw_id)
      id = self.class.parse_positive_id(raw_id, code: "invalid_scheduled_shift", message: "Invalid scheduled shift ID.")
      shift = TimekeepingScheduledShift.where(company_id: company.id).lock("FOR UPDATE").find_by(id: id)
      raise NotFoundError.new("scheduled_shift_not_found", "Scheduled shift not found.") unless shift

      shift
    end

    def parse_id_list!(raw, code:, message:, max:)
      unless raw.is_a?(Array) && raw.any?
        raise ValidationError.new(code, message)
      end

      ids = raw.map { |value| self.class.parse_positive_id(value, code: code, message: message) }.uniq
      raise ValidationError.new(code, "Choose at most #{max} workers at a time.") if ids.length > max

      ids
    end

    def parse_date_list!(raw)
      unless raw.is_a?(Array) && raw.any?
        raise ValidationError.new("invalid_work_date", "Choose at least one day.")
      end

      dates = raw.map { |value| parse_date!(value, code: "invalid_work_date", message: "Each day must be a date (YYYY-MM-DD).") }.uniq.sort
      raise ValidationError.new("invalid_work_date", "Choose at most #{MAX_BULK_DAYS} days at a time.") if dates.length > MAX_BULK_DAYS

      today = PayrollBusinessClock.today
      if dates.any? { |date| (date - today).abs > MAX_DATE_DISTANCE_DAYS }
        raise ValidationError.new("invalid_work_date", "Schedule shifts within a year of today.")
      end

      dates
    end

    def parse_date!(raw, code:, message:)
      text = raw.to_s.strip
      raise ValidationError.new(code, message) unless text.match?(DATE_PATTERN)

      Date.iso8601(text)
    rescue Date::Error
      raise ValidationError.new(code, message)
    end

    def parse_non_negative_count!(raw)
      text = raw.to_s.strip
      unless text.match?(/\A\d{1,6}\z/)
        raise ValidationError.new("invalid_expected_count", "Confirm how many shifts will be cleared.")
      end

      text.to_i
    end

    def parse_expected_clearable_shift_ids!(raw, expected_count:)
      unless raw.is_a?(Array)
        raise ValidationError.new("invalid_expected_clearable_shift_ids", "Confirm the exact shifts to be cleared.")
      end

      ids = raw.map do |value|
        self.class.parse_positive_id(
          value,
          code: "invalid_expected_clearable_shift_ids",
          message: "Confirm the exact shifts to be cleared."
        )
      end
      unique_sorted = ids.uniq.sort
      if unique_sorted.length != ids.length || unique_sorted.length != expected_count
        raise ValidationError.new("invalid_expected_clearable_shift_ids", "Expected shift list must match the confirmed count.")
      end

      unique_sorted
    end

    def normalize_clear_reason!(raw)
      text = raw.to_s.strip
      if text.empty? || text.length > MAX_CLEAR_REASON_LENGTH
        raise ValidationError.new("invalid_reason", "Give a reason for clearing (up to #{MAX_CLEAR_REASON_LENGTH} characters).")
      end

      text
    end

    def serialize_preset(preset)
      {
        id: preset.id,
        name: preset.name,
        start_time_minutes: preset.start_time_minutes,
        end_time_minutes: preset.end_time_minutes,
        crosses_midnight: preset.crosses_midnight?,
        early_clock_in_minutes: preset.early_clock_in_minutes,
        status: preset.status,
        archived_at: preset.archived_at&.iso8601
      }
    end

    def serialize_board_shift(shift, worked:)
      {
        id: shift.id,
        employee_id: shift.employee_id,
        work_date: shift.work_date.iso8601,
        starts_at: shift.starts_at.in_time_zone(shift.timezone).iso8601,
        ends_at: shift.ends_at.in_time_zone(shift.timezone).iso8601,
        early_clock_in_minutes: shift.early_clock_in_minutes,
        preset_id: shift.preset_id,
        preset_name: shift.preset&.name,
        status: shift.status,
        worked: worked,
        cleared_at: shift.cleared_at&.iso8601,
        clear_reason: shift.clear_reason
      }
    end

    def serialize_worker_shift(row, attendance, now)
      state = if attendance
        "worked"
      elsif row.ends_at <= now
        "past"
      elsif row.starts_at <= now
        "in_progress"
      else
        "upcoming"
      end

      Timekeeping::Attendance.serialize_scheduled_shift(row).merge(
        "state" => state,
        "attendance_status" => attendance&.attendance_status
      )
    end
  end
end
