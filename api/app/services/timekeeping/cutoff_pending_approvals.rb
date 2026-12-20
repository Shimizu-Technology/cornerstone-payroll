# frozen_string_literal: true

module Timekeeping
  # Completed shifts in a pay period that still need an approver (p3.06,
  # #879), counted by review group. A shift needs approval when it has no
  # decision yet, its latest decision asks for a correction or leaves overtime
  # pending, or a correction was saved after that decision. Counts only: no
  # hours, pay or worker names leave this class.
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
      pending = needing_approval(pay_period, period_shifts(pay_period).to_a, now: now)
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

    # One worker's own shifts that still need approval, for their phone and the
    # kiosk. Reads only that worker's shifts.
    def count_for_employee(pay_period, employee:, now: Time.current)
      subject_ids = TimekeepingClockSubject.where(company_id: pay_period.company_id, employee_id: employee.id).select(:id)
      needing_approval(pay_period, period_shifts(pay_period).where(clock_subject_id: subject_ids).to_a, now: now).size
    end

    # The given periods (of one company) that hold any of this worker's
    # finished shifts, by effective work date as period_shifts reads it. One query.
    def periods_worked(periods, employee:)
      return [] if periods.empty?

      company_id = employee.company_id
      subject_ids = TimekeepingClockSubject.where(company_id: company_id, employee_id: employee.id).select(:id)
      worked = TimekeepingShift.where(company_id: company_id, status: "completed", clock_subject_id: subject_ids)
        .joins(LATEST_CORRECTION_JOIN).pluck(Arel.sql(EFFECTIVE_FIRST_DATE), Arel.sql(EFFECTIVE_LAST_DATE))
      periods.select { |period| worked.any? { |first, last| last >= period.start_date && first <= period.end_date } }
    end

    def needing_approval(pay_period, shifts, now:)
      return [] if shifts.empty?

      ActiveRecord::Associations::Preloader.new(records: shifts, associations: %i[corrections review_decisions work_choice_record]).call
      needing, decided = shifts.partition { |shift| needs_approval?(latest_decision(shift), latest_revision(shift)) }
      (needing + stale_decisions(pay_period.company, decided, now)).sort_by(&:id)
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

    # The employee records this user is linked to in the company.
    def self_employee_ids(company_id:, user_ids:)
      EmployeeAccountLink.where(company_id: company_id, user_id: user_ids).pluck(:user_id, :employee_id)
        .group_by(&:first).transform_values { |pairs| pairs.map(&:last).to_set }
    end

    def needs_approval?(decision, latest_revision)
      return true unless decision
      # A batch undo (p3.09) puts a shift back to waiting with a "pending" decision.
      return true if decision.review_status.in?(%w[needs_correction pending])
      return true if decision.overtime_authorization_status == "pending"

      latest_revision.to_i > decision.target_source_revision
    end

    # Pending count a viewer may see: every group for complete-scope staff,
    # only their assigned groups for a supervisor or group-scoped reviewer.
    def count_for(counts, review_group_ids: nil)
      return counts.values.sum if review_group_ids.nil?

      review_group_ids.sum { |group_id| counts.fetch(group_id, 0) }
    end
  end
end
