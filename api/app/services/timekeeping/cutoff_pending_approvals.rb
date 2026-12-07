# frozen_string_literal: true

module Timekeeping
  # Completed shifts in a pay period that still need an approver (p3.06,
  # #879), counted by review group. A shift needs approval when it has no
  # decision yet, its latest decision asks for a correction or leaves overtime
  # pending, or a correction was saved after that decision. Counts only: no
  # hours, pay or worker names leave this class.
  module CutoffPendingApprovals
    UNASSIGNED = :unassigned

    module_function

    # { review_group_id (or UNASSIGNED) => count }
    def by_review_group(pay_period)
      shifts = TimekeepingShift.where(company_id: pay_period.company_id, status: "completed",
        clock_in_work_date: pay_period.start_date..pay_period.end_date)
        .includes(:work_choice_record).order(:id).to_a
      return {} if shifts.empty?

      ids = shifts.map(&:id)
      decisions = TimekeepingShiftReviewDecision.where(company_id: pay_period.company_id, shift_id: ids)
        .order(:shift_id, decision_number: :desc).select(:shift_id, :decision_number, :review_status,
          :overtime_authorization_status, :target_source_revision)
        .group_by(&:shift_id).transform_values(&:first)
      revisions = TimekeepingShiftCorrection.where(company_id: pay_period.company_id, shift_id: ids)
        .group(:shift_id).maximum(:revision_number)

      shifts.each_with_object(Hash.new(0)) do |shift, counts|
        next unless needs_approval?(decisions[shift.id], revisions[shift.id])

        group_id = Timekeeping::ShiftReview.resolve_shift_review_group_id(shift: shift)
        counts[group_id || UNASSIGNED] += 1
      end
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
