# frozen_string_literal: true

module AgencyNotices
  class NoticeService
    class Error < StandardError; end
    class ValidationError < Error; end
    class Conflict < Error; end
    class NotFound < Error; end

    MAX_BIGINT = (2**63) - 1

    def self.write_access_allowed?(actor:, company:)
      return false unless actor && company

      ApplicationRecord.uncached do
        actor.active? && actor.payroll_access_allowed? &&
          !company.practice_copy? && !company.legacy_demo? &&
          company.active? && company.organization&.active? &&
          company.organization_id == actor.organization_id &&
          StaffRolePolicy.allowed?(actor, :manage_filing_review, company: company) &&
          CompanyStaffAccess.active_staff_for_company?(
            user_id: actor.id,
            company: company,
            capability: :manage_filing_review
          )
      end
    end

    def initialize(actor:, ip_address: nil, user_agent: nil, expected_organization_id: nil)
      @actor = actor
      @ip_address = ip_address
      @user_agent = user_agent
      @expected_organization_id = expected_organization_id
    end

    def create!(company:, attributes:, &revalidate)
      attrs = attributes.to_h.symbolize_keys
      parsed_assignee_id = parse_assigned_to_id!(attrs[:assigned_to_id])
      parsed_w2c_batch_id = parse_optional_bigint_id!(attrs[:linked_w2c_batch_id], label: "W-2c batch ID")
      parsed_form_941x_id = parse_optional_bigint_id!(attrs[:linked_form_941x_id], label: "Form 941-X correction ID")
      with_notice_write_locks(company: company, locked_assignee_id: parsed_assignee_id) do |locked|
        locked_company = locked.fetch(:company)
        locked_actor = locked.fetch(:actor)
        revalidate&.call(locked_company, locked_actor)
        ensure_switch_on!(locked.fetch(:activations))

        now = Time.current
        notice = AgencyNotice.new(
          company: locked_company,
          created_by: locked_actor || @actor,
          agency: attrs[:agency],
          notice_code: attrs[:notice_code],
          title: attrs[:title],
          tax_year: attrs[:tax_year].presence,
          quarter: attrs[:quarter].presence,
          notice_date: attrs[:notice_date],
          received_on: attrs[:received_on],
          response_due_on: attrs[:response_due_on].presence,
          assigned_to_id: parsed_assignee_id,
          linked_filing_record_id: attrs[:linked_filing_record_id].presence,
          linked_w2c_batch_id: parsed_w2c_batch_id,
          linked_form_941x_id: parsed_form_941x_id,
          receipt_reference: attrs[:receipt_reference].presence,
          status: "open"
        )
        notice.save!

        notice.events.create!(
          company: locked_company,
          actor: locked_actor || @actor,
          event_type: "created",
          to_status: notice.status,
          note: attrs[:note].to_s.strip.presence,
          metadata: {
            agency: notice.agency,
            notice_code: notice.notice_code,
            response_due_on: notice.response_due_on&.iso8601,
            linked_filing_record_id: notice.linked_filing_record_id,
            linked_w2c_batch_id: notice.linked_w2c_batch_id,
            linked_w2c_batch_label: notice.linked_w2c_batch&.display_name,
            linked_form_941x_id: notice.linked_form_941x_id,
            linked_form_941x_label: notice.linked_form_941x&.label,
            routing_warning: notice.routing_warning?
          }.compact,
          occurred_at: now
        )

        if notice.assigned_to_id.present?
          notice.events.create!(
            company: locked_company,
            actor: locked_actor || @actor,
            event_type: "assigned",
            metadata: {
              from_assigned_to_id: nil,
              to_assigned_to_id: notice.assigned_to_id,
              to_assigned_to_name: notice.assigned_to&.name
            },
            occurred_at: now
          )
        end

        audit!(
          notice: notice,
          action: "agency_notices#create",
          metadata: {
            agency: notice.agency,
            notice_code: notice.notice_code,
            assigned_to_id: notice.assigned_to_id,
            linked_w2c_batch_id: notice.linked_w2c_batch_id,
            linked_form_941x_id: notice.linked_form_941x_id,
            routing_warning: notice.routing_warning?
          }.compact
        )
        notice
      end
    end

    def update!(notice:, attributes:, &revalidate)
      attrs = attributes.to_h.symbolize_keys
      assignee_provided = attrs.key?(:assigned_to_id)
      parsed_assignee_id = assignee_provided ? parse_assigned_to_id!(attrs[:assigned_to_id]) : nil
      w2c_provided = attrs.key?(:linked_w2c_batch_id)
      parsed_w2c_batch_id = w2c_provided ? parse_optional_bigint_id!(attrs[:linked_w2c_batch_id], label: "W-2c batch ID") : nil
      form_941x_provided = attrs.key?(:linked_form_941x_id)
      parsed_form_941x_id = form_941x_provided ? parse_optional_bigint_id!(attrs[:linked_form_941x_id], label: "Form 941-X correction ID") : nil
      with_notice_write_locks(company: notice.company, locked_assignee_id: parsed_assignee_id) do |locked|
        locked_company = locked.fetch(:company)
        locked_actor = locked.fetch(:actor)
        revalidate&.call(locked_company, locked_actor)
        ensure_switch_on!(locked.fetch(:activations))

        fresh = AgencyNotice.lock.find_by!(id: notice.id, company_id: locked_company.id)
        fresh.company = locked_company
        note_text = attrs.delete(:note).to_s.strip.presence
        expected_lock_version = parse_lock_version!(attrs[:lock_version])
        if fresh.lock_version != expected_lock_version
          raise ActiveRecord::StaleObjectError.new(fresh, "update")
        end

        old_status = fresh.status
        old_assignee_id = fresh.assigned_to_id
        old_receipt = fresh.receipt_reference
        old_linked_w2c_batch_id = fresh.linked_w2c_batch_id
        old_linked_form_941x_id = fresh.linked_form_941x_id
        now = Time.current

        updatable = attrs.slice(
          :agency,
          :notice_code,
          :title,
          :tax_year,
          :quarter,
          :notice_date,
          :received_on,
          :response_due_on,
          :status,
          :disposition,
          :resolution_summary,
          :receipt_reference,
          :linked_filing_record_id
        )

        %i[tax_year quarter response_due_on disposition resolution_summary receipt_reference linked_filing_record_id].each do |key|
          updatable[key] = nil if updatable.key?(key) && updatable[key].blank?
        end
        if assignee_provided
          updatable[:assigned_to_id] = parsed_assignee_id
          fresh.revalidate_assignee = parsed_assignee_id.present?
        end
        updatable[:linked_w2c_batch_id] = parsed_w2c_batch_id if w2c_provided
        updatable[:linked_form_941x_id] = parsed_form_941x_id if form_941x_provided

        fresh.assign_attributes(updatable)
        apply_status_transition_fields!(fresh, old_status: old_status, now: now, actor: locked_actor || @actor)
        fresh.save!

        amendment_link_metadata = build_amendment_link_metadata(
          notice: fresh,
          old_linked_w2c_batch_id: old_linked_w2c_batch_id,
          old_linked_form_941x_id: old_linked_form_941x_id
        )

        record_update_events!(
          notice: fresh,
          company: locked_company,
          actor: locked_actor || @actor,
          old_status: old_status,
          old_assignee_id: old_assignee_id,
          old_receipt: old_receipt,
          amendment_link_metadata: amendment_link_metadata,
          note_text: note_text,
          now: now
        )

        audit!(
          notice: fresh,
          action: "agency_notices#update",
          metadata: {
            from_status: old_status,
            to_status: fresh.status,
            from_assigned_to_id: old_assignee_id,
            to_assigned_to_id: fresh.assigned_to_id,
            disposition: fresh.disposition,
            receipt_reference: fresh.receipt_reference
          }.compact.merge(amendment_link_metadata)
        )
        fresh
      end
    end

    def add_note!(notice:, note:, &revalidate)
      cleaned = note.to_s.strip
      raise Error, "Enter a note before saving" if cleaned.blank?
      raise Error, "Note must be 5,000 characters or fewer" if cleaned.length > 5000

      with_notice_write_locks(company: notice.company) do |locked|
        locked_company = locked.fetch(:company)
        locked_actor = locked.fetch(:actor)
        revalidate&.call(locked_company, locked_actor)
        ensure_switch_on!(locked.fetch(:activations))

        fresh = AgencyNotice.lock.find_by!(id: notice.id, company_id: locked_company.id)
        event = fresh.events.create!(
          company: locked_company,
          actor: locked_actor || @actor,
          event_type: "note_added",
          note: cleaned,
          metadata: {},
          occurred_at: Time.current
        )
        audit!(notice: fresh, action: "agency_notices#add_note", metadata: { event_id: event.id })
        event
      end
    end

    def upload_document!(notice:, file:, title: nil, role: nil, notes: nil, &revalidate)
      raise Error, "Choose a file to upload" unless file.present?
      unless file.respond_to?(:tempfile) && file.respond_to?(:original_filename) && file.respond_to?(:content_type)
        raise Error, "Please choose a file from your device and try again."
      end

      normalized_role = normalize_role(role, default: "notice_copy")
      ensure_switch_precheck!(notice.company)

      content_type = begin
        ClientDocumentFileValidator.new(file).validate!
      rescue ClientDocumentFileValidator::InvalidFile => e
        raise Error, "#{file.original_filename}: #{e.message}"
      end

      file_key = build_upload_file_key(notice.company_id, file.original_filename)
      storage = R2StorageService.new
      uploaded = false
      committed = false

      begin
        storage.upload(file_key, file.tempfile || file, content_type: content_type)
        uploaded = true

        link = with_notice_write_locks(company: notice.company) do |locked|
          locked_company = locked.fetch(:company)
          locked_actor = locked.fetch(:actor)
          revalidate&.call(locked_company, locked_actor)
          ensure_switch_on!(locked.fetch(:activations))

          fresh = AgencyNotice.lock.find_by!(id: notice.id, company_id: locked_company.id)
          document = ClientDocument.create!(
            company: locked_company,
            uploaded_by: locked_actor || @actor,
            title: title.to_s.strip.presence || "#{fresh.notice_code} — #{file.original_filename}",
            category: "tax_notice",
            file_name: file.original_filename,
            file_key: file_key,
            content_type: content_type,
            file_size: file.size,
            scan_status: ClientDocumentScanner.adapter.initial_status,
            notes: notes.to_s.strip.presence,
            preview_status: ClientDocument.initial_preview_status_for(file),
            visible_to_client: false,
            shared_by_staff: true,
            evidence_retained: true
          )
          document.ensure_usable_for!(:download, staff_read: false)

          attached_event = fresh.events.create!(
            company: locked_company,
            actor: locked_actor || @actor,
            event_type: "document_attached",
            client_document: document,
            metadata: {
              role: normalized_role,
              file_name: document.file_name,
              title: document.title,
              source: "upload"
            },
            occurred_at: Time.current
          )

          created_link = AgencyNoticeDocument.create!(
            company: locked_company,
            agency_notice: fresh,
            client_document: document,
            attached_event: attached_event,
            attached_by: locked_actor || @actor,
            role: normalized_role
          )

          audit!(
            notice: fresh,
            action: "agency_notices#attach_document",
            metadata: {
              client_document_id: document.id,
              role: normalized_role,
              source: "upload",
              file_name: document.file_name
            }
          )
          created_link
        end

        committed = true
        link
      rescue StandardError
        cleanup_unreferenced_upload_key!(storage, file_key) if uploaded && !committed
        raise
      end
    end

    def link_existing_document!(notice:, client_document_id:, role: nil, &revalidate)
      raise Error, "Choose a document to link" if client_document_id.blank?

      normalized_role = normalize_role(role, default: "supporting_evidence")
      attach_locked_document!(
        notice: notice,
        document_id: client_document_id,
        role: normalized_role,
        source: "linked",
        &revalidate
      )
    end

    def unlink_document!(notice:, client_document_id:, note: nil, &revalidate)
      with_notice_write_locks(company: notice.company) do |locked|
        locked_company = locked.fetch(:company)
        locked_actor = locked.fetch(:actor)
        revalidate&.call(locked_company, locked_actor)
        ensure_switch_on!(locked.fetch(:activations))

        document = ClientDocument.lock.find_by(id: client_document_id, company_id: locked_company.id)
        raise NotFound, "Document not found" unless document

        fresh = AgencyNotice.lock.find_by!(id: notice.id, company_id: locked_company.id)
        link = AgencyNoticeDocument.find_by(
          company_id: locked_company.id,
          agency_notice_id: fresh.id,
          client_document_id: document.id
        )
        raise NotFound, "Document is not currently linked to this notice" unless link

        role = link.role
        link.destroy!

        fresh.events.create!(
          company: locked_company,
          actor: locked_actor || @actor,
          event_type: "document_unlinked",
          client_document: document,
          note: note.to_s.strip.presence,
          metadata: {
            role: role,
            file_name: document.file_name,
            title: document.title
          },
          occurred_at: Time.current
        )

        audit!(
          notice: fresh,
          action: "agency_notices#unlink_document",
          metadata: {
            client_document_id: document.id,
            role: role,
            file_name: document.file_name
          }
        )
        fresh
      end
    end

    def self.downloadable_document_for(notice:, document_id:)
      raw_id = document_id.to_s
      return nil unless raw_id.match?(/\A[1-9]\d{0,18}\z/)

      doc_id = raw_id.to_i
      referenced = AgencyNoticeDocument.exists?(
        company_id: notice.company_id,
        agency_notice_id: notice.id,
        client_document_id: doc_id
      ) || AgencyNoticeEvent.where(
        company_id: notice.company_id,
        agency_notice_id: notice.id,
        event_type: AgencyNoticeEvent::PROOF_EVENT_TYPES,
        client_document_id: doc_id
      ).where.not(client_document_id: nil).exists?
      return nil unless referenced

      ClientDocument.find_by(id: doc_id, company_id: notice.company_id)
    end

    private

    # Canonical write lock chain matching OrganizationCompanyTransfer,
    # ModuleSwitch, CompanyAssignmentsController, UsersController, and
    # EmployeeLinks:
    #   Organization (FOR KEY SHARE)
    #   -> Company (FOR UPDATE)
    #   -> CompanyModuleSwitch (FOR SHARE)
    #   -> User(s) [actor + proposed assignee] in ascending id order (FOR SHARE)
    #   -> ClientDocument (FOR UPDATE, when attaching/unlinking) -> AgencyNotice (FOR UPDATE)
    def with_notice_write_locks(company:, locked_assignee_id: nil)
      unless locked_assignee_id.nil? || locked_assignee_id.is_a?(Integer)
        raise ArgumentError, "locked_assignee_id must be an Integer or nil"
      end

      expected_org_id = @expected_organization_id || company.organization_id
      user_ids = [ @actor&.id, locked_assignee_id ].compact.uniq.sort

      ModuleSwitch.with_open_locks(
        company,
        [ AgencyNotice::SWITCH_KEY ],
        expected_organization_id: expected_org_id
      ) do |locked|
        locked_users = if user_ids.any?
          ApplicationRecord.uncached do
            User.where(id: user_ids).order(:id).lock("FOR SHARE").index_by(&:id)
          end
        else
          {}
        end

        yield(
          company: locked.fetch(:company),
          activations: locked.fetch(:activations),
          actor: locked_users[@actor&.id],
          assignee: locked_assignee_id ? locked_users[locked_assignee_id] : nil,
          locked_users: locked_users
        )
      end
    end

    def parse_assigned_to_id!(raw)
      parse_optional_bigint_id!(raw, label: "assignee ID")
    end

    def parse_optional_bigint_id!(raw, label:)
      return nil if raw.nil? || raw == ""

      if raw.is_a?(Integer)
        raise ValidationError, "Invalid #{label}" unless raw.positive? && raw <= MAX_BIGINT

        return raw
      end

      if raw.is_a?(String) && raw.match?(/\A[1-9]\d{0,18}\z/)
        parsed = Integer(raw, 10)
        raise ValidationError, "Invalid #{label}" unless parsed <= MAX_BIGINT

        return parsed
      end

      raise ValidationError, "Invalid #{label}"
    end

    # Acquires locks strictly in canonical order:
    # Organization -> Company -> ModuleSwitch -> User -> ClientDocument -> AgencyNotice
    # matching ClientDocument#archive_or_destroy! so concurrent attach/archive
    # races serialize cleanly in both orderings without deadlock.
    def attach_locked_document!(notice:, document_id:, role:, source:, &revalidate)
      with_notice_write_locks(company: notice.company) do |locked|
        locked_company = locked.fetch(:company)
        locked_actor = locked.fetch(:actor)
        revalidate&.call(locked_company, locked_actor)
        ensure_switch_on!(locked.fetch(:activations))

        document = ClientDocument.find_by(id: document_id, company_id: locked_company.id)
        raise NotFound, "Document not found" unless document

        document.with_lock do
          document.ensure_usable_for!(:download, staff_read: false)
          fresh = AgencyNotice.lock.find_by!(id: notice.id, company_id: locked_company.id)

          if AgencyNoticeDocument.exists?(company_id: locked_company.id, agency_notice_id: fresh.id, client_document_id: document.id)
            raise Conflict, "This document is already attached to this notice"
          end

          document.update!(evidence_retained: true) unless document.evidence_retained?

          attached_event = fresh.events.create!(
            company: locked_company,
            actor: locked_actor || @actor,
            event_type: "document_attached",
            client_document: document,
            metadata: {
              role: role,
              file_name: document.file_name,
              title: document.title,
              source: source
            },
            occurred_at: Time.current
          )

          link = AgencyNoticeDocument.create!(
            company: locked_company,
            agency_notice: fresh,
            client_document: document,
            attached_event: attached_event,
            attached_by: locked_actor || @actor,
            role: role
          )

          audit!(
            notice: fresh,
            action: "agency_notices#attach_document",
            metadata: {
              client_document_id: document.id,
              role: role,
              source: source,
              file_name: document.file_name
            }
          )
          link
        end
      end
    end

    def ensure_switch_precheck!(company)
      return if ModuleSwitch.on?(company, AgencyNotice::SWITCH_KEY)

      raise ModuleSwitch::Off, "Corrected filings, notices & commit receipts is turned off for this company"
    end

    def ensure_switch_on!(activations)
      return if activations[AgencyNotice::SWITCH_KEY].present?

      raise ModuleSwitch::Off, "Corrected filings, notices & commit receipts is turned off for this company"
    end

    def normalize_role(role, default:)
      candidate = role.to_s.strip.presence || default
      unless AgencyNoticeDocument::ROLES.include?(candidate)
        raise Error, "Choose a valid document role"
      end

      candidate
    end

    def apply_status_transition_fields!(notice, old_status:, now:, actor: @actor)
      was_closed = AgencyNotice::CLOSED_STATUSES.include?(old_status)
      now_closed = notice.closed?

      if now_closed && !was_closed
        notice.resolved_by = actor
        notice.resolved_at = now
      elsif !now_closed && was_closed
        notice.resolved_by = nil
        notice.resolved_at = nil
        notice.disposition = nil
      end
    end

    def build_amendment_link_metadata(notice:, old_linked_w2c_batch_id:, old_linked_form_941x_id:)
      metadata = {}
      if old_linked_w2c_batch_id != notice.linked_w2c_batch_id
        metadata[:from_linked_w2c_batch_id] = old_linked_w2c_batch_id
        metadata[:to_linked_w2c_batch_id] = notice.linked_w2c_batch_id
        metadata[:to_linked_w2c_batch_label] = notice.linked_w2c_batch&.display_name
      end
      if old_linked_form_941x_id != notice.linked_form_941x_id
        metadata[:from_linked_form_941x_id] = old_linked_form_941x_id
        metadata[:to_linked_form_941x_id] = notice.linked_form_941x_id
        metadata[:to_linked_form_941x_label] = notice.linked_form_941x&.label
      end
      metadata
    end

    def amendment_link_change_summary(metadata)
      parts = []
      if metadata.key?(:to_linked_w2c_batch_id)
        parts << (metadata[:to_linked_w2c_batch_id] ? "Linked #{metadata[:to_linked_w2c_batch_label] || "W-2c batch ##{metadata[:to_linked_w2c_batch_id]}"}" : "Unlinked W-2c batch")
      end
      if metadata.key?(:to_linked_form_941x_id)
        parts << (metadata[:to_linked_form_941x_id] ? "Linked #{metadata[:to_linked_form_941x_label] || "Form 941-X ##{metadata[:to_linked_form_941x_id]}"}" : "Unlinked Form 941-X correction")
      end
      parts.join("; ").presence
    end

    def record_update_events!(notice:, company:, old_status:, old_assignee_id:, old_receipt:, amendment_link_metadata:, note_text:, now:, actor: @actor)
      status_changed = old_status != notice.status
      was_closed = AgencyNotice::CLOSED_STATUSES.include?(old_status)
      now_closed = notice.closed?
      link_summary = amendment_link_change_summary(amendment_link_metadata)

      if status_changed
        if now_closed && !was_closed
          notice.events.create!(
            company: company,
            actor: actor,
            event_type: "resolved",
            from_status: old_status,
            to_status: notice.status,
            note: note_text || notice.resolution_summary,
            metadata: {
              disposition: notice.disposition,
              receipt_reference: notice.receipt_reference
            }.compact.merge(amendment_link_metadata),
            occurred_at: now
          )
        elsif !now_closed && was_closed
          notice.events.create!(
            company: company,
            actor: actor,
            event_type: "reopened",
            from_status: old_status,
            to_status: notice.status,
            note: note_text,
            metadata: amendment_link_metadata,
            occurred_at: now
          )
        elsif notice.status == "response_sent"
          notice.events.create!(
            company: company,
            actor: actor,
            event_type: "response_recorded",
            from_status: old_status,
            to_status: notice.status,
            note: note_text,
            metadata: { receipt_reference: notice.receipt_reference }.compact.merge(amendment_link_metadata),
            occurred_at: now
          )
        else
          notice.events.create!(
            company: company,
            actor: actor,
            event_type: "status_changed",
            from_status: old_status,
            to_status: notice.status,
            note: note_text,
            metadata: amendment_link_metadata,
            occurred_at: now
          )
        end
      elsif notice.status == "response_sent" && notice.receipt_reference.present? && notice.receipt_reference != old_receipt
        notice.events.create!(
          company: company,
          actor: actor,
          event_type: "response_recorded",
          from_status: old_status,
          to_status: notice.status,
          note: note_text,
          metadata: { receipt_reference: notice.receipt_reference }.merge(amendment_link_metadata),
          occurred_at: now
        )
      elsif note_text.present? || amendment_link_metadata.any?
        combined_note = [ link_summary, note_text ].compact.join(" — ").presence
        notice.events.create!(
          company: company,
          actor: actor,
          event_type: "note_added",
          note: combined_note,
          metadata: amendment_link_metadata,
          occurred_at: now
        )
      end

      if old_assignee_id != notice.assigned_to_id
        notice.events.create!(
          company: company,
          actor: actor,
          event_type: "assigned",
          metadata: {
            from_assigned_to_id: old_assignee_id,
            to_assigned_to_id: notice.assigned_to_id,
            to_assigned_to_name: notice.assigned_to&.name
          },
          occurred_at: now
        )
      end
    end

    def parse_lock_version!(raw)
      if raw.nil? || (raw.is_a?(String) && raw.empty?)
        raise Error, "lock_version is required to update an agency notice"
      end

      if raw.is_a?(Integer)
        raise Error, "lock_version must be a non-negative integer" if raw.negative?

        return raw
      end

      if raw.is_a?(String) && raw.match?(/\A(?:0|[1-9]\d*)\z/)
        return Integer(raw, 10)
      end

      raise Error, "lock_version must be a non-negative integer"
    end

    def build_upload_file_key(company_id, original_filename)
      sanitized_name = File.basename(original_filename.to_s).gsub(/[^A-Za-z0-9.\-_]/, "_")
      StagingStoragePolicy.new_key("client_documents/company_#{company_id}/#{Time.current.strftime('%Y/%m')}/#{SecureRandom.uuid}_#{sanitized_name}")
    end

    def cleanup_unreferenced_upload_key!(storage, file_key)
      return if file_key.blank?
      return if ClientDocument.where(file_key: file_key).exists?

      storage.delete(file_key)
    rescue StandardError => e
      Rails.logger.error("Unable to clean failed agency-notice upload: #{e.class}: #{e.message}")
    end

    def audit!(notice:, action:, metadata: {}, event_category: "activity")
      AuditLog.record!(
        user: @actor,
        company_id: notice.company_id,
        organization_id: notice.company.organization_id,
        action: action,
        record_type: "agency_notices",
        record_id: notice.id,
        subject_name: "#{notice.agency_label} #{notice.notice_code} — #{notice.title}".first(255),
        metadata: metadata,
        ip_address: @ip_address,
        user_agent: @user_agent,
        event_category: event_category
      )
    end
  end
end
