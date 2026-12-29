# frozen_string_literal: true

module PayrollSubmissions
  # Report only the newest files. Older applied files don't settle a newer set.
  class FileStatus
    def initialize(periods)
      @current_ids = PayrollSubmission.where(payroll_submission_period_id: periods.map(&:id),
        company_id: periods.map(&:company_id).uniq)
        .order(:payroll_submission_period_id, revision: :desc)
        .pluck(Arel.sql("DISTINCT ON (payroll_submission_period_id) payroll_submission_period_id"), :id).to_h
      @applied_ids = PayrollSubmissionImport.where(current_submission_id: @current_ids.values)
        .where.not(applied_at: nil).pluck(:current_submission_id).to_set
      @reviewed_ids = PayrollSubmissionStatusEvent.where(payroll_submission_id: @current_ids.values,
        event: "resolve_source").pluck(:payroll_submission_id).to_set
    end

    def for(period)
      submission_id = @current_ids[period&.id]
      return "not_sent" unless submission_id
      return "used" if @applied_ids.include?(submission_id)
      return "reviewed" if @reviewed_ids.include?(submission_id)

      "waiting"
    end
  end
end
