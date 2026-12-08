# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    # Ties converted records together after a run's units are done: a leave
    # request to every schedule that covers its dates (whatever happened to
    # that schedule), a time entry to its schedule and category, and a child
    # record to the record it belongs to. Idempotent: a link is added once.
    class LinkBuilder
      def initialize(ctx)
        @ctx = ctx
      end

      def build!
        items = ExternalWorkforceConversionItem.where(company_id: ctx.company.id, run_id: ctx.run.id).includes(:source_record).to_a
        @by_key = items.index_by { |item| [ item.record_type, item.source_id ] }
        rows = []
        schedules_by_worker = schedule_index(items)
        items.each do |item|
          payload = ctx.payload(item.source_record)
          case item.record_type
          when "leave_request" then leave_links(item, payload, schedules_by_worker, rows) if item.done?
          when "time_entry" then entry_links(item, payload, rows) if item.done?
          when "time_entry_break" then child_link("time_entry_break", item, "time_entry", payload["time_entry_id"], rows)
          when "time_entry_revision" then child_link("time_entry_revision", item, "time_entry", payload["source_time_entry_id"], rows)
          when "review_batch_item" then child_link("time_entry_batch_item", item, "time_entry", payload["time_entry_id"], rows)
          when "worker_time_category" then child_link("worker_category", item, "time_category", payload["time_category_id"], rows)
          when "worker_approval_group"
            child_link("reviewer_candidate", item, "worker", payload["user_id"], rows,
              details: { "approval_group" => payload["approval_group"], "granted" => false })
          end
        end
        insert(rows)
      end

      private

      attr_reader :ctx

      def schedule_index(items)
        items.select { |item| item.record_type == "schedule" }.group_by { |item| ctx.payload(item.source_record)["user_id"].to_s }
      end

      def leave_links(item, payload, schedules_by_worker, rows)
        from = Parsing.date(payload["start_date"])
        to = Parsing.date(payload["end_date"])
        return unless from && to

        Array(schedules_by_worker[payload["user_id"].to_s]).each do |schedule|
          day = Parsing.date(ctx.payload(schedule.source_record)["work_date"])
          next unless day && day >= from && day <= to

          rows << link("leave_schedule_cover", item, schedule,
            "work_date" => day.iso8601, "schedule_disposition" => schedule.disposition, "schedule_reason_code" => schedule.reason_code,
            "scheduled_shift_id" => schedule.target_type == "TimekeepingScheduledShift" ? schedule.target_id : nil)
        end
      end

      def entry_links(item, payload, rows)
        if payload["schedule_id"].present? && (schedule = @by_key[[ "schedule", payload["schedule_id"].to_s ]])
          rows << link("time_entry_schedule", item, schedule, "schedule_disposition" => schedule.disposition,
            "scheduled_shift_id" => schedule.target_type == "TimekeepingScheduledShift" ? schedule.target_id : nil)
        end
        child_link("time_entry_category", item, "time_category", payload["time_category_id"], rows)
      end

      def child_link(type, item, parent_type, parent_id, rows, details: {})
        parent = parent_id.present? && @by_key[[ parent_type, parent_id.to_s ]]
        rows << link(type, item, parent, details) if parent
      end

      def link(type, from, to, details = {})
        { company_id: ctx.company.id, source_system: ctx.snapshot.source_system, run_id: ctx.run.id, link_type: type, from_item_id: from.id,
          to_item_id: to.id, details: details.compact, created_at: ctx.now }
      end

      def insert(rows)
        rows.each_slice(500) do |slice|
          ExternalWorkforceConversionLink.insert_all(slice, unique_by: :idx_ext_conversion_links_unique)
        end
      end
    end
  end
end
