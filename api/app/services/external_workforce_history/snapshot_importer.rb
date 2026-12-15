# frozen_string_literal: true

module ExternalWorkforceHistory
  # Ingests a v1 bundle into a snapshot, one chunk per transaction, so an
  # interrupted import keeps every committed chunk and a retry with the same
  # bundle resumes: identical records are skipped, different bytes for the
  # same record fail closed, and the original evidence is never overwritten.
  class SnapshotImporter
    def initialize(identity_mapper: IdentityMapper.new)
      @identity_mapper = identity_mapper
    end

    # Reads and checks the whole bundle without writing anything.
    def preview(company:, reader:)
      manifest = Contract.validate_manifest!(reader.manifest)
      build_preview(company, manifest, scan(manifest, reader))
    end

    # Reads every chunk once: record checksums for the bundle checksum, and one
    # digest per chunk so the import can notice a file changing on disk later.
    def scan(manifest, reader)
      triples = []
      counts = Hash.new(0)
      seen = {}
      chunk_digests = []
      manifest.chunks.each_with_index do |declared, index|
        records = Contract.validate_chunk!(reader.chunk(declared["path"]), manifest, index)
        chunk_digests << Contract.chunk_digest(records)
        records.each do |record|
          if (previous = seen[record.key])
            next if previous == record.payload_sha256

            raise duplicate_conflict(record, previous)
          end
          seen[record.key] = record.payload_sha256
          triples << [ record.record_type, record.source_id, record.payload_sha256 ]
          counts[record.record_type] += 1
        end
      end
      { triples: triples, counts: counts, chunk_digests: chunk_digests }
    end

    def build_preview(company, manifest, scanned)
      triples = scanned.fetch(:triples)
      counts = scanned.fetch(:counts)
      computed = Contract.bundle_sha256(triples)
      existing = ExternalWorkforceSnapshot.find_by(company_id: company.id, source_system: manifest.source_system,
        snapshot_key: manifest.snapshot_key)

      {
        apply: false,
        snapshot_key: manifest.snapshot_key,
        source_system: manifest.source_system,
        manifest_sha256: manifest.sha256,
        record_total: triples.size,
        record_counts: counts.sort.to_h,
        bundle_sha256: { declared: manifest.bundle_sha256, computed: computed },
        bundle_matches: computed == manifest.bundle_sha256 && counts.sort.to_h == manifest.record_counts &&
          triples.size == manifest.record_total,
        existing_snapshot: existing && {
          id: existing.id, status: existing.status, attempt_count: existing.attempt_count,
          same_manifest: existing.manifest_sha256 == manifest.sha256,
          stored_record_count: existing.records.count
        }
      }
    end

    # Starts a snapshot or resumes one with the identical manifest.
    def begin!(company:, manifest:, authorize:)
      manifest = Contract.validate_manifest!(manifest) if manifest.is_a?(Hash)

      Gate.with_locked_company(company, authorize: authorize) do |locked_company, actor|
        snapshot = ExternalWorkforceSnapshot.lock.find_by(company_id: locked_company.id,
          source_system: manifest.source_system, snapshot_key: manifest.snapshot_key)
        now = Time.current

        if snapshot
          unless ActiveSupport::SecurityUtils.secure_compare(snapshot.manifest_sha256, manifest.sha256)
            raise Error.new("manifest_conflict",
              "Snapshot #{manifest.snapshot_key} was started with a different manifest. Use a new snapshot key for a new export.",
              status: :conflict, details: { snapshot_id: snapshot.id, recorded_manifest_sha256: snapshot.manifest_sha256,
                                            offered_manifest_sha256: manifest.sha256 })
          end
          next [ snapshot, :already_finished ] if snapshot.finished?

          snapshot.update!(status: "in_progress", attempt_count: snapshot.attempt_count + 1, last_attempt_at: now)
          audit!(actor, locked_company, snapshot, "external_workforce_history#snapshot_resumed",
            attempt_count: snapshot.attempt_count)
          next [ snapshot, :resumed ]
        end

        snapshot = ExternalWorkforceSnapshot.create!(
          company: locked_company, source_system: manifest.source_system, snapshot_key: manifest.snapshot_key,
          contract_version: Contract::VERSION, bundle_sha256: manifest.bundle_sha256,
          manifest_canonical: manifest.canonical, manifest_sha256: manifest.sha256,
          expected_record_count: manifest.record_total, status: "in_progress", attempt_count: 1,
          started_by_user: actor, last_attempt_at: now
        )
        audit!(actor, locked_company, snapshot, "external_workforce_history#snapshot_started",
          record_total: manifest.record_total, bundle_sha256: manifest.bundle_sha256)
        [ snapshot, :started ]
      end
    end

    # Adds one chunk's records. A record already stored with the same bytes is
    # kept as is; different bytes for the same type and source ID stop the
    # import and mark the snapshot failed.
    #
    # expected_digest (the chunk's digest from the verified preview) is checked
    # before any record is stored, so a chunk file that changed on disk after
    # the preview is refused whole.
    def ingest_chunk!(company:, snapshot:, records:, authorize:, expected_digest: nil)
      verify_chunk_digest!(records, expected_digest)
      records = dedupe!(records)
      result = Gate.with_locked_company(company, authorize: authorize) do |locked_company, _actor|
        locked = ExternalWorkforceSnapshot.lock.find_by!(id: snapshot.id, company_id: locked_company.id)
        unless locked.status == "in_progress"
          raise Error.new("snapshot_not_in_progress", "Snapshot #{locked.snapshot_key} is #{locked.status}; it cannot take more records.",
            status: :conflict)
        end

        existing = existing_checksums(locked, records)
        conflicts = records.select { |record| existing.key?(record.key) && existing[record.key] != record.payload_sha256 }
        if conflicts.any?
          raise Error.new("payload_conflict",
            "#{conflicts.size} source record(s) already in this snapshot have different bytes. The original evidence was kept.",
            status: :conflict, details: { conflicts: conflicts.first(20).map do |record|
              { record_type: record.record_type, source_id: record.source_id,
                stored_payload_sha256: existing[record.key], offered_payload_sha256: record.payload_sha256 }
            end })
        end

        fresh = records.reject { |record| existing.key?(record.key) }
        if fresh.any?
          now = Time.current
          ExternalWorkforceSnapshotRecord.insert_all!(fresh.map do |record|
            { company_id: locked_company.id, snapshot_id: locked.id, source_system: locked.source_system,
              record_type: record.record_type, source_id: record.source_id, canonical_payload: record.canonical_payload,
              payload_sha256: record.payload_sha256, payload_bytesize: record.bytesize, chunk_index: record.chunk_index,
              created_at: now }
          end)
        end
        { inserted: fresh.size, already_present: records.size - fresh.size }
      end
      result
    rescue Error => error
      mark_failed!(company: company, snapshot: snapshot, code: error.code, detail: error.message, authorize: authorize) if
        error.code == "payload_conflict"
      raise
    end

    # Completes the snapshot when the stored inventory matches the manifest
    # exactly, then proposes identity mappings for workers not yet mapped.
    def finalize!(company:, snapshot:, authorize:)
      mismatch = nil
      result = Gate.with_locked_company(company, authorize: authorize) do |locked_company, actor|
        locked = ExternalWorkforceSnapshot.lock.find_by!(id: snapshot.id, company_id: locked_company.id)
        next { snapshot: locked, proposed_mappings: 0 } if locked.finished?
        unless locked.status == "in_progress"
          raise Error.new("snapshot_not_in_progress", "Snapshot #{locked.snapshot_key} is #{locked.status}.", status: :conflict)
        end

        inventory = Inventory.for(locked)
        manifest = locked.manifest
        expected_counts = manifest.fetch("record_counts").select { |_type, count| count.positive? }.sort.to_h
        if inventory[:record_total] != locked.expected_record_count || inventory[:record_counts] != expected_counts ||
            inventory[:bundle_sha256] != locked.bundle_sha256
          mismatch = { expected_record_total: locked.expected_record_count, stored_record_total: inventory[:record_total],
                       expected_record_counts: expected_counts, stored_record_counts: inventory[:record_counts],
                       expected_bundle_sha256: locked.bundle_sha256, stored_bundle_sha256: inventory[:bundle_sha256] }
          next nil
        end

        locked.update!(status: "completed", completed_at: Time.current)
        proposed = @identity_mapper.propose_for_snapshot!(company: locked_company, snapshot: locked, actor: actor)
        audit!(actor, locked_company, locked, "external_workforce_history#snapshot_completed",
          record_total: inventory[:record_total], bundle_sha256: inventory[:bundle_sha256], proposed_mappings: proposed)
        { snapshot: locked, proposed_mappings: proposed }
      end
      return result unless mismatch

      detail = "The stored records do not match the manifest (#{mismatch[:stored_record_total]} of #{mismatch[:expected_record_total]} records)."
      mark_failed!(company: company, snapshot: snapshot, code: "inventory_mismatch", detail: detail, authorize: authorize)
      raise Error.new("inventory_mismatch", "#{detail} Retry the import with the complete bundle.", status: :conflict,
        details: mismatch)
    end

    # Runs a whole bundle: begin or resume, every chunk, then completion. The
    # whole bundle is checked first, so a bad checksum, duplicate or secret
    # field never leaves a snapshot or evidence rows behind. Any interruption
    # after the snapshot starts marks it failed for a later retry.
    def import!(company:, reader:, authorize:)
      manifest = Contract.validate_manifest!(reader.manifest)
      scanned = scan(manifest, reader)
      check_bundle!(build_preview(company, manifest, scanned))
      snapshot, state = begin!(company: company, manifest: manifest, authorize: authorize)
      return summary(snapshot, state, inserted: 0, already_present: 0, proposed_mappings: 0) if state == :already_finished

      inserted = 0
      already_present = 0
      begin
        manifest.chunks.each_with_index do |declared, index|
          records = Contract.validate_chunk!(reader.chunk(declared["path"]), manifest, index)
          counts = ingest_chunk!(company: company, snapshot: snapshot, records: records, authorize: authorize,
            expected_digest: scanned.fetch(:chunk_digests)[index])
          inserted += counts[:inserted]
          already_present += counts[:already_present]
        end
        finished = finalize!(company: company, snapshot: snapshot, authorize: authorize)
      rescue StandardError => error
        code = error.is_a?(Error) ? error.code : "interrupted"
        unless code.in?(%w[payload_conflict inventory_mismatch])
          # Only our own messages are kept; a database or network error's text
          # goes to the log, never to the operator's screen.
          detail = if error.is_a?(Error) then error.message.to_s.truncate(500)
          else
            Rails.logger.error("[ExternalWorkforceHistory] snapshot #{snapshot.id} import failed: #{error.class}: #{error.message.to_s.truncate(500)}")
            "The import stopped before it finished (#{error.class.name.demodulize}). Run the same import again to resume."
          end
          mark_failed!(company: company, snapshot: snapshot, code: code, detail: detail, authorize: authorize)
        end
        raise
      rescue Interrupt
        # Ctrl-C is not a StandardError; the committed chunks stay and a retry resumes.
        mark_failed!(company: company, snapshot: snapshot, code: "interrupted", detail: "The import was interrupted.",
          authorize: authorize)
        raise
      end

      summary(finished[:snapshot], state, inserted: inserted, already_present: already_present,
        proposed_mappings: finished[:proposed_mappings])
    end

    def mark_failed!(company:, snapshot:, code:, detail:, authorize:)
      Gate.with_locked_company(company, authorize: authorize) do |locked_company, actor|
        locked = ExternalWorkforceSnapshot.lock.find_by(id: snapshot.id, company_id: locked_company.id)
        next unless locked&.status == "in_progress"

        failure_code = code.to_s.match?(/\A[a-z][a-z0-9_]{1,63}\z/) ? code.to_s : "interrupted"
        locked.update!(status: "failed", failed_at: Time.current, failure_code: failure_code, failure_detail: detail.to_s.truncate(2000))
        audit!(actor, locked_company, locked, "external_workforce_history#snapshot_failed", failure_code: failure_code)
      end
    rescue StandardError => error
      # The original failure is what the operator needs; this only adds status.
      Rails.logger.warn("[ExternalWorkforceHistory] could not mark snapshot #{snapshot.id} failed: #{error.class}")
    end

    private

    def verify_chunk_digest!(records, expected_digest)
      return if expected_digest.nil?

      actual = Contract.chunk_digest(records)
      return if ActiveSupport::SecurityUtils.secure_compare(actual, expected_digest)

      chunk_index = records.first&.chunk_index
      raise Error.new("chunk_changed",
        "A chunk file changed after the bundle was checked#{chunk_index ? " (chunk #{chunk_index})" : ''}. None of its records were stored. " \
        "Restore the original bundle and run the same import again.",
        status: :conflict, details: { chunk_index: chunk_index, expected_chunk_sha256: expected_digest, offered_chunk_sha256: actual })
    end

    def check_bundle!(preview)
      return if preview[:bundle_matches]

      raise Error.new("bundle_mismatch",
        "The bundle's records do not match its manifest (counts or bundle_sha256). Nothing was imported.",
        status: :unprocessable_content,
        details: { bundle_sha256: preview[:bundle_sha256], record_total: preview[:record_total],
                   record_counts: preview[:record_counts] })
    end

    def dedupe!(records)
      by_key = {}
      records.each do |record|
        if (previous = by_key[record.key])
          raise duplicate_conflict(record, previous.payload_sha256) unless previous.payload_sha256 == record.payload_sha256

          next
        end
        by_key[record.key] = record
      end
      by_key.values
    end

    # The same (record_type, source_id) twice in one bundle with different
    # bytes: both checksums are reported, like a conflict with stored evidence.
    def duplicate_conflict(record, first_payload_sha256)
      Error.new("payload_conflict", "#{record.record_type} #{record.source_id} appears twice in the bundle with different bytes.",
        status: :conflict,
        details: { conflicts: [ { record_type: record.record_type, source_id: record.source_id,
                                  stored_payload_sha256: first_payload_sha256, offered_payload_sha256: record.payload_sha256 } ] })
    end

    def existing_checksums(snapshot, records)
      records.group_by(&:record_type).each_with_object({}) do |(type, typed), found|
        ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id, company_id: snapshot.company_id, record_type: type,
          source_id: typed.map(&:source_id)).pluck(:source_id, :payload_sha256).each do |source_id, sha|
          found[[ type, source_id ]] = sha
        end
      end
    end

    def summary(snapshot, state, inserted:, already_present:, proposed_mappings:)
      { apply: true, snapshot_id: snapshot.id, snapshot_key: snapshot.snapshot_key, status: snapshot.status, state: state,
        attempt_count: snapshot.attempt_count, inserted: inserted, already_present: already_present,
        stored_record_count: snapshot.records.count, bundle_sha256: snapshot.bundle_sha256,
        proposed_mappings: proposed_mappings }
    end

    def audit!(actor, company, snapshot, action, **metadata)
      AuditLog.record!(
        user: actor, organization_id: company.organization_id, company_id: company.id, action: action,
        record_type: "ExternalWorkforceSnapshot", record_id: snapshot.id, event_category: "configuration",
        metadata: { snapshot_key: snapshot.snapshot_key, source_system: snapshot.source_system, status: snapshot.status }.merge(metadata)
      )
    end
  end
end
