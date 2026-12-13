# frozen_string_literal: true

module PayPeriodReadiness
  # An external time source that takes a published payroll calendar
  # (payroll_calendar_v2; AIRE today). Ready means the pay run exists and the
  # source confirmed its published cutoff. A publication that is still being
  # delivered, or that the source refused, is not ready.
  class CalendarSource
    attr_reader :source

    # Loads calendar delivery state and finalized imports for every run of
    # these adapters in two queries.
    def self.preload(adapters, runs)
      return if adapters.empty?

      by_company = adapters.index_by { |adapter| adapter.source.company_id }
      run_ids = runs.select { |run| by_company.key?(run.company_id) }.map(&:id)
      source_ids = adapters.map { |adapter| adapter.source.id }
      calendars = AirePayrollCalendarPeriod.where(pay_period_id: run_ids, time_tracking_source_id: source_ids)
        .includes(:publications).index_by(&:pay_period_id)
      finalized = AirePayrollCalendar::CutoffChange.finalized_imports
        .where(pay_period_id: run_ids, time_tracking_source_id: source_ids).distinct.pluck(:pay_period_id).to_set
      adapters.each { |adapter| adapter.preloaded(calendars, finalized) }
    end

    def initialize(company, source, history_complete:)
      @company = company
      @source = source
      @history_complete = history_complete
      @calendars = {}
      @finalized = Set.new
    end

    def preloaded(calendars, finalized)
      @calendars = calendars
      @finalized = finalized
    end

    def kind = "calendar_source"

    def source_name = @source.name

    # Publisher refuses demo companies and sources without approved history,
    # and AIRE needs its lock rollout boundary before it can publish.
    def enabled?
      return false if @company.demo?
      return false if aire? && @source.cutoff_enforcement_starts_on.nil?

      @history_complete
    end

    # Periods before the AIRE lock rollout lock manually (Contract#lock_mode).
    def first_period_start
      @source.cutoff_enforcement_starts_on if aire?
    end

    def ready?(pay_period)
      publication_state(pay_period) == "delivered"
    end

    # A publication exists but the source hasn't confirmed it.
    def sent?(pay_period)
      %w[pending failed].include?(publication_state(pay_period))
    end

    def unready_state(pay_period)
      case publication_state(pay_period)
      when "pending" then "publication_pending"
      when "failed" then "publication_failed"
      else "needs_publication"
      end
    end

    # none, pending (being delivered or retrying), failed (refused, or no
    # retry left) or delivered (the source confirmed a version).
    def publication_state(pay_period)
      publications = pay_period ? Array(@calendars[pay_period.id]&.publications) : []
      return "none" if publications.empty?
      return "delivered" if publications.any?(&:delivered?)

      latest = publications.max_by(&:schedule_version)
      retrying = latest.delivery_status == "failed" && !latest.rejected? && latest.next_delivery_attempt_at.present?
      latest.delivery_status == "pending" || retrying ? "pending" : "failed"
    end

    def publication_error(pay_period)
      latest = Array(@calendars[pay_period.id]&.publications).max_by(&:schedule_version)
      return unless latest && latest.delivery_status == "failed"

      latest.rejection_message
    end

    # The run's contract cutoff, so an admin lock time counts. Nil when the
    # contract is not valid yet; the check then uses the schedule's policy.
    def contract_cutoff_at(pay_period)
      value = @source.connector.calendar_contract(pay_period).payload["cutoff_at"]
      value && Time.iso8601(value)
    rescue AirePayrollCalendar::Contract::Error, ArgumentError
      nil
    end

    # After a missed cutoff the source locks without a published period and
    # Payroll imports the finalized batch.
    def recovered?(pay_period)
      @finalized.include?(pay_period.id)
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
