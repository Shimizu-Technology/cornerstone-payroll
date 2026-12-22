# frozen_string_literal: true

module Timekeeping
  # Mid-shift work category switches (p3.02, #875; AIRE's switch_category).
  #
  # AIRE closes one time entry and opens another. Here the shift stays one
  # shift, so its breaks, meal rules, 12-hour close, review and totals are
  # unchanged, and a switch can never create an overlap. The category history
  # is the clock-in choice followed by the switches, and each segment's hours
  # are worked out from it so the segments always add up to the shift's
  # worked time exactly (after a correction, too).
  #
  # The worker switches from their phone (PhoneClock#switch_work_category!)
  # or the shared kiosk (Kiosk#switch_work_category!, AP-2); an authorized
  # reviewer recovers a switch the worker missed, with a reason
  # (StaffAssistedEntry#switch_work_category!). Every way, the caller holds the
  # worker's TimekeepingClockSubject and the open shift FOR UPDATE, so two
  # switches, or a switch and a clock-out, can't interleave; the database
  # refuses a switch outside an open, working shift or out of order.
  module CategorySwitches
    MIN_SEGMENT_SECONDS = 60
    MAX_PER_SHIFT = 48
    NO_CATEGORY_NAME = "No work category"

    Segment = Data.define(:category_id, :category_name, :started_at, :ended_at, :worked_seconds)

    # Which of a shift's corrections the pricing reads (`correction:` on
    # #segments, #day_shares, #unpaid_intervals and #unplaced_unpaid_seconds):
    # - LATEST (the default): the shift's latest correction, if any, as every
    #   caller has always read it;
    # - nil: none, for a shift that was paid uncorrected, so a correction
    #   made since isn't read;
    # - a correction id: exactly that correction of this shift, for a day
    #   paid with it (docs/design/CORRECTIVE_PAYCHECK_MULTI_RATE_2026-12-21.md
    #   §4.3). PinnedCorrectionMissing if the shift has no such correction.
    LATEST = :latest

    class PinnedCorrectionMissing < StandardError; end

    module_function

    AUDIT_ACTIONS = {
      "phone" => "timekeeping_shift#switch_work_category",
      "kiosk" => "timekeeping_shift#kiosk_switch_work_category",
      "manual_recovery" => "timekeeping_shift#staff_assisted_switch_work_category"
    }.freeze

    # `errors` is the caller's error namespace (PhoneClock, Kiosk or
    # StaffAssistedEntry), so each surface keeps its own error shape. A kiosk
    # switch passes actor: nil and its tablet and session; the audit row then
    # names the tablet, as every kiosk audit row does.
    def record!(company:, subject:, shift:, employee:, work_category_id:, at:, channel:, actor:, key:, fingerprint:, errors:,
      link: nil, reason: nil, kiosk_device: nil, kiosk_session: nil)
      # The caller's locked company row and open phone clock activation; a
      # real company also holds its open clock rules switch until the write
      # commits (Timekeeping::ClockRules.hold_opt_in?). Kiosk switches too.
      unless Timekeeping::ClockRules.available?(company) && Timekeeping::ClockRules.hold_opt_in?(company)
        raise ModuleSwitch::Off, "Work category switches are off for this company"
      end
      unless shift.active?
        raise errors::ConflictError.new("not_clocked_in", "This shift is no longer open. Refresh to see it.")
      end
      if shift.status == "on_break"
        raise errors::ConflictError.new("on_break", "End the break before switching work category.")
      end

      switches = TimekeepingWorkCategorySwitch.where(company_id: company.id, shift_id: shift.id).order(:sequence_number).to_a
      if switches.size >= MAX_PER_SHIFT
        raise errors::ValidationError.new("too_many_switches", "This shift already has #{MAX_PER_SHIFT} work category switches.")
      end

      category = allowed_category!(company: company, subject: subject, work_category_id: work_category_id, errors: errors)
      from_id, from_name = current_category(shift, switches)
      if from_id == category.id
        raise errors::ValidationError.new("same_work_category", "You're already working under #{category.name}.")
      end

      segment_start = switches.last&.switched_at || shift.clocked_in_at
      if at <= segment_start || at - segment_start < MIN_SEGMENT_SECONDS
        raise errors::ValidationError.new(
          "segment_too_short",
          "That was less than a minute after the last change, so nothing was switched. Wait a minute, then switch."
        )
      end

      work_date = PayrollBusinessClock.date_for(at)
      # An overnight shift counts on the date it started as well.
      from, to = [ shift.clock_in_work_date, work_date ].minmax
      Timekeeping::PeriodLocks.assert_unlocked!(company_id: company.id, from: from, to: to, error_class: errors::ConflictError)

      row = TimekeepingWorkCategorySwitch.create!(
        company: company,
        clock_subject: subject,
        shift: shift,
        employee: employee,
        sequence_number: switches.size + 1,
        from_work_category_id: from_id,
        from_work_category_name: from_name,
        to_work_category: category,
        to_work_category_name: category.name,
        switched_at: at,
        work_date: work_date,
        timezone: PayrollBusinessClock::TIME_ZONE,
        capture_channel: channel,
        actor_user: actor,
        employee_account_link: link,
        kiosk_device: kiosk_device,
        kiosk_session: kiosk_session,
        client_action_key: key,
        request_fingerprint: fingerprint,
        reason: reason,
        created_at: Time.current.floor(6)
      )
      shift.association(:work_category_switches).reset

      audit = -> { audit_switch!(row, company: company, actor: actor, channel: channel, subject: subject, employee: employee,
        category: category, from_id: from_id, at: at, reason: reason) }
      if kiosk_device
        Current.set(actor: AuditActor.kiosk(id: kiosk_device.id, name: kiosk_device.name)) { audit.call }
      else
        audit.call
      end
      row
    end

    def audit_switch!(row, company:, actor:, channel:, subject:, employee:, category:, from_id:, at:, reason:)
      shift = row.shift
      AuditLog.record!(
        user: actor,
        organization_id: company.organization_id,
        company_id: company.id,
        action: AUDIT_ACTIONS.fetch(channel),
        record_type: "TimekeepingShift",
        record_id: shift.id,
        metadata: {
          shift_id: shift.id,
          clock_subject_id: subject.id,
          employee_id: employee.id,
          switch_id: row.id,
          sequence_number: row.sequence_number,
          from_work_category_id: from_id,
          to_work_category_id: category.id,
          switched_at: at.iso8601(6),
          capture_channel: channel,
          kiosk_device_id: row.kiosk_device_id,
          kiosk_session_id: row.kiosk_session_id,
          reason: reason
        }.compact
      )
    end

    # The category the worker can switch to must be on their active
    # assignment and still active, read under FOR SHARE like a clock-in choice.
    def allowed_category!(company:, subject:, work_category_id:, errors:)
      text = work_category_id.to_s.strip
      unless text.match?(Timekeeping::PhoneClock::POSITIVE_ID_PATTERN)
        raise errors::ValidationError.new("invalid_work_category", "Choose a work category assigned to you.")
      end

      assignment = TimekeepingWorkerAssignment.active.where(company_id: company.id, clock_subject_id: subject.id).lock("FOR SHARE").first
      raise errors::ValidationError.new("no_active_assignment", "No work categories are assigned to you yet.") unless assignment

      unless assignment.assignment_categories.where(company_id: company.id, work_category_id: text.to_i).exists?
        raise errors::ValidationError.new("work_category_not_assigned", "That work category is not assigned to you.")
      end

      category = TimekeepingWorkCategory.where(company_id: company.id).lock("FOR SHARE").find_by(id: text.to_i)
      if category.nil? || category.archived?
        raise errors::ValidationError.new("work_category_archived", "That work category has been archived. Choose another.")
      end

      category
    end

    def current_category(shift, switches = nil)
      last = (switches || loaded_switches(shift)).last
      return [ last.to_work_category_id, last.to_work_category_name ] if last

      choice = shift.work_choice_record
      choice ? [ choice.work_category_id, choice.work_category_name_snapshot ] : [ nil, nil ]
    end

    # Segments over the shift's effective interval: its correction, if any,
    # as `correction:` picks it (LATEST above). A switch a correction moved outside the interval drops out; one
    # at or before the corrected start sets the starting category. Hours are
    # each segment's time less the unpaid time inside it (unpaid_intervals,
    # so a correction's own meal intervals count too), scaled so the segments
    # add up to the shift's worked seconds exactly.
    def segments(shift, now:, correction: LATEST)
      pin = correction
      switches = loaded_switches(shift)
      correction = effective_correction(shift, pin)
      start = correction&.corrected_clocked_in_at || shift.clocked_in_at
      finish = correction&.corrected_clocked_out_at || shift.clocked_out_at || now
      finish = start if finish < start
      total = correction ? correction.corrected_worked_seconds : Timekeeping::PolicyEvaluator.effective_worked_seconds(shift, now: now)

      choice = shift.work_choice_record
      current = [ choice&.work_category_id, choice&.work_category_name_snapshot ]
      bounds = []
      switches.each do |row|
        if row.switched_at <= start
          current = [ row.to_work_category_id, row.to_work_category_name ]
        elsif row.switched_at < finish
          bounds << [ row.switched_at, [ row.to_work_category_id, row.to_work_category_name ] ]
        end
      end

      pieces = []
      cursor = start
      bounds.each do |at, category|
        pieces << [ current, cursor, at ]
        current = category
        cursor = at
      end
      pieces << [ current, cursor, finish ]

      unpaid = unpaid_intervals(shift, correction: pin)
      weights = pieces.map do |_category, from, to|
        overlap = unpaid.sum { |started, ended| [ [ to, ended ].min - [ from, started ].max, 0 ].max }
        # Milliseconds, so the shares below divide in whole numbers.
        [ (((to - from) - overlap) * 1000).round, 0 ].max
      end
      allocated = allocate(total.to_i, weights)
      open = shift.active? && correction.nil?

      pieces.each_with_index.map do |(category, from, to), index|
        Segment.new(
          category_id: category[0], category_name: category[1] || NO_CATEGORY_NAME,
          started_at: from, ended_at: open && index == pieces.size - 1 ? nil : to, worked_seconds: allocated[index]
        )
      end
    end

    # Each category's share of the shift's time on one Guam workday, for
    # pricing native time by rate (NativeHoursWorksheetPreview): the segments
    # cut at the day's bounds, less the unpaid time inside each piece, so a
    # meal comes off the category it was taken in. After a correction that is
    # the original unpaid breaks it kept plus its own unpaid meal intervals
    # (as Timekeeping::ShiftReview evaluates it), clipped to the corrected
    # times. Returns [[category_id, category_name, weight]] with weights in
    # milliseconds; the caller splits the day's compensable seconds by them.
    # `correction:` picks the correction read (LATEST above).
    def day_shares(shift, work_date:, now:, correction: LATEST)
      day_start, day_end = Timekeeping::PolicyEvaluator.guam_day_bounds(work_date)
      unpaid = unpaid_intervals(shift, correction: correction)
      segments(shift, now: now, correction: correction).filter_map do |segment|
        from = [ segment.started_at, day_start ].max
        to = [ segment.ended_at || now, day_end ].min
        next unless to > from

        overlap = unpaid.sum { |started, ended| [ [ to, ended ].min - [ from, started ].max, 0 ].max }
        [ segment.category_id, segment.category_name, [ (((to - from) - overlap) * 1000).round, 0 ].max ]
      end
    end

    # [started_at, ended_at] of the shift's unpaid time.
    def unpaid_intervals(shift, correction: LATEST)
      correction = effective_correction(shift, correction)
      breaks = shift.breaks.select { |brk| brk.completed? && brk.paid == false }
      return breaks.map { |brk| [ brk.started_at, brk.ended_at ] } unless correction

      meals = Array(correction.corrected_unpaid_meal_intervals).map { |row| Timekeeping::ShiftReview::MealInterval.from_stored(row) }
      replaced = meals.map(&:source_break_id).to_set
      start = correction.corrected_clocked_in_at
      finish = correction.corrected_clocked_out_at || start
      (breaks.reject { |brk| replaced.include?(brk.id) }.map { |brk| [ brk.started_at, brk.ended_at ] } +
        meals.map { |meal| [ meal.started_at, meal.ended_at ] }).filter_map do |from, to|
        from = [ from, start ].max
        to = [ to, finish ].min
        [ from, to ] if to > from
      end
    end

    # Unpaid time a correction took off the shift as a total, with no break
    # or meal interval saying when: the corrected span less its worked
    # seconds and its placed unpaid time. Which category lost those minutes
    # is unknown, so a caller pricing categories at different rates holds
    # rather than prorating them. Zero without a correction.
    def unplaced_unpaid_seconds(shift, correction: LATEST)
      pin = correction
      correction = effective_correction(shift, pin)
      return 0 unless correction

      start = correction.corrected_clocked_in_at
      finish = [ correction.corrected_clocked_out_at || start, start ].max
      placed = 0
      reach = start
      unpaid_intervals(shift, correction: pin).sort.each do |from, to|
        from = [ from, reach ].max
        next unless to > from

        placed += to - from
        reach = to
      end
      [ ((finish - start) - placed).round - correction.corrected_worked_seconds.to_i, 0 ].max
    end

    # The correction `correction:` names (LATEST above): the latest by
    # revision then id, none, or the shift's correction with that id.
    def effective_correction(shift, correction)
      return shift.corrections.max_by { |row| [ row.revision_number, row.id ] } if correction == LATEST
      return nil if correction.nil?
      raise ArgumentError, "correction must be :latest, nil or a correction id, got #{correction.inspect}" unless correction.is_a?(Integer)

      shift.corrections.to_a.find { |row| row.id == correction } ||
        raise(PinnedCorrectionMissing, "Shift #{shift.id} has no correction #{correction}")
    end

    # Whole seconds in proportion to the weights; the last segment with any
    # weight takes the remainder, so the sum always equals `total`.
    def allocate(total, weights)
      sum = weights.sum
      return weights.map.with_index { |_weight, index| index == weights.size - 1 ? total : 0 } unless sum.positive?

      shares = weights.map { |weight| (total * weight / sum).floor }
      last = weights.rindex(&:positive?)
      shares[last] += total - shares.sum
      shares
    end

    def payload(shift, now:)
      zone = shift.timezone
      switches = loaded_switches(shift)
      list = segments(shift, now: now)
      by_category = list.group_by { |segment| [ segment.category_id, segment.category_name ] }.map do |(id, name), rows|
        { "work_category_id" => id&.to_s, "work_category_name" => name, "worked_seconds" => rows.sum(&:worked_seconds) }
      end
      current_id, current_name = current_category(shift, switches)
      {
        "current_work_category" => current_id ? { "id" => current_id.to_s, "name" => current_name } : nil,
        "switches" => switches.map { |row| serialize_switch(row, zone) },
        "segments" => list.map do |segment|
          {
            "work_category_id" => segment.category_id&.to_s,
            "work_category_name" => segment.category_name,
            "started_at" => format_instant(segment.started_at, zone),
            "ended_at" => segment.ended_at && format_instant(segment.ended_at, zone),
            "worked_seconds" => segment.worked_seconds
          }
        end,
        "by_category" => by_category
      }
    end

    def serialize_switch(row, zone)
      {
        "id" => row.id.to_s,
        "sequence_number" => row.sequence_number,
        "from_work_category_id" => row.from_work_category_id&.to_s,
        "from_work_category_name" => row.from_work_category_name || NO_CATEGORY_NAME,
        "to_work_category_id" => row.to_work_category_id.to_s,
        "to_work_category_name" => row.to_work_category_name,
        "switched_at" => format_instant(row.switched_at, zone),
        "capture_channel" => row.capture_channel,
        "actor_name" => row.capture_channel == "manual_recovery" ? row.actor_user && (row.actor_user.name.presence || row.actor_user.email) : nil,
        "reason" => row.reason
      }
    end

    def loaded_switches(shift)
      shift.work_category_switches.sort_by { |row| [ row.sequence_number, row.id ] }
    end

    def format_instant(instant, zone)
      instant.in_time_zone(zone || PayrollBusinessClock::TIME_ZONE).iso8601
    end
  end
end
