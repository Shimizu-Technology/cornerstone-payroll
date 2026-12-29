# frozen_string_literal: true

module PayrollSubmissions
  # Report only the newest files. Older applied files don't settle a newer set.
  class FileStatus
    def initialize(periods)
      @current_ids = {}
      return if periods.empty?

      company_ids = periods.map(&:company_id).uniq
      @current_ids = PayrollSubmission.where(payroll_submission_period_id: periods.map(&:id),
        company_id: company_ids)
        .order(:payroll_submission_period_id, revision: :desc)
        .pluck(Arel.sql("DISTINCT ON (payroll_submission_period_id) payroll_submission_period_id"), :id).to_h
      return if @current_ids.empty?

      @applied_runs = PayrollSubmissionImport.joins(payroll_import: :pay_period)
        .where(company_id: company_ids, current_submission_id: @current_ids.values)
        .where.not(applied_at: nil).where("pay_periods.correction_status IS DISTINCT FROM 'voided'")
        .pluck(:current_submission_id, "pay_periods.id").group_by(&:first)
      @reviewed_ids = PayrollSubmissionStatusEvent.where(company_id: company_ids, payroll_submission_id: @current_ids.values,
        event: "resolve_source").pluck(:payroll_submission_id).to_set
    end

    def for(period, pay_period_id:)
      submission_id = @current_ids[period&.id]
      return "not_sent" unless submission_id
      return "used" if @applied_runs.fetch(submission_id, []).any? { |_, run_id| pay_period_id.nil? || run_id == pay_period_id }
      return "reviewed" if @reviewed_ids.include?(submission_id)

      "waiting"
    end
  end
end
