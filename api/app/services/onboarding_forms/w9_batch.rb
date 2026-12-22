# frozen_string_literal: true

module OnboardingForms
  # The W-9 side of a bulk invite batch (Batch with form_kind "w9"). Each
  # contractor gets the same emailed Form W-9 link a single send from the
  # employee page creates, through W9InviteService, with every one of its
  # checks (digital W-9 on, approved wording, contractor, email on file, no
  # bounced address).
  #
  # Out-of-band email confirmation, in bulk: the review screen lists every
  # recipient with their masked address, and the sender confirms, once, that
  # they checked outside the app that each address shown is that contractor's.
  # The preview returns a confirmation key, a keyed digest of exactly those
  # people and addresses, for this sender. Starting the batch needs that key
  # back: if anyone's address, or who would be sent, changed since the review,
  # the key no longer matches and nothing starts. Each send keeps a digest of
  # the address the sender confirmed, and the job skips anyone whose address
  # changed before their email went out. No address or token is stored.
  #
  # Exclusions, with reasons: not an active contractor, no email (or a
  # placeholder or shared one), a bounced address, an open W-9 link already,
  # a W-9 already on file (unless the company asks everyone for a new form),
  # a signed W-9 waiting for review, or a closed W-9 request.
  #
  # The cap is its own: DAILY_CAP W-9 invites a day per company, single sends
  # from the employee page included, apart from the W-4 cap.
  module W9Batch
    class AlreadyTaken < StandardError; end

    WORDING = "w9_required"
    DAILY_CAP = 200
    KEY_PURPOSE = "onboarding-forms-w9-batch-confirmation"
    CHANGED_SINCE_REVIEW = "The list or an email address changed since you reviewed it. Review the W-9 invites again."
    CONFIRM_FIRST = "Confirm that you checked each contractor's email address outside this app before sending."
    EMAIL_CHANGED = "The email on file changed after you confirmed it. Confirm the new address and send again."
    UNCONFIRMED = Batch::UNCONFIRMED
    AUDIT_ACTOR = "Bulk W-9 invite cancel"
    # A W-9 already on file: sending again only if the company asks everyone for a new form.
    ON_FILE = %w[signed_electronically paper_w9_on_file marked_on_file applied_for].freeze

    module_function

    # Why digital W-9 invites can't go out for this company now, or nil.
    # Read-only: the tracker asks on every load.
    def unavailable_reason(company)
      return "Digital W-9 isn't turned on for this company. Upload a paper W-9." unless ModuleSwitch.on?(company, W9Digital::KEY)

      ceremony = W9CeremonyVersion.current
      usable = company.demo? || ceremony&.usable_for_company?(company)
      return "Electronic W-9 signing wording isn't approved yet. Upload a paper W-9." unless usable

      nil
    end

    # Why this W-9 row can't be sent now, or nil. The tracker's send_block.
    def send_block(employee:, status:, pending_review:, redo_needed:, contact_block:, unavailable:)
      return unavailable if unavailable
      return Tracker::PENDING_REVIEW if pending_review
      return "W-9 request was closed. Add the contractor again to send a new one." if employee.w9_intake_closed?
      return "W-9 already on file" if ON_FILE.include?(status) && !redo_needed

      contact_block
    end

    def preview(company:, actor:, employee_ids:, tracker:)
      Guard.prevent_impersonated_writes!
      EmployeeLinks.require_invitation_management!(actor, company)
      require_inviter!(actor, company)
      if (reason = unavailable_reason(company))
        raise Batch::Refused, reason
      end

      ids = Batch.normalize_ids!(employee_ids)
      recipients = []
      excluded = []
      emails = {}
      ids.each do |id|
        row = tracker.row_for(id, form: "w9")
        unless row
          name = company.employees.where(id: id).pick(:first_name, :last_name)&.compact&.join(" ")
          excluded << Batch::Exclusion.new(employee_id: id, name: name.presence || "Worker", reason: "Not an active contractor",
            reason_code: "not_contractor")
          next
        end
        if row.send_block || row.open_request
          excluded << Batch::Exclusion.new(employee_id: id, name: row.employee.display_name,
            reason: row.send_block || already_sent(row.open_request), reason_code: exclusion_code(row))
        else
          emails[id] = EmployeeLinks.normalized_email(row.employee.email)
          recipients << Batch::Recipient.new(employee_id: id, name: row.employee.display_name,
            masked_email: Batch.mask_email(row.employee.email), wording: WORDING, status_label: row.status_label)
        end
      end
      { recipients: recipients, excluded: excluded, max_size: Batch::MAX_SIZE, daily_remaining: daily_remaining(company),
        form_kind: "w9", email_confirmation_required: true, confirmation_key: confirmation_key(company, actor, emails) }
    end

    # Called by Batch.start! under the company lock, with the plan it just made.
    def verify_confirmation!(plan, email_binding_confirmed:, confirmation_key:)
      raise Batch::Refused, CONFIRM_FIRST unless ActiveModel::Type::Boolean.new.cast(email_binding_confirmed) == true
      unless confirmation_key.is_a?(String) &&
          ActiveSupport::SecurityUtils.secure_compare(confirmation_key, plan.fetch(:confirmation_key))
        raise Batch::Refused, CHANGED_SINCE_REVIEW
      end
    end

    # The keyed digest of the addresses each recipient will get their link at.
    def recipient_digests(company, employee_ids)
      company.employees.where(id: employee_ids).pluck(:id, :email).to_h do |id, email|
        [ id, email_digest(company.id, id, EmployeeLinks.normalized_email(email)) ]
      end
    end

    # The job's step for one queued W-9 send.
    def deliver!(send, batch)
      # An earlier run created this send's link and stopped before its
      # result: don't email a second link.
      if send.employee_w9_invite_id
        Batch.settle_queued_send!(send, status: "failed", message: UNCONFIRMED, reason_code: "unconfirmed")
        return
      end

      company = batch.company
      employee = Employee.where(company_id: company.id).find(send.employee_id)
      # A fresh read for each person: someone who signed or got a link while
      # earlier ones went out is held back, not emailed from a stale snapshot.
      row = Tracker.new(company, staff: false, employee_ids: [ employee.id ]).row_for(employee.id, form: "w9")
      refusal = if row.nil? then [ "Not an active contractor", "not_contractor" ]
      elsif row.send_block then [ row.send_block, exclusion_code(row) ]
      elsif row.open_request && row.last_send&.id != send.id then [ already_sent(row.open_request), "already_asked" ]
      end
      email = EmployeeLinks.normalized_email(employee.email)
      refusal ||= [ EMAIL_CHANGED, "email_changed" ] unless send.recipient_email_digest.present? &&
        ActiveSupport::SecurityUtils.secure_compare(send.recipient_email_digest, email_digest(company.id, employee.id, email))
      if refusal
        Batch.settle_queued_send!(send, status: "skipped", message: Batch.client_reason(refusal.first), reason_code: refusal.last)
        return
      end

      result = W9InviteService.create!(company: company, employee: employee, actor: batch.started_by, recipient_email: email,
        email_binding_confirmed: true, on_created: ->(invite) { record_issue!(send, invite) })
      record_result!(send, batch, result.delivery_status.to_s)
    rescue AlreadyTaken
      nil
    rescue W9InviteService::AccessDenied, EmployeeLinks::Forbidden => error
      Batch.settle_queued_send!(send, status: "skipped", message: Batch.client_safe_message(error.message, batch.started_by),
        reason_code: "forbidden", staff_message: error.message.truncate(500))
    rescue W9InviteService::Error, ModuleSwitch::Off => error
      Batch.settle_queued_send!(send, status: "skipped", message: error.message, reason_code: "not_sendable")
    rescue StandardError => error
      Rails.logger.error("[OnboardingForms::W9Batch] send #{send.id} failed: #{error.class}")
      Batch.settle_queued_send!(send, status: "failed", message: "Couldn't send this W-9 invite. Try again from the tracker.",
        reason_code: "error")
    end

    # Inside W9InviteService's transaction, before the email: the send names
    # its link, so a cancel can close it and a recovered run knows an email
    # may have gone. A send a cancel already took rolls the link back.
    def record_issue!(send, invite)
      row = OnboardingFormSend.where(company_id: send.company_id).lock.find(send.id)
      raise AlreadyTaken unless row.status == "queued" && row.employee_w9_invite_id.nil?

      row.update!(channel: "w9_link", employee_w9_invite_id: invite.id)
    end

    def record_result!(send, batch, delivery)
      status = if %w[sent captured].include?(delivery) then "sent"
      elsif delivery == "skipped" then "skipped"
      else "failed"
      end
      ApplicationRecord.transaction do
        # cancel!'s lock order: batch, then send.
        OnboardingFormBatch.where(company_id: batch.company_id).lock.find(batch.id)
        send.reload.lock!
        if send.status == "queued"
          send.update!(status: status, email_status: delivery, sent_at: (Time.current if status == "sent"),
            message: { "skipped" => "email is off", "failed" => "email failed" }[status])
        else
          # The cancel took this send while its email went out: its status
          # stays, and the email's result is added.
          late = { email_status: delivery }
          late[:sent_at] = Time.current if status == "sent" && send.sent_at.nil? && send.status.in?(%w[revoke_pending revoked revoke_failed])
          send.update!(late)
        end
        AuditLog.record!(
          user: batch.started_by, organization_id: batch.company.organization_id, company_id: batch.company_id,
          action: "onboarding_form#w9_invite_#{status}", record_type: "Employee", record_id: send.employee_id,
          event_category: "compliance",
          metadata: { channel: "w9_link", email_status: delivery, send_id: send.id, batch_id: batch.id, email_binding_confirmed: true }
        )
      end
    end

    # Closes the W-9 link a cancelled batch's send created, if it is still
    # open. Lock order of W9Routes: company, employee, the link, its open
    # request; then the send (the block, from CancelRevocation). :revoked,
    # :signed (the contractor signed first), :ended, or :not_owed when the
    # block returns false.
    def revoke_invite!(send, actor:)
      EmployeeLinks.lock_company!(send.company_id)
      employee = Employee.where(company_id: send.company_id).lock("FOR NO KEY UPDATE").find(send.employee_id)
      invite = EmployeeW9Invite.where(company_id: send.company_id, employee_id: employee.id).lock.find_by(id: send.employee_w9_invite_id)
      return :not_owed if block_given? && !yield
      return :ended unless invite
      return :signed if invite.status == "completed"
      return :ended unless invite.status == "pending"

      now = Time.current
      audit_actor = actor || AuditActor.system_job(AUDIT_ACTOR)
      W9Routes.close_invite!(invite, employee: employee, reason: "cancelled", actor: audit_actor, at: now)
      requests = OnboardingFormRequest.open_requests.w9.where(company_id: send.company_id, employee_id: employee.id,
        employee_w9_invite_id: invite.id).order(:id).lock.to_a
      OnboardingFormRequests.apply_route_close!(requests, reason: "cancelled", actor: audit_actor, at: now)
      :revoked
    end

    # W-9 batches count everyone they selected; single sends from the employee
    # page count each link. Guam's day, like the W-4 cap.
    def daily_remaining(company)
      start = PayrollBusinessClock.today.in_time_zone(EmployeeEmails::Message::GUAM_TIME_ZONE).beginning_of_day
      batched = OnboardingFormSend.where(company_id: company.id, form_kind: "w9").where.not(employee_w9_invite_id: nil)
        .select(:employee_w9_invite_id)
      used = OnboardingFormBatch.where(company_id: company.id, form_kind: "w9", started_at: start..).sum(:selected_count) +
        EmployeeW9Invite.where(company_id: company.id, created_at: start..).where.not(id: batched).count
      [ DAILY_CAP - used, 0 ].max
    end

    def require_inviter!(actor, company)
      return if W9InviteService.inviter_allowed?(actor, company)

      raise EmployeeLinks::Forbidden, "You do not have permission to send Form W-9 invites."
    end

    def exclusion_code(row)
      reason = row.send_block
      return "already_asked" if reason.nil?

      case reason
      when "Add email first" then "no_email"
      when "Email bounced or was marked spam" then "bounced"
      when "W-9 already on file" then "on_file"
      when Tracker::PENDING_REVIEW then "awaiting_review"
      when Tracker::STAFF_LOGIN_BLOCK then "staff_login"
      else "send_blocked"
      end
    end

    def already_sent(date)
      "W-9 link already sent #{date.strftime('%b %-d')}. Open request."
    end

    # Bound to this sender and these exact people and addresses.
    def confirmation_key(company, actor, emails)
      list = emails.sort.map { |id, email| "#{id}=#{email}" }.join("\n")
      OpenSSL::HMAC.hexdigest("SHA256", secret, "confirm:#{company.id}:#{actor.id}\n#{list}")
    end

    def email_digest(company_id, employee_id, email)
      OpenSSL::HMAC.hexdigest("SHA256", secret, "email:#{company_id}:#{employee_id}:#{email}")
    end

    def secret
      Rails.application.key_generator.generate_key(KEY_PURPOSE, 32)
    end
  end
end
