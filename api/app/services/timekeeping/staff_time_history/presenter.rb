# frozen_string_literal: true

module Timekeeping
  module StaffTimeHistory
    # JSON for the staff console's Tax time history page. Read-only.
    class Presenter
      ITEM_LIMIT = 200
      PRACTICE_PATHS = {
        "tax_return" => ->(reference) { "/admin/returns/#{reference.source_ref_id}" },
        "operation_task" => ->(reference) { "/admin/clients/#{reference.client_source_id}" }
      }.freeze

      def initialize(company:)
        @company = company
      end

      def workspace(status: "open")
        statuses = status == "all" ? TimekeepingHistoryReconciliationItem::STATUSES : [ status ]
        items = TimekeepingHistoryReconciliationItem.where(company_id: company.id, source_instance: SOURCE, status: statuses)
                                                    .order(Arel.sql("CASE status WHEN 'open' THEN 0 ELSE 1 END"), :kind, :id)
        {
          "imports" => TimekeepingHistoryImport.where(company_id: company.id, source_instance: SOURCE).recent_first.limit(20).map { |import| import_json(import) },
          "summary" => Reconciliation.new(company: company).summary,
          "items" => items.limit(ITEM_LIMIT).includes(:disposed_by_user).map { |item| item_json(item) },
          "items_total" => items.count,
          "dispositions" => TimekeepingHistoryReconciliationItem::DISPOSITIONS,
          "practice_link_available" => tax_origin.present?
        }
      end

      # Every revision of one Tax entry, oldest first, with the practice
      # records and saved exports it is linked to and its open questions.
      def entry(source_entry_id)
        revisions = TimekeepingHistoryEntryRevision.where(company_id: company.id, source_instance: SOURCE, source_entry_id: source_entry_id)
                                                   .order(:source_revision, :id).to_a
        return nil if revisions.empty?

        current_id = StaffTimeHistory.current_revisions(company).where(source_entry_id: source_entry_id).pick(:id)
        exports = TimekeepingHistoryExport.where(company_id: company.id, source_instance: SOURCE)
                                          .where("? = ANY(entry_ids)", source_entry_id).order(:public_id, :id)
        {
          "source_entry_id" => source_entry_id,
          "revisions" => revisions.map { |revision| revision_json(revision, current_id) },
          "practice_references" => TimekeepingHistoryPracticeReference.where(company_id: company.id, source_instance: SOURCE, source_entry_id: source_entry_id)
                                                                      .order(:kind, :source_ref_id).map { |reference| reference_json(reference) },
          "exports" => exports.map { |export| export_json(export) },
          "items" => TimekeepingHistoryReconciliationItem.where(company_id: company.id, source_instance: SOURCE, source_entry_id: source_entry_id)
                                                         .order(:id).includes(:disposed_by_user).map { |item| item_json(item) }
        }
      end

      def import_json(import)
        {
          "id" => import.id.to_s, "export_id" => import.export_id, "status" => import.status,
          "range_start" => import.range_start.iso8601, "range_end" => import.range_end.iso8601,
          "chunk_count" => import.chunk_count, "next_chunk" => import.next_chunk,
          "expected" => import.manifest["expected"], "received" => import.counts.slice(*EXPECTED_KEYS, "by_approval_status"),
          "changes" => import.counts.except(*EXPECTED_KEYS, "by_approval_status"),
          "failed_attempts" => import.failed_attempts, "last_error_message" => import.last_error_message,
          "last_failed_at" => import.last_failed_at&.iso8601, "started_at" => import.created_at.iso8601,
          "completed_at" => import.completed_at&.iso8601, "stopped_at" => import.stopped_at&.iso8601, "stop_reason" => import.stop_reason
        }
      end

      def item_json(item)
        {
          "id" => item.id.to_s, "kind" => item.kind, "subject_key" => item.subject_key, "status" => item.status,
          "source_entry_id" => item.source_entry_id, "detail" => item.detail, "allowed_dispositions" => item.allowed_dispositions,
          "disposition" => item.disposition, "disposition_reason" => item.disposition_reason,
          "disposed_by" => item.disposed_by_user && (item.disposed_by_user.name.presence || item.disposed_by_user.email),
          "disposed_at" => item.disposed_at&.iso8601, "updated_at" => item.updated_at.iso8601
        }
      end

      private

      attr_reader :company

      def revision_json(revision, current_id)
        {
          "id" => revision.id.to_s, "revision" => revision.source_revision, "acceptance" => revision.acceptance,
          "current" => revision.id == current_id, "work_date" => revision.work_date.iso8601, "tax_user_id" => revision.tax_user_id,
          "staff_role" => revision.staff_role, "recorded_minutes" => revision.recorded_minutes, "break_minutes" => revision.break_minutes,
          "clock_in_at" => revision.clock_in_at&.iso8601, "clock_out_at" => revision.clock_out_at&.iso8601,
          "entry_method" => revision.entry_method, "entry_status" => revision.entry_status, "approval_status" => revision.approval_status,
          "overtime_status" => revision.overtime_status, "client_source_id" => revision.client_source_id,
          "category_source_id" => revision.category_source_id, "task_source_id" => revision.task_source_id,
          "period_type" => revision.period_type, "period_start" => revision.period_start&.iso8601,
          "locked_at" => revision.locked_at&.iso8601, "allocations" => revision.allocations, "correction" => revision.correction,
          "payload_checksum" => revision.payload_checksum, "imported_at" => revision.created_at.iso8601
        }
      end

      def reference_json(reference)
        path = PRACTICE_PATHS.fetch(reference.kind).call(reference)
        {
          "id" => reference.id.to_s, "kind" => reference.kind, "source_ref_id" => reference.source_ref_id,
          "client_source_id" => reference.client_source_id, "label" => reference.label, "status" => reference.ref_status,
          "practice_path" => path, "practice_url" => tax_origin && "#{tax_origin}#{path}"
        }
      end

      def export_json(export)
        {
          "public_id" => export.public_id, "export_type" => export.export_type, "tax_checksum" => export.tax_checksum,
          "state" => export.state, "protects_entries" => export.protects_entries, "generated_at" => export.generated_at.iso8601,
          "stale_at" => export.stale_at&.iso8601, "stale_reason" => export.stale_reason,
          "start_date" => export.start_date.iso8601, "end_date" => export.end_date.iso8601
        }
      end

      # The Tax web origin, from the configured staff entrance.
      def tax_origin
        return @tax_origin if defined?(@tax_origin)

        url = TaxStaffAccess::EntranceUrl.resolve
        uri = url && URI.parse(url)
        @tax_origin = uri ? "#{uri.scheme}://#{uri.host}#{":#{uri.port}" unless uri.port == uri.default_port}" : nil
      rescue URI::InvalidURIError
        @tax_origin = nil
      end
    end
  end
end
