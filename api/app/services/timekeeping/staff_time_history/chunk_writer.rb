# frozen_string_literal: true

module Timekeeping
  module StaffTimeHistory
    # Writes one chunk's rows inside Importer's transaction and locks, and
    # counts what arrived for the manifest comparison. Each write is a no-op
    # when the same evidence is already staged.
    class ChunkWriter
      attr_reader :counts

      def initialize(company:, import:, chunk_index:, users:, now:)
        @company = company
        @import = import
        @chunk_index = chunk_index
        @users = users
        @now = now
        @counts = Hash.new(0).merge("by_approval_status" => Hash.new(0))
      end

      def entry!(row)
        entry = normalize_entry(row)
        tally_entry(entry)

        existing = TimekeepingHistoryEntryRevision.where(company_id: company.id, source_instance: SOURCE, source_entry_id: entry[:source_entry_id])
                                                  .order(source_revision: :desc, id: :desc).to_a
        same = existing.find { |revision| revision.source_revision == entry[:source_revision] }
        if same
          return counts["unchanged_revisions"] += 1 if same.payload_checksum == entry[:payload_checksum]

          counts["conflicting_revisions"] += 1
          return item!("revision_conflict", "entry:#{entry[:source_entry_id]}:rev:#{entry[:source_revision]}", entry[:source_entry_id],
                       "revision" => entry[:source_revision], "staged_checksum" => same.payload_checksum,
                       "received_checksum" => entry[:payload_checksum])
        end

        prior = existing.find { |revision| revision.acceptance == "accepted" }
        acceptance = "accepted"
        if prior.nil?
          counts["new_entries"] += 1
        elsif entry[:source_revision] < prior.source_revision
          counts["earlier_revisions"] += 1
        elsif protected?(prior) && !authorized_correction?(entry[:correction])
          acceptance = "held"
          counts["held_corrections"] += 1
        else
          counts[protected?(prior) ? "authorized_corrections" : "revisions"] += 1
        end

        revision = TimekeepingHistoryEntryRevision.create!(entry.merge(company_id: company.id, import_id: import.id, chunk_index: chunk_index,
                                                                       source_instance: SOURCE, acceptance: acceptance, created_at: now))
        return unless acceptance == "held"

        item!("unauthorized_correction", "entry:#{entry[:source_entry_id]}:rev:#{entry[:source_revision]}", entry[:source_entry_id],
              "revision_id" => revision.id, "revision" => revision.source_revision, "prior_revision_id" => prior.id,
              "prior_revision" => prior.source_revision, "prior_minutes" => prior.recorded_minutes, "minutes" => revision.recorded_minutes,
              "reason" => prior.locked_at ? "locked" : "exported")
      end

      def export!(row)
        raise_invalid!("export") unless row.is_a?(Hash) && row["public_id"].is_a?(String) && row["public_id"].present? &&
          row["checksum"].is_a?(String) && row["checksum"].present? && iso_date?(row["start_date"]) && iso_date?(row["end_date"]) &&
          time?(row["generated_at"]) && row["export_type"].is_a?(String) && row["state"].is_a?(String)
        counts["exports"] += 1
        snapshot_checksum = StaffTimeHistory.checksum(row)
        scope = TimekeepingHistoryExport.where(company_id: company.id, source_instance: SOURCE, public_id: row["public_id"])
        return counts["unchanged_exports"] += 1 if scope.exists?(snapshot_checksum: snapshot_checksum)

        earlier = scope.where.not(tax_checksum: row["checksum"]).order(:id).first
        TimekeepingHistoryExport.create!(
          company_id: company.id, import_id: import.id, source_instance: SOURCE, public_id: row["public_id"], export_type: row["export_type"],
          tax_checksum: row["checksum"], snapshot_checksum: snapshot_checksum, state: row["state"], readiness_status: row["readiness_status"],
          protects_entries: row["protects_entries"] == true, start_date: row["start_date"], end_date: row["end_date"],
          generated_at: row["generated_at"], stale_at: time_or_nil(row["stale_at"]), stale_reason: row["stale_reason"].presence,
          entry_ids: Array(row["entry_ids"]).grep(Integer).uniq.sort, summary: row["summary"].is_a?(Hash) ? row["summary"] : {},
          source_record: row, created_at: now
        )
        return unless earlier

        # Tax's checksum covers a saved export's fixed contents; a different one
        # for the same export means the original no longer matches.
        item!("export_checksum_changed", "export:#{row['public_id']}", nil,
              "public_id" => row["public_id"], "original_checksum" => earlier.tax_checksum, "received_checksum" => row["checksum"])
      end

      def reference!(row)
        valid = row.is_a?(Hash) && TimekeepingHistoryPracticeReference::KINDS.include?(row["kind"]) && row["id"].is_a?(Integer) &&
          row["entry_id"].is_a?(Integer) && (row["kind"] == "tax_return" || row["client_id"].is_a?(Integer))
        raise_invalid!("practice reference") unless valid

        counts["practice_references"] += 1
        inserted = TimekeepingHistoryPracticeReference.insert_all(
          [ { company_id: company.id, import_id: import.id, source_instance: SOURCE, kind: row["kind"], source_ref_id: row["id"],
              source_entry_id: row["entry_id"], client_source_id: row["client_id"], label: row["label"].to_s.strip.truncate(240).presence,
              ref_status: row["status"].to_s.presence, created_at: now } ],
          unique_by: :idx_tk_history_references_source, returning: %w[id]
        )
        counts["unchanged_practice_references"] += 1 if inserted.rows.empty?
      end

      private

      attr_reader :company, :import, :chunk_index, :users, :now

      def normalize_entry(row)
        valid = row.is_a?(Hash) && row["id"].is_a?(Integer) && iso_date?(row["work_date"]) && row["hours"].is_a?(Numeric) &&
          row["hours"] >= 0 && (row["work_version"].nil? || row["work_version"].is_a?(Integer)) &&
          (row["user_id"].nil? || row["user_id"].is_a?(Integer)) && (row["allocations"].nil? || row["allocations"].is_a?(Array))
        raise_invalid!("time entry") unless valid

        allocations = Array(row["allocations"]).map { |allocation| normalize_allocation(allocation) }
        {
          source_entry_id: row["id"], source_revision: row["work_version"] || 0, payload_checksum: StaffTimeHistory.checksum(row),
          tax_user_id: row["user_id"], staff_role: users.dig(row["user_id"], "role").presence,
          work_date: Date.iso8601(row["work_date"]), clock_in_at: time_or_nil(row["clock_in_at"]), clock_out_at: time_or_nil(row["clock_out_at"]),
          recorded_minutes: StaffTimeHistory.minutes_for(row["hours"]), break_minutes: integer_or_nil(row["break_minutes"]),
          entry_method: row["entry_method"].presence, entry_status: row["status"].presence, approval_status: row["approval_status"].presence,
          overtime_status: row["overtime_status"].presence, client_source_id: integer_or_nil(row["client_id"]),
          category_source_id: integer_or_nil(row["category_id"]), task_source_id: integer_or_nil(row["task_id"]),
          tax_return_id: integer_or_nil(row["tax_return_id"]), period_type: row["period_start"].present? ? row["period_type"].presence : nil,
          period_start: row["period_type"].present? ? date_or_nil(row["period_start"]) : nil, locked_at: time_or_nil(row["locked_at"]),
          source_updated_at: time_or_nil(row["updated_at"]), allocations: allocations,
          correction: row["correction"].is_a?(Hash) ? row["correction"].slice("reason", "authorized_by", "authorized_at") : nil,
          source_record: row
        }
      end

      def normalize_allocation(allocation)
        raise_invalid!("split") unless allocation.is_a?(Hash) && allocation["hours"].is_a?(Numeric) && allocation["hours"].positive?

        {
          "id" => integer_or_nil(allocation["id"]), "position" => integer_or_nil(allocation["position"]),
          "minutes" => StaffTimeHistory.minutes_for(allocation["hours"]), "client_id" => integer_or_nil(allocation["client_id"]),
          "category_id" => integer_or_nil(allocation["category_id"]), "task_id" => integer_or_nil(allocation["task_id"]),
          "period_type" => allocation["period_type"].presence, "period_start" => allocation["period_start"].presence
        }
      end

      def tally_entry(entry)
        counts["entries"] += 1
        counts["allocations"] += entry[:allocations].length
        counts["recorded_minutes"] += entry[:recorded_minutes]
        counts["by_approval_status"][entry[:approval_status] || "none"] += 1
      end

      # Locked in Tax, or covered by a saved export that protects its entries
      # and hasn't gone stale.
      def protected?(revision)
        return true if revision.locked_at

        latest_snapshots = TimekeepingHistoryExport.where(company_id: company.id, source_instance: SOURCE)
                                                   .select("DISTINCT ON (public_id) *").order(:public_id, id: :desc)
        TimekeepingHistoryExport.from(latest_snapshots, :timekeeping_history_exports)
                                .where(protects_entries: true, state: "active")
                                .exists?([ "? = ANY(entry_ids)", revision.source_entry_id ])
      end

      def authorized_correction?(correction)
        correction.is_a?(Hash) && correction["reason"].to_s.strip.present? && correction["authorized_by"].to_s.strip.present?
      end

      def item!(kind, subject_key, source_entry_id, detail)
        Reconciliation.record_item!(company: company, import: import, kind: kind, subject_key: subject_key,
                                    source_entry_id: source_entry_id, detail: detail)
      end

      def raise_invalid!(what)
        raise ValidationError.new("invalid_chunk", "A #{what} in chunk #{chunk_index + 1} is incomplete. Nothing from this chunk was saved.")
      end

      def integer_or_nil(value)
        value.is_a?(Integer) ? value : nil
      end

      def iso_date?(value)
        value.is_a?(String) && Date.iso8601(value)
      rescue Date::Error
        false
      end

      def date_or_nil(value)
        iso_date?(value) ? Date.iso8601(value) : nil
      end

      def time?(value)
        value.is_a?(String) && Time.iso8601(value)
      rescue ArgumentError
        false
      end

      def time_or_nil(value)
        time?(value) ? Time.iso8601(value) : nil
      end
    end
  end
end
