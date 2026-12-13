# frozen_string_literal: true

module PayPeriodReadiness
  # An external time source that takes a published payroll calendar
  # (payroll_calendar_v2; AIRE today). Ready means the pay run exists and its
  # cutoff is published to the source before the cutoff passes.
  class CalendarSource
    attr_reader :source

    def initialize(company, source)
      @company = company
      @source = source
    end

    def kind = "calendar_source"

    def source_name = @source.name

    # Publisher refuses demo companies and sources without approved history,
    # and AIRE needs its lock rollout boundary before it can publish.
    def enabled?
      return false if @company.demo?
      return false if aire? && @source.cutoff_enforcement_starts_on.nil?

      @source.historical_reconciliation_complete?
    end

    # Periods before the AIRE lock rollout lock manually (Contract#lock_mode).
    def first_period_start
      @source.cutoff_enforcement_starts_on if aire?
    end

    def ready?(pay_period)
      return false unless pay_period

      AirePayrollCalendarPublication.joins(:aire_payroll_calendar_period)
        .where(aire_payroll_calendar_periods: { pay_period_id: pay_period.id, time_tracking_source_id: @source.id })
        .exists?
    end

    # The run's contract cutoff, so an admin lock time counts. Nil when the
    # contract is not valid yet; the check then uses the schedule's policy.
    def cutoff_at(pay_period)
      value = @source.connector.calendar_contract(pay_period).payload["cutoff_at"]
      value && Time.iso8601(value)
    rescue AirePayrollCalendar::Contract::Error, ArgumentError
      nil
    end

    # After a missed cutoff the source locks without a published period and
    # Payroll imports the finalized batch.
    def recovered?(pay_period)
      AirePayrollCalendar::CutoffChange.finalized_import?(pay_period, @source)
    end

    def publish_blocker(pay_period)
      @source.connector.calendar_contract(pay_period).validate!
      nil
    rescue AirePayrollCalendar::Contract::Error, ArgumentError => e
      e.message
    end

    private

    def aire?
      @source.source_type == "aire_services"
    end
  end
end
