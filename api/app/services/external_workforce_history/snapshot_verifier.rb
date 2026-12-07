# frozen_string_literal: true

module ExternalWorkforceHistory
  # Re-reads every stored record's bytes, recomputes its SHA-256 and canonical
  # form, and recomputes the bundle checksum and counts against the manifest.
  # check never writes; verify! also marks a clean, completed snapshot verified.
  class SnapshotVerifier
    BATCH = 500
    MAX_FAILURES = 50

    def check(snapshot)
      failures = []
      triples = []
      counts = Hash.new(0)
      scope = ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id, company_id: snapshot.company_id)
      scope.find_each(batch_size: BATCH) do |record|
        triples << [ record.record_type, record.source_id, record.computed_sha256 ]
        counts[record.record_type] += 1
        problem = record_problem(record)
        failures << { record_id: record.id, record_type: record.record_type, source_id: record.source_id, problem: problem } if
          problem && failures.size < MAX_FAILURES
      end

      manifest = snapshot.manifest
      expected_counts = manifest.fetch("record_counts").select { |_type, count| count.positive? }.sort.to_h
      computed_bundle = Contract.bundle_sha256(triples)
      manifest_ok = Contract.sha256(snapshot.manifest_canonical) == snapshot.manifest_sha256
      bundle_ok = computed_bundle == snapshot.bundle_sha256
      counts_ok = counts.sort.to_h == expected_counts && triples.size == snapshot.expected_record_count

      {
        snapshot_id: snapshot.id,
        snapshot_key: snapshot.snapshot_key,
        verified: failures.empty? && manifest_ok && bundle_ok && counts_ok,
        record_total: triples.size,
        expected_record_total: snapshot.expected_record_count,
        record_counts: counts.sort.to_h,
        expected_record_counts: expected_counts,
        manifest_sha256_matches: manifest_ok,
        bundle_sha256: { recorded: snapshot.bundle_sha256, computed: computed_bundle },
        record_failures: failures,
        checked_at: Time.current.iso8601
      }
    end

    # The full record scan runs before the company lock is taken, so a large
    # snapshot never holds the organization and company locks while hashing.
    # The lock is then held only to confirm the snapshot is unchanged since the
    # scan and to flip its status.
    def verify!(company:, snapshot_id:, authorize:)
      snapshot = find_finished!(company, snapshot_id)
      result = check(snapshot)
      Gate.with_locked_company(company, authorize: authorize) do |locked_company, actor|
        locked = ExternalWorkforceSnapshot.lock.find_by(id: snapshot_id, company_id: locked_company.id)
        raise Error.new("snapshot_not_found", "Snapshot not found.", status: :not_found) unless locked
        unless locked.finished?
          raise Error.new("snapshot_not_complete", "Only a completed snapshot can be verified.", status: :conflict)
        end

        # Records are immutable once the snapshot is finished, so only the
        # count can differ from the scan; compare it under the lock.
        stored = ExternalWorkforceSnapshotRecord.where(snapshot_id: locked.id, company_id: locked_company.id).count
        if result[:verified] && stored != result[:record_total]
          raise Error.new("snapshot_changed", "The snapshot changed while it was being verified. Run verification again.",
            status: :conflict)
        end

        locked.update!(status: "verified", verified_at: Time.current, verified_by_user: actor) if result[:verified]
        AuditLog.record!(
          user: actor, organization_id: locked_company.organization_id, company_id: locked_company.id,
          action: "external_workforce_history#snapshot_#{result[:verified] ? 'verified' : 'verification_failed'}",
          record_type: "ExternalWorkforceSnapshot", record_id: locked.id, event_category: "configuration",
          metadata: { snapshot_key: locked.snapshot_key, record_total: result[:record_total],
                      bundle_sha256: result[:bundle_sha256], record_failure_count: result[:record_failures].size }
        )
        result.merge(status: locked.status)
      end
    end

    def verify_record(record)
      {
        record_id: record.id,
        record_type: record.record_type,
        source_id: record.source_id,
        payload_sha256: record.payload_sha256,
        computed_sha256: record.computed_sha256,
        payload_bytesize: record.payload_bytesize,
        verified: record_problem(record).nil?
      }
    end

    private

    def find_finished!(company, snapshot_id)
      snapshot = ExternalWorkforceSnapshot.find_by(id: snapshot_id.to_s[/\A[1-9]\d*\z/], company_id: company.id)
      raise Error.new("snapshot_not_found", "Snapshot not found.", status: :not_found) unless snapshot
      raise Error.new("snapshot_not_complete", "Only a completed snapshot can be verified.", status: :conflict) unless snapshot.finished?

      snapshot
    end

    def record_problem(record)
      return "checksum_mismatch" unless record.checksum_verified?
      return "not_canonical" unless Contract.canonical_json(record.payload) == record.canonical_payload

      nil
    rescue JSON::ParserError, Error
      "not_canonical"
    end
  end
end
