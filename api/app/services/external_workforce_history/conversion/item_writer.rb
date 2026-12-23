# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    # Converts one unit of work (a source record and the children that convert
    # with it) and records each record's outcome. A unit commits or rolls back
    # as a whole; unmatched and failed outcomes are written after the rollback
    # so they stay visible.
    class ItemWriter
      ORPHAN_REASONS = {
        "worker_time_category" => [ "worker_record_missing", "AIRE worker %<parent>s is not in this snapshot, so this category assignment has no worker to attach to.", "source_data" ],
        "worker_approval_group" => [ "worker_record_missing", "AIRE worker %<parent>s is not in this snapshot, so this approval group has no worker to attach to.", "source_data" ],
        "time_entry_break" => [ "time_entry_missing", "AIRE time entry %<parent>s is not in this snapshot (it may have been deleted), so this break has no shift to attach to.", "source_data" ],
        "time_entry_revision" => [ "time_entry_missing", "AIRE time entry %<parent>s is not in this snapshot (it may have been deleted in AIRE), so this revision has no shift to attach to.", "source_data" ],
        "review_batch_item" => [ "time_entry_missing", "AIRE time entry %<parent>s is not in this snapshot, so this review batch item has no shift to attach to.", "source_data" ],
        "audit_log" => [ "leave_request_missing", "AIRE leave request %<parent>s is not in this snapshot, so this decision history entry has no request to attach to.", "source_data" ],
        "setting" => [ "location_setting_not_converted", "This location setting was not part of a converted site.", "operator" ]
      }.freeze

      def initialize(ctx)
        @ctx = ctx
      end

      def process(record)
        children = child_records(record)
        item = ctx.items[record.id]
        return retry_children(record, children, item) if item&.done?

        attempt(record, children)
      rescue ExternalWorkforceHistory::Error, ModuleSwitch::Off
        raise
      rescue StandardError => error
        # The unit's savepoint rolled back, and so did any item it had written.
        ctx.forget_items(([ record ] + children.to_a).map(&:id))
        write_all_unmatched(record, children.to_a, *refusal_for(error, record))
      end

      # True when this converted record still has child records that did not
      # convert and its converter can re-attempt them on their own.
      def retriable?(record)
        item = ctx.items[record.id]
        return false unless item&.disposition == "converted" && converter_class(record).retries_children?

        retryable_children(record).any?
      end

      # When the retryable children of a converted record were last attempted (never = the epoch).
      def child_attempt_stamp(record)
        retryable_children(record).map { |child| ctx.items[child.id]&.last_attempt_at || Time.at(0).utc }.min
      end

      def write_orphan(record)
        code, template, owner = ORPHAN_REASONS.fetch(record.record_type)
        relation = Context::CHILD_RELATIONS[record.record_type]
        parent = relation ? ctx.payload(record)[relation[:key]] : record.source_id
        write_item(record, "unmatched", unmatched: Unmatched.new(code, format(template, parent: parent), owner: owner))
      end

      private

      attr_reader :ctx

      def attempt(record, children)
        unit = [ record ] + children
        item = ctx.items[record.id]
        return if item&.done?

        if (bad = unit.find { |row| !row.checksum_verified? })
          return write_all_unmatched(record, children, Unmatched.new("evidence_checksum_mismatch",
            "#{bad.record_type} #{bad.source_id} no longer matches its stored checksum. Verify the snapshot before converting.", owner: "engineering"), "failed")
        end
        prior = ctx.converted(record.record_type, record.source_id)
        return write_prior(record, children, prior) if prior && prior.run_id != ctx.run.id

        ActiveRecord::Base.transaction(requires_new: true) do
          result = converter(record).call(record, children.group_by(&:record_type))
          write_converted(record, children, result)
        end
      end

      def refusal_for(error, record)
        case error
        when Unmatched then [ error, "unmatched" ]
        when ActiveRecord::RecordInvalid
          [ Unmatched.new("record_invalid", validation_message(error), owner: "operator"), "failed" ]
        when ActiveRecord::StatementInvalid, ActiveRecord::RecordNotUnique then [ database_refusal(error), "failed" ]
        else
          Rails.logger.error("[ExternalWorkforceHistory] conversion error #{error.class} for #{record.record_type} #{record.source_id}")
          [ Unmatched.new("conversion_error", "Conversion stopped on an unexpected #{error.class.name.demodulize} for this record.", owner: "engineering"), "failed" ]
        end
      end

      def converter(record) = converter_class(record).new(ctx)

      def converter_class(record)
        "ExternalWorkforceHistory::Conversion::Converters::#{Runner::CONVERTERS.fetch(record.record_type)}".constantize
      end

      def retryable_children(record)
        types = converter_class(record).retryable_child_types
        child_records(record).select { |child| types.include?(child.record_type) && !ctx.items[child.id]&.done? }
      end

      # The parent already converted: re-attempt only its children that did not
      # convert. The parent's native record is never touched, and its item only
      # gets a new converted-shift fingerprint (the two native_fingerprint facts,
      # W-F design 2.5) when the shift was still unedited.
      def retry_children(record, children, parent_item)
        return unless parent_item.disposition == "converted" && converter_class(record).retries_children?

        types = converter_class(record).retryable_child_types
        todo = children.select { |child| types.include?(child.record_type) && !ctx.items[child.id]&.done? }
        bad, todo = todo.partition { |child| !child.checksum_verified? }
        bad.each do |child|
          write_item(child, "failed", unmatched: Unmatched.new("evidence_checksum_mismatch",
            "#{child.record_type} #{child.source_id} no longer matches its stored checksum. Verify the snapshot before converting.", owner: "engineering"))
        end
        return if todo.empty?

        ActiveRecord::Base.transaction(requires_new: true) do
          outcomes = converter(record).retry_children(record, parent_item, todo, children.group_by(&:record_type))
          write_outcomes(todo, outcomes.index_by { |outcome| outcome.record.id }, record, missing: :skip)
        end
      rescue ExternalWorkforceHistory::Error, ModuleSwitch::Off
        raise
      rescue StandardError => error
        ctx.forget_items([ record.id ] + todo.map(&:id)) if todo
        failure, disposition = refusal_for(error, record)
        todo&.each { |child| write_item(child, disposition, unmatched: failure) }
      end

      def child_records(record)
        if record.record_type == "setting"
          ctx.location_settings.reject { |row| row.id == record.id }
        else
          ctx.children_of(record.record_type, record.source_id).values.flatten
        end
      end

      def write_converted(record, children, result)
        if result.unmatched
          write_item(record, "unmatched", unmatched: result.unmatched)
        else
          write_item(record, "converted", target: result.target, facts: result.facts)
        end
        write_outcomes(children, result.children.index_by { |child| child.record.id }, record, missing: :fail)
      end

      # `missing` is what a child with no outcome gets: :fail records it as not
      # processed; :skip leaves it alone. A child that already converted is never rewritten.
      def write_outcomes(children, by_id, record, missing:)
        children.each do |child|
          outcome = by_id[child.id]
          if outcome.nil?
            next if missing == :skip || ctx.items[child.id]&.done?

            write_item(child, "failed", unmatched: Unmatched.new("child_not_processed", "This record was not processed with its #{record.record_type}.", owner: "engineering"))
          elsif outcome.unmatched
            write_item(child, "unmatched", unmatched: outcome.unmatched)
          else
            write_item(child, "converted", target: outcome.target, facts: outcome.facts)
          end
        end
      end

      def write_all_unmatched(record, children, error, disposition = "unmatched")
        write_item(record, disposition, unmatched: error)
        children.each do |child|
          write_item(child, disposition, unmatched: Unmatched.new("parent_#{disposition}",
            "Not converted because #{record.record_type} #{record.source_id} is #{disposition}: #{error.message}",
            owner: error.owner, details: { parent_reason_code: error.code }))
        end
      end

      # A newer snapshot met a record an earlier snapshot already converted.
      def write_prior(record, children, prior)
        if prior.payload_sha256 != record.payload_sha256
          return write_all_unmatched(record, children, Unmatched.new("source_changed_since_conversion",
            "#{record.record_type} #{record.source_id} changed in AIRE after an earlier snapshot converted it. The native record was left as it is; review the change.",
            owner: "operator", details: { converted_snapshot_id: prior.snapshot_id }))
        end

        write_item(record, "skipped_existing", target_type: prior.target_type, target_id: prior.target_id, facts: prior.facts)
        children.each do |child|
          earlier = ctx.converted(child.record_type, child.source_id)
          if earlier && earlier.payload_sha256 == child.payload_sha256
            write_item(child, "skipped_existing", target_type: earlier.target_type, target_id: earlier.target_id, facts: earlier.facts)
          else
            write_item(child, "unmatched", unmatched: Unmatched.new("new_child_after_conversion",
              "This #{child.record_type} was not in the snapshot that converted #{record.record_type} #{record.source_id}. Review it by hand.", owner: "operator"))
          end
        end
      end

      def write_item(record, disposition, target: nil, facts: {}, unmatched: nil, target_type: nil, target_id: nil)
        if target
          target_type = target.class.name
          target_id = target.id
        end
        attributes = {
          disposition: disposition, target_type: target_type, target_id: target_id, facts: facts || {},
          reason_code: unmatched&.code, reason: unmatched&.message&.truncate(1000), owner: unmatched&.owner,
          last_attempt_at: ctx.now, converted_at: disposition == "converted" ? ctx.now : nil
        }
        attributes[:facts] = attributes[:facts].merge(unmatched.details.stringify_keys) if unmatched&.details.present?
        item = ctx.items[record.id]
        if item
          item.update!(attributes.merge(attempt_count: item.attempt_count + 1))
        else
          item = ExternalWorkforceConversionItem.create!(attributes.merge(
            company_id: ctx.company.id, source_system: record.source_system, run_id: ctx.run.id, snapshot_id: ctx.snapshot.id,
            source_record_id: record.id, record_type: record.record_type, source_id: record.source_id, payload_sha256: record.payload_sha256
          ))
        end
        ctx.remember_item(item)
        item
      end

      def validation_message(error)
        error.record.errors.full_messages.first(3).join("; ").truncate(400)
      end

      # Only the database's own one-line refusal, never row values.
      def database_refusal(error)
        line = (error.cause&.message || error.message).to_s.lines.first.to_s.sub(/\AERROR:\s*/, "").strip.truncate(300)
        Unmatched.new("database_refused", "The database refused this record: #{line}", owner: "operator")
      end
    end
  end
end
