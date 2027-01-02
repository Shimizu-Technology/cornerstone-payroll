# frozen_string_literal: true

module Timekeeping
  # Completed shifts in a pay period that still need an approver (p3.06,
  # #879), counted by review group. A shift needs approval when it has no
  # decision yet, its latest decision asks for a correction or approves the
  # hours and leaves overtime pending, or a correction was saved after that
  # decision. Counts only: no hours, pay or worker names leave this class.
  module CutoffPendingApprovals
    UNASSIGNED = :unassigned

    # One shift that needs approval: its review group (nil when unassigned)
    # and the worker's employee id, so a reviewer's own shifts can be left out
    # of what they are asked to approve.
    PendingShift = Data.define(:group_id, :employee_id)

    module_function

    # { review_group_id (or UNASSIGNED) => count }. exclude_employee_ids drops
    # a reviewer's own shifts: nobody reviews their own time.
    def by_review_group(pay_period, shifts: nil, exclude_employee_ids: nil, now: Time.current)
      (shifts || pending_shifts(pay_period, now: now)).each_with_object(Hash.new(0)) do |shift, counts|
        next if exclude_employee_ids&.include?(shift.employee_id)

        counts[shift.group_id || UNASSIGNED] += 1
      end
    end

    # The latest correction's work dates, as shift review filters its queue by
    # date: a corrected shift belongs to the period its corrected dates fall in.
    LATEST_CORRECTION_JOIN = <<~SQL.squish
      LEFT JOIN LATERAL (
        SELECT c.corrected_clock_in_work_date, c.corrected_clock_out_work_date
        FROM timekeeping_shift_corrections c
        WHERE c.company_id = timekeeping_shifts.company_id AND c.shift_id = timekeeping_shifts.id
        ORDER BY c.revision_number DESC, c.id DESC
        LIMIT 1
      ) latest_corr ON TRUE
    SQL
    EFFECTIVE_FIRST_DATE = "COALESCE(latest_corr.corrected_clock_in_work_date, timekeeping_shifts.clock_in_work_date)"
    EFFECTIVE_LAST_DATE = "COALESCE(latest_corr.corrected_clock_out_work_date, timekeeping_shifts.clock_out_work_date, " \
                          "latest_corr.corrected_clock_in_work_date, timekeeping_shifts.clock_in_work_date)"

    # Every completed shift in the period that still needs approval. The period
    # is read by effective (corrected) work date and a decision counts only
    # while it still covers the shift's material evidence, exactly as the shift
    # review queue does: a later shift that pushes the workweek into overtime
    # makes Monday's approval stale without touching Monday's corrections.
    def pending_shifts(pay_period, now: Time.current)
      company_id = pay_period.company_id
      pending = needing_approval(pay_period.company, period_shifts(pay_period).to_a, now: now)
      return [] if pending.empty?

      subject_ids = pending.map(&:clock_subject_id).uniq
      employee_by_subject = TimekeepingClockSubject.where(company_id: company_id, id: subject_ids).pluck(:id, :employee_id).to_h
      # One query for every shift that falls back to its historical assignment.
      unchosen_subject_ids = pending.reject(&:work_choice_record).map(&:clock_subject_id).uniq
      assignments = unchosen_subject_ids.empty? ? {} : TimekeepingWorkerAssignment
        .where(company_id: company_id, clock_subject_id: unchosen_subject_ids).to_a.group_by(&:clock_subject_id)

      pending.map do |shift|
        group_id = Timekeeping::ShiftReview.resolve_shift_review_group_id(shift: shift, historical_assignments_by_subject: assignments)
        PendingShift.new(group_id: group_id, employee_id: employee_by_subject[shift.clock_subject_id])
      end
    end

    # How far a shift's clock-in can sit from its work dates: time zones and
    # overnight shifts. Shifts a correction moved are found through the
    # correction instead.
    CLOCK_IN_BUFFER = 2.days
    # A corrected shift's workweek can start up to a week before its first
    # work date, and an overnight shift starts a day before the range it
    # reaches into.
    MOVED_WORKWEEK_LOOKBACK = 8.days

    # One worker's own finished shifts that still need approval and fall in
    # any of the given periods by effective work date, as [first_date,
    # last_date] pairs, for their phone and the kiosk. Reads only that worker's
    # shifts in this company, and only near the periods' own dates (clock-in
    # time, or the corrected workweek for a moved shift), so a gap between an
    # old open period and today is never read.
    def pending_dates_for_employee(company, employee:, periods:, now: Time.current)
      ranges = date_ranges(periods)
      return [] if ranges.empty?

      subject_ids = TimekeepingClockSubject.where(company_id: company.id, employee_id: employee.id).pluck(:id)
      return [] if subject_ids.empty?

      moved_ids = TimekeepingShiftCorrection.where(company_id: company.id, clock_subject_id: subject_ids)
        .where(any_range("timekeeping_shift_corrections.corrected_workweek_started_on", ranges) { |range| [ range.begin - MOVED_WORKWEEK_LOOKBACK, range.end ] })
        .distinct.pluck(:shift_id)
      mine = TimekeepingShift.where(company_id: company.id, status: "completed", clock_subject_id: subject_ids)
      clocked_in = any_range("timekeeping_shifts.clocked_in_at", ranges) do |range|
        [ Timekeeping::PolicyEvaluator.guam_day_bounds(range.begin - CLOCK_IN_BUFFER).first,
          Timekeeping::PolicyEvaluator.guam_day_bounds(range.end + CLOCK_IN_BUFFER).last ]
      end
      overlaps = ranges.map do |range|
        ActiveRecord::Base.sanitize_sql_array([ "(#{EFFECTIVE_LAST_DATE} >= ? AND #{EFFECTIVE_FIRST_DATE} <= ?)", range.begin, range.end ])
      end.join(" OR ")
      shifts = mine.where(clocked_in).or(mine.where(id: moved_ids))
        .joins(LATEST_CORRECTION_JOIN).where(overlaps)
        .select("timekeeping_shifts.*", "#{EFFECTIVE_FIRST_DATE} AS effective_first_date",
          "#{EFFECTIVE_LAST_DATE} AS effective_last_date")
        .order(:id).to_a
      needing_approval(company, shifts, now: now).map { |shift| [ shift.effective_first_date, shift.effective_last_date ] }
    end

    # The periods' dates as few ranges as possible: touching or overlapping
    # periods merge.
    def date_ranges(periods)
      periods.map { |period| period.start_date..period.end_date }.sort_by(&:begin).each_with_object([]) do |range, merged|
        if merged.any? && range.begin <= merged.last.end + 1
          merged[-1] = merged.last.begin..[ merged.last.end, range.end ].max
        else
          merged << range
        end
      end
    end

    # "column BETWEEN a AND b OR ...", one term per range, bounds from the block.
    def any_range(column, ranges)
      ranges.map { |range| ActiveRecord::Base.sanitize_sql_array([ "(#{column} BETWEEN ? AND ?)", *yield(range) ]) }.join(" OR ")
    end

    def needing_approval(company, shifts, now:)
      return [] if shifts.empty?

      ActiveRecord::Associations::Preloader.new(records: shifts, associations: %i[corrections review_decisions work_choice_record]).call
      needing, decided = shifts.partition { |shift| needs_approval?(latest_decision(shift), latest_revision(shift)) }
      (needing + stale_decisions(company, decided, now)).sort_by(&:id)
    end

    def period_shifts(pay_period)
      TimekeepingShift.where(company_id: pay_period.company_id, status: "completed")
        .joins(LATEST_CORRECTION_JOIN)
        .where("#{EFFECTIVE_LAST_DATE} >= ?", pay_period.start_date)
        .where("#{EFFECTIVE_FIRST_DATE} <= ?", pay_period.end_date)
        .order(:id)
    end

    def latest_decision(shift)
      shift.review_decisions.max_by { |row| [ row.decision_number, row.id ] }
    end

    def latest_revision(shift)
      shift.corrections.map(&:revision_number).max
    end

    # Decided shifts whose approval no longer covers the evidence it was made
    # on (shift review calls these "waiting for review" again).
    def stale_decisions(company, decided, now)
      return [] if decided.empty?

      ActiveRecord::Associations::Preloader.new(
        records: decided, associations: [ :clock_subject, :breaks, :punches, :recovery_events, { shift_exceptions: :actor_user } ]
      ).call
      current = Timekeeping::ShiftReview.new.decision_currency_for_shifts(company: company, shifts: decided, now: now)
      decided.reject { |shift| current.fetch(shift.id, false) }
    end

    # The employee records this user is linked to in the company, left out of
    # what they are asked to approve. An approver allowed to approve their own
    # time (Timekeeping::SelfApproval) has none left out.
    def self_employee_ids(company_id:, user_ids:)
      self_approvers = TimekeepingSelfApprovalGrant.active.where(company_id: company_id, user_id: user_ids).pluck(:user_id)
      EmployeeAccountLink.where(company_id: company_id, user_id: user_ids).where.not(user_id: self_approvers)
        .pluck(:user_id, :employee_id)
        .group_by(&:first).transform_values { |pairs| pairs.map(&:last).to_set }
    end

    def needs_approval?(decision, latest_revision)
      return true unless decision
      return true if to_do?(review_status: decision.review_status, overtime_status: decision.overtime_authorization_status)

      latest_revision.to_i > decision.target_source_revision
    end

    # "To do", the one answer Review shifts, Today and the cutoff share. Only
    # needs_approval? also asks whether the decision is out of date; the other
    # two are given a status that already says so. A batch undo (p3.09) puts a
    # shift back to waiting with a "pending" decision. A denied shift is settled
    # as unpaid (Timekeeping::NativeDayProjection), so its overtime is not a
    # question anyone has to answer.
    def to_do?(review_status:, overtime_status:)
      review_status.in?(%w[pending needs_correction]) || overtime_waiting?(review_status: review_status, overtime_status: overtime_status)
    end

    def overtime_waiting?(review_status:, overtime_status:)
      review_status == "approved" && overtime_status == "pending"
    end

    # Pending count a viewer may see: every group for complete-scope staff,
    # only their assigned groups for a supervisor or group-scoped reviewer.
    def count_for(counts, review_group_ids: nil)
      return counts.values.sum if review_group_ids.nil?

      review_group_ids.sum { |group_id| counts.fetch(group_id, 0) }
    end
  end
end
