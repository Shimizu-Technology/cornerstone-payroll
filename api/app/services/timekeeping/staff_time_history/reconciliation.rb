# frozen_string_literal: true

module Timekeeping
  module StaffTimeHistory
    # Compares staged Tax history with the export's manifest and with the
    # current staff, client, category and task mappings.
    #
    # refresh! runs under the history locks when an import completes (and after
    # a disposition that changes which revision counts). It records an item for
    # every relationship that doesn't line up, clears derived items whose
    # problem has gone away, and reopens a cleared one that comes back. A
    # resolved item keeps its disposition and the detail it was decided on.
    # summary is the read-only report.
    class Reconciliation
      MISSING_ENTRY_KINDS = %w[orphan_reference export_entry_missing].freeze

      def self.record_item!(company:, import:, kind:, subject_key:, source_entry_id:, detail:)
        item = TimekeepingHistoryReconciliationItem.lock.find_or_initialize_by(
          company_id: company.id, source_instance: SOURCE, kind: kind, subject_key: subject_key
        )
        item.first_import_id ||= import.id
        item.last_import_id = import.id
        # A decided item keeps the detail the decision was made on, whatever a
        # later import finds; the database refuses to change it.
        unless item.status == "resolved"
          item.source_entry_id = source_entry_id
          item.detail = detail
          item.status = "open" if item.new_record? || item.status == "cleared"
        end
        item.save!
        item
      end

      def initialize(company:)
        @company = company
      end

      # Returns the reconciliation summary stored on the import. include_counts
      # compares the import with its manifest, which only means something once
      # every chunk has arrived.
      # include_missing looks for references and exports whose entries never
      # arrived, which also only means something once the whole export is in.
      def refresh!(import:, include_counts: true, include_missing: true)
        found = derived_problems(include_missing: include_missing)
        found.concat(count_problems(import)) if include_counts
        found.each do |problem|
          self.class.record_item!(company: company, import: import, **problem)
        end

        found_keys = found.map { |problem| [ problem[:kind], problem[:subject_key] ] }.to_set
        evaluated_kinds = TimekeepingHistoryReconciliationItem::DERIVED_KINDS
        evaluated_kinds -= MISSING_ENTRY_KINDS unless include_missing
        TimekeepingHistoryReconciliationItem.where(company_id: company.id, source_instance: SOURCE, status: "open", kind: evaluated_kinds)
                                            .order(:id).lock.each do |item|
          item.update!(status: "cleared", last_import_id: import.id) unless found_keys.include?([ item.kind, item.subject_key ])
        end
        summary.slice("totals", "items")
      end

      def summary
        current = StaffTimeHistory.current_revisions(company)
        {
          "totals" => totals(current),
          "review_states" => group_minutes(current, :approval_status),
          "entry_statuses" => group_minutes(current, :entry_status),
          "overtime_statuses" => group_minutes(current, :overtime_status),
          "by_worker" => by_worker(current),
          "by_client" => by_client(current),
          "items" => item_counts
        }
      end

      private

      attr_reader :company

      def totals(current)
        revisions = TimekeepingHistoryEntryRevision.where(company_id: company.id, source_instance: SOURCE)
        {
          "entries" => current.count,
          "revisions" => revisions.count,
          "held_revisions" => revisions.where(acceptance: "held").count,
          "recorded_minutes" => current.sum(:recorded_minutes),
          "allocations" => current.sum(Arel.sql("jsonb_array_length(allocations)")),
          "duration_only_entries" => current.where(clock_in_at: nil).count,
          "unassigned_entries" => current.where(unassigned_sql).count,
          "exports" => TimekeepingHistoryExport.where(company_id: company.id, source_instance: SOURCE).distinct.count(:public_id),
          "practice_references" => TimekeepingHistoryPracticeReference.where(company_id: company.id, source_instance: SOURCE).count
        }
      end

      def group_minutes(current, column)
        current.group(column).pluck(column, Arel.sql("COUNT(*)"), Arel.sql("SUM(recorded_minutes)")).map do |value, entries, minutes|
          { "value" => value || "none", "entries" => entries, "minutes" => minutes.to_i }
        end.sort_by { |row| row["value"] }
      end

      def by_worker(current)
        rows = current.group(:tax_user_id).pluck(:tax_user_id, Arel.sql("(ARRAY_AGG(staff_role ORDER BY id DESC))[1]"), Arel.sql("COUNT(*)"),
                                                 Arel.sql("SUM(recorded_minutes)"))
        links = staff_links
        employees = Employee.where(id: links.values.filter_map(&:employee_id)).index_by(&:id)
        rows.map do |tax_user_id, revision_role, entries, minutes|
          link = links[tax_user_id]
          {
            "tax_user_id" => tax_user_id, "email" => user_emails[tax_user_id], "role" => user_roles[tax_user_id] || revision_role,
            "entries" => entries, "minutes" => minutes.to_i,
            "mapping" => link && { "disposition" => link.disposition, "employee_name" => employees[link.employee_id]&.full_name }
          }
        end.sort_by { |row| [ row["mapping"] ? 1 : 0, row["email"].to_s, row["tax_user_id"].to_i ] }
      end

      # Split-aware: an entry's splits carry its minutes when it has any.
      def by_client(current)
        sql = <<~SQL.squish
          SELECT client_id, SUM(minutes) FROM (
            SELECT (allocation->>'client_id')::bigint AS client_id, (allocation->>'minutes')::integer AS minutes
              FROM (#{current.to_sql}) entries, jsonb_array_elements(entries.allocations) allocation
            UNION ALL
            SELECT client_source_id, recorded_minutes FROM (#{current.to_sql}) entries WHERE jsonb_array_length(allocations) = 0
          ) minutes GROUP BY client_id
        SQL
        choices = TimekeepingPracticeChoice.where(company_id: company.id, source_instance: SOURCE, kind: "client").index_by(&:source_id)
        TimekeepingHistoryEntryRevision.connection.select_rows(sql).map do |client_id, minutes|
          choice = choices[client_id]
          { "client_source_id" => client_id, "name" => choice&.name || (client_id ? nil : "Unassigned"), "status" => choice&.status,
            "internal" => choice&.internal_client? || false, "minutes" => minutes.to_i }
        end.sort_by { |row| -row["minutes"] }
      end

      def item_counts
        items = TimekeepingHistoryReconciliationItem.where(company_id: company.id, source_instance: SOURCE)
        {
          "by_status" => items.group(:status).count,
          "open_by_kind" => items.where(status: "open").group(:kind).count
        }
      end

      def derived_problems(include_missing: true)
        current = StaffTimeHistory.current_revisions(company)
        problems = staff_problems(current) + choice_problems(current) + entry_problems(current)
        include_missing ? problems + reference_problems + export_problems : problems
      end

      def staff_problems(current)
        links = staff_links
        rows = current.group(:tax_user_id).pluck(:tax_user_id, Arel.sql("COUNT(*)"), Arel.sql("SUM(recorded_minutes)"),
                                                 Arel.sql("(ARRAY_AGG(staff_role ORDER BY id DESC))[1]"))
        rows.flat_map do |tax_user_id, entries, minutes, revision_role|
          detail = { "tax_user_id" => tax_user_id, "email" => user_emails[tax_user_id], "entries" => entries, "minutes" => minutes.to_i }
          problems = []
          unless tax_user_id && links[tax_user_id]
            problems << { kind: "unmapped_staff", subject_key: "tax_user:#{tax_user_id || 'none'}", source_entry_id: nil, detail: detail }
          end
          # Tax's current hours feed picks people by today's role, so later
          # refreshes would miss this person's earlier time. The role comes from
          # the newest manifest that lists them, so a role change shows even
          # when none of their entries changed.
          if (user_roles[tax_user_id] || revision_role) == "client"
            problems << { kind: "staff_role_changed", subject_key: "tax_user:#{tax_user_id}", source_entry_id: nil, detail: detail.merge("role" => "client") }
          end
          problems
        end
      end

      CHOICE_LOOKUPS = {
        "client" => { column: :client_source_id, key: "client_id", extract: "(allocation->>'client_id')::bigint",
                      present: "allocation->>'client_id' IS NOT NULL" },
        "category" => { column: :category_source_id, key: "category_id", extract: "(allocation->>'category_id')::bigint",
                        present: "allocation->>'category_id' IS NOT NULL" },
        "task" => { column: :task_source_id, key: "task_id", extract: "(allocation->>'task_id')::bigint",
                    present: "allocation->>'task_id' IS NOT NULL" }
      }.freeze

      def choice_problems(current)
        CHOICE_LOOKUPS.flat_map do |kind, spec|
          ids = (current.where.not(spec[:column] => nil).distinct.pluck(spec[:column]) + allocation_ids(current, spec)).uniq
          known = TimekeepingPracticeChoice.where(company_id: company.id, source_instance: SOURCE, kind: kind, source_id: ids).pluck(:source_id)
          (ids - known).sort.map do |id|
            { kind: "unmapped_#{kind}", subject_key: "#{kind}:#{id}", source_entry_id: nil,
              detail: { "source_id" => id, "entries" => entries_using(current, spec, id) } }
          end
        end
      end

      def allocation_ids(current, spec)
        current.joins("CROSS JOIN LATERAL jsonb_array_elements(timekeeping_history_entry_revisions.allocations) AS allocation")
               .where(Arel.sql(spec[:present]))
               .distinct
               .pluck(Arel.sql(spec[:extract]))
               .map(&:to_i)
      end

      def entries_using(current, spec, id)
        current.where(spec[:column] => id)
               .or(current.where("allocations @> ?::jsonb", [ { spec[:key] => id } ].to_json))
               .count
      end

      def entry_problems(current)
        unassigned = current.where(unassigned_sql).pluck(:source_entry_id, :recorded_minutes, :work_date, :tax_user_id).map do |id, minutes, date, user|
          { kind: "unassigned_time", subject_key: "entry:#{id}", source_entry_id: id,
            detail: { "minutes" => minutes, "work_date" => date.iso8601, "tax_user_id" => user } }
        end
        split_sum = "(SELECT COALESCE(SUM((allocation->>'minutes')::integer), 0) FROM jsonb_array_elements(allocations) allocation)"
        mismatched = current.where("jsonb_array_length(allocations) > 0 AND #{split_sum} <> recorded_minutes")
                            .pluck(:source_entry_id, :recorded_minutes, Arel.sql(split_sum)).map do |id, minutes, split_minutes|
          { kind: "split_mismatch", subject_key: "entry:#{id}", source_entry_id: id,
            detail: { "recorded_minutes" => minutes, "split_minutes" => split_minutes.to_i } }
        end
        unassigned + mismatched
      end

      def reference_problems
        TimekeepingHistoryPracticeReference.where(company_id: company.id, source_instance: SOURCE)
                                           .where.not(source_entry_id: TimekeepingHistoryEntryRevision.where(company_id: company.id, source_instance: SOURCE)
                                                                                                       .select(:source_entry_id))
                                           .pluck(:kind, :source_ref_id, :source_entry_id).map do |kind, ref_id, entry_id|
          { kind: "orphan_reference", subject_key: "#{kind}:#{ref_id}:entry:#{entry_id}", source_entry_id: entry_id,
            detail: { "reference_kind" => kind, "source_ref_id" => ref_id } }
        end
      end

      def export_problems
        staged = TimekeepingHistoryEntryRevision.where(company_id: company.id, source_instance: SOURCE).distinct.pluck(:source_entry_id).to_set
        latest = TimekeepingHistoryExport.where(company_id: company.id, source_instance: SOURCE)
                                         .select("DISTINCT ON (public_id) *").order(:public_id, id: :desc)
        TimekeepingHistoryExport.from(latest, :timekeeping_history_exports).filter_map do |export|
          missing = export.entry_ids.reject { |id| staged.include?(id) }
          next if missing.empty?

          { kind: "export_entry_missing", subject_key: "export:#{export.public_id}", source_entry_id: nil,
            detail: { "public_id" => export.public_id, "export_type" => export.export_type, "missing_entry_ids" => missing.first(50),
                      "missing_count" => missing.length } }
        end
      end

      # What the manifest said this export holds, against what arrived.
      def count_problems(import)
        expected = import.manifest.fetch("expected", {})
        received = import.counts
        problems = EXPECTED_KEYS.filter_map do |key|
          next if expected[key].to_i == received[key].to_i

          { kind: "count_mismatch", subject_key: "import:#{import.id}:#{key}", source_entry_id: nil,
            detail: { "export_id" => import.export_id, "count" => key, "expected" => expected[key].to_i, "received" => received[key].to_i } }
        end
        expected_states = expected["by_approval_status"]
        if expected_states.is_a?(Hash)
          received_states = received.fetch("by_approval_status", {})
          (expected_states.keys | received_states.keys).each do |state|
            next if expected_states[state].to_i == received_states[state].to_i

            problems << { kind: "count_mismatch", subject_key: "import:#{import.id}:approval:#{state}", source_entry_id: nil,
                          detail: { "export_id" => import.export_id, "count" => "#{state == 'none' ? 'unreviewed' : state} entries", "expected" => expected_states[state].to_i,
                                    "received" => received_states[state].to_i } }
          end
        end
        problems
      end

      # No client on the entry and none on any split, or a split without one.
      def unassigned_sql
        "(jsonb_array_length(allocations) = 0 AND client_source_id IS NULL) OR " \
          "EXISTS (SELECT 1 FROM jsonb_array_elements(allocations) allocation WHERE allocation->>'client_id' IS NULL)"
      end

      def staff_links
        @staff_links ||= WorkHourStaffLink.active.where(organization_id: company.organization_id).index_by(&:tax_user_id)
      end

      # Emails from the most recent manifest that listed each Tax user.
      def user_emails
        @user_emails ||= latest_manifest_users.transform_values { |user| user["email"] }.compact_blank
      end

      # Roles from the most recent manifest that listed each Tax user.
      def user_roles
        @user_roles ||= latest_manifest_users.transform_values { |user| user["role"] }.compact_blank
      end

      # Each Tax user as the newest manifest listing them described them.
      def latest_manifest_users
        @latest_manifest_users ||= TimekeepingHistoryImport.where(company_id: company.id, source_instance: SOURCE).order(:id).each_with_object({}) do |import, users|
          Array(import.manifest["users"]).each do |user|
            known = users[user["id"]] || {}
            users[user["id"]] = known.merge(user.slice("email", "role").compact_blank)
          end
        end
      end
    end
  end
end
