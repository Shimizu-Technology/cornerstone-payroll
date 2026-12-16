# frozen_string_literal: true

module AgencyNotices
  class Serializer
    class << self
      def summary(notice, today: PayrollBusinessClock.today, module_enabled: nil, active_doc_count: nil, proof_doc_count: nil)
        enabled = module_enabled.nil? ? ModuleSwitch.on?(notice.company, AgencyNotice::SWITCH_KEY) : module_enabled
        active_count = active_doc_count.nil? ? notice.notice_documents.size : active_doc_count
        proof_count = proof_doc_count.nil? ? proof_document_ids_for(notice).size : proof_doc_count
        warning = notice.routing_warning?

        {
          id: notice.id,
          company_id: notice.company_id,
          company_name: notice.company.name,
          is_demo: notice.company.demo?,
          module_enabled: enabled,
          agency: notice.agency,
          agency_label: notice.agency_label,
          notice_code: notice.notice_code,
          title: notice.title,
          tax_year: notice.tax_year,
          quarter: notice.quarter,
          notice_date: notice.notice_date.iso8601,
          received_on: notice.received_on.iso8601,
          response_due_on: notice.response_due_on&.iso8601,
          overdue: notice.overdue?(today),
          due_soon: notice.due_soon?(today),
          eastern_time_cutoff_warning: notice.eastern_time_cutoff_warning?,
          eastern_time_cutoff_message: notice.eastern_time_cutoff_warning? ? RoutingCue::EASTERN_TIME_CUTOFF_MESSAGE : nil,
          routing_warning: warning,
          routing_warning_message: warning ? RoutingCue::ROUTING_WARNING_MESSAGE : nil,
          status: notice.status,
          disposition: notice.disposition,
          resolution_summary: notice.resolution_summary,
          receipt_reference: notice.receipt_reference,
          assigned_to_id: notice.assigned_to_id,
          assigned_to_name: notice.assigned_to&.name,
          created_by_id: notice.created_by_id,
          created_by_name: notice.created_by&.name,
          resolved_by_id: notice.resolved_by_id,
          resolved_by_name: notice.resolved_by&.name,
          resolved_at: notice.resolved_at&.iso8601,
          linked_filing_record_id: notice.linked_filing_record_id,
          linked_w2c_batch_id: notice.linked_w2c_batch_id,
          linked_w2c_batch: serialize_w2c_batch(notice.linked_w2c_batch),
          linked_form_941x_id: notice.linked_form_941x_id,
          linked_form_941x: serialize_form_941x(notice.linked_form_941x),
          active_document_count: active_count,
          proof_document_count: proof_count,
          lock_version: notice.lock_version,
          created_at: notice.created_at.iso8601,
          updated_at: notice.updated_at.iso8601
        }
      end

      def detail(notice, today: PayrollBusinessClock.today, module_enabled: nil)
        active_links = notice.notice_documents.includes(:attached_by, :client_document).to_a
        events = notice.events.includes(:actor, :client_document).to_a
        active_by_doc_id = active_links.index_by(&:client_document_id)
        proof_docs = build_proof_history(active_links, events, active_by_doc_id)

        summary(
          notice,
          today: today,
          module_enabled: module_enabled,
          active_doc_count: active_links.size,
          proof_doc_count: proof_docs.size
        ).merge(
          linked_filing_record: serialize_filing_record(notice.linked_filing_record),
          documents: active_links.map { |link| serialize_active_document(link) },
          proof_history_documents: proof_docs,
          events: events.map { |event| serialize_event(event) }
        )
      end

      def serialize_filing_record(record)
        return nil unless record

        {
          id: record.id,
          filing_type: record.filing_type,
          display_name: record.display_name,
          agency: record.agency,
          agency_label: record.agency_label,
          tax_year: record.tax_year,
          quarter: record.quarter,
          filing_kind: record.filing_kind,
          sequence_number: record.sequence_number,
          status: record.status,
          confirmation_number: record.confirmation_number,
          submitted_at: record.submitted_at&.iso8601
        }
      end

      def serialize_w2c_batch(batch)
        return nil unless batch

        {
          id: batch.id,
          tax_year: batch.tax_year,
          sequence_number: batch.sequence_number,
          target_agencies: batch.target_agencies,
          status: batch.status,
          status_label: w2c_batch_status_label(batch),
          label: batch.display_name
        }
      end

      def w2c_batch_status_label(batch)
        if batch.status == "filed"
          if batch.combined?
            ssa_state = w2c_agency_filing_state(batch.ssa_filing_record)
            drt_state = w2c_agency_filing_state(batch.drt_filing_record)
            return "filed" if ssa_state == "filed" && drt_state == "filed"

            return "SSA #{ssa_state} · Guam DRT #{drt_state}"
          elsif batch.targets?("ssa")
            ssa_state = w2c_agency_filing_state(batch.ssa_filing_record)
            return ssa_state == "filed" ? "filed" : "SSA #{ssa_state}"
          elsif batch.targets?("drt")
            drt_state = w2c_agency_filing_state(batch.drt_filing_record)
            return drt_state == "filed" ? "filed" : "Guam DRT #{drt_state}"
          end
        end

        batch.status.to_s.tr("_", " ")
      end

      def w2c_agency_filing_state(record)
        return "pending" if record.nil?
        return "rejected" if record.status == "rejected"
        return "needs correction" if record.status == "needs_correction"

        "filed"
      end

      def serialize_form_941x(correction)
        return nil unless correction

        {
          id: correction.id,
          tax_year: correction.tax_year,
          quarter: correction.quarter,
          sequence_number: correction.sequence_number,
          process_type: correction.process_type,
          amendment_track: correction.amendment_track,
          status: correction.status,
          irs_disposition: correction.irs_disposition,
          label: correction.label
        }
      end

      private

      def proof_document_ids_for(notice)
        active_ids = notice.notice_documents.map(&:client_document_id)
        event_ids = notice.events.filter_map do |event|
          event.client_document_id if AgencyNoticeEvent::PROOF_EVENT_TYPES.include?(event.event_type)
        end
        (active_ids + event_ids).uniq
      end

      def serialize_active_document(link)
        doc = link.client_document
        {
          id: link.id,
          client_document_id: doc.id,
          role: link.role,
          title: doc.title,
          file_name: doc.file_name,
          content_type: doc.content_type,
          file_size: doc.file_size,
          category: doc.category,
          visible_to_client: doc.visible_to_client,
          evidence_retained: doc.evidence_retained,
          scan_status: doc.scan_status,
          attached_by_id: link.attached_by_id,
          attached_by_name: link.attached_by&.name,
          attached_at: link.created_at.iso8601
        }
      end

      def build_proof_history(active_links, events, active_by_doc_id)
        docs_by_id = {}
        first_attached = {}
        last_unlinked = {}
        last_role = {}

        active_links.each do |link|
          docs_by_id[link.client_document_id] = link.client_document
          first_attached[link.client_document_id] ||= link.created_at
          last_role[link.client_document_id] = link.role
        end

        events.sort_by { |event| [ event.occurred_at, event.id ] }.each do |event|
          next unless AgencyNoticeEvent::PROOF_EVENT_TYPES.include?(event.event_type) &&
            event.client_document_id && event.client_document

          doc_id = event.client_document_id
          docs_by_id[doc_id] ||= event.client_document
          role = event.metadata&.dig("role")
          if event.event_type == "document_attached"
            first_attached[doc_id] = [ first_attached[doc_id], event.occurred_at ].compact.min
            last_role[doc_id] = role if role.present?
          elsif event.event_type == "document_unlinked"
            last_unlinked[doc_id] = [ last_unlinked[doc_id], event.occurred_at ].compact.max
            last_role[doc_id] = role if role.present?
          end
        end

        docs_by_id.values.sort_by { |doc| [ first_attached[doc.id] || doc.created_at, doc.id ] }.map do |doc|
          active_link = active_by_doc_id[doc.id]
          {
            client_document_id: doc.id,
            title: doc.title,
            file_name: doc.file_name,
            content_type: doc.content_type,
            file_size: doc.file_size,
            category: doc.category,
            visible_to_client: doc.visible_to_client,
            evidence_retained: doc.evidence_retained,
            scan_status: doc.scan_status,
            role: active_link&.role || last_role[doc.id] || "supporting_evidence",
            active: active_link.present?,
            first_attached_at: (first_attached[doc.id] || doc.created_at).iso8601,
            last_unlinked_at: last_unlinked[doc.id]&.iso8601
          }
        end
      end

      def serialize_event(event)
        {
          id: event.id,
          event_type: event.event_type,
          actor_id: event.actor_id,
          actor_name: event.actor&.name,
          client_document_id: event.client_document_id,
          document_file_name: event.client_document&.file_name || event.metadata["file_name"],
          document_title: event.client_document&.title || event.metadata["title"],
          from_status: event.from_status,
          to_status: event.to_status,
          note: event.note,
          metadata: event.metadata,
          occurred_at: event.occurred_at.iso8601,
          created_at: event.created_at.iso8601
        }
      end
    end
  end
end
