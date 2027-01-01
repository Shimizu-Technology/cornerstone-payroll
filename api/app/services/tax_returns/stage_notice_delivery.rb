# frozen_string_literal: true

module TaxReturns
  # Sends one waiting client status email (TaxReturns::StageNotice or
  # DocumentRequestNotice), for TaxStageNoticeDeliveryJob. Everything is read
  # again from fresh records first: a stage notice goes only if the return is
  # still in the stage it entered (and hasn't left and come back) and the
  # stage still emails the client (and, for a "documents needed" stage, if
  # they haven't come in meanwhile); one asking for documents goes only if
  # something asked for is still needed. Neither goes once the client or the
  # return has been set to no email.
  #
  # The Tax email hold (TaxPortal::EmailHold) and DemoOutbound apply as they
  # do to portal invites. No database lock is held across the call to Resend;
  # Resend's idempotency key makes a retry after an unknown outcome safe. A
  # failed send is retried with backoff (StageNotice::RETRY_BACKOFF), then
  # recorded as failed. Audit entries and logs carry IDs and reason codes,
  # never an address or the email's words.
  class StageNoticeDelivery
    Prepared = Data.define(:notice_id, :organization_id, :tax_client_id, :email, :payload, :portal_link)
    BillTurn = Data.define(:return_id)

    # :sent, :skipped, :failed, :retry, :waiting or :gone.
    def self.run!(organization_id:, notice_id:, now: Time.current)
      new(organization_id, notice_id, now).run!
    end

    # Whether the practice's client portal is switched on.
    def self.client_portal_on?(organization_id)
      sql = ActiveRecord::Base.sanitize_sql_array([
        "SELECT ? = ANY (active_switch_keys) FROM organization_module_runtime_state(?)",
        OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY, Integer(organization_id)
      ])
      ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } == true
    end

    def initialize(organization_id, notice_id, now)
      @organization_id = Integer(organization_id)
      @notice_id = Integer(notice_id)
      @now = now
    end

    def run!
      organization = Organization.find_by(id: @organization_id)
      return :gone unless organization

      prepared = scoped("tax_stage_notice_prepare") { prepare(organization) }
      if prepared.is_a?(BillTurn)
        return BillDelivery.with_delivery_lock(prepared.return_id) do
          bill = scoped("tax_stage_notice_prepare") { prepare(organization, bill_locked: true) }
          bill.is_a?(Symbol) ? bill : deliver(organization, bill)
        rescue BillPdf::RenderError => error
          retry_or_fail(error)
        end
      end
      return prepared if prepared.is_a?(Symbol)

      deliver(organization, prepared)
    rescue DedicatedAdvisoryLock::Unavailable
      :waiting
    end

    private

    def prepare(organization, bill_locked: false)
      notice = TaxPracticeNotification.for_organization(@organization_id).lock.find_by(id: @notice_id)
      return :gone unless notice && notice.status == "pending" && StageNotice.client_email?(notice)
      return :waiting if notice.deliver_after&.>(@now) || notice.next_attempt_at&.>(@now)

      billing = BillDelivery.notice?(notice)
      return BillTurn.new(return_id: notice.tax_return_id) if billing && !bill_locked

      tax_return = notice.tax_return
      stage = tax_return&.stage
      asking = DocumentRequestNotice.notice?(notice)
      client = tax_return&.tax_client
      bill = Bill.from_return(tax_return, source: "return") if billing && tax_return && !tax_return.linked_invoice_id
      portal_url = if billing
        BillDelivery.portal_url(tax_return, organization) if tax_return && notice.metadata["method"] == "portal"
      elsif client
        portal_url_for(organization, client, tax_return)
      end

      reason = currency_reason(notice, tax_return, stage, asking: asking, billing: billing, bill: bill, portal_url: portal_url) ||
        StageNotice.recipient_skip_reason(tax_return, client,
          client_must_act: billing || asking || StageNotice.client_must_act?(stage)) ||
        delivery_skip_reason(organization, notice)
      if reason
        notice.update!(status: "skipped", skip_reason: reason)
        return :skipped
      end

      template = if billing
        BillDelivery::TEMPLATE
      elsif asking
        DocumentRequestNotice::TEMPLATE
      else
        StageNoticeEmail.template_for(stage)
      end
      office = office_for(organization).with(portal_url: portal_url)
      content = StageNoticeEmail.content(template, tax_return: tax_return, stage_name: stage&.name, office: office)
      message = StageNoticeEmail.message(content, office: office)
      # A bill stays with the address that was on file at confirmation.
      notice.update!(recipient_email: billing ? notice.recipient_email : client.email, subject: content.subject,
        body_preview: content.paragraphs.join("\n").first(2_000))
      payload = message.payload(to: notice.recipient_email)
      if billing && notice.metadata["method"] == "pdf"
        pdf = BillPdf.new(tax_return, organization: organization, bill: bill, created_at: notice.created_at).render
        payload[:attachments] = [ { filename: BillPdf::FILENAME, content: pdf.bytes } ]
      end
      Prepared.new(notice_id: notice.id, organization_id: @organization_id, tax_client_id: client.id, email: notice.recipient_email,
        payload: payload, portal_link: portal_url.present?)
    end

    def currency_reason(notice, tax_return, stage, asking:, billing:, bill:, portal_url:)
      if billing
        BillDelivery.delivery_skip_reason(notice, tax_return, bill: bill, portal_url: portal_url)
      elsif asking
        asking_skip_reason(tax_return)
      else
        currency_skip_reason(notice, tax_return, stage)
      end
    end

    def deliver(organization, prepared)
      response = DemoOutbound.scoped(nil, channel: StageNotice::CHANNEL, organization: organization) do
        PortalNotifications::Transport.deliver(prepared.payload, idempotency_key: "tax-stage-notice-#{prepared.notice_id}")
      end
      if response["suppressed"]
        return record("tax_stage_notice_skipped") do |notice|
          notice.update!(status: "skipped", skip_reason: "not_delivered_here")
          :skipped
        end
      end

      captured = response["captured"] || response["staging_captured"] || response["local_captured"] ? true : nil
      record("tax_stage_notice_sent") do |notice|
        notice.update!(status: "sent", failure_reason: nil, next_attempt_at: nil,
          metadata: notice.metadata.merge("portal_link" => prepared.portal_link, "captured" => captured).compact)
        :sent
      end
    rescue StandardError => error
      PayrollTelemetry.log(:warn, "tax_stage_notice_delivery_failed", organization_id: @organization_id,
        tax_practice_notification_id: @notice_id, error_class: error.class.name)
      retry_or_fail(error)
    end

    def retry_or_fail(error)
      record("tax_stage_notice_attempt_failed") do |notice|
        attempts = notice.attempts + 1
        reason = "Delivery failed (#{error.class.name.first(120)})"
        if attempts >= StageNotice::MAX_ATTEMPTS
          notice.update!(status: "failed", attempts: attempts, failure_reason: reason, next_attempt_at: nil)
          :failed
        else
          notice.update!(attempts: attempts, failure_reason: reason, next_attempt_at: @now + StageNotice::RETRY_BACKOFF[attempts - 1])
          :retry
        end
      end
    end

    # Writes the outcome to the notice, if it is still pending, under a fresh
    # lock. Returns the block's outcome, or :gone.
    def record(action)
      scoped(action) do
        notice = TaxPracticeNotification.for_organization(@organization_id).lock.find_by(id: @notice_id)
        next :gone unless notice&.status == "pending"

        yield notice
      end
    end

    def currency_skip_reason(notice, tax_return, stage)
      return "stage_changed_again" if tax_return.nil? || stage.nil?
      return "stage_changed_again" if tax_return.tax_workflow_stage_id != notice.metadata&.dig("to_stage_id").to_i

      latest = StageNotice.entry_event(tax_return, stage)
      return "stage_changed_again" unless latest&.id == notice.metadata&.dig("workflow_event_id").to_i
      return "stage_emails_off" unless stage.notify_client && stage.is_active
      return unless stage.portal_action_kind == "documents_needed"

      StageNotice.asked_already_reason(tax_return, stage, since: notice.created_at) || documents_skip_reason(tax_return)
    end

    # No "documents needed" email once the portal says the documents are in
    # or no longer needed.
    def documents_skip_reason(tax_return)
      { all_received: "nothing_still_needed", none_left: "nothing_still_needed", upload_received: "documents_came_in" }[DocumentsIn.current_state(tax_return)]
    end

    def asking_skip_reason(tax_return)
      tax_return ? DocumentRequestNotice.currency_skip_reason(tax_return) : "nothing_still_needed"
    end

    def delivery_skip_reason(organization, notice)
      if TaxPortal::EmailHold.held?(organization)
        TaxPortal::EmailHold.audit_held!(organization: organization, action: "tax_stage_notice#held",
          resource_type: "TaxPracticeNotification", resource_id: notice.id.to_s, tax_client_id: notice.tax_client_id,
          channel: StageNotice::CHANNEL)
        return "email_on_hold"
      end
      return "email_not_set_up" unless PortalNotifications.delivery_enabled? && PortalNotifications::Transport.configured?
      unless DemoOutbound.organization_permit?(organization: organization, email: notice.tax_client&.email, channel: StageNotice::CHANNEL)
        return "demo_address_refused"
      end

      nil
    end

    # The portal button goes in only when the practice's client portal is
    # on, staff have shown this return in the portal, and the address the
    # email goes to has its own active portal login (the client's own, or an
    # entity officer's for a business) that may open this return, by the same
    # rule the portal uses (TaxPortal::VisibleReturns). Someone the client
    # shared with never counts. Otherwise: office phone and hours.
    def portal_url_for(organization, client, tax_return)
      return nil unless tax_return.portal_visible && self.class.client_portal_on?(@organization_id)

      own_login = StageNotice.own_portal_logins(@organization_id, client.id)
        .any? { |link| TaxPortal::VisibleReturns.for(link).exists?(id: tax_return.id) }
      own_login ? TaxPortalOriginRegistry.portal_origin(organization.portal_host_label) : nil
    end

    def office_for(organization)
      settings = TaxPracticeSetting.current_for(organization)
      name = EmployeeEmails::Message.header_text(settings.firm_name.presence || organization.name, max: 80) || "Your tax office"
      # A demo organization's reply-to could reach a real address, so it has none.
      email = DemoOutbound.demo_organization?(organization) ? nil : settings.firm_email.presence
      StageNoticeEmail::Office.new(name: name, phone: settings.firm_phone.presence, hours: settings.firm_hours.presence,
        email: email, portal_url: nil)
    end

    def scoped(action, &)
      TenantScope.as_tax_system(reason: "Send a client status email", actor: "TaxStageNoticeDeliveryJob",
        organization_id: @organization_id, action: action, metadata: { tax_practice_notification_id: @notice_id }) do
        TaxPracticeNotification.transaction(&)
      end
    end
  end
end
