# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    # Read payloads for conversion: runs, per-record outcomes (with who
    # resolves what), role mappings and the leave request trace. Pay rates and
    # other pay data are never part of a conversion payload.
    class Workspace
      ITEMS_PER_PAGE = 50
      DISPOSITION_FILTERS = (ExternalWorkforceConversionItem::DISPOSITIONS + %w[all open]).freeze
      RESOLUTION_HINTS = {
        "worker_mapping" => "Match the worker to a Payroll employee in Workforce history, then run the conversion again.",
        "operator" => "An operator decides: fix the native record named in the reason, then run the conversion again.",
        "source_data" => "The source record is incomplete or inconsistent in AIRE. Correct it there and import a new snapshot.",
        "engineering" => "Needs an engineer: the stored evidence or conversion hit something unexpected."
      }.freeze

      def self.run_summary(run)
        counts = ExternalWorkforceConversionItem.where(company_id: run.company_id, run_id: run.id).group(:record_type, :disposition).count
        by_type = counts.each_with_object(Hash.new { |hash, key| hash[key] = {} }) { |((type, disposition), count), memo| memo[type][disposition] = count }
        {
          id: run.id, snapshot_id: run.snapshot_id, status: run.status, attempt_count: run.attempt_count,
          started_at: run.started_at.iso8601, last_attempt_at: run.last_attempt_at.iso8601, completed_at: run.completed_at&.iso8601,
          failure_code: run.failure_code, lock_version: run.lock_version, summary: run.summary,
          counts_by_record_type: by_type.sort.to_h
        }
      end

      def index(company:)
        snapshots = ExternalWorkforceSnapshot.where(company_id: company.id).order(created_at: :desc, id: :desc).limit(50).to_a
        runs = ExternalWorkforceConversionRun.where(company_id: company.id, snapshot_id: snapshots.map(&:id)).index_by(&:snapshot_id)
        {
          snapshots: snapshots.map do |snapshot|
            run = runs[snapshot.id]
            { id: snapshot.id, snapshot_key: snapshot.snapshot_key, status: snapshot.status, convertible: snapshot.finished?,
              exported_at: snapshot.manifest["exported_at"], run: run && self.class.run_summary(run) }
          end,
          scope: scope_note
        }
      end

      def run(company:, run_id:)
        self.class.run_summary(find_run!(company, run_id))
      end

      def items(company:, run_id:, disposition: nil, record_type: nil, query: nil, page: 1)
        run = find_run!(company, run_id)
        disposition = disposition.to_s.presence || "all"
        unless DISPOSITION_FILTERS.include?(disposition)
          raise Error.new("filter_invalid", "Filter by #{DISPOSITION_FILTERS.join(', ')}.")
        end

        scope = ExternalWorkforceConversionItem.where(company_id: company.id, run_id: run.id)
        scope = case disposition
        when "all" then scope
        when "open" then scope.open_items
        else scope.where(disposition: disposition)
        end
        scope = scope.where(record_type: record_type) if record_type.present?
        scope = scope.where("source_id = :q OR reason_code = :q OR reason ILIKE :like", q: query.to_s.strip, like: "%#{ExternalWorkforceConversionItem.sanitize_sql_like(query.to_s.strip)}%") if query.present?
        page = [ page.to_i, 1 ].max
        total = scope.count
        rows = scope.order(:record_type, :id).offset((page - 1) * ITEMS_PER_PAGE).limit(ITEMS_PER_PAGE)
        { run_id: run.id, page: page, per_page: ITEMS_PER_PAGE, total: total, items: rows.map { |item| item_payload(item) } }
      end

      # One entry per AIRE worker with their role and what conversion did
      # with it. Nothing here is a grant: a Payroll role is suggested only.
      def role_mappings(company:, run_id:)
        run = find_run!(company, run_id)
        ExternalWorkforceConversionItem.where(company_id: company.id, run_id: run.id, record_type: "worker").order(:id).map do |item|
          mapping = ExternalWorkforceIdentityMapping.find_by(company_id: company.id, source_system: item.run.source_system, source_worker_id: item.source_id)
          { source_worker_id: item.source_id, disposition: item.disposition, reason_code: item.reason_code,
            aire_role: item.facts["aire_role"], suggested_payroll_role: item.facts["suggested_payroll_role"],
            privilege_granted: item.facts["privilege_granted"] == true, approval_group: item.facts["approval_group"],
            review_group_id: item.facts["review_group_id"], login_link_status: mapping&.login_link_status,
            employee_id: mapping&.employee_id }
        end
      end

      def leave_requests(company:, run_id:, status: nil, leave_type: nil)
        run = find_run!(company, run_id)
        items = ExternalWorkforceConversionItem.where(company_id: company.id, run_id: run.id, record_type: "leave_request").order(:id).to_a
        items = items.select { |item| item.facts["status"] == status } if status.present?
        items = items.select { |item| item.facts["leave_type"] == leave_type } if leave_type.present?
        { run_id: run.id, leave_requests: items.map { |item| leave_summary(item) } }
      end

      # J2: a migrated leave request with its decision history and the schedules
      # that cover its dates.
      def leave_trace(company:, run_id:, source_id:)
        run = find_run!(company, run_id)
        item = ExternalWorkforceConversionItem.find_by(company_id: company.id, run_id: run.id, record_type: "leave_request", source_id: source_id.to_s)
        raise Error.new("leave_request_not_found", "No AIRE leave request #{source_id} in this conversion.", status: :not_found) unless item

        request = item.done? ? TimekeepingLeaveRequest.find_by(id: item.target_id, company_id: company.id) : nil
        evidence = item.source_record
        events = request ? request.events.to_a : []
        source_events = item.target_id ? ExternalWorkforceConversionItem.where(company_id: company.id, run_id: run.id, record_type: "audit_log",
          target_type: "TimekeepingLeaveRequest", target_id: item.target_id).order(:id).to_a : []
        links = ExternalWorkforceConversionLink.where(company_id: company.id, run_id: run.id, link_type: "leave_schedule_cover", from_item_id: item.id)
          .includes(:to_item).order(:id)
        {
          run_id: run.id,
          leave_request: leave_summary(item).merge(native: request && native_leave(request)),
          evidence: { source_record_id: evidence.id, snapshot_id: evidence.snapshot_id, payload_sha256: evidence.payload_sha256,
                      checksum_verified: evidence.checksum_verified? },
          decision_history: events.map { |event| event_payload(event) },
          source_audit_entries: source_events.map { |log| { source_id: log.source_id }.merge(log.facts.slice("action", "occurred_at", "actor_role", "outcome", "event_version", "event_type", "reason", "target_status").symbolize_keys) },
          schedule_links: links.map { |link| schedule_link(link) },
          conflicts: schedule_conflicts(item)
        }
      end

      private

      def scope_note
        {
          converted: %w[time_category setting worker worker_time_category worker_approval_group schedule_time_preset schedule leave_request audit_log
                        time_entry time_entry_break time_entry_revision review_batch review_batch_item],
          not_in_this_conversion: "Statements, obligations, pay rates, account links, kiosk sessions and cutoff history convert in later slices."
        }
      end

      def find_run!(company, run_id)
        run = ExternalWorkforceConversionRun.find_by(id: run_id.to_s[/\A[1-9]\d*\z/], company_id: company.id)
        raise Error.new("run_not_found", "Conversion run not found.", status: :not_found) unless run

        run
      end

      def item_payload(item)
        {
          id: item.id, record_type: item.record_type, source_id: item.source_id, disposition: item.disposition,
          reason_code: item.reason_code, reason: item.reason, owner: item.owner, how_to_resolve: RESOLUTION_HINTS[item.owner],
          target_type: item.target_type, target_id: item.target_id, payload_sha256: item.payload_sha256,
          source_record_id: item.source_record_id, snapshot_id: item.snapshot_id, attempt_count: item.attempt_count,
          last_attempt_at: item.last_attempt_at.iso8601, converted_at: item.converted_at&.iso8601, facts: safe_facts(item.facts)
        }
      end

      def safe_facts(facts)
        facts.except("hourly_rate_cents", "effective_rate_cents_snapshot")
      end

      def leave_summary(item)
        { source_id: item.source_id, disposition: item.disposition, reason_code: item.reason_code, reason: item.reason,
          leave_type: item.facts["leave_type"], status: item.facts["status"], other_description: item.facts["other_description"],
          history_source: item.facts["history_source"], event_count: item.facts["event_count"], leave_request_id: item.target_id }
      end

      def native_leave(request)
        { id: request.id, employee_id: request.employee_id, leave_type: request.leave_type, other_description: request.other_description,
          status: request.status, version: request.version, start_date: request.start_date.iso8601, end_date: request.end_date.iso8601,
          note: request.note, decided_at: request.decided_at&.iso8601, decision_reason: request.decision_reason,
          cancelled_at: request.cancelled_at&.iso8601 }
      end

      def event_payload(event)
        { version: event.version, event_type: event.event_type, from_status: event.from_status, to_status: event.to_status,
          actor_role: event.actor_role, reason: event.reason, at: event.created_at.iso8601 }
      end

      # The link was made when the run last finished; the schedule's outcome is read live so a schedule
      # that converted on a later attempt shows its scheduled shift.
      def schedule_link(link)
        schedule = link.to_item
        shift_id = schedule.target_type == "TimekeepingScheduledShift" ? schedule.target_id : link.details["scheduled_shift_id"]
        { schedule_source_id: schedule.source_id, work_date: link.details["work_date"], schedule_disposition: schedule.disposition,
          reason_code: schedule.reason_code, scheduled_shift_id: shift_id }
      end

      # Schedules that could not convert because they collide with this
      # leave, or leave that could not convert because of native shifts.
      def schedule_conflicts(item)
        return [] unless item.reason_code.in?(%w[leave_conflicts_with_scheduled_shift overlapping_leave_request])

        [ { reason_code: item.reason_code, **item.facts.slice("conflicting_scheduled_shift_ids", "conflicting_leave_request_ids") } ]
      end
    end
  end
end
