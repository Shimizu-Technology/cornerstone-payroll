# frozen_string_literal: true

module Timekeeping
  module StaffTimeHistory
    # Stages one Tax export: start! records its manifest, apply_chunk! applies
    # one checksummed chunk at a time in its own transaction.
    #
    # Safe to interrupt and retry. A chunk either commits whole or not at all;
    # the import's next_chunk cursor says where to resume; a chunk already
    # applied with the same checksum is acknowledged without writing; an entry
    # revision, export snapshot or reference already staged is never added
    # twice. A changed revision of an entry adds a row beside the earlier one,
    # which is kept. A change to locked or protected-export time without an
    # authorized correction is held for a decision.
    class Importer
      Result = Data.define(:import, :applied, :completed)

      def initialize(company:, actor:, authorize: nil)
        @company = company
        @actor = actor
        @authorize = authorize
      end

      # Returns the import for this export, creating it the first time. The
      # same manifest again returns the same import, so a retried start is safe.
      def start!(manifest:)
        StaffTimeHistory.require_available!(company)
        manifest = validate_manifest!(manifest)
        manifest_checksum = StaffTimeHistory.checksum(manifest)

        StaffTimeHistory.with_history_locks(company, authorize: authorize) do |locked_company, latest|
          existing = TimekeepingHistoryImport.find_by(company_id: locked_company.id, source_instance: SOURCE, export_id: manifest["export_id"])
          if existing
            next existing if existing.manifest_checksum == manifest_checksum

            raise ConflictError.new("export_changed",
              "Payroll already has export #{manifest['export_id']} with different contents. Ask Tax for a new export instead of changing this one.")
          end
          if latest&.in_progress?
            raise ConflictError.new("import_in_progress",
              "Export #{latest.export_id} hasn't finished importing. Resume it, or stop it before starting another.",
              details: { import_id: latest.id, export_id: latest.export_id })
          end

          TimekeepingHistoryImport.create!(
            company: locked_company, source_instance: SOURCE, export_id: manifest["export_id"], manifest: manifest,
            manifest_checksum: manifest_checksum, range_start: Date.iso8601(manifest.dig("range", "start")),
            range_end: Date.iso8601(manifest.dig("range", "end")), chunk_count: manifest["chunk_count"], started_by_user: actor
          )
        end
      end

      # Ends an unfinished import so a new export can start (for example when
      # Tax has to regenerate a damaged export). Chunks it applied stay staged.
      def stop!(import_id:, reason:)
        StaffTimeHistory.require_available!(company)
        reason = reason.to_s.strip
        raise ValidationError.new("reason_required", "Say why, in a few words.") if reason.empty?
        raise ValidationError.new("reason_too_long", "Keep the reason under 500 characters.") if reason.length > 500

        StaffTimeHistory.with_history_locks(company, authorize: authorize) do |_locked_company, latest|
          raise ConflictError.new("import_not_in_progress", "Only an unfinished import can be stopped.") unless latest&.id == import_id.to_i && latest.in_progress?

          latest.update!(status: "stopped", stopped_at: Time.current, stopped_by_user: actor, stop_reason: reason)
          latest
        end
      end

      def apply_chunk!(import_id:, index:, chunk:)
        StaffTimeHistory.require_available!(company)
        index = Integer(index, exception: false)
        raise ValidationError.new("invalid_chunk", "Chunk number is missing.") if index.nil? || index.negative?

        chunk = validate_chunk!(chunk)
        chunk_checksum = StaffTimeHistory.checksum(chunk)
        begin
          StaffTimeHistory.with_history_locks(company, authorize: authorize) do |locked_company, latest|
            import = TimekeepingHistoryImport.find_by(id: import_id, company_id: locked_company.id)
            raise ValidationError.new("import_not_found", "That import wasn't found.") unless import

            # Only the latest import can be in progress, and its row is locked.
            import = latest if latest&.id == import.id
            next acknowledge!(import, index, chunk_checksum) if import.chunk_applied?(index)

            check_chunk!(import, index, chunk, chunk_checksum)
            apply!(locked_company, import, index, chunk, chunk_checksum)
          end
        rescue ConflictError, ValidationError, PracticeChoices::NotPracticeCompany, ModuleSwitch::Off
          raise
        rescue StandardError => error
          record_failure!(import_id, error)
          raise
        end
      end

      private

      attr_reader :company, :actor, :authorize

      def acknowledge!(import, index, chunk_checksum)
        return Result.new(import: import, applied: false, completed: import.completed?) if import.applied_chunks[index.to_s] == chunk_checksum

        raise ConflictError.new("chunk_changed",
          "Chunk #{index + 1} was already imported with different contents. Nothing was changed.")
      end

      def check_chunk!(import, index, chunk, chunk_checksum)
        raise ConflictError.new("import_completed", "This import has already finished.") if import.completed?
        raise ConflictError.new("import_stopped", "This import was stopped. Start the export again under a new export id.") unless import.in_progress?
        unless index == import.next_chunk
          raise ConflictError.new("chunk_out_of_order",
            "Chunk #{index + 1} can't be imported yet. Resume from chunk #{import.next_chunk + 1}.",
            details: { next_chunk: import.next_chunk })
        end
        raise ValidationError.new("chunk_not_in_export", "That chunk doesn't belong to this export.") unless chunk["export_id"] == import.export_id && chunk["index"] == index
        return if import.chunk_checksum(index) == chunk_checksum

        raise ValidationError.new("chunk_checksum_mismatch",
          "Chunk #{index + 1} doesn't match the export's checksum. It may be damaged or from another export. Nothing was changed.")
      end

      def apply!(locked_company, import, index, chunk, chunk_checksum)
        now = Time.current
        writer = ChunkWriter.new(company: locked_company, import: import, chunk_index: index,
                                 users: users_by_id(import), now: now)
        # Exports first, so an export in this chunk protects the entries it covers.
        Array(chunk["exports"]).each { |row| writer.export!(row) }
        Array(chunk["entries"]).each { |row| writer.entry!(row) }
        Array(chunk["practice_references"]).each { |row| writer.reference!(row) }

        next_chunk = import.next_chunk + 1
        completed = next_chunk == import.chunk_count
        import.update!(
          next_chunk: next_chunk,
          applied_chunks: import.applied_chunks.merge(index.to_s => chunk_checksum),
          counts: merge_counts(import.counts, writer.counts),
          last_error_code: nil, last_error_message: nil
        )
        if completed
          reconciliation = Reconciliation.new(company: locked_company).refresh!(import: import)
          import.update!(status: "completed", completed_at: now, reconciliation: reconciliation)
        end
        Result.new(import: import, applied: true, completed: completed)
      end

      def merge_counts(current, delta)
        current.merge(delta) do |_key, old, new|
          old.is_a?(Hash) ? merge_counts(old, new) : old.to_i + new.to_i
        end
      end

      def users_by_id(import)
        Array(import.manifest["users"]).index_by { |user| user["id"] }
      end

      # Records a failed attempt on the import, outside the rolled-back chunk.
      def record_failure!(import_id, error)
        TimekeepingHistoryImport.where(id: import_id, company_id: company.id, status: "in_progress").update_all(
          [ "failed_attempts = failed_attempts + 1, last_error_code = ?, last_error_message = ?, last_failed_at = ?, updated_at = ?",
            "unexpected", "The chunk stopped before it finished. Nothing from it was saved. Resume to try it again.", Time.current, Time.current ]
        )
        Rails.logger.error("[StaffTimeHistory] chunk for import #{import_id} failed: #{error.class}: #{error.message}")
      rescue StandardError
        nil
      end

      def validate_manifest!(raw)
        manifest = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
        manifest = manifest.deep_stringify_keys if manifest.is_a?(Hash)
        invalid = ->(detail) { raise ValidationError.new("invalid_manifest", "This file isn't a Tax staff time history export (#{detail}).") }
        invalid.call("not an export") unless manifest.is_a?(Hash)
        invalid.call("schema version") unless manifest["schema_version"].to_s.start_with?(SCHEMA_MAJOR)
        invalid.call("source") unless manifest["source"] == SOURCE
        invalid.call("export id") unless manifest["export_id"].is_a?(String) && manifest["export_id"].match?(EXPORT_ID)
        invalid.call("date range") unless iso_date?(manifest.dig("range", "start")) && iso_date?(manifest.dig("range", "end")) &&
          manifest.dig("range", "end") >= manifest.dig("range", "start")
        count = manifest["chunk_count"]
        invalid.call("chunk count") unless count.is_a?(Integer) && count.between?(1, 10_000)
        sums = manifest["chunk_checksums"]
        invalid.call("chunk checksums") unless sums.is_a?(Array) && sums.length == count && sums.all? { |sum| sum.is_a?(String) && sum.match?(CHECKSUM) }
        expected = manifest["expected"]
        invalid.call("expected counts") unless expected.is_a?(Hash) && EXPECTED_KEYS.all? { |key| expected[key].is_a?(Integer) && expected[key] >= 0 }
        invalid.call("users") unless manifest["users"].nil? ||
          (manifest["users"].is_a?(Array) && manifest["users"].all? { |user| user.is_a?(Hash) && user["id"].is_a?(Integer) })
        manifest
      end

      def validate_chunk!(raw)
        chunk = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
        chunk = chunk.deep_stringify_keys if chunk.is_a?(Hash)
        raise ValidationError.new("invalid_chunk", "This chunk isn't part of a Tax staff time history export.") unless chunk.is_a?(Hash)

        { "entries" => MAX_CHUNK_ENTRIES, "exports" => MAX_CHUNK_EXPORTS, "practice_references" => MAX_CHUNK_REFERENCES }.each do |key, limit|
          rows = chunk[key] || []
          raise ValidationError.new("invalid_chunk", "The chunk's #{key.tr('_', ' ')} aren't a list.") unless rows.is_a?(Array)
          raise ValidationError.new("chunk_too_large", "A chunk can hold at most #{limit} #{key.tr('_', ' ')}.") if rows.length > limit
        end
        chunk
      end

      def iso_date?(value)
        value.is_a?(String) && Date.iso8601(value)
      rescue Date::Error
        false
      end
    end
  end
end
