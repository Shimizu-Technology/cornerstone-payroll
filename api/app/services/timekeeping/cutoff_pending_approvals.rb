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
    def by_review_group(pay_period, shifts: nil, exclude_employee_ids: nil)
      (shifts || pending_shifts(pay_period)).each_with_object(Hash.new(0)) do |shift, counts|
        next if exclude_employee_ids&.include?(shift.employee_id)

        counts[shift.group_id || UNASSIGNED] += 1
      end
    end

    # Every completed shift in the period that still needs approval.
    def pending_shifts(pay_period)
      company_id = pay_period.company_id
      shifts = TimekeepingShift.where(company_id: company_id, status: "completed",
        clock_in_work_date: pay_period.start_date..pay_period.end_date)
        .includes(:work_choice_record).order(:id).to_a
      return [] if shifts.empty?

      ids = shifts.map(&:id)
      decisions = TimekeepingShiftReviewDecision.where(company_id: company_id, shift_id: ids)
        .order(:shift_id, decision_number: :desc).select(:shift_id, :decision_number, :review_status,
          :overtime_authorization_status, :target_source_revision)
        .group_by(&:shift_id).transform_values(&:first)
      revisions = TimekeepingShiftCorrection.where(company_id: company_id, shift_id: ids)
        .group(:shift_id).maximum(:revision_number)

      pending = shifts.select { |shift| needs_approval?(decisions[shift.id], revisions[shift.id]) }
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

    # The employee records this user is linked to in the company.
    def self_employee_ids(company_id:, user_ids:)
      EmployeeAccountLink.where(company_id: company_id, user_id: user_ids).pluck(:user_id, :employee_id)
        .group_by(&:first).transform_values { |pairs| pairs.map(&:last).to_set }
    end

    def needs_approval?(decision, latest_revision)
      return true unless decision
      return true if decision.review_status == "needs_correction"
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
