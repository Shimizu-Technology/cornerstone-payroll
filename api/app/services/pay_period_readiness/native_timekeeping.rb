# frozen_string_literal: true

module PayPeriodReadiness
  # Payroll's native timekeeping. Its cutoff and worker notices resolve from
  # existing pay periods, so ready means the regular pay period exists before
  # the cutoff. Until then there is no cutoff and no notice.
  #
  # TODO(#1091): when native cutoff controls merge, gate on
  # Timekeeping::Cutoff.enabled?(company) and return
  # Timekeeping::Cutoff.resolve(pay_period).cutoff_at from #contract_cutoff_at
  # so an operator's lock time counts. Until then the check uses the
  # schedule's policy cutoff in the schedule's timezone, the same rule
  # Timekeeping::Cutoff.policy_cutoff_at uses, and the copy doesn't promise
  # cutoff enforcement or worker notices.
  class NativeTimekeeping
    def initialize(company)
      @company = company
    end

    def kind = "native_timekeeping"

    def source_name = "Timekeeping"

    def source = nil

    def enabled? = !@company.practice_copy?

    def first_period_start = nil

    def ready?(pay_period) = pay_period.present?

    def sent?(_pay_period) = false

    def unready_state(_pay_period) = "needs_pay_run"

    def contract_cutoff_at(_pay_period) = nil

    def policy_cutoff_at(pay_period, previous_pay_date: nil)
      TimeTracking::PayrollCalendarContract.new(pay_period, previous_pay_date: previous_pay_date).policy_cutoff_at
    end

    def publication_status(_pay_period) = "none"

    def recovered?(_pay_period) = false

    def publish_blocker(_pay_period) = nil

    def publication_error(_pay_period) = nil
  end
end
