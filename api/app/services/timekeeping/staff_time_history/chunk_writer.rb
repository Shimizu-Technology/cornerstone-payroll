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

        # The revision that counts now: the newest accepted one, or a held
        # correction someone has accepted since. Later changes are held against it.
        prior = existing.find { |revision| usable?(revision) }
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
        raise_invalid!("An export", "it needs an id, checksum, state, type and dates") unless valid_export?(row)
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
          entry_ids: Array(row["entry_ids"]).uniq.sort, summary: row["summary"].is_a?(Hash) ? row["summary"] : {},
          source_record: row, created_at: now
        )
        @protected_entry_ids = nil
        return unless earlier

        # Tax's checksum covers a saved export's fixed contents; a different one
        # for the same export means the original no longer matches.
        item!("export_checksum_changed", "export:#{row['public_id']}", nil,
              "public_id" => row["public_id"], "original_checksum" => earlier.tax_checksum, "received_checksum" => row["checksum"])
      end

      def reference!(row)
        raise_invalid!("A practice reference", "it needs a kind, an id and the entry it belongs to") unless valid_reference?(row)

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

      def valid_export?(row)
        return false unless row.is_a?(Hash)

        id = row["public_id"]
        entry_ids = row["entry_ids"]
        id.is_a?(String) && id.present? && id.length <= StaffTimeHistory::MAX_PUBLIC_ID_LENGTH &&
          row["checksum"].is_a?(String) && row["checksum"].present? &&
          row["export_type"].is_a?(String) && row["export_type"].present? && row["state"].is_a?(String) && row["state"].present? &&
          (start_date = date_or_nil(row["start_date"])) && (end_date = date_or_nil(row["end_date"])) && end_date >= start_date &&
          time?(row["generated_at"]) && (row["stale_at"].nil? || time?(row["stale_at"])) &&
          (entry_ids.nil? || (entry_ids.is_a?(Array) && entry_ids.all? { |entry_id| valid_id?(entry_id) })) &&
          (row["summary"].nil? || row["summary"].is_a?(Hash))
      end

      def valid_reference?(row)
        row.is_a?(Hash) && TimekeepingHistoryPracticeReference::KINDS.include?(row["kind"]) && valid_id?(row["id"]) && valid_id?(row["entry_id"]) &&
          (row["kind"] == "tax_return" ? row["client_id"].nil? || valid_id?(row["client_id"]) : valid_id?(row["client_id"]))
      end

      def normalize_entry(row)
        raise_invalid!("A time entry", "it isn't an entry") unless row.is_a?(Hash)

        id = row["id"]
        raise_invalid!("A time entry", "it needs a Tax entry id") unless valid_id?(id)
        what = "Time entry #{id}"
        raise_invalid!(what, "it needs a work date") unless iso_date?(row["work_date"])
        minutes = minutes_from!(what, "hours", row["hours"], allow_zero: true)
        version = row["work_version"]
        raise_invalid!(what, "its work version must be a whole number from 0") unless version.nil? || (version.is_a?(Integer) && version.between?(0, StaffTimeHistory::MAX_INTEGER))
        breaks = row["break_minutes"]
        raise_invalid!(what, "its break minutes must be a whole number from 0") unless breaks.nil? || (breaks.is_a?(Integer) && breaks.between?(0, StaffTimeHistory::MAX_INTEGER))
        raise_invalid!(what, "its splits aren't a list") unless row["allocations"].nil? || row["allocations"].is_a?(Array)

        allocations = Array(row["allocations"]).map { |allocation| normalize_allocation(what, allocation) }
        # A period is a type and a start date together; the raw row keeps whatever else arrived.
        period_start = date_or_nil(row["period_start"])
        period_type = text!(what, "period_type", row["period_type"])
        period_type, period_start = nil, nil unless period_type && period_start
        {
          source_entry_id: id, source_revision: version || 0, payload_checksum: StaffTimeHistory.checksum(row),
          tax_user_id: optional_id!(what, "user_id", row["user_id"]), staff_role: users.dig(row["user_id"], "role").presence,
          work_date: Date.iso8601(row["work_date"]), clock_in_at: time_or_nil(row["clock_in_at"]), clock_out_at: time_or_nil(row["clock_out_at"]),
          recorded_minutes: minutes, break_minutes: breaks,
          entry_method: text!(what, "entry_method", row["entry_method"]), entry_status: text!(what, "status", row["status"]),
          approval_status: text!(what, "approval_status", row["approval_status"]), overtime_status: text!(what, "overtime_status", row["overtime_status"]),
          client_source_id: optional_id!(what, "client_id", row["client_id"]), category_source_id: optional_id!(what, "category_id", row["category_id"]),
          task_source_id: optional_id!(what, "task_id", row["task_id"]), tax_return_id: optional_id!(what, "tax_return_id", row["tax_return_id"]),
          period_type: period_type, period_start: period_start,
          locked_at: time_or_nil(row["locked_at"]), source_updated_at: time_or_nil(row["updated_at"]), allocations: allocations,
          correction: row["correction"].is_a?(Hash) ? row["correction"].slice("reason", "authorized_by", "authorized_at") : nil,
          source_record: row
        }
      end

      def normalize_allocation(what, allocation)
        raise_invalid!(what, "a split isn't valid") unless allocation.is_a?(Hash)

        minutes = minutes_from!(what, "split hours", allocation["hours"], allow_zero: false)
        {
          "id" => optional_id!(what, "split id", allocation["id"]), "position" => small_integer_or_nil(allocation["position"]), "minutes" => minutes,
          "client_id" => optional_id!(what, "split client_id", allocation["client_id"]),
          "category_id" => optional_id!(what, "split category_id", allocation["category_id"]),
          "task_id" => optional_id!(what, "split task_id", allocation["task_id"]),
          "period_type" => allocation["period_type"].presence, "period_start" => allocation["period_start"].presence
        }
      end

      # Hours as whole minutes, within what one entry can hold.
      def minutes_from!(what, label, hours, allow_zero:)
        valid = hours.is_a?(Numeric) && hours.finite? && (allow_zero ? hours >= 0 : hours.positive?)
        raise_invalid!(what, "#{label} must be a number#{allow_zero ? ' from 0' : ' above 0'}") unless valid

        minutes = StaffTimeHistory.minutes_for(hours)
        raise_invalid!(what, "#{label} can't be more than #{StaffTimeHistory::MAX_RECORDED_MINUTES / 60} hours") if minutes > StaffTimeHistory::MAX_RECORDED_MINUTES
        minutes
      end

      def tally_entry(entry)
        counts["entries"] += 1
        counts["allocations"] += entry[:allocations].length
        counts["recorded_minutes"] += entry[:recorded_minutes]
        counts["by_approval_status"][entry[:approval_status] || "none"] += 1
      end

      def usable?(revision)
        revision.acceptance == "accepted" || accepted_held_ids.include?(revision.id)
      end

      # Held corrections someone has accepted; fixed for the whole chunk,
      # since a disposition can't run while a chunk holds the locks.
      def accepted_held_ids
        @accepted_held_ids ||= StaffTimeHistory.accepted_held_revision_ids(company).to_set
      end

      # Locked in Tax, or covered by a saved export that protects its entries
      # and hasn't gone stale.
      def protected?(revision)
        revision.locked_at.present? || protected_entry_ids.include?(revision.source_entry_id)
      end

      # Entries covered by the newest snapshot of each protecting export, read
      # once per chunk (and again when the chunk adds an export).
      def protected_entry_ids
        @protected_entry_ids ||= begin
          latest_snapshots = TimekeepingHistoryExport.where(company_id: company.id, source_instance: SOURCE)
                                                     .select("DISTINCT ON (public_id) *").order(:public_id, id: :desc)
          TimekeepingHistoryExport.from(latest_snapshots, :timekeeping_history_exports)
                                  .where(protects_entries: true, state: "active")
                                  .pluck(Arel.sql("unnest(entry_ids)")).to_set
        end
      end

      def authorized_correction?(correction)
        correction.is_a?(Hash) && correction["reason"].to_s.strip.present? && correction["authorized_by"].to_s.strip.present?
      end

      def item!(kind, subject_key, source_entry_id, detail)
        Reconciliation.record_item!(company: company, import: import, kind: kind, subject_key: subject_key,
                                    source_entry_id: source_entry_id, detail: detail)
      end

      def raise_invalid!(what, detail = nil)
        raise ValidationError.new("invalid_chunk",
          "#{what} in chunk #{chunk_index + 1} is incomplete#{" (#{detail})" if detail}. Nothing from this chunk was saved.")
      end

      def valid_id?(value)
        StaffTimeHistory.positive_id(value).is_a?(Integer) && value.is_a?(Integer)
      end

      # nil, or a valid Tax id; anything else names the entry instead of
      # reaching the database.
      def optional_id!(what, label, value)
        return nil if value.nil?

        raise_invalid!(what, "#{label} isn't a valid Tax id") unless valid_id?(value)
        value
      end

      def text!(what, label, value)
        return nil if value.nil? || value == ""

        raise_invalid!(what, "#{label} must be text") unless value.is_a?(String)
        value.presence
      end

      def small_integer_or_nil(value)
        value.is_a?(Integer) && value.between?(0, StaffTimeHistory::MAX_INTEGER) ? value : nil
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
