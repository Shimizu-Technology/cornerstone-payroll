# frozen_string_literal: true

module TaxReturns
  # The notice is both the durable request receipt and the email outbox entry.
  # Its outcome is read from the notice itself, including after a lost reply.
  module BillDelivery
    KIND = "bill_delivery"
    DEDUPE_PREFIX = "tax-bill-"
    TEMPLATE = "bill_ready"
    SUBJECT = "Your bill is ready"
    REQUEST_KEY = /\A[0-9a-f]{32}\z/i
    INVOICE_MESSAGE = "This return is billed through Invoices. Use that invoice so the client gets one bill."
    DETACHED_INVOICE_MESSAGE = "An invoice from this return is still in Invoices. Keep using it, or void it before sending a new bill."

    module_function

    def scope(tax_return)
      TaxPracticeNotification.for_organization(tax_return.organization_id).where(tax_return_id: tax_return.id, kind: KIND)
        .where("dedupe_key LIKE ?", "#{DEDUPE_PREFIX}%")
    end

    def notice?(notice)
      notice.kind == KIND && notice.dedupe_key.to_s.start_with?(DEDUPE_PREFIX) && notice.channel == "email"
    end

    def latest(tax_return)
      scope(tax_return).order(id: :desc).first
    end

    def previous_request(tax_return, key)
      scope(tax_return).find_by(dedupe_key: dedupe_key(tax_return, key))
    end

    def dedupe_key(tax_return, key)
      "#{DEDUPE_PREFIX}#{tax_return.id}-#{key.downcase}"
    end

    def billed_directly?(tax_return)
      scope(tax_return).where(status: %w[pending sent]).or(
        scope(tax_return).where("metadata ->> 'method' = 'portal'")
      ).exists?
    end

    # Unlinking leaves the invoice in Invoices. It can still be issued there,
    # so it has to be voided before switching to a bill from the return.
    def detached_invoice?(tax_return)
      ids = tax_return.workflow_events.where(event_type: "payment_updated")
        .where("metadata ? 'unlinked_bill_invoice_id'").pluck(Arel.sql("metadata ->> 'unlinked_bill_invoice_id'"))
      Invoice.where(id: ids, organization_id: tax_return.organization_id, tax_practice_origin: true)
        .where.not(status: "voided").exists?
    end

    def portal_url(tax_return, organization)
      client = tax_return.tax_client
      return if client.archived? || !StageNoticeDelivery.client_portal_on?(organization.id)

      has_login = StageNotice.own_portal_logins(organization.id, client.id).any? do |link|
        TaxPortal::ActingLinkAuthority.new(link: link, tax_client: client).taxpayer_decision.allowed?
      end
      TaxPortalOriginRegistry.portal_origin(organization.portal_host_label) if has_login
    end

    def preview(tax_return, organization:, bill: Bill.for(tax_return))
      client = tax_return.tax_client
      method = if portal_url(tax_return, organization)
        "portal"
      elsif client.email.present?
        "pdf"
      else
        "print"
      end
      reason = if method == "print"
        "no_email_on_file"
      else
        StageNotice.recipient_skip_reason(tax_return, client, client_must_act: true) ||
          StageNotice.gate_reason(organization) || StageNotice.demo_reason(organization, client) || staging_skip_reason(method, client)
      end
      {
        method: method, skip_reason: reason, skip_label: StageNotice::SKIP_REASONS[reason],
        show_return: method == "portal" && !tax_return.portal_visible, balance_cents: bill.balance_cents,
        test_capture: reason.nil? && test_capture?
      }
    end

    def test_capture?
      PortalNotifications::Transport.capture? || LocalDeployment.local?
    end

    def staging_skip_reason(method, client)
      return if test_capture? || !StagingOutboundPolicy.staging?
      return "bill_pdf_attachments_off" if method == "pdf"

      "not_delivered_here" unless StagingOutboundPolicy.mail_payload({ to: client.email })
    end

    def payload(tax_return, notice, organization:, bill: Bill.for(tax_return))
      shown = tax_return.bill_shared && tax_return.portal_visible && !bill.voided? &&
        (bill.fee_cents.positive? || tax_return.payment_status == "waived") && portal_url(tax_return, organization).present?
      {
        portal_shown: shown,
        billed_directly: notice.present? && billed_directly?(tax_return),
        blocked_by_invoice: !tax_return.linked_invoice_id && detached_invoice?(tax_return),
        last: (outcome(notice, bill) if notice)
      }
    end

    def outcome(notice, bill)
      method = notice.metadata.fetch("method")
      status = if method == "print"
        "printed"
      elsif !notice.metadata["captured"]
        notice.status
      else
        "captured"
      end
      {
        id: notice.id, method: method, status: status, at: (notice.sent_at || notice.created_at).iso8601,
        deliver_after: notice.deliver_after&.iso8601, skip_label: StageNotice::SKIP_REASONS[notice.skip_reason],
        changed: !matches_bill?(notice, bill)
      }
    end

    # Called under the return lock, inside the same transaction as the staff audit.
    def record!(tax_return, organization:, due_on:, plan:, key:, actor:)
      now = Time.current
      method = plan.fetch(:method)
      reason = plan[:skip_reason] unless method == "print"
      changes = { bill_due_on: due_on }
      changes.merge!(bill_shared: true, portal_visible: true) if method == "portal"
      tax_return.update!(changes)
      bill = Bill.from_return(tax_return, source: "return")
      notice = TaxPracticeNotification.create!(
        organization: organization, tax_client: tax_return.tax_client, tax_return: tax_return, kind: KIND,
        channel: method == "print" ? "manual" : "email", status: method == "print" ? "sent" : reason ? "skipped" : "pending",
        skip_reason: reason, recipient_email: (StageNotice.usable_address(tax_return.tax_client) unless method == "print"),
        subject: SUBJECT, deliver_after: (now + StageNotice::HOLD if method != "print"), dedupe_key: dedupe_key(tax_return, key),
        created_by: actor, metadata: { method: method, fee_cents: bill.fee_cents, paid_cents: bill.paid_cents,
          due_on: bill.due_on&.iso8601 }
      )
      TaxReturnWorkflowEvent.record!(tax_return, actor, "bill_prepared", history_line(method, reason),
        metadata: { tax_practice_notification_id: notice.id })
      StageNotice.audit_hold!(organization, [ notice ], actor) if reason == "email_on_hold"
      StageNotice.schedule_deliveries([ notice ]) if notice.status == "pending"
      notice
    end

    def history_line(method, reason)
      return "Bill prepared for print" if method == "print"
      return "Bill saved and email queued" if reason.nil?

      method == "portal" ? "Bill shown to the client without email" : "Bill saved without sending email"
    end

    def matches_bill?(notice, bill)
      notice.metadata.values_at("fee_cents", "paid_cents", "due_on") == [ bill.fee_cents, bill.paid_cents, bill.due_on&.iso8601 ]
    end

    def delivery_skip_reason(notice, tax_return, portal_url:)
      return "bill_no_longer_owed" unless tax_return && !tax_return.linked_invoice_id

      bill = Bill.from_return(tax_return, source: "return")
      return "bill_no_longer_owed" unless bill.balance_cents.positive?
      return "bill_changed" unless matches_bill?(notice, bill)

      return "bill_email_changed" if StageNotice.usable_address(tax_return.tax_client)&.downcase != notice.recipient_email
      method = notice.metadata["method"]
      if method == "portal" && !(tax_return.portal_visible && tax_return.bill_shared && portal_url)
        return "bill_no_longer_shown"
      end
      staging_skip_reason(method, tax_return.tax_client)
    end
  end
end
