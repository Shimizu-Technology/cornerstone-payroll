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

      # Converted rows tied to a snapshot: as their latest observation, by
      # their original record, or as the snapshot that conflicted with them.
      # One fixed statement per model (statements keep their evidence in
      # summary_evidence, obligations in evidence_summary).
      TIED_TO_SNAPSHOT = {
        "ExternalWorkforceStatementRecord" => <<~SQL.squish,
          external_workforce_statement_records.external_workforce_snapshot_id = :snapshot
          OR external_workforce_statement_records.snapshot_record_id IN
            (SELECT id FROM external_workforce_snapshot_records WHERE company_id = :company AND snapshot_id = :snapshot)
          OR external_workforce_statement_records.summary_evidence #>> '{checksum_conflict,conflicting_snapshot_id}' = :snapshot_text
          OR external_workforce_statement_records.summary_evidence #>> '{reconciliation_metadata,latest_snapshot_id}' = :snapshot_text
        SQL
        "ExternalWorkforcePayrollObligation" => <<~SQL.squish
          external_workforce_payroll_obligations.external_workforce_snapshot_id = :snapshot
          OR external_workforce_payroll_obligations.snapshot_record_id IN
            (SELECT id FROM external_workforce_snapshot_records WHERE company_id = :company AND snapshot_id = :snapshot)
          OR external_workforce_payroll_obligations.evidence_summary #>> '{checksum_conflict,conflicting_snapshot_id}' = :snapshot_text
          OR external_workforce_payroll_obligations.evidence_summary #>> '{reconciliation_metadata,latest_snapshot_id}' = :snapshot_text
        SQL
      }.freeze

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

      # A converted statement, receipt or obligation tied to this snapshot,
      # either as its original or as its latest observation. Each must keep
      # both lines of provenance:
      # - original: the record it was first converted from, in a finished
      #   snapshot of this company, with that record's checksum;
      # - latest: the record its latest snapshot saw (named in its
      #   reconciliation metadata after a lifecycle update, else the same
      #   source record in that snapshot), with the checksum it expects.
      # An unresolved checksum conflict (checksum_status "mismatch") is never
      # intact, and a row an incoming snapshot conflicted with (named only in
      # its checksum_conflict or reconciliation metadata) is tied to that
      # snapshot too, so its restore fails. Workers and pay periods must be
      # this company's.
      def converted(model, snapshot)
        rows = model.where(company_id: company.id).where(TIED_TO_SNAPSHOT.fetch(model.name),
          snapshot: snapshot.id, company: company.id, snapshot_text: snapshot.id.to_s)
        finished = ExternalWorkforceSnapshot.where(company_id: company.id, status: %w[completed verified]).pluck(:id).to_set
        tally = Hash.new(0)
        failures = []
        period_ids = PayPeriod.where(company_id: company.id).select(:id)
        rows.includes(:snapshot_record).find_each(batch_size: BATCH) do |row|
          tally["total"] += 1
          tally["checksum_#{row.checksum_status}"] += 1
          tally["updated_by_later_snapshot"] += 1 if row.snapshot_record && row.snapshot_record.snapshot_id != row.external_workforce_snapshot_id
          problem = provenance_problem(row, finished)
          tally["pay_period_linked"] += 1 if row.pay_period_id
          failures << { "id" => row.id, "problem" => problem } if problem && failures.size < MAX_FAILURES
          tally["failures"] += 1 if problem
        end
        foreign_periods = rows.where.not(pay_period_id: nil).where.not(pay_period_id: period_ids).count
        foreign_periods += rows.where.not(target_pay_period_id: nil).where.not(target_pay_period_id: period_ids).count if
          model.column_names.include?("target_pay_period_id")
        foreign_workers = rows.where.not(employee_id: nil).where.not(employee_id: Employee.where(company_id: company.id).select(:id)).count
        {
          "total" => tally["total"],
          "checksum_verified" => tally["checksum_verified"],
          "checksum_mismatch" => tally["checksum_mismatch"],
          "updated_by_later_snapshot" => tally["updated_by_later_snapshot"],
          "pay_period_linked" => tally["pay_period_linked"],
          "foreign_pay_period_refs" => foreign_periods,
          "foreign_employee_refs" => foreign_workers,
          "failure_count" => tally["failures"],
          "failures" => failures,
          "intact" => tally["failures"].zero? && foreign_periods.zero? && foreign_workers.zero?
        }
      end

      # Statements keep their evidence in summary_evidence, obligations in
      # evidence_summary.
      def summary_column(model)
        model.column_names.include?("summary_evidence") ? "summary_evidence" : "evidence_summary"
      end

      def provenance_problem(row, finished)
        return "unresolved_checksum_mismatch" if row.checksum_status != "verified"

        original = row.snapshot_record
        return "original_record_missing" if original.nil? || original.company_id != company.id || !finished.include?(original.snapshot_id)
        return "original_checksum_mismatch" unless ActiveSupport::SecurityUtils.secure_compare(row.original_checksum.to_s, original.payload_sha256)
        return "recomputed_checksum_mismatch" unless row.recomputed_checksum == original.computed_sha256 && original.checksum_verified?
        return "latest_snapshot_unfinished" unless finished.include?(row.external_workforce_snapshot_id)

        evidence = row.public_send(summary_column(row.class))
        meta = evidence.is_a?(Hash) ? evidence["reconciliation_metadata"] : nil
        meta = {} unless meta.is_a?(Hash)
        latest = if meta["latest_snapshot_record_id"].present?
          ExternalWorkforceSnapshotRecord.find_by(id: meta["latest_snapshot_record_id"], company_id: company.id)
        else
          ExternalWorkforceSnapshotRecord.find_by(company_id: company.id, snapshot_id: row.external_workforce_snapshot_id,
            record_type: row.source_record_type, source_id: row.raw_source_id)
        end
        expected = meta["latest_source_checksum"].presence || row.original_checksum
        return "latest_provenance_missing" unless latest && latest.snapshot_id == row.external_workforce_snapshot_id &&
          latest.record_type == row.source_record_type && latest.source_id == row.raw_source_id &&
          (meta["latest_snapshot_id"].blank? || meta["latest_snapshot_id"].to_i == row.external_workforce_snapshot_id)
        return "latest_checksum_mismatch" unless latest.checksum_verified? &&
          ActiveSupport::SecurityUtils.secure_compare(expected.to_s, latest.payload_sha256)

        nil
      end

      # Payroll's own receipts of the prior service's work, checked
      # independently:
      # - every finalized import's batch checksum is recomputed from its
      #   stored payload (the export's own scope, payload without export) and
      #   must equal the checksum, payload hash and batch ID it was stored
      #   with (PayrollBatchPayloadValidator and OriginalAllocationProof's rule);
      # - the payable lines an applied finalized import must have are read
      #   from its stored payload (each employee's adjustments), not from the
      #   rows that survive. Each is either an ordinary line, needing its
      #   allocation and at least one line acknowledgement in any lifecycle
      #   status (imported at apply, committed at reconciliation, then
      #   payment), or an accounting correction (TimeTracking::CorrectionCoverage),
      #   needing a disposition that still verifies against the frozen line
      #   and its exact receipt; never both. An allocation the payload doesn't
      #   name is a stray; every line acknowledgement must match its line's
      #   hours; a non-supplemental batch needs its batch acknowledgement;
      # - every receipt resolves to this company's source, items and periods.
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
        detail.merge!(import_checksums(imports), acknowledgement_reconciliation(imports, acknowledgements))
        broken = detail.select do |name, _count|
          name.end_with?("_unresolved", "_malformed", "_mismatch", "_missing", "_unreconciled", "_unallocated", "_unverified")
        end
        detail.merge("intact" => broken.values.all?(&:zero?))
      end

      def import_checksums(imports)
        tally = Hash.new(0)
        imports.find_each(batch_size: 100) do |import|
          next unless import.finalized_batch?

          tally["finalized"] += 1
          payload = import.raw_payload.is_a?(Hash) ? import.raw_payload : {}
          checksum = import.external_batch_checksum.to_s
          recomputed = TimeTracking::CanonicalPayload.checksum(payload.except("export"))
          # A malformed export block is a mismatch, never an error.
          exported = payload["export"].is_a?(Hash) ? payload["export"]["checksum"] : nil
          intact = SHA256.match?(checksum) && ActiveSupport::SecurityUtils.secure_compare(recomputed, checksum) &&
            exported == checksum && import.source_payload_hash == checksum &&
            payload["batch_id"].to_s == import.external_batch_id.to_s
          tally["mismatch"] += 1 unless intact
        end
        { "time_tracking_imports_finalized" => tally["finalized"], "time_tracking_imports_checksum_mismatch" => tally["mismatch"] }
      end

      def acknowledgement_reconciliation(imports, acknowledgements)
        applied = imports.where(status: "applied").to_a.select(&:finalized_batch?)
        frozen = applied.each_with_object({}) do |import, result|
          payload_lines(import).each { |entry_id, line_key, hours| result[[ import.id.to_s, entry_id, line_key ]] = hours }
        end
        expected = frozen.keys
        applied_ids = applied.map { |import| import.id.to_s }.to_set
        corrections = correction_coverage(imports)
        # A correction confirmed on an import not yet applied was verified
        # against that import's own payload; only applied imports' lines are
        # reconciled here.
        corrected = corrections.delete(:covered).select { |key| applied_ids.include?(key.first) }.to_set
        ordinary = expected.reject { |key| corrected.include?(key) }
        lines = TimeTrackingEntryAllocation.where(company_id: company.id, time_tracking_import_id: imports.select(:id))
          .pluck(:time_tracking_import_id, :payroll_item_id, :source_time_entry_id, :line_key, :total_hours, :regular_hours, :overtime_hours)
        allocated = lines.to_set { |line| [ line[0], line[2], line[3] ].map(&:to_s) }
        # An ordinary allocation must carry the hours its frozen payload line
        # was checksummed with, whatever its acknowledgements say.
        diverged = lines.count do |line|
          hours = frozen[[ line[0], line[2], line[3] ].map(&:to_s)]
          hours && line.last(3).map(&:to_d) != hours
        end
        line_acks = acknowledgements.where(financial_correction_link_id: nil)
        acked = line_acks.pluck(:time_tracking_import_id, :source_time_entry_id, :source_line_key).to_set { |key| key.map(&:to_s) }
        # A pre-line-contract acknowledgement names its time entry, not a
        # line, and covers that entry's lines (as it reconciles by entry).
        legacy = line_acks.where(source_line_key: nil).pluck(:time_tracking_import_id, :source_time_entry_id).to_set { |key| key.map(&:to_s) }
        expected_set = expected.to_set
        stray = lines.count { |line| applied_ids.include?(line[0].to_s) && !expected_set.include?([ line[0], line[2], line[3] ].map(&:to_s)) }
        batches = applied.reject(&:supplemental_batch?).map(&:id)
        batch_acked = AirePayrollAcknowledgement.where(time_tracking_import_id: batches).distinct.pluck(:time_tracking_import_id)
        {
          "payable_lines_expected" => expected.size,
          "payable_lines_corrected" => expected.size - ordinary.size,
          "payable_lines_unallocated" => ordinary.count { |key| !allocated.include?(key) },
          "payable_lines_unreconciled" => stray,
          "payable_lines_hours_mismatch" => diverged,
          "correction_lines_unreconciled" => (corrected - expected_set).size + allocated.count { |key| corrected.include?(key) },
          "entry_acknowledgements_missing" => ordinary.count { |key| !acked.include?(key) && !legacy.include?(key.first(2)) },
          "entry_acknowledgements_unreconciled" => unreconciled_acknowledgements(line_acks, lines),
          "batch_acknowledgements_missing" => (batches - batch_acked).size
        }.merge(corrections)
      end

      # Accounting corrections in place of ordinary lines, as
      # TimeTracking::CorrectionCoverage reads them: a disposition must still
      # verify against its frozen line, original allocation and corrective
      # item, and carry its receipt, whose payload must prove that exact
      # disposition. Only a verified disposition with a verified receipt
      # covers its line; any other fails, and so does a verification that
      # raises.
      def correction_coverage(imports)
        covered = Set.new
        tally = Hash.new(0)
        ids = TimeTrackingCorrectionDisposition.where(company_id: company.id, time_tracking_import_id: imports.select(:id))
          .distinct.pluck(:time_tracking_import_id)
        imports.where(id: ids).find_each(batch_size: 100) do |import|
          TimeTracking::CorrectionCoverage.new(import).disposition_states.each do |state|
            row = state[:record]
            tally["dispositions"] += 1
            outcome = correction_outcome(row, state[:verification_error])
            next tally[outcome] += 1 unless outcome == "verified"

            covered << [ row.time_tracking_import_id, row.source_time_entry_id, row.line_key ].map(&:to_s)
          end
        rescue StandardError
          tally["correction_dispositions_unverified"] += 1
        end
        {
          covered: covered,
          "correction_dispositions" => tally["dispositions"],
          "correction_dispositions_unverified" => tally["correction_dispositions_unverified"],
          "correction_receipts_missing" => tally["correction_receipts_missing"],
          "correction_receipts_unverified" => tally["correction_receipts_unverified"]
        }
      end

      def correction_outcome(row, verification_error)
        return "correction_dispositions_unverified" if verification_error

        receipt = row.time_tracking_correction_receipt
        return "correction_receipts_missing" unless receipt

        # The model checks a payload's fields only when it is an object, so
        # anything else (an array, an empty object) never proves a correction.
        return "correction_receipts_unverified" unless receipt.payload.is_a?(Hash) && receipt.payload.present?

        receipt.valid? ? "verified" : "correction_receipts_unverified"
      rescue StandardError
        "correction_dispositions_unverified"
      end

      # [time entry ID, line key, [total, regular, overtime hours]] for every
      # adjustment line the stored batch payload pays (hours read as
      # TimeTracking::CorrectionCoverage reads them).
      def payload_lines(import)
        payload = import.raw_payload.is_a?(Hash) ? import.raw_payload : {}
        Array(payload["employees"]).flat_map { |employee| employee.is_a?(Hash) ? Array(employee["adjustments"]) : [] }
          .select { |line| line.is_a?(Hash) }.map do |line|
            hours = %w[total_hours regular_hours overtime_hours].map { |key| decimal(line[key]) }
            [ line["source_time_entry_id"].to_s, line["line_key"].to_s, hours ]
          end
      end

      # Rounded to cents, as TimeTracking::EntryAllocationRecorder stores the
      # allocation it records from the same line.
      def decimal(value)
        BigDecimal(value.to_s.presence || "0").round(2)
      rescue ArgumentError
        nil
      end

      # A line acknowledgement must match its payable line: the item, time
      # entry and line, and (on the line contract) the line's hours.
      def unreconciled_acknowledgements(line_acks, lines)
        by_line = lines.index_by { |line| line.first(4).map(&:to_s) }
        by_entry = lines.group_by { |line| line.first(3).map(&:to_s) }
        count = 0
        line_acks.find_each(batch_size: BATCH) do |ack|
          if ack.contract_version.nil?
            count += 1 unless by_entry.key?([ ack.time_tracking_import_id, ack.payroll_item_id, ack.source_time_entry_id ].map(&:to_s))
          else
            line = by_line[[ ack.time_tracking_import_id, ack.payroll_item_id, ack.source_time_entry_id, ack.source_line_key ].map(&:to_s)]
            hours = [ ack.total_hours, ack.regular_hours, ack.overtime_hours ].map { |value| value&.to_d }
            count += 1 if line.nil? || hours != line.last(3).map(&:to_d)
          end
        end
        count
      end

      # The snapshot's conversion links, items and mappings must resolve, and a
      # finished conversion must still reconcile with the native records it
      # wrote (Conversion::Reconciliation): every source record has an
      # outcome, every converted item's native target exists, nothing
      # converted has changed since. A conversion still running or failed is
      # incomplete, so not intact. A conversion a newer snapshot superseded is
      # reported, not required.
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
        detail["conversion_reconciliation"] = conversion_reconciliation(snapshot, runs.first)
        recorded = SNAPSHOT_AUDIT_ACTIONS.all? { |action| detail["audit_log_entries"].key?(action) } &&
          (snapshot.status != "verified" || detail["audit_log_entries"].key?("external_workforce_history#snapshot_verified")) &&
          completion_audit_matches?(snapshot, originals.count)
        broken = detail.select { |name, _value| name.end_with?("_unresolved", "_mismatch", "_foreign_employee") }.values
        detail.merge("snapshot_audit_recorded" => recorded,
          "intact" => recorded && broken.all?(&:zero?) && detail["conversion_reconciliation"].fetch("intact"))
      end

      # The completion audit entry must record the inventory that was
      # verified: the snapshot's bundle checksum and stored record count.
      def completion_audit_matches?(snapshot, record_total)
        completed = AuditLog.where(company_id: company.id, record_type: "ExternalWorkforceSnapshot", record_id: snapshot.id,
          action: "external_workforce_history#snapshot_completed").order(:id).last
        metadata = completed&.metadata
        metadata.is_a?(Hash) && metadata["bundle_sha256"] == snapshot.bundle_sha256 && strict_count(metadata["record_total"]) == record_total
      end

      # A whole number, or a string of digits only; anything else (a suffix,
      # an object, an array, a boolean, nil) is no count at all.
      def strict_count(value)
        return value if value.is_a?(Integer)

        value.is_a?(String) && value.match?(/\A\d+\z/) ? Integer(value, 10) : nil
      end

      def conversion_reconciliation(snapshot, run)
        return { "status" => "not_converted", "intact" => true } unless run
        return { "status" => run.status, "intact" => true } if run.status == "superseded"
        return { "status" => run.status, "intact" => false } unless run.finished?

        report = ExternalWorkforceHistory::Conversion::Reconciliation.new.report(company: company, snapshot_id: snapshot.id)
        entities = report[:entities].to_h { |row| [ row[:entity], row[:unexplained_difference] ] }.select { |_name, count| count.positive? }
        {
          "status" => run.status,
          "native_targets_missing" => report[:entities].sum { |row| row[:converted] + row[:skipped_existing] - row[:native_targets_present] },
          "entities_with_differences" => entities.sort.to_h,
          "unexplained_difference_total" => report[:unexplained_difference_total],
          "intact" => report[:reconciled] == true
        }
      end
    end
  end
end
