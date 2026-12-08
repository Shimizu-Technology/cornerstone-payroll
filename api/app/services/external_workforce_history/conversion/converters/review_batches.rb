# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    module Converters
      # AIRE review_batches -> native review batches. The batch's own items
      # convert with their time entries (see TimeEntries), so a batch is the
      # container the entries' bulk decisions point to.
      class ReviewBatches < Base
        def call(record, _children)
          row = data(record)
          created_at = Parsing.instant(row["created_at"]) || ctx.now
          undone_at = Parsing.instant(row["undone_at"])
          items = batch_items(record)
          review_status = items.any? { |item| Parsing.bool(data(item)["approved_time"]) } ? "approved" : "needs_correction"
          reason = "Converted from AIRE review batch #{row['public_id'] || record.source_id}".first(1000)

          attributes = {
            company_id: ctx.company.id, module_switch: ctx.activation, actor_user_id: ctx.actor.id, actor_role: "converted_external_history",
            review_status: review_status, reason: reason, action_key: native_key("batch", record), request_fingerprint: record.payload_sha256,
            status: undone_at ? "undone" : "active", requested_count: row["entry_count"].to_i, saved_count: row["entry_count"].to_i,
            refused_count: 0, review_group_ids: [], results_snapshot: [], finalized_at: created_at, created_at: created_at, updated_at: created_at
          }
          if undone_at
            attributes.merge!(undone_at: undone_at, undone_by_user_id: ctx.actor.id, undo_reason: "Undone in AIRE before conversion".first(1000),
              undo_action_key: native_key("batch-undo", record), undo_request_fingerprint: record.payload_sha256,
              reverted_count: row["entry_count"].to_i)
          end
          batch = TimekeepingReviewBatch.create!(attributes)
          result(batch, { "public_id" => row["public_id"], "entry_count" => row["entry_count"], "overtime_count" => row["overtime_count"],
                          "hours" => row["hours"], "source_actor_id" => row["actor_id"], "source_undone_by_id" => row["undone_by_id"],
                          "idempotency_key" => row["idempotency_key"] })
        end

        private

        def batch_items(record)
          @batch_items ||= ExternalWorkforceSnapshotRecord.where(snapshot_id: ctx.snapshot.id, company_id: ctx.company.id, record_type: "review_batch_item").to_a
          @batch_items.select { |item| data(item)["review_batch_id"].to_s == record.source_id }
        end
      end
    end
  end
end
