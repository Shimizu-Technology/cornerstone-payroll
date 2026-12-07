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
    # Ids are positive bigints; the history tables check the same range.
    MAX_ID = (2**63) - 1
    MAX_RECORDED_MINUTES = 6_000
    MAX_INTEGER = (2**31) - 1
    MAX_PUBLIC_ID_LENGTH = 193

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

    # The import, item or entry asked for isn't in this company's history.
    class NotFoundError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :not_found, details: details)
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
        when Hash then value.keys.map(&:to_s).sort.to_h { |key| [ key, canonical(value.key?(key) ? value[key] : value[key.to_sym]) ] }
        when Array then value.map { |item| canonical(item) }
        else value
        end
      end

      def minutes_for(hours)
        (BigDecimal(hours.to_s) * 60).round.to_i
      end

      # A positive 64-bit id from a request (or an export), or nil. A string
      # must be plain decimal digits: "1abc" and "0x10" are not ids.
      def positive_id(value)
        id = case value
        when Integer then value
        when String then value.match?(/\A[1-9]\d{0,18}\z/) ? value.to_i : nil
        end
        id if id&.between?(1, MAX_ID)
      end

      # A chunk number from a request, or nil.
      def chunk_index(value)
        index = case value
        when Integer then value
        when String then value.match?(/\A\d{1,9}\z/) ? value.to_i : nil
        end
        index if index&.between?(0, MAX_INTEGER)
      end

      # A reason is a string someone typed; anything else counts as missing.
      def reason_text(value)
        value.is_a?(String) ? value.strip : ""
      end

      # One structured audit row, written inside the history locks so it
      # commits or rolls back with the change it records.
      def audit!(actor:, company:, action:, record:, **metadata)
        AuditLog.record!(
          user: actor, company_id: company.id, organization_id: company.organization_id, action: action,
          record_type: record.class.name, record_id: record.id, metadata: { source: SOURCE }.merge(metadata),
          event_category: "configuration"
        )
      end

      # Every history write takes this chain, in this order and no other:
      #   Organization (FOR SHARE) -> Company (FOR SHARE)
      #   -> Phone clock switch (FOR SHARE) + practice-company check + authorize
      #   -> the company's history advisory lock
      #   -> the company's latest history import (FOR UPDATE)
      # The advisory lock serializes imports, chunks and dispositions for the
      # company: under READ COMMITTED the row lock alone can't, because a
      # first-ever import has no row to lock and a waiter's "latest" can be
      # stale once the holder commits a newer one. Everything under the locks
      # reads uncached, so the checks see committed state. Yields the locked
      # company and the latest import (or nil).
      def with_history_locks(company, authorize: nil)
        Current.prevent_view_as_side_effects!
        TimekeepingHistoryImport.transaction do
          ActiveRecord::Base.uncached do
            CompanyFeatures.without_cache do
              organization = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
              locked_company = Company.lock("FOR SHARE").find(company.id)
              unless locked_company.organization_id == organization.id && organization.active? && locked_company.active? &&
                  locked_company.operating? && !locked_company.practice_copy?
                raise PracticeChoices::NotPracticeCompany
              end

              ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do
                raise PracticeChoices::NotPracticeCompany unless PracticeChoices.practice_company?(locked_company)

                authorize&.call(locked_company)
                acquire_history_advisory_lock!(locked_company)
                latest = TimekeepingHistoryImport.where(company_id: locked_company.id, source_instance: SOURCE).order(id: :desc).lock.first
                yield locked_company, latest
              end
            end
          end
        end
      end

      def acquire_history_advisory_lock!(company)
        TimekeepingHistoryImport.with_connection do |connection|
          lock_name = connection.quote("staff-time-history:#{company.id}:#{SOURCE}")
          connection.execute("SELECT pg_advisory_xact_lock(hashtextextended(#{lock_name}, 0))")
        end
      end

      # Cheap refusal before any lock; repeated under the locks for writes.
      def require_available!(company)
        raise PracticeChoices::NotPracticeCompany unless PracticeChoices.practice_company?(company)
        raise ModuleSwitch::Off, "This module is off" unless ModuleSwitch.on?(company, SWITCH_KEY)
      end

      # Held corrections someone has since accepted.
      def accepted_held_revision_ids(company)
        TimekeepingHistoryReconciliationItem
          .where(company_id: company.id, source_instance: SOURCE, kind: "unauthorized_correction", disposition: "accept_correction")
          .pluck(Arel.sql("(detail->>'revision_id')::bigint"))
      end

      # Revisions that are part of the history: accepted ones, plus held
      # corrections someone has since accepted.
      def usable_revisions(company, accepted_held: accepted_held_revision_ids(company))
        scope = TimekeepingHistoryEntryRevision.where(company_id: company.id, source_instance: SOURCE)
        accepted_held.any? ? scope.where("acceptance = 'accepted' OR id IN (?)", accepted_held) : scope.where(acceptance: "accepted")
      end

      # The newest usable revision of each entry (or of one entry), as a
      # relation that can be filtered, grouped and summed like the table itself.
      def current_revisions(company, source_entry_id: nil)
        usable = usable_revisions(company)
        usable = usable.where(source_entry_id: source_entry_id) if source_entry_id
        latest = usable.select("DISTINCT ON (source_entry_id) timekeeping_history_entry_revisions.*")
                       .order(:source_entry_id, source_revision: :desc, id: :desc)
        TimekeepingHistoryEntryRevision.from(latest, :timekeeping_history_entry_revisions)
      end
    end
  end
end
