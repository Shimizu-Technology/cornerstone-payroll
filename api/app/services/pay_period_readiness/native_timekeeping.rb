# frozen_string_literal: true

module PayPeriodReadiness
  # Payroll's native timekeeping. Its cutoff and worker notices resolve from
  # existing pay periods, so ready means the regular pay period exists before
  # the cutoff. Until then there is no cutoff and no notice.
  #
  # TODO(#1091): when native cutoff controls merge, gate on
  # Timekeeping::Cutoff.enabled?(company) and return
  # Timekeeping::Cutoff.resolve(pay_period).cutoff_at from #cutoff_at so an
  # operator's lock time counts. Until then the check uses the schedule's
  # policy cutoff, the same rule Timekeeping::Cutoff.policy_cutoff_at uses.
  class NativeTimekeeping
    def self.applies?(company)
      !company.practice_copy? && ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY)
    end

    def initialize(company)
      @company = company
    end

    def kind = "native_timekeeping"

    def source_name = "Timekeeping"

    def enabled? = true

    def first_period_start = nil

    def ready?(pay_period) = pay_period.present?

    def cutoff_at(_pay_period) = nil

    # A pay period that exists is ready, so a missed native cutoff only lists
    # periods that still have no pay run.
    def recovered?(_pay_period) = true

    def publish_blocker(_pay_period) = nil
  end
end
