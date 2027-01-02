# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    # Source vs target for one snapshot's conversion: counts and hours by
    # entity, prior approvals, corrections, review batches, schedules, leave
    # (open "Other" leave included), and every record that did not convert,
    # named with its reason. Target numbers are read from the native tables,
    # not from the conversion's own bookkeeping, so a record that was changed
    # or removed after conversion shows up as an unexplained difference.
    class Reconciliation
      MAX_LISTED = 200
      ENTITIES = [
        [ "categories", %w[time_category] ], [ "sites_and_location_rules", %w[setting] ], [ "workers", %w[worker] ],
        [ "worker_categories", %w[worker_time_category] ], [ "approval_groups", %w[worker_approval_group] ],
        [ "schedule_presets", %w[schedule_time_preset] ], [ "schedules", %w[schedule] ], [ "leave_requests", %w[leave_request] ],
        [ "leave_decision_history", %w[audit_log] ], [ "time_entries", %w[time_entry] ], [ "breaks", %w[time_entry_break] ],
        [ "revisions_and_corrections", %w[time_entry_revision] ], [ "review_batches", %w[review_batch] ],
        [ "review_batch_items", %w[review_batch_item] ]
      ].freeze

      def report(company:, snapshot_id:)
        snapshot = ExternalWorkforceSnapshot.find_by(id: snapshot_id.to_s[/\A[1-9]\d*\z/], company_id: company.id)
        raise Error.new("snapshot_not_found", "Snapshot not found.", status: :not_found) unless snapshot

        run = ExternalWorkforceConversionRun.find_by(company_id: company.id, snapshot_id: snapshot.id)
        source_counts = ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: snapshot.id).group(:record_type).count
        items = run ? ExternalWorkforceConversionItem.where(company_id: company.id, run_id: run.id).includes(:source_record).to_a : []
        finished = run&.finished? == true
        entities = ENTITIES.map { |name, types| entity_row(company, snapshot, name, types, source_counts, items, finished: finished) }
        meal_rule = meal_rule_breaks(company, items)
        hours = hours_report(company, snapshot, items, meal_rule)
        leave = leave_report(company, snapshot, run)
        approvals = approvals_report(company, snapshot, items)
        differences = differences_list(items, meal_rule)
        unexplained = entities.sum { |row| row[:unexplained_difference] } + hours[:unexplained_hours_difference_seconds].abs +
          approvals[:unexplained_difference]
        {
          snapshot: { id: snapshot.id, snapshot_key: snapshot.snapshot_key, status: snapshot.status, bundle_sha256: snapshot.bundle_sha256 },
          run: run && Workspace.run_summary(run).slice(:id, :status, :attempt_count, :last_attempt_at, :completed_at),
          entities: entities, hours: hours, approvals: approvals, leave: leave, flexible_hours: flexible_hours_report(items),
          out_of_scope: out_of_scope(source_counts, snapshot, company),
          differences: { total: differences.size, listed: differences.first(MAX_LISTED), truncated: differences.size > MAX_LISTED },
          unexplained_difference_total: unexplained, reconciled: run&.finished? == true && unexplained.zero?
        }
      end

      private

      def entity_row(company, snapshot, name, types, source_counts, items, finished:)
        scoped = items.select { |item| types.include?(item.record_type) }
        source = scoped_source_count(company, snapshot, types, source_counts)
        by = scoped.group_by(&:disposition).transform_values(&:size)
        done = scoped.select(&:done?)
        present = target_presence(company, done)
        missing = done.size - present
        stale = done.count do |item|
          item.disposition == "converted" && (item.source_record.payload_sha256 != item.payload_sha256 || !item.source_record.checksum_verified?)
        end
        pending = source - scoped.size
        # Once a run has finished, every source record has an outcome: a record with none (or an outcome with no record) is a gap.
        gap = finished ? pending.abs : 0
        {
          entity: name, record_types: types, source_count: source, converted: by.fetch("converted", 0),
          skipped_existing: by.fetch("skipped_existing", 0), unmatched: by.fetch("unmatched", 0), failed: by.fetch("failed", 0),
          not_attempted: pending, native_targets_present: present, unexplained_difference: missing + stale + gap
        }
      end

      def scoped_source_count(company, snapshot, types, source_counts)
        return source_counts.slice(*types).values.sum unless types == %w[setting] || types == %w[audit_log]

        records = ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: snapshot.id, record_type: types.first)
        records.count { |record|
          payload = record.payload
          types == %w[setting] ? payload["key"].to_s.match?(Context::LOCATION_SETTING_KEY) : payload["auditable_type"] == "LeaveRequest"
        }
      end

      # How many converted items still have their native target. Several source
      # rows may share one native target (a review group, a clock subject), so
      # each source row counts once if its target exists.
      def target_presence(company, done_items)
        done_items.group_by(&:target_type).sum do |type, rows|
          next 0 unless ExternalWorkforceConversionItem::TARGET_TYPES.include?(type)

          ids = type.constantize.where(company_id: company.id, id: rows.map(&:target_id).uniq).pluck(:id).to_set
          rows.count { |row| ids.include?(row.target_id) }
        end
      end

      def hours_report(company, snapshot, items, meal_rule)
        entries = ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: snapshot.id, record_type: "time_entry").map { |record| [ record, record.payload ] }
        source_seconds = entries.sum { |_record, row| seconds(row["hours"]) }
        by_source_id = items.select { |item| item.record_type == "time_entry" }.index_by(&:source_id)
        unmatched_seconds = entries.sum do |record, row|
          item = by_source_id[record.source_id]
          item.nil? || !item.done? ? seconds(row["hours"]) : 0
        end
        done = by_source_id.values.select(&:done?)
        native = native_effective_seconds(company, done)
        differences = done.filter_map { |item| item.facts["hours_difference_seconds"] }.sum
        expected = source_seconds - unmatched_seconds
        {
          source_total_seconds: source_seconds, source_total_hours: hours(source_seconds), unmatched_source_seconds: unmatched_seconds,
          unmatched_source_hours: hours(unmatched_seconds), converted_native_seconds: native, converted_native_hours: hours(native),
          explained_source_disagreement_seconds: differences, unexplained_hours_difference_seconds: (native - expected) - differences,
          # Native meal rule: a break under 30 minutes is paid time even though AIRE deducted it.
          meal_rule_paid_break_seconds: meal_rule.sum { |row| row[:seconds] }, meal_rule_paid_break_hours: hours(meal_rule.sum { |row| row[:seconds] }),
          overtime: overtime_hours(company, snapshot)
        }
      end

      def overtime_hours(company, snapshot)
        sources = ExternalWorkforceSnapshotRecord.where(company_id: company.id, record_type: "review_batch_item", snapshot_id: snapshot.id)
        { review_batch_item_overtime_hours: hours(sources.sum { |record| seconds(record.payload["overtime_hours"]) }) }
      end

      # The native breaks on converted shifts that are paid, so AIRE's deducted time is paid under the meal rule.
      def meal_rule_breaks(company, items)
        done = items.select(&:done?)
        shift_ids = done.select { |item| item.record_type == "time_entry" && item.target_type == "TimekeepingShift" }.map(&:target_id)
        return [] if shift_ids.empty?

        by_break = done.select { |item| item.record_type == "time_entry_break" && item.target_type == "TimekeepingBreak" }.index_by(&:target_id)
        by_shift = done.select { |item| item.record_type == "time_entry" }.index_by(&:target_id)
        TimekeepingBreak.where(company_id: company.id, shift_id: shift_ids, paid: true).order(:id).pluck(:id, :shift_id, :duration_seconds).map do |id, shift_id, duration|
          source = by_break[id] || by_shift[shift_id]
          { record_type: source&.record_type, source_id: source&.source_id, shift_id: shift_id, break_id: id, seconds: duration.to_i }
        end
      end

      # Effective worked seconds of each converted shift: its latest correction
      # when it has one, else its own.
      def native_effective_seconds(company, done_items)
        shift_ids = done_items.select { |item| item.target_type == "TimekeepingShift" }.map(&:target_id).uniq
        return 0 if shift_ids.empty?

        shifts = TimekeepingShift.where(company_id: company.id, id: shift_ids).pluck(:id, :worked_seconds).to_h
        latest = TimekeepingShiftCorrection.where(company_id: company.id, shift_id: shift_ids).order(:revision_number)
          .pluck(:shift_id, :corrected_worked_seconds).to_h
        shifts.sum { |id, own| latest.fetch(id, own).to_i }
      end

      def approvals_report(company, snapshot, items)
        entries = ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: snapshot.id, record_type: "time_entry").map { |record| [ record.source_id, record.payload ] }
        by_source_id = items.select { |item| item.record_type == "time_entry" }.index_by(&:source_id)
        source = Hash.new(0)
        entries.each { |_id, row| source[row["approval_status"].to_s.presence || "pending"] += 1 }
        converted_ids = by_source_id.values.select(&:done?)
        native = Hash.new(0)
        mismatch = 0
        shift_ids = converted_ids.select { |item| item.target_type == "TimekeepingShift" }.map(&:target_id)
        latest = TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: shift_ids).order(:decision_number).to_a.group_by(&:shift_id).transform_values(&:last)
        overtime = Hash.new(0)
        converted_ids.each do |item|
          next unless item.target_type == "TimekeepingShift"

          decision = latest[item.target_id]
          status = decision&.review_status
          status = "pending" if status.nil? || status == "pending"
          native[status] += 1
          overtime[decision&.overtime_authorization_status || "not_applicable"] += 1
          expected = item.facts["approval"].to_s
          expected_overtime = item.facts["overtime_authorization"].to_s
          native_overtime = decision&.overtime_authorization_status || "not_applicable"
          mismatch += 1 if (expected.present? && expected != status) || (expected_overtime.present? && expected_overtime != native_overtime)
        end
        unmatched_source = Hash.new(0)
        entries.each do |source_id, row|
          item = by_source_id[source_id]
          unmatched_source[row["approval_status"].to_s.presence || "pending"] += 1 if item.nil? || !item.done?
        end
        { source_by_status: source.sort.to_h, converted_native_by_status: native.sort.to_h, unmatched_source_by_status: unmatched_source.sort.to_h,
          converted_native_overtime: overtime.sort.to_h, unexplained_difference: mismatch }
      end

      # Workers this conversion set up, and how many started with Flexible hours
      # because the company doesn't schedule them (as set at conversion; anyone
      # can be changed since).
      def flexible_hours_report(items)
        set_up = items.select { |item| item.record_type == "worker" && item.done? && item.facts["assignment_id"] }
        given = set_up.count { |item| item.facts["flexible_hours"] == true }
        { workers_set_up: set_up.size, given_flexible_hours: given,
          note: "#{given} of #{set_up.size} converted workers were given Flexible hours because the company doesn't require schedules and they have none. " \
            "Their ordinary shifts can approve themselves." }
      end

      def leave_report(company, snapshot, run)
        items = run ? ExternalWorkforceConversionItem.where(company_id: company.id, run_id: run.id, record_type: "leave_request").to_a : []
        sources = ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: snapshot.id, record_type: "leave_request").map(&:payload)
        by_id = items.index_by(&:source_id)
        open_other = sources.select { |row| row["leave_type"] == "other" && row["status"].to_s.downcase == "pending" }
        converted_open_other = open_other.count { |row| by_id[row["id"].to_s]&.done? }
        { source_by_status: sources.group_by { |row| row["status"].to_s }.transform_values(&:size).sort.to_h,
          converted_by_status: by_id.values.select(&:done?).group_by { |item| item.facts["status"].to_s }.transform_values(&:size).sort.to_h,
          open_other_source: open_other.size, open_other_converted: converted_open_other,
          open_other_unmatched: open_other.size - converted_open_other,
          schedule_links: ExternalWorkforceConversionLink.where(company_id: company.id, link_type: "leave_schedule_cover", run_id: run&.id).count }
      end

      def differences_list(items, meal_rule)
        open_rows = items.select { |item| ExternalWorkforceConversionItem::OPEN_DISPOSITIONS.include?(item.disposition) }.map do |item|
          { kind: item.disposition, record_type: item.record_type, source_id: item.source_id, reason_code: item.reason_code, owner: item.owner,
            reason: item.reason }
        end
        disagreements = items.select { |item| item.done? && item.facts["hours_difference_seconds"].to_i != 0 }.map do |item|
          missing = item.facts["source_hours_missing"] == true
          recorded = missing ? "no hours" : "#{item.facts['source_hours']} hours"
          { kind: missing ? "hours_missing_in_source" : "hours_disagree_with_times", record_type: item.record_type, source_id: item.source_id,
            reason_code: missing ? "source_hours_missing" : "source_hours_disagree_with_times", owner: "source_data",
            reason: "AIRE recorded #{recorded}, but its clock times and breaks give #{hours(item.facts['effective_worked_seconds'].to_i)} hours.",
            difference_seconds: item.facts["hours_difference_seconds"] }
        end
        meal_rule_rows = meal_rule.map do |row|
          { kind: "meal_rule_paid_break", record_type: row[:record_type], source_id: row[:source_id], reason_code: "short_break_paid_under_meal_rule", owner: "operator",
            reason: "AIRE deducted a #{(row[:seconds] / 60.0).round(1)} minute break, but the native meal rule pays a break under 30 minutes, so those #{hours(row[:seconds])} hours are paid time in Payroll.",
            difference_seconds: row[:seconds] }
        end
        open_rows + disagreements + meal_rule_rows
      end

      # Source record types this conversion does not touch, with their counts.
      def out_of_scope(source_counts, snapshot, company)
        converted_types = Runner::IN_SCOPE_TYPES
        others = source_counts.reject { |type, _count| converted_types.include?(type) || type == "setting" || type == "audit_log" }
        settings = source_counts.fetch("setting", 0) - scoped_source_count(company, snapshot, %w[setting], source_counts)
        audit = source_counts.fetch("audit_log", 0) - scoped_source_count(company, snapshot, %w[audit_log], source_counts)
        others = others.merge("setting_not_location" => settings, "audit_log_not_leave" => audit).reject { |_type, count| count.zero? }
        { record_counts: others.sort.to_h, note: "Statements, obligations, pay rates, account links, kiosk sessions and cutoff history convert in later slices." }
      end

      def seconds(value)
        decimal = Parsing.decimal(value)
        decimal ? Parsing.seconds(decimal) : 0
      end

      def hours(seconds)
        format("%.2f", BigDecimal(seconds.to_s) / 3600)
      end
    end
  end
end
