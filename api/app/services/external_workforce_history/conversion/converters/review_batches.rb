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
          items = ctx.review_batch_items(record.source_id)
          # A bulk review batch only ever approves time and/or overtime; one with no such item has no
          # status to record, and one is never made up for it.
          unless items.any? { |item| Parsing.bool(data(item)["approved_time"]) || Parsing.bool(data(item)["approved_overtime"]) }
            raise Unmatched.new("review_batch_not_an_approval",
              "AIRE review batch #{row['public_id'] || record.source_id} has no item that approved time or overtime in this snapshot, so there is no review status to record for it.",
              owner: "source_data")
          end
          review_status = "approved"
          reason = "Converted from AIRE review batch #{row['public_id'] || record.source_id}".first(1000)
          entry_count = [ row["entry_count"].to_i, 0 ].max

          attributes = {
            company_id: ctx.company.id, module_switch: ctx.activation, actor_user_id: ctx.actor.id, actor_role: TimekeepingReviewBatch::CONVERTED_ACTOR_ROLE,
            review_status: review_status, reason: reason, action_key: native_key("batch", record), request_fingerprint: record.payload_sha256,
            status: undone_at ? "undone" : "active", requested_count: entry_count, saved_count: entry_count,
            refused_count: 0, review_group_ids: [], results_snapshot: [], finalized_at: created_at, created_at: created_at, updated_at: created_at
          }
          if undone_at
            attributes.merge!(undone_at: undone_at, undone_by_user_id: ctx.actor.id, undo_reason: "Undone in AIRE before conversion".first(1000),
              undo_action_key: native_key("batch-undo", record), undo_request_fingerprint: record.payload_sha256,
              reverted_count: entry_count)
          end
          batch = TimekeepingReviewBatch.create!(attributes)
          result(batch, { "public_id" => row["public_id"], "entry_count" => row["entry_count"], "overtime_count" => row["overtime_count"],
                          "hours" => row["hours"], "source_actor_id" => row["actor_id"], "source_undone_by_id" => row["undone_by_id"],
                          "idempotency_key" => row["idempotency_key"] })
        end
      end
    end
  end
end
