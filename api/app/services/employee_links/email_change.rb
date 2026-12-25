# frozen_string_literal: true

module EmployeeLinks
  # What a change to Employee#email means for the employee app. The employer
  # (client or staff) is the source of truth for the address, so the edit is
  # never blocked; instead, inside the edit's transaction (the employee row
  # is already locked, step 1 of the EmployeeLinks lock order):
  #
  # - an open invite closes: its token and code stop working and its invite
  #   generation moves on, so a Clerk sign-up started for it can't bind. Staff
  #   or the client resend it to the new address.
  # - the change is audited with who made it and both addresses, as side
  #   effects, so the edit's own audit is still written.
  # - a pending notice to the OLD address is saved when the person has any
  #   link, an ended one included, and another to each of their logins'
  #   own email when it differs. The job sends it after commit and a
  #   recurring sweep retries what's left (the ActivationNoticeEmail
  #   pattern), so a queue outage can't lose it.
  #
  # An active link's sign-in is the login's own email, which this never
  # touches. Callers that bypass model callbacks (bulk updates) call it
  # themselves with each row's original address.
  module EmailChange
    class DeliveryError < StandardError; end

    CHANNEL = "employee_email_change_notice"
    MAX_ATTEMPTS = 5
    RETRY_AFTER = 10.minutes

    module_function

    # actor: the user making the change, when not the request's Current.user.
    def call(employee:, from:, to:, actor: nil)
      return if EmployeeLinks.normalized_email(from).to_s == EmployeeLinks.normalized_email(to).to_s

      revoke_w9_invites!(employee, actor || Current.user) if employee.contractor?
      # An emailed W-4 link went to the old address (W4Routes audits the close).
      close_w4_links!(employee, actor || Current.user) unless employee.contractor?
      links = EmployeeAccountLink.where(employee_id: employee.id).where.not(status: "revoked").order(:id).lock.to_a
      # Ended links, and every link on the records this one replaced (each
      # W-2/1099 change), read without a lock: only open invites change
      # here. A person whose access ended still hears that their address
      # changed, before anyone can invite the new one.
      ended = EmployeeAccountLink.where(company_id: employee.company_id, employee_id: EmployeeLinks.record_chain_ids(employee))
        .where.not(id: links.map(&:id)).to_a
      return if links.empty? && ended.empty?

      user = actor || Current.user
      audit_actor = change_actor(user)
      now = Time.current
      recipients = notice_recipients(links + ended, from, to)
      EmployeeLinks.side_effect_audit do
        closed = links.select(&:invited?).each { |link| close_invite!(link, now, user, audit_actor) }
        record_audit!(employee, from, to, closed, user, audit_actor, recipients)
      end
      recipients.each { |recipient| schedule_notice!(employee, recipient[:email]) }
    end

    # The address stays on file (certified payroll retention keeps it), but it
    # is a shared placeholder inbox, so what was emailed there closes as if
    # the address had changed away from it: an emailed W-4 link and its
    # sessions, a contractor's W-9 links, and an app invite emailed there. No notice
    # is sent, since nothing about the address changed. Called by the bulk
    # clear of a shared placeholder email, which holds the employee lock.
    # Returns true when it closed anything.
    def close_shared_inbox_access!(employee:, actor:)
      w9 = employee.contractor? ? W9Routes.close_others!(employee: employee, reason: "email_changed", actor: actor) : []
      w4 = employee.contractor? ? [] : W4Routes.close_others!(employee: employee, reason: "email_changed", actor: actor)
      # Only an invite still open and emailed to this address: a printed
      # sign-up code never went to the shared inbox (and is the way to reach
      # a kept worker), and a closed invite stays closed, so a retry closes
      # and audits nothing.
      now = Time.current
      invites = EmployeeAccountLink.where(company_id: employee.company_id, employee_id: employee.id)
        .where.not(status: "revoked").order(:id).lock
        .select { |link| link.invite_open?(now) && link.invite_delivery == "email" && EmployeeLinks.same_email?(link.invite_email, employee.email) }
      if invites.any?
        audit_actor = change_actor(actor)
        EmployeeLinks.side_effect_audit { invites.each { |link| close_invite!(link, now, actor, audit_actor) } }
      end
      w9.any? || w4.any? || invites.any?
    end

    # Who hears about the change: the previous email on file, and the email
    # of each login that signed up for or claimed this record, when it
    # differs (a printed-code sign-up or a claimed login can use another
    # address). Never the new address, and each address once.
    def notice_recipients(links, from, to)
      new_address = EmployeeLinks.normalized_email(to).to_s
      seen = [ new_address ]
      candidates = [ [ from, "previous_email" ] ]
      used_ids = links.select(&:activated_at).map(&:user_id).compact
      bound_ids = links.map(&:user_id).compact
      User.where(id: used_ids).or(User.where(id: bound_ids, invitation_status: "accepted"))
        .where.not(clerk_id: nil).order(:id).each do |login|
        candidates << [ login.email, "login_email" ]
      end
      candidates.filter_map do |address, kind|
        email = EmployeeLinks.normalized_email(address).to_s
        next if email.empty? || seen.include?(email) || !EmployeeLinks.email_format?(email)

        seen << email
        { email: email, kind: kind }
      end
    end

    # Closes the contractor's open W-9 links through W9Routes, the same way
    # every other route closes them (#1420): row by row in id order under the
    # employee row this edit's UPDATE already holds, with reason
    # "email_changed" and every digest cleared. A preview in the employee app
    # is cleared too. revoked_by is the person who made the change; it stays
    # empty for a system job or the worker's own edit, whose audit actor still
    # names them. The audit below is kept as it was, for each edit that closed
    # a link.
    def revoke_w9_invites!(employee, user)
      audit_actor = change_actor(user)
      closer = user && audit_actor.type != "employee" ? user : audit_actor
      closed = W9Routes.close_others!(employee: employee, reason: "email_changed", actor: closer)
      return if closed.empty?

      # A side effect, like every audit here, so the edit's own audit
      # (employees#update) is still written.
      EmployeeLinks.side_effect_audit do
        AuditLog.record!(user: user, actor: audit_actor, company_id: employee.company_id,
          organization_id: employee.company.organization_id, action: "employee_w9#invites_revoked_after_email_change",
          record_type: "Employee", record_id: employee.id, event_category: "compliance", metadata: { revoked_count: closed.size })
      end
    end

    # A W-2 worker's emailed W-4 link went to the old address, so it closes
    # the same way (W4Routes audits it as employee_w4#links_closed).
    def close_w4_links!(employee, user)
      return unless EmployeeW4Invite.where(company_id: employee.company_id, employee_id: employee.id, status: "pending").exists?

      audit_actor = change_actor(user)
      W4Routes.close_others!(employee: employee, reason: "email_changed",
        actor: user && audit_actor.type != "employee" ? user : audit_actor)
    end

    def close_invite!(link, now, user, audit_actor)
      link.update!(invite_token_digest: nil, invite_code_digest: nil, invite_expires_at: now,
        invite_generation: link.invite_generation.to_i + 1)
      EmployeeLinks.audit!(link, "invite_closed_by_email_change", user: user, actor: audit_actor)
    end

    def record_audit!(employee, from, to, closed, user, audit_actor, recipients)
      AuditLog.record!(
        user: user, actor: audit_actor, organization_id: employee.company.organization_id, company_id: employee.company_id,
        action: "employee_links#contact_email_changed", record_type: "employees", record_id: employee.id,
        subject_name: employee.display_name, event_category: "security",
        metadata: { from_email: EmployeeLinks.normalized_email(from).presence, to_email: EmployeeLinks.normalized_email(to).presence,
                    closed_invite_link_ids: closed.map(&:id), notified: recipients.map { |recipient| recipient[:kind] } }.compact
      )
    end

    # Who made the change: the given or signed-in client or staff user, the
    # employee, or a named system path.
    def change_actor(user)
      return AuditActor.for_user(user) if user

      Current.actor || AuditActor.system_job("Employee email change")
    end

    # Saved in the change's transaction, one row (and one change_id) per
    # committed change; sent after commit.
    def schedule_notice!(employee, recipient)
      to = EmployeeLinks.normalized_email(recipient)
      return unless EmployeeLinks.email_format?(to)

      notice = EmployeeEmailChangeNotice.create!(company_id: employee.company_id, employee: employee,
        change_id: SecureRandom.uuid, recipient_email: to, status: "pending")
      notice_id = notice.id
      ActiveRecord.after_all_transactions_commit { enqueue_delivery(notice_id) }
      notice
    end

    # A failed enqueue never fails the committed edit; the sweep sends it.
    def enqueue_delivery(notice_id)
      SendEmployeeEmailChangeNoticeJob.perform_later(notice_id)
    rescue StandardError => error
      Rails.logger.warn("[EmployeeLinks::EmailChange] Couldn't enqueue notice #{notice_id} (#{error.class}); left for the sweep")
    end

    # Sends a pending or failed notice. Returns :sent, :captured, :skipped
    # or :failed; on a transport failure it records the attempt and raises
    # DeliveryError, whose message names only the notice and error class
    # (never the address), so the job's retry log can't leak it.
    def deliver_pending!(notice_id)
      notice = EmployeeEmailChangeNotice.find_by(id: notice_id)
      return :skipped unless notice

      outcome = :skipped
      failure = nil
      notice.with_lock do
        next if %w[sent skipped].include?(notice.status)
        if notice.status == "failed" && notice.attempts >= MAX_ATTEMPTS
          outcome = :failed
          next
        end

        to = notice.recipient_email
        company = notice.company
        unless EmployeeLinks.email_format?(to) && PortalNotifications.delivery_enabled? &&
            PortalNotifications::Transport.configured? && DemoOutbound.permit?(company: company, email: to, channel: CHANNEL)
          notice.update!(status: "skipped")
          next
        end

        attempts = notice.attempts + 1
        begin
          response = DemoOutbound.scoped(company, channel: CHANNEL) do
            PortalNotifications::Transport.deliver(payload(company, to), idempotency_key: "employee-email-changed-#{notice.change_id}")
          end
          if response["suppressed"]
            notice.update!(status: "skipped", attempts: attempts)
          else
            notice.update!(status: "sent", attempts: attempts, sent_at: Time.current)
            outcome = response["captured"] || response["staging_captured"] ? :captured : :sent
          end
        rescue StandardError => error
          Rails.logger.warn("[EmployeeLinks::EmailChange] Notice #{notice.id} failed: #{error.class}")
          notice.update!(status: "failed", attempts: attempts)
          failure = error
          outcome = :failed
        end
      end
      raise DeliveryError, "Email change notice #{notice.id} failed: #{failure.class}" if failure

      outcome
    end

    # The recovery sweep: pending notices whose job was lost, and failed
    # ones due another try.
    def retry_unsent!(limit: 100)
      due = EmployeeEmailChangeNotice.where(status: "pending")
        .or(EmployeeEmailChangeNotice.where(status: "failed").where(attempts: ...MAX_ATTEMPTS).where(updated_at: ..RETRY_AFTER.ago))
        .order(:id).limit(limit)
      due.pluck(:id).count do |id|
        deliver_pending!(id)
        true
      rescue DeliveryError
        false
      end
    end

    def payload(company, to)
      message(EmployeeEmails::Brand.for(company)).payload(to: to)
    end

    # Never the new address, a sign-in link or anything about pay. The help
    # email is the Brand's (a demo's only when allow-listed), so the body and
    # the reply-to name the same address.
    def message(brand)
      employer = brand.name
      contact = ("You can reach #{employer} at #{brand.help_email}." if brand.help_email)
      EmployeeEmails::Message.new(
        brand: brand,
        subject: "The email for your #{employer} employee app was changed",
        heading: "The email for your #{employer} employee app was changed",
        paragraphs: [
          "If you made this change, you don't need to do anything. If you didn't, contact #{employer} right away.",
          contact
        ].compact,
        preheader: "If you didn't make this change, contact #{employer} right away."
      )
    end
  end
end
