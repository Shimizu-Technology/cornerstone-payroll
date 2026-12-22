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
  # Bulk sends have their own limit, apart from the W-4 cap: a new W-9 batch
  # fits only within DAILY_CAP a day per company, single sends from the
  # employee page counted. It limits bulk sends only; a single send from the
  # employee page isn't refused by it.
  #
  # Deploy skew: W-9 batches run on their own job class (OnboardingFormW9BatchJob).
  # A worker still on older code can't load it: the job fails and is retried,
  # and nobody is marked skipped. It never works a W-9 batch as a W-4 one.
  module W9Batch
    class AlreadyTaken < StandardError; end

    WORDING = "w9_required"
    DAILY_CAP = 200
    KEY_PURPOSE = "onboarding-forms-w9-batch-confirmation"
    CHANGED_SINCE_REVIEW = "The list or an email address changed since you reviewed it. Review the W-9 invites again."
    CONFIRM_FIRST = "Confirm that you checked each contractor's email address outside this app before sending."
    REVIEW_EXPIRED = "This review is more than 30 minutes old. Review the W-9 invites again."
    # How long a review's confirmation key stays good.
    KEY_LIFETIME = 30.minutes
    LINK_OPEN = "A W-9 link is already open for this contractor"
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
      "Electronic W-9 signing wording isn't approved yet. Upload a paper W-9." unless usable
    end

    # Why this W-9 row can't be sent now, or nil. The tracker's send_block.
    def send_block(employee:, status:, pending_review:, redo_needed:, contact_block:, unavailable:)
      return unavailable if unavailable
      return Tracker::PENDING_REVIEW if pending_review
      return "W-9 request was closed. Add the contractor again to send a new one." if employee.w9_intake_closed?
      return "W-9 already on file" if ON_FILE.include?(status) && !redo_needed

      contact_block
    end

    # What the review screen gets: the plan without the full addresses.
    def preview(company:, actor:, employee_ids:, tracker:)
      plan(company: company, actor: actor, employee_ids: employee_ids, tracker: tracker).except(:emails, :company_id, :actor_id)
    end

    # The plan, with each recipient's normalized address (:emails, never
    # returned to a browser): the confirmation key and the stored digests both
    # come from this one read.
    def plan(company:, actor:, employee_ids:, tracker:)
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
        form_kind: "w9", email_confirmation_required: true, confirmation_key: confirmation_key(company, actor, emails),
        emails: emails, company_id: company.id, actor_id: actor.id }
    end

    # Called by Batch.start! under the company lock, with the plan it just made.
    def verify_confirmation!(plan, email_binding_confirmed:, confirmation_key:)
      raise Batch::Refused, CONFIRM_FIRST unless ActiveModel::Type::Boolean.new.cast(email_binding_confirmed) == true

      issued, digest = confirmation_key.to_s.split(".", 2)
      raise Batch::Refused, CHANGED_SINCE_REVIEW unless issued.to_s.match?(/\A\d{1,12}\z/) && digest.present?
      # The key the plan would have made when the review was shown: the same
      # people and addresses, this sender, that time.
      expected = confirmation_digest(plan.fetch(:company_id), plan.fetch(:actor_id), plan.fetch(:emails), issued.to_i)
      raise Batch::Refused, CHANGED_SINCE_REVIEW unless ActiveSupport::SecurityUtils.secure_compare(digest, expected)

      age = Time.current.to_i - issued.to_i
      raise Batch::Refused, REVIEW_EXPIRED unless age.between?(-60, KEY_LIFETIME.to_i)
    end

    # The keyed digest of each address the sender confirmed: the plan's own
    # normalized addresses, the ones its confirmation key covers. Never a
    # second read, which could pick up an address edited since.
    def recipient_digests(company, emails)
      emails.to_h { |id, email| [ id, email_digest(company.id, id, email) ] }
    end

    RESOLVED_MESSAGES = {
      "revoked" => "W-9 link closed after the batch was cancelled",
      "sent" => "Signed the W-9 after the batch was cancelled."
    }.freeze

    # A send still owed a close (pending or given up), read from its W-9 link
    # as it is now: once the link closes some other way (a newer link, an
    # email edit, a paper W-9) the warning is over, and a signed link reads
    # sent. Read-time, so nothing writes on a read. Shared by the batch and
    # the tracker. invites: revoke_owed_invites of the sends being read, so a
    # page of them costs one query, not one each.
    def live_status(send, invites: nil)
      return send.status unless Batch::REVOKE_OWED.include?(send.status)

      invites ||= revoke_owed_invites([ send ])
      invite = invites[send.employee_w9_invite_id]
      invite = nil unless invite && invite.company_id == send.company_id && invite.employee_id == send.employee_id
      return "revoked" if invite.nil? || %w[revoked expired].include?(invite.status) || invite.expires_at <= Time.current
      return "sent" if invite.status == "completed"

      send.status
    end

    # The W-9 links behind these sends' owed closes, by id, in one query per
    # company. Batch.revoke_failed_links does the same for W-4.
    def revoke_owed_invites(sends)
      wanted = sends.select { |send| Batch::REVOKE_OWED.include?(send.status) && send.employee_w9_invite_id }
      return {} if wanted.empty?

      wanted.group_by(&:company_id).flat_map do |company_id, rows|
        EmployeeW9Invite.where(company_id: company_id, id: rows.map(&:employee_w9_invite_id).uniq).to_a
      end.index_by(&:id)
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
      # A single link from the contractor's page since the batch started: the
      # tracker's open request is this send's own while it is queued, so check
      # the links themselves. W9InviteService checks again under its lock.
      if refusal.nil? && EmployeeW9Invite.where(company_id: company.id, employee_id: employee.id).active_pending.exists?
        refusal = [ LINK_OPEN, "already_asked" ]
      end
      email = EmployeeLinks.normalized_email(employee.email)
      refusal ||= [ EMAIL_CHANGED, "email_changed" ] unless send.recipient_email_digest.present? &&
        ActiveSupport::SecurityUtils.secure_compare(send.recipient_email_digest, email_digest(company.id, employee.id, email))
      if refusal
        Batch.settle_queued_send!(send, status: "skipped", message: Batch.client_reason(refusal.first), reason_code: refusal.last)
        return
      end

      result = W9InviteService.create!(company: company, employee: employee, actor: batch.started_by, recipient_email: email,
        email_binding_confirmed: true, skip_if_open: true, on_created: ->(invite) { record_issue!(send, invite) })
      record_result!(send, batch, result.delivery_status.to_s)
    rescue AlreadyTaken
      nil
    rescue W9InviteService::AccessDenied, EmployeeLinks::Forbidden => error
      Batch.settle_queued_send!(send, status: "skipped", message: Batch.client_safe_message(error.message, batch.started_by),
        reason_code: "forbidden", staff_message: error.message.truncate(500))
    rescue W9InviteService::Error, ModuleSwitch::Off => error
      open_link = error.try(:code) == "w9_link_open"
      Batch.settle_queued_send!(send, status: "skipped", message: open_link ? LINK_OPEN : error.message,
        reason_code: open_link ? "already_asked" : "not_sendable")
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
      status = if OnboardingFormRequests::DISPATCHED_STATUSES.include?(delivery) then "sent"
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
          send.update!(late_result(send, status, delivery))
        end
        AuditLog.record!(
          user: batch.started_by, organization_id: batch.company.organization_id, company_id: batch.company_id,
          action: "onboarding_form#w9_invite_#{status}", record_type: "Employee", record_id: send.employee_id,
          event_category: "compliance",
          metadata: { channel: "w9_link", email_status: delivery, send_id: send.id, batch_id: batch.id, email_binding_confirmed: true }
        )
      end
    end

    # The cancel (or a stalled-run finish) settled this send while its email
    # went out: its status stays and the email's result is added, as
    # W4Invite#late_result does. A dispatched email gets its send time, and a
    # row finished as "failed, unconfirmed" only because the run looked
    # stalled reads sent.
    def late_result(send, status, delivery)
      late = { email_status: delivery }
      return late unless status == "sent" && send.sent_at.nil?

      case send.status
      when "revoke_pending", "revoked", "revoke_failed" then late.merge(sent_at: Time.current)
      when "failed"
        late.merge(status: "sent", sent_at: Time.current, **(send.reason_code == "unconfirmed" ? { reason_code: nil, message: nil } : {}))
      else late
      end
    end

    # Closes the W-9 link a cancelled batch's send created, if it is still
    # open. Locks, in order: the company (KEY SHARE), the employee (NO KEY
    # UPDATE), the link, then the send (the block, from CancelRevocation),
    # then the link's open requests. A W-9 issue (W9InviteService.create!)
    # takes the company FOR UPDATE and the employee first too, so the two
    # never hold the send and a request against each other. :revoked,
    # :signed (the contractor signed first), :ended, or :not_owed when the
    # block returns false.
    def revoke_invite!(send, actor:)
      require_inviter!(actor, Company.find(send.company_id)) if actor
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

    # "<issued unix time>.<digest>": bound to this sender, these exact people
    # and addresses, and when the review was shown (KEY_LIFETIME).
    def confirmation_key(company, actor, emails, issued: Time.current.to_i)
      "#{issued}.#{confirmation_digest(company.id, actor.id, emails, issued)}"
    end

    def confirmation_digest(company_id, actor_id, emails, issued)
      list = emails.sort.map { |id, email| "#{id}=#{email}" }.join("\n")
      OpenSSL::HMAC.hexdigest("SHA256", secret, "confirm:#{company_id}:#{actor_id}:#{issued}\n#{list}")
    end

    def email_digest(company_id, employee_id, email)
      OpenSSL::HMAC.hexdigest("SHA256", secret, "email:#{company_id}:#{employee_id}:#{email}")
    end

    def secret
      Rails.application.key_generator.generate_key(KEY_PURPOSE, 32)
    end
  end
end
