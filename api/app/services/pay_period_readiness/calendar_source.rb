# frozen_string_literal: true

module PayPeriodReadiness
  # An external time source that takes a published payroll calendar
  # (payroll_calendar_v2; AIRE today). Ready means the pay run exists and the
  # source confirmed its published cutoff. A publication that is still being
  # delivered, unconfirmed, or refused is not ready.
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

    def initialize(company, source, history_complete:, now: Time.current)
      @company = company
      @source = source
      @history_complete = history_complete
      @now = now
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
      publication_status(pay_period) == "delivered"
    end

    # A publication exists but the source hasn't confirmed it.
    def sent?(pay_period)
      !%w[none delivered].include?(publication_status(pay_period))
    end

    def unready_state(pay_period)
      case publication_status(pay_period)
      when "none" then "needs_publication"
      when "pending", "unconfirmed" then "publication_pending"
      else "publication_failed"
      end
    end

    # The latest version's delivery, kept apart from cutoff timing:
    # - none: nothing sent
    # - delivered: the source confirmed a version
    # - pending: being delivered, or a retry is scheduled
    # - unconfirmed: delivery stopped without an answer (a lost response or an
    #   outage), so the source may have applied it
    # - rejected: the source refused it (409/422)
    # A failed delivery that wasn't refused stays unconfirmed even after the
    # cutoff: the source may have applied it and only the answer was lost.
    def publication_status(pay_period)
      publications = pay_period ? Array(@calendars[pay_period.id]&.publications) : []
      return "none" if publications.empty?
      return "delivered" if publications.any?(&:delivered?)

      latest = publications.max_by(&:schedule_version)
      return "rejected" if latest.rejected?
      return "pending" if latest.delivery_status == "pending" || latest.next_delivery_attempt_at.present?

      "unconfirmed"
    end

    # Why the latest version isn't confirmed, without the client's exception
    # class prefix: the source's refusal, or the last delivery error.
    def publication_error(pay_period)
      latest = Array(@calendars[pay_period.id]&.publications).max_by(&:schedule_version)
      return unless latest && latest.delivery_status == "failed"

      latest.rejection_message || latest.last_error.to_s.sub(/\A[\w:]+: /, "").delete_prefix("#{@source.name}: ").presence
    end

    # The run's contract cutoff, so an admin lock time counts. Nil when the
    # contract is not valid yet; the check then uses the policy cutoff.
    def contract_cutoff_at(pay_period)
      value = @source.connector.calendar_contract(pay_period).payload["cutoff_at"]
      value && Time.iso8601(value)
    rescue AirePayrollCalendar::Contract::Error, ArgumentError
      nil
    end

    # AIRE's policy is Guam time; other calendar sources follow the schedule's
    # own timezone (TimeTracking::PayrollCalendarContract).
    def policy_cutoff_at(pay_period, previous_pay_date: nil)
      if aire?
        AirePayrollCalendar::Contract.new(pay_period, source: @source, previous_pay_date: previous_pay_date).policy_cutoff_at
      else
        TimeTracking::PayrollCalendarContract.new(pay_period, previous_pay_date: previous_pay_date).policy_cutoff_at
      end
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
