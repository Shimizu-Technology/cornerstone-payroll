# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    # Converts one verified-or-completed snapshot into native Payroll records.
    #
    # - Original evidence is only read: each record's checksum is rechecked
    #   before it converts and the snapshot rows are never written.
    # - Every unit of work (one source record plus the child records that
    #   belong with it) commits atomically and records an item: converted,
    #   skipped_existing, unmatched or failed. A retry resumes the same run and
    #   attempts only what has not converted, so partial progress is never
    #   repeated and never duplicated. A record that converted but whose child
    #   records did not (a worker whose category was in conflict) is retried
    #   child-only: the record itself is never created again.
    # - A "pass" is one sweep over every record that is not converted. Chunked
    #   calls (`limit`) continue the same pass: records never attempted come
    #   first, then records not yet re-attempted in this pass, so the calls
    #   always advance and the run finishes.
    # - A snapshot older than one already converted is refused, so an older
    #   export cannot overwrite a newer snapshot's converted state.
    #
    # Lock order for each batch (ExternalWorkforceHistory::Gate): Organization
    # (FOR SHARE) -> Company (FOR SHARE) -> phone clock switch (FOR SHARE) ->
    # the caller's authorization -> this company's snapshots (FOR UPDATE, by id).
    class Runner
      BATCH_SIZE = 100
      MAX_LIMIT = 5000
      # Dependencies convert first: categories and the site, then workers
      # (assignments), presets, review batches, leave, schedules and time.
      PLAN_RANK = {
        "time_category" => 0, "setting" => 1, "worker" => 2, "schedule_time_preset" => 3, "review_batch" => 4,
        "leave_request" => 5, "schedule" => 6, "time_entry" => 7
      }.freeze
      TOP_LEVEL_TYPES = PLAN_RANK.keys.freeze
      CHILD_TYPES = Context::CHILD_RELATIONS.keys.freeze
      IN_SCOPE_TYPES = (TOP_LEVEL_TYPES + CHILD_TYPES).freeze
      UnitRef = Struct.new(:id, :record_type, :source_id)
      CONVERTERS = {
        "time_category" => "Categories", "setting" => "Settings", "worker" => "Workers", "schedule_time_preset" => "Presets",
        "review_batch" => "ReviewBatches", "leave_request" => "LeaveRequests", "schedule" => "Schedules", "time_entry" => "TimeEntries"
      }.freeze

      def convert!(company:, snapshot_id:, authorize:, limit: nil)
        snapshot = ExternalWorkforceSnapshot.find_by(id: snapshot_id.to_s[/\A[1-9]\d*\z/], company_id: company.id)
        raise Error.new("snapshot_not_found", "Snapshot not found.", status: :not_found) unless snapshot
        unless snapshot.finished?
          raise Error.new("snapshot_not_ready", "Finish importing this snapshot before converting it (status: #{snapshot.status}).", status: :conflict)
        end

        limit = limit.present? ? limit.to_i.clamp(1, MAX_LIMIT) : nil
        @shared = {}
        @plan = {}
        @snapshot_work_windows = nil
        attempted = Set.new
        first = true
        processed = 0
        loop do
          outcome = Gate.with_locked_company(company, authorize: authorize) do |locked_company, actor|
            run_batch(locked_company, actor, snapshot, attempted: attempted, first: first, budget: limit ? limit - processed : BATCH_SIZE)
          end
          first = false
          raise stale_error(snapshot) if outcome[:stale]

          processed += outcome[:processed]
          break if outcome[:finished] || (limit && processed >= limit) || outcome[:processed].zero?
        end
        report(company, snapshot, processed)
      rescue ExternalWorkforceHistory::Error, ModuleSwitch::Off, ActiveRecord::StaleObjectError
        raise
      rescue StandardError => error
        mark_failed(company, snapshot, error, authorize)
        raise
      end

      private

      def run_batch(company, actor, snapshot, attempted:, first:, budget:)
        locked = ExternalWorkforceSnapshot.where(company_id: company.id, source_system: snapshot.source_system).order(:id).lock("FOR UPDATE").to_a
        snapshot = locked.find { |row| row.id == snapshot.id }
        refuse_sealed_dates!(company, snapshot)
        newer = locked.select { |row| (order_key(row) <=> order_key(snapshot)) > 0 }
        if newer.any? && ExternalWorkforceConversionRun.where(company_id: company.id, snapshot_id: newer.map(&:id)).exists?
          supersede!(company, snapshot)
          return { stale: true, processed: 0, finished: true }
        end

        activation = CompanyModuleSwitch.open.where(company_id: company.id, key: Gate::SWITCH_KEY).lock("FOR SHARE").first
        raise ModuleSwitch::Off, "Phone clock is switched off for this company." unless activation
        # Conversion creates clock subjects and converted shifts. It stays
        # refused for a real company until converted history is kept apart
        # from clock time (W-F PR 5), and while earlier payroll would go on a
        # payment hold (Timekeeping::GoLiveGuard).
        if (refusal = Timekeeping::GoLiveGuard.blocking(company))
          raise Error.new(*refusal, status: :conflict)
        end

        run = begin_run!(company, actor, snapshot, locked, first: first)
        ctx = Context.new(company: company, actor: actor, activation: activation, run: run, snapshot: snapshot, shared: @shared)
        writer = ItemWriter.new(ctx)
        batch_size = [ budget, BATCH_SIZE ].min
        pending = pending_units(ctx, writer, plan_for(ctx), attempted, pass_started_at(run), batch_size)
        batch = pending.first(batch_size)
        ctx.lock_batch_subjects!(ExternalWorkforceSnapshotRecord.where(id: batch.map(&:first)).to_a) if batch.any?
        batch.each do |id, _type, _source|
          attempted << id
          writer.process(ExternalWorkforceSnapshotRecord.find(id))
        end
        remaining = pending.size - batch.size
        finished = remaining.zero?
        if finished
          sweep_orphans!(ctx)
          LinkBuilder.new(ctx).build!
        end
        finish_run!(ctx, remaining: remaining)
        { stale: false, processed: batch.size, finished: finished }
      end

      def refuse_sealed_dates!(company, snapshot)
        # Include the full spanning workweek, not just the pay period dates.
        seals = PayrollSourceSeal.pre_v4_commit.where(company_id: company.id).order(:spanning_started_on, :id)
          .pluck(:pay_period_id, :spanning_started_on, :spanning_ended_on)
        return if seals.empty?

        # The snapshot records are immutable. Read the seal windows again
        # under the existing company lock at the start of every batch.
        windows = @snapshot_work_windows ||= snapshot_work_windows(snapshot)
        conflict = seals.find do |_, first, last|
          windows.any? { |start_on, end_on| start_on <= last && first <= end_on }
        end
        return unless conflict

        period_id, first, last = conflict
        raise Error.new("conversion_overlaps_older_payroll_seal",
          "AIRE time in this snapshot overlaps an older time record for payroll ##{period_id} " \
          "(#{first.strftime('%b %-d, %Y')} through #{last.strftime('%b %-d, %Y')}). " \
          "Keep this snapshot for your records and import a new snapshot without time on these dates. " \
          "Contact support if you need to convert time on these dates.", status: :conflict)
      end

      def snapshot_work_windows(snapshot)
        records = snapshot.records.where(company_id: snapshot.company_id, record_type: %w[time_entry time_entry_revision])
          .group_by(&:record_type)
        revisions = records.fetch("time_entry_revision", []).map(&:payload).group_by { |row| row["source_time_entry_id"].to_s }
        records.fetch("time_entry", []).flat_map do |record|
          row = record.payload
          next [] if Converters::TimeEntries::APPROVAL_FOR[row["approval_status"].to_s.downcase] == "denied"

          current = work_window(row, record)
          next [] unless current

          prior = revisions.fetch(record.source_id, []).filter_map do |revision|
            payload = Converters::TimeEntries.revision_snapshot(revision, work_date: row["work_date"])
            work_window(payload, record) if payload
          end
          [ current, *prior ]
        end.uniq
      end

      def work_window(row, record)
        Converters::TimeEntries.interval_for(row, record).map { |instant| PayrollBusinessClock.date_for(instant) }
      rescue Unmatched
        nil
      end

      # Units still to attempt in this pass, in dependency order. When more are
      # waiting than one batch holds, records never attempted go first so chunked
      # calls advance past records that keep coming back unmatched.
      def pending_units(ctx, writer, plan, attempted, pass_started_at, batch_size)
        fresh = {}
        pending = plan.select do |id, type, source|
          next false if attempted.include?(id)

          item = ctx.items[id]
          if item.nil?
            fresh[id] = true
          elsif !item.done?
            item.last_attempt_at < pass_started_at
          else
            ref = UnitRef.new(id, type, source)
            writer.retriable?(ref) && writer.child_attempt_stamp(ref) < pass_started_at
          end
        end
        return pending if pending.size <= batch_size

        pending.partition { |id, _type, _source| fresh[id] }.flatten(1)
      end

      def pass_started_at(run)
        Time.iso8601(run.summary["pass_started_at"].to_s)
      rescue ArgumentError
        Time.current
      end

      def begin_run!(company, actor, snapshot, locked, first:)
        now = Time.current
        run = ExternalWorkforceConversionRun.lock.find_by(company_id: company.id, source_system: snapshot.source_system, snapshot_id: snapshot.id)
        if run.nil?
          run = ExternalWorkforceConversionRun.create!(
            company_id: company.id, source_system: snapshot.source_system, snapshot_id: snapshot.id, status: "in_progress",
            started_by_user_id: actor.id, last_attempt_by_user_id: actor.id, started_at: now, last_attempt_at: now,
            summary: { "pass_started_at" => now.iso8601(6) }
          )
          older = locked.select { |row| (order_key(row) <=> order_key(snapshot)) < 0 }.map(&:id)
          ExternalWorkforceConversionRun.where(company_id: company.id, snapshot_id: older).where.not(status: "superseded")
            .find_each { |row| row.update!(status: "superseded", completed_at: row.completed_at) }
        elsif first
          # An unfinished run keeps its pass going; a finished one starts a new pass over what did not convert.
          continuing = run.status.in?(%w[in_progress failed]) && run.summary["pass_started_at"].present?
          summary = run.summary.merge("pass_started_at" => continuing ? run.summary["pass_started_at"] : now.iso8601(6))
          run.update!(status: "in_progress", attempt_count: run.attempt_count + 1, last_attempt_by_user_id: actor.id, last_attempt_at: now,
            completed_at: nil, failure_code: nil, failure_detail: nil, summary: summary)
        end
        run
      end

      def supersede!(company, snapshot)
        ExternalWorkforceConversionRun.where(company_id: company.id, snapshot_id: snapshot.id).where.not(status: "superseded")
          .find_each { |row| row.update!(status: "superseded") }
      end

      def stale_error(snapshot)
        Error.new("stale_snapshot",
          "A newer snapshot has already been converted, so snapshot #{snapshot.snapshot_key} cannot be converted or resumed. Nothing was changed.",
          status: :conflict)
      end

      # Newest export wins; the import order breaks a tie.
      def order_key(snapshot)
        [ Time.iso8601(snapshot.manifest.fetch("exported_at")), snapshot.id ]
      end

      # [record id, type, source id] for every top-level record, in dependency
      # order. Only the first location setting leads the site; the rest convert with it.
      def plan_for(ctx)
        @plan ||= {}
        @plan[ctx.run.id] ||= begin
          rows = ExternalWorkforceSnapshotRecord.where(snapshot_id: ctx.snapshot.id, company_id: ctx.company.id,
            record_type: TOP_LEVEL_TYPES).order(:id).pluck(:id, :record_type, :source_id)
          site_lead = ctx.location_settings.first&.id
          rows.select { |id, type, _source| type != "setting" || id == site_lead }
            .sort_by { |id, type, _source| [ PLAN_RANK.fetch(type), id ] }
        end
      end

      # Child records whose parent is not in the snapshot can never convert.
      def sweep_orphans!(ctx)
        writer = ItemWriter.new(ctx)
        ExternalWorkforceSnapshotRecord.where(snapshot_id: ctx.snapshot.id, company_id: ctx.company.id, record_type: CHILD_TYPES)
          .order(:id).find_each do |record|
            next if ctx.items[record.id]
            next if record.record_type == "audit_log" && ctx.payload(record)["auditable_type"] != "LeaveRequest"

            writer.write_orphan(record)
          end
        ExternalWorkforceSnapshotRecord.where(snapshot_id: ctx.snapshot.id, company_id: ctx.company.id, record_type: "setting")
          .order(:id).find_each do |record|
            next if ctx.items[record.id] || !ctx.payload(record)["key"].to_s.match?(Context::LOCATION_SETTING_KEY)

            writer.write_orphan(record)
          end
      end

      def finish_run!(ctx, remaining:)
        run = ctx.run
        counts = ExternalWorkforceConversionItem.where(company_id: ctx.company.id, run_id: run.id).group(:disposition).count
        summary = run.summary.merge("by_disposition" => counts.sort.to_h, "remaining_units" => remaining, "updated_at" => ctx.now.iso8601)
        status = if remaining.positive? then "in_progress"
        elsif counts.slice("unmatched", "failed").values.sum.positive? then "completed_with_exceptions"
        else "completed"
        end
        run.update!(status: status, summary: summary, completed_at: status == "in_progress" ? nil : Time.current)
      end

      def mark_failed(company, snapshot, error, authorize)
        return unless snapshot

        Gate.with_locked_company(company, authorize: authorize) do |locked_company, _actor|
          run = ExternalWorkforceConversionRun.lock.find_by(company_id: locked_company.id, snapshot_id: snapshot.id)
          next unless run && run.status == "in_progress"

          run.update!(status: "failed", failure_code: "interrupted", failure_detail: "#{error.class}".truncate(200))
        end
      rescue StandardError => failure
        Rails.logger.warn("[ExternalWorkforceHistory] could not mark conversion failed: #{failure.class}")
      end

      def report(company, snapshot, processed)
        run = ExternalWorkforceConversionRun.find_by!(company_id: company.id, snapshot_id: snapshot.id)
        Workspace.run_summary(run).merge(processed: processed)
      end
    end
  end
end
