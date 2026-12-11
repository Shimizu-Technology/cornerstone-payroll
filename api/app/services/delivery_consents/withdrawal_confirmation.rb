# frozen_string_literal: true

module DeliveryConsents
  # The written confirmation an employee gets after withdrawing an electronic
  # delivery consent: which consent, the date it takes effect (Guam), that
  # paper copies follow, and how to consent again. The final W-2GU consent
  # promises it by email (26 CFR 31.6051-1(j)(3)(v)(B)); pay statements get
  # the same email.
  #
  # The state lives on the consent row. The withdrawal's transaction marks it
  # "pending" (or "skipped" with a reason the app shows the employee), the
  # job sends it after commit, and a recurring sweep retries what's left
  # (the EmployeeLinks::EmailChange pattern). A consent is withdrawn once and
  # the consent id is the provider's idempotency key, so one withdrawal is
  # one email. Every outcome is audited.
  #
  # Goes only to the employee's verified employees.email, never with pay
  # amounts, SSNs or anything else private. A demo company's email goes only
  # to an allow-listed address (DemoOutbound).
  module WithdrawalConfirmation
    class DeliveryError < StandardError; end

    CHANNEL = "employee_delivery_consent_withdrawal"
    AUDIT_ACTION = "employee_delivery_consents#withdrawal_confirmation"
    MAX_ATTEMPTS = 5
    RETRY_AFTER = 10.minutes
    # A pending row this new still belongs to its own job.
    PENDING_GRACE = 2.minutes

    COPY = {
      "w2gu" => {
        label: "Form W-2GU",
        noun: "your Form W-2GU (Guam Wage and Tax Statement)",
        paper: "%<employer>s will furnish your Form W-2GU on paper, at no charge, for any form not yet furnished. " \
          "A Form W-2GU already furnished electronically before this date isn't affected."
      },
      "pay_statements" => {
        label: "pay statements",
        noun: "your pay statements (pay stubs)",
        paper: "%<employer>s will give you paper pay statements from now on."
      }
    }.freeze

    module_function

    # Called in the withdrawal's transaction, after withdrawn_at is set.
    # Never from a view-only support session or a Clerk "Sign in as"
    # (impersonated) session: the email confirms the employee's own act.
    # Snapshots the verified address, so every attempt goes to the same
    # recipient under the same idempotency key even if the email on file
    # changes before it sends.
    def schedule!(consent, employee:, impersonated:)
      Current.prevent_view_as_side_effects!
      raise ActiveRecord::ReadOnlyError, "Only the employee can withdraw their own consent" if impersonated

      to = employee.email
      if (reason = skip_reason(consent.company, to, verified: employee.email_verified_at.present?))
        consent.update!(withdrawal_confirmation_status: "skipped", withdrawal_confirmation_skip_reason: reason)
        audit!(consent, employee, "skipped", skip_reason: reason)
        return consent
      end

      consent.update!(withdrawal_confirmation_status: "pending", withdrawal_confirmation_recipient_email: to)
      consent_id = consent.id
      ActiveRecord.after_all_transactions_commit { enqueue_delivery(consent_id) }
      consent
    end

    # A failed enqueue never fails the committed withdrawal; the sweep sends it.
    def enqueue_delivery(consent_id)
      SendDeliveryConsentWithdrawalConfirmationJob.perform_later(consent_id)
    rescue StandardError => error
      Rails.logger.warn("[DeliveryConsents::WithdrawalConfirmation] Couldn't enqueue consent #{consent_id} (#{error.class}); left for the sweep")
    end

    def skip_reason(company, to, verified: true)
      return "email_not_verified" unless EmployeeLinks.email_format?(to) && verified
      return "email_delivery_disabled" unless PortalNotifications.delivery_enabled?
      return "email_not_configured" unless PortalNotifications::Transport.configured?
      return "recipient_not_allowed" unless DemoOutbound.permit?(company: company, email: to, channel: CHANNEL)

      nil
    end

    # Sends a pending or failed confirmation to its snapshotted recipient.
    # Returns :sent, :captured, :skipped or :failed; on a transport failure
    # it records the attempt and raises DeliveryError, whose message names
    # only the consent and error class (never the address), so the job's
    # retry log can't leak it. Only the transport call is rescued: if saving
    # the outcome fails after a send, the transaction rolls back and a retry
    # reuses the idempotency key, so the provider won't deliver it twice.
    #
    # sweep: true skips a row another worker holds (SKIP LOCKED) and one not
    # yet due (sweep_due?), so the sweep never races the row's own job.
    def deliver_pending!(consent_id, sweep: false)
      outcome = :skipped
      failure = nil
      DeliveryConsent.transaction do
        consent = DeliveryConsent.lock(sweep ? "FOR UPDATE SKIP LOCKED" : true).find_by(id: consent_id)
        status = consent&.withdrawal_confirmation_status
        next unless %w[pending failed].include?(status) && consent.withdrawn?
        if status == "failed" && consent.withdrawal_confirmation_attempts >= MAX_ATTEMPTS
          outcome = :failed
          next
        end
        next if sweep && !sweep_due?(consent)

        employee = consent.employee
        company = consent.company
        to = consent.withdrawal_confirmation_recipient_email
        if (reason = skip_reason(company, to))
          consent.update!(withdrawal_confirmation_status: "skipped", withdrawal_confirmation_skip_reason: reason)
          audit!(consent, employee, "skipped", skip_reason: reason)
          next
        end

        attempts = consent.withdrawal_confirmation_attempts + 1
        begin
          response = DemoOutbound.scoped(company, channel: CHANNEL) do
            PortalNotifications::Transport.deliver(payload(consent, to), idempotency_key: idempotency_key(consent))
          end
        rescue StandardError => error
          Rails.logger.warn("[DeliveryConsents::WithdrawalConfirmation] Consent #{consent.id} failed: #{error.class}")
          consent.update!(withdrawal_confirmation_status: "failed", withdrawal_confirmation_attempts: attempts)
          audit!(consent, employee, "failed", attempt: attempts, error_class: error.class.name)
          failure = error
          outcome = :failed
          next
        end

        if response["suppressed"]
          consent.update!(withdrawal_confirmation_status: "skipped", withdrawal_confirmation_skip_reason: "recipient_not_allowed",
            withdrawal_confirmation_attempts: attempts)
          audit!(consent, employee, "skipped", skip_reason: "recipient_not_allowed")
        else
          consent.update!(withdrawal_confirmation_status: "sent", withdrawal_confirmation_attempts: attempts,
            withdrawal_confirmation_sent_at: Time.current, withdrawal_confirmation_skip_reason: nil)
          audit!(consent, employee, "sent", recipient_email: to, attempt: attempts)
          outcome = response["captured"] || response["staging_captured"] ? :captured : :sent
        end
      end
      raise DeliveryError, "Withdrawal confirmation for consent #{consent_id} failed: #{failure.class}" if failure

      outcome
    end

    def idempotency_key(consent)
      "delivery-consent-withdrawn-#{consent.id}"
    end

    # The recovery sweep: pending confirmations whose job was lost, and
    # failed ones due another try.
    def retry_unsent!(limit: 100)
      due = DeliveryConsent.where(withdrawal_confirmation_status: "pending").where(updated_at: ..PENDING_GRACE.ago)
        .or(DeliveryConsent.where(withdrawal_confirmation_status: "failed")
          .where(withdrawal_confirmation_attempts: ...MAX_ATTEMPTS).where(updated_at: ..RETRY_AFTER.ago))
        .order(:id).limit(limit)
      due.pluck(:id).count do |id|
        deliver_pending!(id, sweep: true)
        true
      rescue DeliveryError
        false
      end
    end

    # Rechecked under the row lock: the row's own job may have moved it on
    # since the sweep listed it.
    def sweep_due?(consent)
      wait = consent.withdrawal_confirmation_status == "pending" ? PENDING_GRACE : RETRY_AFTER
      consent.updated_at <= wait.ago
    end

    # What the app tells the employee about the email: "sending", "sent" or
    # "not_sent" (with the reason), or nil when none is owed.
    def state_for(consent)
      status = consent&.withdrawal_confirmation_status
      return unless status

      if status == "sent"
        { status: "sent" }
      elsif status == "skipped" || (status == "failed" && consent.withdrawal_confirmation_attempts >= MAX_ATTEMPTS)
        { status: "not_sent", reason: consent.withdrawal_confirmation_skip_reason || "delivery_failed" }
      else
        { status: "sending" }
      end
    end

    def payload(consent, to)
      company = consent.company
      message(EmployeeEmails::Brand.for(company), kind: consent.kind, withdrawn_at: consent.withdrawn_at,
        app_url: EmployeeLinks::AppUrl.origin_for(company)).payload(to: to)
    end

    def message(brand, kind:, withdrawn_at:, app_url:)
      copy = COPY.fetch(kind)
      employer = brand.name
      date = EmployeeEmails::Message.guam_date(withdrawn_at)
      my_info_url = "#{app_url}/my-info" if app_url
      reconsent = "Changed your mind? You can give consent again at any time in your employee app under My info."
      contact = "If you didn't make this change, contact #{employer}#{" at #{brand.help_email}" if brand.help_email}."
      EmployeeEmails::Message.new(
        brand: brand,
        subject: "Confirmation: you turned off electronic #{copy[:label]}",
        heading: "You turned off electronic #{copy[:label]}",
        paragraphs: [
          "This confirms that you withdrew your consent to receive #{copy[:noun]} electronically from #{employer}.",
          "Effective date: #{date} (Guam time). Your withdrawal took effect when we received it.",
          format(copy[:paper], employer: employer),
          (reconsent unless my_info_url)
        ].compact,
        action: (my_info_url && { label: "Open My info", url: my_info_url, lead: reconsent, text_line: "#{reconsent} #{my_info_url}" }),
        closing: [ contact ],
        preheader: "Your withdrawal took effect on #{date}. Paper copies follow."
      )
    end

    def audit!(consent, employee, outcome, **metadata)
      AuditLog.record!(
        actor: Current.actor || AuditActor.system_job("Delivery consent withdrawal confirmation"),
        user: Current.user,
        organization_id: consent.company.organization_id,
        company_id: consent.company_id,
        action: "#{AUDIT_ACTION}_#{outcome}",
        record_type: DeliveryConsent.table_name,
        record_id: consent.id,
        subject_name: employee.display_name,
        event_category: "employee_portal",
        metadata: metadata.merge(kind: consent.kind, employee_id: employee.id,
          effective_on: consent.withdrawn_at.in_time_zone(EmployeeEmails::Message::GUAM_TIME_ZONE).to_date.iso8601).compact
      )
    end
  end
end
