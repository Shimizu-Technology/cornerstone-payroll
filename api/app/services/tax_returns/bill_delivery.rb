# frozen_string_literal: true

module TaxReturns
  # The notice is both the durable request receipt and the email outbox entry.
  # Its outcome is read from the notice itself, including after a lost reply.
  module BillDelivery
    KIND = "bill_delivery"
    DEDUPE_PREFIX = "tax-bill-"
    RECEIPT_PREFIX = "bill-request-"
    TEMPLATE = "bill_ready"
    SUBJECT = "Your bill is ready"
    REQUEST_KEY = /\A[0-9a-f]{32}\z/i
    INVOICE_MESSAGE = "This return is billed through Invoices. Use that invoice so the client gets one bill."
    PLAN_FIELDS = %i[method skip_reason show_return balance_cents test_capture confirmation_digest].freeze

    module_function

    def scope(tax_return)
      receipts(tax_return).where("dedupe_key LIKE ?", "#{DEDUPE_PREFIX}%")
    end

    def receipts(tax_return)
      TaxPracticeNotification.for_organization(tax_return.organization_id).where(tax_return_id: tax_return.id, kind: KIND)
    end

    def notice?(notice)
      notice.kind == KIND && notice.dedupe_key.to_s.start_with?(DEDUPE_PREFIX) && notice.channel == "email"
    end

    def latest(tax_return)
      scope(tax_return).order(id: :desc).first
    end

    def previous_request(tax_return, key)
      receipts(tax_return).find_by(dedupe_key: [ dedupe_key(tax_return, key), dedupe_key(tax_return, key, prefix: RECEIPT_PREFIX) ])
    end

    def dedupe_key(tax_return, key, prefix: DEDUPE_PREFIX)
      "#{prefix}#{tax_return.id}-#{key.downcase}"
    end

    def notice_for_receipt(tax_return, receipt)
      id = receipt.metadata["bill_delivery_id"]
      id ? scope(tax_return).find(id) : receipt
    end

    def request_digest(plan, due_on)
      Digest::SHA256.hexdigest([ plan.values_at(*PLAN_FIELDS), due_on&.iso8601 ].to_json)
    end

    # The delivery worker holds the same lock from its final check through
    # the provider's reply, without holding a return or notice row lock.
    def delivery_lock_key(return_id)
      Digest::SHA256.digest("tax-bill-delivery:#{return_id}").unpack1("q>")
    end

    def lock_for_update?(tax_return)
      TaxReturn.connection.select_value(TaxReturn.sanitize_sql_array([
        "SELECT pg_try_advisory_xact_lock(?)", delivery_lock_key(tax_return.id)
      ]))
    end

    def with_delivery_lock(return_id, &block)
      DedicatedAdvisoryLock.with_lock(delivery_lock_key(return_id), wait_seconds: 0, &block)
    end

    def billed_directly?(tax_return)
      scope(tax_return).where(status: %w[pending sent]).or(
        scope(tax_return).where("metadata ->> 'method' = 'portal'")
      ).exists?
    end

    # Unlinking leaves the invoice in Invoices. It can still be issued there,
    # so it has to be closed before switching to a bill from the return.
    def detached_invoice_message(tax_return)
      ids = tax_return.workflow_events.where(event_type: "payment_updated")
        .where("metadata ? 'unlinked_bill_invoice_id'").pluck(Arel.sql("metadata ->> 'unlinked_bill_invoice_id'"))
      statuses = Invoice.visible.where(id: ids, organization_id: tax_return.organization_id, tax_practice_origin: true)
        .where.not(status: "voided").distinct.pluck(:status)
      return if statuses.empty?

      action = statuses == [ "draft" ] ? "delete the draft" : "void the invoice"
      "An invoice from this return is still in Invoices. Keep using it, or #{action} before sending a new bill."
    end

    def portal_url(tax_return, organization)
      client = tax_return.tax_client
      return if client.archived? || !StageNoticeDelivery.client_portal_on?(organization.id)

      links = TaxClientAccountLink.for_organization(organization).active.where(tax_client_id: client.id).where.not(user_id: nil)
      has_login = links.any? do |link|
        TaxPortal::ActingLinkAuthority.new(link: link, tax_client: client).taxpayer_decision.allowed?
      end
      TaxPortalOriginRegistry.portal_origin(organization.portal_host_label) if has_login
    end

    # How a bill sent now would reach the client.
    def method_for(tax_return, portal_url)
      return "portal" if portal_url

      tax_return.tax_client.email.present? ? "pdf" : "print"
    end

    def preview(tax_return, organization:, bill: Bill.for(tax_return))
      client = tax_return.tax_client
      method = method_for(tax_return, portal_url(tax_return, organization))
      reason = if method == "print"
        "no_email_on_file"
      else
        StageNotice.recipient_skip_reason(tax_return, client, client_must_act: true) ||
          StageNotice.gate_reason(organization) || StageNotice.demo_reason(organization, client) || staging_skip_reason(method, client)
      end
      email = StageNotice.usable_address(client)
      {
        method: method, skip_reason: reason, skip_label: StageNotice::SKIP_REASONS[reason],
        show_return: method == "portal" && !tax_return.portal_visible, balance_cents: bill.balance_cents,
        test_capture: reason.nil? && test_capture?, recipient_email: email,
        confirmation_digest: OpenSSL::HMAC.hexdigest("SHA256", Rails.application.key_generator.generate_key("tax bill preview"),
          [ tax_return.id, client.email.to_s.strip.downcase, bill.fee_cents, bill.paid_cents ].to_json)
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
      url = portal_url(tax_return, organization)
      shown = tax_return.bill_shared && tax_return.portal_visible && !bill.voided? &&
        (bill.fee_cents.positive? || (tax_return.payment_status == "waived" && !bill.invoice?)) && url.present?
      invoice_message = detached_invoice_message(tax_return) unless tax_return.linked_invoice_id
      {
        portal_shown: shown, next_method: method_for(tax_return, url), test_capture: test_capture?,
        billed_directly: notice.present? && billed_directly?(tax_return),
        blocked_by_invoice: invoice_message.present?, invoice_message: invoice_message,
        last: (outcome(notice, tax_return, organization: organization, bill: bill) if notice)
      }
    end

    # Why a waiting email won't go out as things stand now, by the rules the
    # delivery applies when its time comes. nil when it will go.
    def waiting_skip_reason(notice, tax_return, organization:, bill:)
      return unless notice.status == "pending"

      client = tax_return.tax_client
      url = portal_url(tax_return, organization) if notice.metadata["method"] == "portal"
      delivery_skip_reason(notice, tax_return, bill: bill, portal_url: url) ||
        StageNotice.recipient_skip_reason(tax_return, client, client_must_act: true) ||
        StageNotice.gate_reason(organization) || StageNotice.demo_reason(organization, client)
    end

    def outcome(notice, tax_return, organization:, bill:)
      method = notice.metadata.fetch("method")
      waiting_reason = waiting_skip_reason(notice, tax_return, organization: organization, bill: bill)
      status = if method == "print"
        "printed"
      elsif waiting_reason
        "skipped"
      elsif !notice.metadata["captured"]
        notice.status
      else
        "captured"
      end
      {
        id: notice.id, method: method, status: status, at: (notice.sent_at || notice.created_at).iso8601,
        deliver_after: notice.deliver_after&.iso8601, skip_label: StageNotice::SKIP_REASONS[waiting_reason || notice.skip_reason],
        changed: !matches_bill?(notice, bill), test_capture: notice.metadata["test_capture"] == true
      }
    end

    # Called under the return lock, inside the same transaction as the staff audit.
    def record!(tax_return, organization:, bill:, plan:, key:, digest:, actor:)
      now = Time.current
      method = plan.fetch(:method)
      reason = plan[:skip_reason] unless method == "print"
      address = plan[:recipient_email]&.downcase unless method == "print"
      pending = scope(tax_return).where(channel: "email", status: "pending").order(:id).lock.to_a
      matching = pending.reverse.find do |notice|
        method != "print" && reason.nil? && matches_bill?(notice, bill) &&
          notice.metadata["method"] == method && notice.recipient_email == address &&
          (notice.metadata["test_capture"] == true) == plan[:test_capture]
      end
      (pending - [ matching ]).each { |notice| notice.update!(status: "skipped", skip_reason: "bill_replaced") }

      changes = { bill_due_on: bill.due_on }
      changes.merge!(bill_shared: true, portal_visible: true) if method == "portal"
      tax_return.update!(changes)
      if matching
        TaxPracticeNotification.create!(
          organization: organization, tax_client: tax_return.tax_client, tax_return: tax_return, kind: KIND,
          channel: "manual", status: "skipped", skip_reason: "same_bill_pending", subject: SUBJECT, created_by: actor,
          dedupe_key: dedupe_key(tax_return, key, prefix: RECEIPT_PREFIX),
          metadata: { request_digest: digest, bill_delivery_id: matching.id }
        )
        return matching
      end

      notice = TaxPracticeNotification.create!(
        organization: organization, tax_client: tax_return.tax_client, tax_return: tax_return, kind: KIND,
        channel: method == "print" ? "manual" : "email", status: method == "print" ? "sent" : reason ? "skipped" : "pending",
        skip_reason: reason, recipient_email: address,
        subject: SUBJECT, deliver_after: (now + StageNotice::HOLD if method != "print"), dedupe_key: dedupe_key(tax_return, key),
        created_by: actor, metadata: { method: method, fee_cents: bill.fee_cents, paid_cents: bill.paid_cents,
          due_on: bill.due_on&.iso8601, test_capture: plan[:test_capture], request_digest: digest }
      )
      TaxReturnWorkflowEvent.record!(tax_return, actor, "bill_prepared", history_line(method, reason, test_capture: plan[:test_capture]),
        metadata: { tax_practice_notification_id: notice.id })
      StageNotice.audit_hold!(organization, [ notice ], actor) if reason == "email_on_hold"
      StageNotice.schedule_deliveries([ notice ]) if notice.status == "pending"
      notice
    end

    def history_line(method, reason, test_capture:)
      return "Bill prepared for print" if method == "print"
      return "Bill saved and test email queued" if test_capture
      return "Bill saved and email queued" if reason.nil?

      method == "portal" ? "Bill shown to the client without email" : "Bill saved without sending email"
    end

    def matches_bill?(notice, bill)
      notice.metadata.values_at("fee_cents", "paid_cents", "due_on") == [ bill.fee_cents, bill.paid_cents, bill.due_on&.iso8601 ]
    end

    def delivery_skip_reason(notice, tax_return, bill:, portal_url:)
      return "bill_in_invoices" if tax_return.linked_invoice_id || detached_invoice_message(tax_return)
      return "bill_no_longer_owed" unless bill&.balance_cents&.positive?
      return "bill_changed" unless matches_bill?(notice, bill)

      return "bill_email_changed" if StageNotice.usable_address(tax_return.tax_client)&.downcase != notice.recipient_email
      return "not_delivered_here" if notice.metadata["test_capture"] && !test_capture?

      method = notice.metadata["method"]
      if method == "portal" && !(tax_return.portal_visible && tax_return.bill_shared && portal_url)
        return "bill_no_longer_shown"
      end
      staging_skip_reason(method, tax_return.tax_client)
    end
  end
end
