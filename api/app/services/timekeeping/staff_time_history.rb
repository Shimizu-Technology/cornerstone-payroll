# frozen_string_literal: true

require "digest"

module Timekeeping
  # Historical Cornerstone Tax staff time, reconciled in Payroll (p2.06).
  #
  # Tax stays authoritative for its time and practice records. An authorized
  # read-only export (Staff Time History v1, see
  # docs/STAFF_TIME_HISTORY_IMPORT.md) arrives as a manifest and checksummed
  # chunks. Importer stages every entry revision, saved export and practice
  # reference as append-only evidence; Reconciliation compares what arrived
  # with the manifest and the current client, category, task and staff
  # mappings, and keeps whatever doesn't line up visible for a disposition.
  #
  # Nothing staged here is approved, billable or payable: no pay, review or
  # profitability row is written. Like the practice choices, only the
  # organization's practice company has this history, and it ships behind the
  # Phone clock module switch.
  module StaffTimeHistory
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    SOURCE = TimekeepingPracticeChoice::DEFAULT_SOURCE
    SCHEMA_MAJOR = "1."
    MAX_CHUNK_ENTRIES = 2_000
    MAX_CHUNK_EXPORTS = 500
    MAX_CHUNK_REFERENCES = 2_000
    CHECKSUM = /\A[0-9a-f]{64}\z/
    EXPORT_ID = /\A[A-Za-z0-9._:-]{1,128}\z/
    EXPECTED_KEYS = %w[entries allocations exports practice_references recorded_minutes].freeze

    class Error < StandardError
      attr_reader :code, :status, :details

      def initialize(code, message, status:, details: {})
        @code = code
        @status = status
        @details = details
        super(message)
      end
    end

    # The export or request can't be used as sent.
    class ValidationError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :unprocessable_entity, details: details)
      end
    end

    # Valid on its own, but it disagrees with what Payroll already holds.
    class ConflictError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :conflict, details: details)
      end
    end

    class << self
      # SHA-256 of the value as JSON with every object's keys sorted, so the
      # same export always has the same checksum whatever order Tax wrote it in.
      def checksum(value)
        Digest::SHA256.hexdigest(JSON.generate(canonical(value)))
      end

      def canonical(value)
        case value
        when Hash then value.keys.map(&:to_s).sort.to_h { |key| [ key, canonical(value[key] || value[key.to_sym]) ] }
        when Array then value.map { |item| canonical(item) }
        else value
        end
      end

      def minutes_for(hours)
        (BigDecimal(hours.to_s) * 60).round.to_i
      end

      # Every history write takes this chain, in this order and no other:
      #   Organization (FOR SHARE) -> Company (FOR SHARE)
      #   -> Phone clock switch (FOR SHARE) + practice-company check + authorize
      #   -> the company's latest history import (FOR UPDATE)
      # The latest import row serializes imports, chunks and dispositions for
      # the company. Yields the locked company and that import (or nil).
      def with_history_locks(company, authorize: nil)
        TimekeepingHistoryImport.transaction do
          organization = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
          locked_company = Company.lock("FOR SHARE").find(company.id)
          unless locked_company.organization_id == organization.id && organization.active? && locked_company.active? &&
              locked_company.operating? && !locked_company.practice_copy?
            raise PracticeChoices::NotPracticeCompany
          end

          ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do
            raise PracticeChoices::NotPracticeCompany unless PracticeChoices.practice_company?(locked_company)

            authorize&.call(locked_company)
            latest = TimekeepingHistoryImport.where(company_id: locked_company.id, source_instance: SOURCE).order(id: :desc).lock.first
            yield locked_company, latest
          end
        end
      end

      # Cheap refusal before any lock; repeated under the locks for writes.
      def require_available!(company)
        raise PracticeChoices::NotPracticeCompany unless PracticeChoices.practice_company?(company)
        raise ModuleSwitch::Off, "This module is off" unless ModuleSwitch.on?(company, SWITCH_KEY)
      end

      # Revisions that are part of the history: accepted ones, plus held
      # corrections someone has since accepted.
      def usable_revisions(company)
        accepted_held = TimekeepingHistoryReconciliationItem
          .where(company_id: company.id, source_instance: SOURCE, kind: "unauthorized_correction", disposition: "accept_correction")
          .pluck(Arel.sql("(detail->>'revision_id')::bigint"))
        scope = TimekeepingHistoryEntryRevision.where(company_id: company.id, source_instance: SOURCE)
        accepted_held.any? ? scope.where("acceptance = 'accepted' OR id IN (?)", accepted_held) : scope.where(acceptance: "accepted")
      end

      # The newest usable revision of each entry, as a relation that can be
      # filtered, grouped and summed like the table itself.
      def current_revisions(company)
        latest = usable_revisions(company)
          .select("DISTINCT ON (source_entry_id) timekeeping_history_entry_revisions.*")
          .order(:source_entry_id, source_revision: :desc, id: :desc)
        TimekeepingHistoryEntryRevision.from(latest, :timekeeping_history_entry_revisions)
      end
    end
  end
end
