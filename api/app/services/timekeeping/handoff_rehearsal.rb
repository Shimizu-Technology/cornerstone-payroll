# frozen_string_literal: true

module Timekeeping
  # Scheduled clock handoff rehearsal and release-blocking readiness gate
  # (p3.17, #890). Orchestrates and verifies p3.14 (converted statements and
  # open obligations), p3.15 (carried cutoff state and acknowledgments), p3.16
  # (dated period ownership fence), and p2.11 (native time pay authorization)
  # before a company hands pay periods from the legacy external time source to
  # native Payroll timekeeping.
  module HandoffRehearsal
    CONTRACT_VERSION = 1
    CHECK_CODES = TimekeepingHandoffRehearsalItem::CHECK_CODES
    GUAM_WAGE_DEADLINE_DAYS = CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS
    AIRE_PERIOD_START_DAYS = Timekeeping::PeriodOwnershipFence::Transitions::AIRE_PERIOD_START_DAYS

    class Error < StandardError
      attr_reader :code, :status, :details

      def initialize(code, message, status: :unprocessable_content, details: {})
        @code = code
        @status = status
        @details = details
        super(message)
      end
    end

    module_function

    def enabled?(company)
      eligible_demo?(company) && Timekeeping::Cutoff.controls_enabled?(company)
    end

    def eligible_demo?(company)
      company.is_a?(Company) && company.demo? && company.payroll_environment == "live" &&
        company.test_workspace_purpose.nil? && company.migration_source_company_id.nil?
    end

    # Deterministic clearance receipt tied to the exact company, effective date,
    # fence generation, and canonical inventory checksum.
    def clearance_digest(company_id:, native_effective_on:, fence_generation:, inventory_checksum:)
      TimeTracking::CanonicalPayload.checksum(
        "contract_version" => CONTRACT_VERSION,
        "kind" => "clock_handoff_clearance",
        "company_id" => company_id.to_i,
        "native_effective_on" => native_effective_on.iso8601,
        "fence_generation" => fence_generation.to_i,
        "inventory_checksum" => inventory_checksum.to_s
      )
    end

    def parse_effective_on!(raw)
      text = raw.to_s
      raise ArgumentError unless text.match?(/\A\d{4}-\d{2}-\d{2}\z/)

      Date.iso8601(text)
    rescue ArgumentError, Date::Error
      raise Error.new("invalid_effective_date", "Choose the date native timekeeping takes over (YYYY-MM-DD).")
    end

    def validate_effective_date!(company:, effective_on:, source: nil)
      if effective_on < PayrollBusinessClock.today
        raise Error.new("invalid_effective_date", "Choose today or a later date for the handoff.")
      end

      active_source = source || TimeTrackingSource.where(company_id: company.id, active: true).first
      return unless active_source&.source_type == "aire_services" && AIRE_PERIOD_START_DAYS.exclude?(effective_on.day)

      raise Error.new(
        "invalid_effective_date",
        "Choose the first or sixteenth of a month: the external source's pay periods start on those days."
      )
    end
  end
end
