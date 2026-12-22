# frozen_string_literal: true

module EmployeeDocuments
  # Provider delivery events (delivered, delayed, bounced, complained) for
  # employee document notices (M4-5) and contractor W-9 invites (onboarding
  # slice 6, W-9 only).
  #
  # Every verified webhook event is stored first (EmailProviderEvent, unique
  # on the Svix event id, so a replay changes nothing), and only then matched
  # to the notice or W-9 invite whose provider_message_id it names. A record
  # saves that id when the send commits, which can be after a fast bounce
  # arrives, so the send commit and the periodic sweep
  # (DispatchEmployeeTaxFormNoticesJob) reconcile any stored events too.
  #
  # Events apply oldest first. An event older than the one already applied
  # never overwrites it, a bounce or complaint is final, and a later
  # "delayed" never hides a delivery. Events for other email (staff and
  # client notifications) match no tracked record and are pruned after
  # EmailProviderEvent::RETENTION.
  module NoticeDeliveryEvent
    RANK = { "unknown" => 0, "delayed" => 1, "delivered" => 2, "bounced" => 3, "complained" => 3 }.freeze
    INVITE_RANK = {
      "unknown" => 0, "sent" => 0, "captured" => 0, "skipped" => 0, "failed" => 0,
      "delayed" => 1, "delivered" => 2, "bounced" => 3, "complained" => 3
    }.freeze
    WEBHOOK_INVITE_STATUSES = %w[delayed delivered bounced complained].freeze
    PROVIDER = "resend"
    SWEEP_LIMIT = 500

    module_function

    # Stores one verified event and applies it when its notice is known.
    # Returns the stored event, or nil for a replay of an event already kept.
    def record!(event_id:, event_type:, message_id:, status:, bounce_type: nil, occurred_at: nil)
      event = store!(event_id: event_id, event_type: event_type, message_id: message_id, status: status,
        bounce_type: bounce_type, occurred_at: occurred_at)
      reconcile!(event.provider_message_id) if event&.delivery_status && event.provider_message_id
      event
    end

    def store!(event_id:, event_type:, message_id:, status:, bounce_type:, occurred_at:)
      status = nil unless EmailProviderEvent::DELIVERY_STATUSES.include?(status)
      now = Time.current
      row = {
        provider: PROVIDER, event_id: event_id.to_s.first(255), event_type: event_type.to_s.first(100).presence || "unknown",
        provider_message_id: (message_id.first(255).presence if message_id.is_a?(String)), delivery_status: status,
        bounce_type: (bounce_type.to_s.first(64).presence if status == "bounced"),
        occurred_at: parse_time(occurred_at) || now, created_at: now, updated_at: now
      }
      inserted = EmailProviderEvent.insert_all([ row ], unique_by: :idx_email_provider_events_once, returning: %w[id])
      id = inserted.rows.first&.first
      EmailProviderEvent.find(id) if id
    end

    # Applies the stored, not yet applied events for one provider message id
    # to its document notice or W-9 invite, oldest first. Returns the matched
    # record, or nil when none has that id yet (the events wait for it).
    def reconcile!(message_id)
      return unless message_id.is_a?(String) && message_id.present?

      within_scope do |company_id|
        reconcile_notice!(message_id, company_id) || reconcile_w9_invite!(message_id, company_id)
      end
    end

    def reconcile_notice!(message_id, company_id)
      EmployeeDocumentNotice.transaction do
        notices = EmployeeDocumentNotice.where(provider_message_id: message_id)
        notices = notices.where(company_id: company_id) if company_id
        notice = notices.lock.first
        next unless notice

        events = EmailProviderEvent.unapplied.where(provider: PROVIDER, provider_message_id: message_id)
          .order(:occurred_at, :id).lock.to_a
        events.each do |event|
          PaperTaxFormFollowUp.record!(notice, event)
          apply!(notice, event)
          event.update!(applied_at: Time.current)
        end
        notice
      end
    end

    def reconcile_w9_invite!(message_id, company_id)
      EmployeeW9Invite.transaction do
        invites = EmployeeW9Invite.where(provider_message_id: message_id)
        invites = invites.where(company_id: company_id) if company_id
        invite_company_id = invites.pick(:company_id)
        next unless invite_company_id

        # Company before invite, as every W-9 link action locks them. The
        # audit row below also locks the company.
        EmployeeLinks.lock_company!(invite_company_id)
        invite = invites.lock.first
        next unless invite

        events = EmailProviderEvent.unapplied.where(provider: PROVIDER, provider_message_id: message_id)
          .order(:occurred_at, :id).lock.to_a
        events.each do |event|
          apply_w9_invite!(invite, event)
          event.update!(applied_at: Time.current)
        end
        invite
      end
    end

    # Reconciles stored events whose notice or W-9 invite now has their
    # provider id, and prunes events kept past retention. Run by the sweep.
    def sweep!(limit: SWEEP_LIMIT)
      TenantScope.as_system(reason: "Reconcile stored email provider events with employee document notices and W-9 invites") do
        notice_ids = EmailProviderEvent.unapplied.where(provider: PROVIDER)
          .where(provider_message_id: EmployeeDocumentNotice.where.not(provider_message_id: nil).select(:provider_message_id))
          .order(:provider_message_id).distinct.limit(limit).pluck(:provider_message_id)
        invite_ids = EmailProviderEvent.unapplied.where(provider: PROVIDER)
          .where(provider_message_id: EmployeeW9Invite.where.not(provider_message_id: nil).select(:provider_message_id))
          .order(:provider_message_id).distinct.limit(limit).pluck(:provider_message_id)
        ids = (notice_ids + invite_ids).uniq
        ids.each { |id| reconcile!(id) }
        EmailProviderEvent.where(created_at: ...EmailProviderEvent::RETENTION.ago).in_batches(of: 1_000).delete_all
        ids.size
      end
    end

    # The webhook and the sweep run unscoped and match across companies; a
    # send commit runs inside its company's scope and keeps to it.
    def within_scope
      context = TenantScope.current
      return yield(context.mode == "company" ? context.company_id : nil) if context

      TenantScope.as_system(reason: "Match an email provider delivery event to its document notice or W-9 invite") { yield nil }
    end

    def apply!(notice, event)
      status = event.delivery_status
      return false if EmployeeDocumentNotice::FINAL_DELIVERY_STATUSES.include?(notice.delivery_status)
      return false if notice.delivery_event_at && event.occurred_at < notice.delivery_event_at
      return false if RANK.fetch(status) < RANK.fetch(notice.delivery_status)

      notice.update!(delivery_status: status, delivery_event_at: event.occurred_at,
        bounce_type: (event.bounce_type if status == "bounced"))
      audit_problem!(notice) if EmployeeDocumentNotice::FINAL_DELIVERY_STATUSES.include?(status)
      true
    end

    def apply_w9_invite!(invite, event)
      status = event.event_type == "email.failed" ? "failed" : event.delivery_status
      return false if invite.delivery_blocked?

      # A transient/soft bounce does not permanently block the address and may
      # be superseded by a newer provider event (e.g. later delivery or hard bounce).
      current_is_provider = WEBHOOK_INVITE_STATUSES.include?(invite.delivery_status) ||
        (invite.delivery_status == "failed" && invite.provider_message_id.present?)
      if current_is_provider && invite.delivery_status_at && event.occurred_at < invite.delivery_status_at
        return false
      end

      unless invite.delivery_status == "bounced" && !invite.delivery_blocked?
        incoming_rank = status == "failed" ? 2 : INVITE_RANK.fetch(status)
        current_rank = (invite.delivery_status == "failed" && invite.provider_message_id.present?) ? 2 : INVITE_RANK.fetch(invite.delivery_status)
        return false if incoming_rank < current_rank
      end

      invite.update!(delivery_status: status, delivery_status_at: event.occurred_at,
        bounce_type: (event.bounce_type if status == "bounced"))
      audit_w9_invite_problem!(invite) if EmployeeW9Invite::FINAL_DELIVERY_STATUSES.include?(status)
      true
    end

    def parse_time(value)
      Time.zone.parse(value.to_s) if value.is_a?(String) && value.present?
    rescue ArgumentError
      nil
    end

    # A bounce or complaint is recorded for staff, without the address.
    def audit_problem!(notice)
      company = notice.company
      source = TaxFormNotice.tax_form_kind?(notice.kind) ? "employee_tax_forms" : "employee_pay_stubs"
      AuditLog.record!(
        actor: AuditActor.system_job(name), organization_id: company.organization_id, company_id: company.id,
        action: "#{source}#notice_#{notice.delivery_status}", record_type: "EmployeeDocumentNotice",
        record_id: notice.id, subject_name: notice.employee&.display_name, event_category: "employee_portal",
        metadata: { employee_document_id: notice.employee_document_id, employee_id: notice.employee_id,
                    notice_kind: notice.kind, bounce_type: notice.bounce_type }.compact
      )
    end

    # A bounced or spam-reported W-9 invite is recorded without the address.
    def audit_w9_invite_problem!(invite)
      company = invite.company
      AuditLog.record!(
        actor: AuditActor.system_job(name), organization_id: company.organization_id, company_id: company.id,
        action: "employee_w9#invite_#{invite.delivery_status}", record_type: "EmployeeW9Invite",
        record_id: invite.id, subject_name: invite.employee&.display_name, event_category: "compliance",
        metadata: { employee_id: invite.employee_id, bounce_type: invite.bounce_type }.compact
      )
    end
  end
end
