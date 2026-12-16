# frozen_string_literal: true

require "digest"
require "json"

module Timekeeping
  module Retirement
    # Restores retained workforce evidence from what Payroll stores, with no
    # call to the prior timekeeping service (p5.01, #897), and proves it whole:
    # - every original snapshot record's SHA-256 recomputed from its stored
    #   bytes, its canonical form re-derived, and the bundle checksum, counts
    #   and manifest checksum recomputed (SnapshotVerifier#check);
    # - wage and time entries and the source revisions that changed them, each
    #   revision linked back to its time entry;
    # - converted statements, receipts and obligations, each tied to the
    #   original record it came from with that record's checksum, and to a pay
    #   period and worker of this company;
    # - Payroll's own receipts for the prior service (rollout receipts, entry
    #   acknowledgements and their imports), each tied to this company's
    #   payroll items and pay periods;
    # - the readable audit links: conversion links and items, worker mappings
    #   and the snapshot's audit log entries.
    #
    # Fails closed: a single mismatch anywhere leaves the restore not intact,
    # and restore! refuses. A retained bundle on disk can also be compared,
    # record for record, with the stored snapshot it was imported as.
    #
    # Read-only. The report carries IDs, codes, counts and checksums, never a
    # payload, a name or an amount.
    class WorkforceEvidenceRestorer
      CONTRACT = "timekeeping_retirement_workforce_evidence_restore.v1"
      SHA256 = /\A[0-9a-f]{64}\z/
      MAX_FAILURES = 50
      BATCH = 500
      WAGE_TIME_TYPES = %w[time_entry time_entry_break worker_pay_rate payroll_batch_entry].freeze
      SNAPSHOT_AUDIT_ACTIONS = %w[
        external_workforce_history#snapshot_started external_workforce_history#snapshot_completed
      ].freeze

      Error = ExternalWorkforceHistory::Error

      attr_reader :company

      def initialize(company:)
        @company = company
      end

      def restore(snapshot_id:)
        in_company do
          snapshot = find_snapshot!(snapshot_id)
          sections = {
            "original_records" => original_records(snapshot),
            "wage_and_time" => wage_and_time(snapshot),
            "source_revisions" => source_revisions(snapshot),
            "statements" => converted(ExternalWorkforceStatementRecord, snapshot),
            "obligations" => converted(ExternalWorkforcePayrollObligation, snapshot),
            "receipts" => receipts,
            "audit_links" => audit_links(snapshot)
          }
          report = {
            "contract" => CONTRACT,
            "company_id" => company.id,
            "snapshot_id" => snapshot.id,
            "snapshot_status" => snapshot.status,
            "legacy_service_calls" => 0,
            "sections" => sections,
            "failed_sections" => sections.reject { |_name, section| section.fetch("intact") }.keys,
            "intact" => sections.values.all? { |section| section.fetch("intact") }
          }
          report.merge("digest_sha256" => self.class.digest(report))
        end
      end

      def restore!(snapshot_id:)
        report = restore(snapshot_id: snapshot_id)
        return report if report.fetch("intact")

        raise Error.new("evidence_not_intact", "Retained workforce evidence failed its integrity check.", status: :conflict,
          details: { failed_sections: report.fetch("failed_sections") })
      end

      # Recomputes every record of a retained bundle directory from its bytes
      # and compares the whole inventory with the stored snapshot of the same
      # key. A record whose bytes don't match its declared checksum refuses
      # the bundle outright.
      def restore_bundle(reader:)
        manifest = ExternalWorkforceHistory::Contract.validate_manifest!(reader.manifest)
        scanned = ExternalWorkforceHistory::SnapshotImporter.new.scan(manifest, reader)
        in_company do
          stored = ExternalWorkforceSnapshot.find_by(company_id: company.id, source_system: manifest.source_system,
            snapshot_key: manifest.snapshot_key)
          raise Error.new("snapshot_not_found", "No stored snapshot matches this bundle.", status: :not_found) unless stored

          computed = ExternalWorkforceHistory::Contract.bundle_sha256(scanned.fetch(:triples))
          stored_triples = ExternalWorkforceHistory::Inventory.triples(stored)
          checks = {
            "manifest_matches" => manifest.sha256 == stored.manifest_sha256,
            "bundle_sha256_matches" => computed == stored.bundle_sha256 && computed == manifest.bundle_sha256,
            "records_match" => scanned.fetch(:triples).sort == stored_triples.sort,
            "counts_match" => scanned.fetch(:counts).sort.to_h == manifest.record_counts.select { |_type, count| count.positive? }.sort.to_h
          }
          { "snapshot_id" => stored.id, "record_total" => scanned.fetch(:triples).size, "bundle_sha256" => computed,
            "checks" => checks, "intact" => checks.values.all? }
        end
      rescue Error => error
        raise if error.code == "snapshot_not_found"

        { "intact" => false, "refused_with" => error.code }
      end

      # The reason an original record fails, or nil. Public so a rehearsal can
      # prove a changed record is caught.
      def record_problem(record)
        return "checksum_mismatch" unless record.checksum_verified?
        return "not_canonical" unless ExternalWorkforceHistory::Contract.canonical_json(record.payload) == record.canonical_payload

        nil
      rescue JSON::ParserError, Error
        "not_canonical"
      end

      # SHA-256 of the report's canonical form: keys sorted at every depth.
      def self.digest(report)
        Cutover::StatementContinuityVerifier.digest(report)
      end

      private

      def in_company(&)
        TenantScope.with_company(company.id, &)
      end

      def find_snapshot!(snapshot_id)
        snapshot = ExternalWorkforceSnapshot.find_by(id: snapshot_id.to_s[/\A[1-9]\d*\z/], company_id: company.id)
        raise Error.new("snapshot_not_found", "Snapshot not found.", status: :not_found) unless snapshot
        raise Error.new("snapshot_not_complete", "Only a completed snapshot can be restored.", status: :conflict) unless snapshot.finished?

        snapshot
      end

      def records(snapshot)
        ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id, company_id: company.id)
      end

      def original_records(snapshot)
        check = ExternalWorkforceHistory::SnapshotVerifier.new.check(snapshot)
        {
          "record_total" => check[:record_total],
          "expected_record_total" => check[:expected_record_total],
          "record_counts" => check[:record_counts],
          "manifest_sha256_matches" => check[:manifest_sha256_matches],
          "bundle_sha256" => check[:bundle_sha256].transform_keys(&:to_s),
          "record_failures" => check[:record_failures].map { |failure| failure.slice(:record_id, :record_type, :problem).transform_keys(&:to_s) },
          "intact" => check[:verified]
        }
      end

      def wage_and_time(snapshot)
        counts = records(snapshot).where(record_type: WAGE_TIME_TYPES).group(:record_type).count.sort.to_h
        failures = []
        records(snapshot).where(record_type: WAGE_TIME_TYPES).find_each(batch_size: BATCH) do |record|
          problem = record_problem(record)
          failures << { "record_id" => record.id, "problem" => problem } if problem && failures.size < MAX_FAILURES
        end
        { "record_counts" => counts, "record_failures" => failures, "intact" => failures.empty? }
      end

      # Every revision of a time entry names its entry. A revision whose entry
      # is in the snapshot is linked; one whose entry was deleted at the
      # source (the revision says so) is a recorded deletion; any other
      # revision has lost its entry, and the restore is not intact.
      def source_revisions(snapshot)
        entries = records(snapshot).where(record_type: "time_entry").pluck(:source_id).to_set
        tally = Hash.new(0)
        missing = []
        records(snapshot).where(record_type: "time_entry_revision").find_each(batch_size: BATCH) do |record|
          tally["revisions"] += 1
          payload = record.payload
          entry_id = payload["source_time_entry_id"].to_s
          if record_problem(record)
            tally["checksum_failures"] += 1
          elsif entries.include?(entry_id)
            tally["linked"] += 1
          elsif payload["deleted"] == true
            tally["recorded_deletions"] += 1
          else
            tally["unlinked"] += 1
            missing << record.id if missing.size < MAX_FAILURES
          end
        rescue JSON::ParserError
          tally["checksum_failures"] += 1
        end
        detail = %w[revisions linked recorded_deletions unlinked checksum_failures].index_with { |name| tally[name] }
        detail.merge("unlinked_record_ids" => missing, "intact" => tally["unlinked"].zero? && tally["checksum_failures"].zero?)
      end

      # A converted statement, receipt or obligation must still point at its
      # original record in the same snapshot, carry that record's checksum,
      # and name only this company's worker and pay periods.
      def converted(model, snapshot)
        rows = model.where(company_id: company.id, external_workforce_snapshot_id: snapshot.id)
        tally = Hash.new(0)
        failures = []
        period_ids = PayPeriod.where(company_id: company.id).select(:id)
        rows.includes(:snapshot_record).find_each(batch_size: BATCH) do |row|
          tally["total"] += 1
          tally["checksum_#{row.checksum_status}"] += 1
          original = row.snapshot_record
          problem =
            if original.nil? || original.company_id != company.id || original.snapshot_id != snapshot.id
              "original_record_missing"
            elsif !ActiveSupport::SecurityUtils.secure_compare(row.original_checksum.to_s, original.payload_sha256)
              "original_checksum_mismatch"
            elsif row.checksum_status == "verified" && row.recomputed_checksum != original.computed_sha256
              "recomputed_checksum_mismatch"
            end
          tally["pay_period_linked"] += 1 if row.pay_period_id
          failures << { "id" => row.id, "problem" => problem } if problem && failures.size < MAX_FAILURES
        end
        foreign_periods = rows.where.not(pay_period_id: nil).where.not(pay_period_id: period_ids).count
        foreign_periods += rows.where.not(target_pay_period_id: nil).where.not(target_pay_period_id: period_ids).count if
          model.column_names.include?("target_pay_period_id")
        foreign_workers = rows.where.not(employee_id: nil).where.not(employee_id: Employee.where(company_id: company.id).select(:id)).count
        {
          "total" => tally["total"],
          "checksum_verified" => tally["checksum_verified"],
          "checksum_mismatch" => tally["checksum_mismatch"],
          "pay_period_linked" => tally["pay_period_linked"],
          "foreign_pay_period_refs" => foreign_periods,
          "foreign_employee_refs" => foreign_workers,
          "failures" => failures,
          "intact" => failures.empty? && foreign_periods.zero? && foreign_workers.zero?
        }
      end

      # Payroll's own receipts of the prior service's work, read in place:
      # each must still resolve to this company's source, payroll item, import
      # and pay period, with a well-formed checksum.
      def receipts
        items = PayrollItem.where(company_id: company.id).select(:id)
        imports = TimeTrackingImport.where(company_id: company.id)
        acknowledgements = AirePayrollEntryAcknowledgement.where(company_id: company.id)
        rollout = AireVerifiedHistoryRolloutReceipt.where(company_id: company.id)
        detail = {
          "rollout_receipts" => rollout.count,
          "rollout_receipts_unresolved" => rollout.where.not(time_tracking_source_id: TimeTrackingSource.where(company_id: company.id).select(:id)).count,
          "rollout_receipts_malformed" => rollout.count { |receipt| !SHA256.match?(receipt.manifest_sha256.to_s) },
          "entry_acknowledgements" => acknowledgements.count,
          "entry_acknowledgements_unresolved" =>
            acknowledgements.where.not(payroll_item_id: items).or(acknowledgements.where.not(time_tracking_import_id: imports.select(:id))).count,
          "time_tracking_imports" => imports.count,
          "time_tracking_imports_unresolved" => imports.where.not(pay_period_id: PayPeriod.where(company_id: company.id).select(:id)).count,
          "time_tracking_imports_malformed" => imports.where.not(external_batch_checksum: nil)
            .where.not("external_batch_checksum ~ '^[0-9a-f]{64}$'").count
        }
        detail.merge("intact" => detail.select { |name, _count| name.end_with?("_unresolved", "_malformed") }.values.all?(&:zero?))
      end

      def audit_links(snapshot)
        originals = records(snapshot)
        runs = ExternalWorkforceConversionRun.where(company_id: company.id, snapshot_id: snapshot.id)
        items = ExternalWorkforceConversionItem.where(company_id: company.id, run_id: runs.select(:id))
        links = ExternalWorkforceConversionLink.where(company_id: company.id, run_id: runs.select(:id))
        mappings = ExternalWorkforceIdentityMapping.where(company_id: company.id, snapshot_id: snapshot.id)
        item_ids = items.select(:id)
        detail = {
          "conversion_runs" => runs.count,
          "conversion_items" => items.count,
          "conversion_items_unresolved" => items.where.not(source_record_id: originals.select(:id)).count,
          "conversion_items_checksum_mismatch" => items.joins(:source_record)
            .where("external_workforce_conversion_items.payload_sha256 <> external_workforce_snapshot_records.payload_sha256").count,
          "conversion_links" => links.count,
          "conversion_links_unresolved" => links.where.not(from_item_id: item_ids).or(links.where.not(to_item_id: item_ids)).count,
          "identity_mappings" => mappings.count,
          "identity_mappings_unresolved" => mappings.where.not(worker_record_id: originals.where(record_type: "worker").select(:id)).count,
          "identity_mappings_foreign_employee" => mappings.where.not(employee_id: nil)
            .where.not(employee_id: Employee.where(company_id: company.id).select(:id)).count,
          "audit_log_entries" => AuditLog.where(company_id: company.id, record_type: "ExternalWorkforceSnapshot", record_id: snapshot.id)
            .group(:action).count.sort.to_h
        }
        recorded = SNAPSHOT_AUDIT_ACTIONS.all? { |action| detail["audit_log_entries"].key?(action) } &&
          (snapshot.status != "verified" || detail["audit_log_entries"].key?("external_workforce_history#snapshot_verified"))
        broken = detail.select { |name, _value| name.end_with?("_unresolved", "_mismatch", "_foreign_employee") }.values
        detail.merge("snapshot_audit_recorded" => recorded, "intact" => recorded && broken.all?(&:zero?))
      end
    end
  end
end
