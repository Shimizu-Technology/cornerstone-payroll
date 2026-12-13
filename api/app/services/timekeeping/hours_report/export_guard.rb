# frozen_string_literal: true

module Timekeeping
  class HoursReport
    # Exported time stays as it was (p2.05). Every write that can change time
    # a saved export covers goes through here, inside the company's locked
    # write transaction: a reviewer's correction (work details or clock time)
    # needs export_acknowledged, and a worker's own unreasoned split is refused.
    #
    # The company's own locks are shared ones, which don't keep a correction
    # and an export being saved apart. So saving an export takes this lock
    # exclusively, and every check here takes it shared, before reading the
    # exports: a correction either finishes before the export is saved (the
    # export then shows it as a change) or waits for it and sees it.
    #
    # An export covers a work item when its period includes the item's work
    # date, its scope includes the item's review group, and it is either the
    # whole report or the timesheet of that same person. Another group's or
    # another person's export never flags it.
    module ExportGuard
      ACKNOWLEDGEMENT_MESSAGE = "This time is in a saved export. The export stays as it was and will be marked stale. " \
                                "Confirm that you're correcting exported time, with your reason."

      module_function

      LOCK_NAMESPACE = "timekeeping_hours_exports"

      # Held to the end of the transaction. exclusive: saving an export.
      def lock!(company, exclusive: false)
        function = exclusive ? "pg_advisory_xact_lock" : "pg_advisory_xact_lock_shared"
        key = ActiveRecord::Base.connection.quote("#{LOCK_NAMESPACE}:#{company.id}")
        ActiveRecord::Base.connection.execute("SELECT #{function}(hashtextextended(#{key}, 0))")
      end

      # The saved exports (without bytes) that cover time on any of these
      # work dates for this review group and person, oldest first.
      def covering(company:, work_dates:, group_id:, person_key:)
        dates = Array(work_dates).compact.uniq
        # Group-scoped exports never include unassigned shifts, whose group is nil.
        return [] if dates.empty? || group_id.nil?

        date_match = dates.map { "(period_start <= ? AND period_end >= ?)" }.join(" OR ")
        TimekeepingHoursReportExport.without_content.where(company_id: company.id)
          .where(date_match, *dates.flat_map { |date| [ date, date ] })
          .where("scope -> 'group_ids' @> ?::jsonb", [ group_id.to_i ].to_json)
          .where("person_key IS NULL OR person_key = ?", person_key.to_s)
          .order(:created_at, :id).to_a
      end

      # The same match as covering, for an export already loaded (its period,
      # scope hash and person).
      def covers?(period_start:, period_end:, scope:, export_person_key:, work_date:, group_id:, person_key:)
        return false if group_id.nil? || work_date.nil?

        work_date.between?(period_start, period_end) && Array(scope["group_ids"]).map(&:to_i).include?(group_id.to_i) &&
          (export_person_key.nil? || export_person_key == person_key)
      end

      # Whether the person may see the export (its scope is inside theirs).
      def visible_to(exports, company:, actor:, audience: :staff)
        viewer = viewer_scope(company: company, actor: actor, audience: audience)
        exports.select { |row| Scope.from_h(row.scope).within?(viewer) }
      end

      def viewer_scope(company:, actor:, audience: :staff)
        Scope.new(
          group_ids: ShiftReview.assigned_review_group_ids_for(company: company, actor: actor, audience: audience).map(&:to_i).uniq.sort,
          include_time_only: audience == :staff && StaffRolePolicy.allowed?(actor, :view_client_profitability, company: company)
        )
      end

      # A reviewer correction. Returns the covering exports (empty when
      # none), or raises 422 export_acknowledgement_required when there are
      # some and the reviewer has not confirmed. Runs after the replay and
      # authorization checks, under the company lock.
      def require_acknowledged!(company:, actor:, work_dates:, group_id:, person_key:, acknowledged:, audience: :staff)
        lock!(company)
        covered = covering(company: company, work_dates: work_dates, group_id: group_id, person_key: person_key)
        return covered if covered.empty? || acknowledged == true

        visible = visible_to(covered, company: company, actor: actor, audience: audience)
        raise Error.new(
          "export_acknowledgement_required", ACKNOWLEDGEMENT_MESSAGE,
          details: { "covered_export_count" => visible.size,
                     "covered_exports" => visible.map { |row| acknowledgement_details(row, audience) } }
        )
      end

      def acknowledgement_details(row, audience)
        return Workspace.serialize_export(row) unless audience == :client

        # Identify the saved report without staff identities, fingerprints or totals.
        { "reference" => row.reference, "kind" => row.export_kind, "kind_label" => row.kind_label,
          "period" => { "start_date" => row.period_start.iso8601, "end_date" => row.period_end.iso8601 } }
      end

      # A worker's split of their own session. Never silent: it would move
      # time a saved export already shows.
      def refuse_worker_change!(company:, work_dates:, group_id:, person_key:)
        lock!(company)
        return if covering(company: company, work_dates: work_dates, group_id: group_id, person_key: person_key).empty?

        raise WorkLines::ValidationError.new(
          "shift_in_saved_export",
          "This session is in an export your manager already saved, so it can't be split here. Ask a reviewer for a correction."
        )
      end
    end
  end
end
