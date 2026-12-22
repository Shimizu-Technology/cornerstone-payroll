# frozen_string_literal: true

module OnboardingForms
  # Bulk W-4 invites (onboarding spec v6 §4).
  #
  # - At most 50 people per batch, enforced here and by a database check.
  # - On-file addresses only. A row with no email, a placeholder, a shared or
  #   bounced address, an address that belongs to a staff member or manager,
  #   an open request, or a tax-agency lock-in is excluded with its reason.
  # - The sender passes a fresh second factor first (the controller).
  # - One running batch per company (a unique index and an advisory lock),
  #   and at most DAILY_CAP people a day per company.
  # - A repeated request key returns the batch it started.
  # - Sent by OnboardingFormBatchJob, never inline.
  # - Cancel stops unsent rows and revokes the invite links already issued,
  #   retried by CancelRevocation until each is closed or it gives up.
  #
  # Approval of what comes back stays staff-only, whoever sent the batch.
  #
  # form_kind "w9" sends Form W-9 links to contractors the same way; W9Batch
  # has what differs (its exclusions, the sender's email confirmation, its
  # own daily cap, and closing W-9 links on cancel).
  module Batch
    class Refused < StandardError; end

    MAX_SIZE = OnboardingFormBatch::MAX_SIZE
    DAILY_CAP = 200
    LOCK_NAMESPACE = 742_031_911
    # A running batch with no progress for this long has stopped (its job
    # died). The next start, or anyone looking at it, finishes it.
    STALLED_AFTER = 30.minutes
    NUDGE_AFTER = 2.minutes
    ALREADY_RUNNING = "Invites are already going out for this company. Wait for them to finish, then try again."
    CANCEL_REVOKE_REASON = "Bulk W-4 invite cancelled by the sender"
    # A send that recorded its email attempt (an invite's link, or an app
    # request) but whose run stopped before recording the result: it isn't
    # sent again, so nobody gets a second email.
    UNCONFIRMED = "This email may have gone out, but it wasn't confirmed. If they didn't get it, send it again."
    CANCELLED_UNCONFIRMED = "Batch cancelled. This email may have gone out, but it wasn't confirmed."

    module_function

    Exclusion = Data.define(:employee_id, :name, :reason, :reason_code)
    # What a client reads for a refusal made as a staff member.
    REFUSED_FOR_CLIENT = "This invite couldn't be sent. Ask Cornerstone why."
    # route: "link" or "app" for a W-4 (Tracker#w4_route); nil for a W-9.
    Recipient = Data.define(:employee_id, :name, :masked_email, :wording, :status_label, :route) do
      def initialize(route: nil, **rest) = super
    end

    # What a batch for these people would do, without sending anything.
    def preview(company:, actor:, employee_ids:, tracker: Tracker.new(company, staff: actor.staff_member?), form_kind: "w4")
      return W9Batch.preview(company: company, actor: actor, employee_ids: employee_ids, tracker: tracker) if w9?(form_kind)

      Guard.prevent_impersonated_writes!
      EmployeeLinks.require_invitation_management!(actor, company)
      ids = normalize_ids!(employee_ids)
      recipients = []
      excluded = []
      ids.each do |id|
        row = tracker.row_for(id, form: "w4")
        unless row
          name = company.employees.where(id: id).pick(:first_name, :last_name)&.compact&.join(" ")
          excluded << Exclusion.new(employee_id: id, name: name.presence || "Employee", reason: "Not an active W-2 employee",
            reason_code: "not_w2")
          next
        end
        if row.send_block || row.open_request
          code = if row.send_block.nil? then "already_asked"
          elsif row.send_block == Tracker::STAFF_LOGIN_BLOCK then "staff_login"
          else "send_blocked"
          end
          excluded << Exclusion.new(employee_id: id, name: row.employee.display_name,
            reason: row.send_block || already_asked(row.open_request), reason_code: code)
        else
          recipients << Recipient.new(employee_id: id, name: row.employee.display_name,
            masked_email: mask_email(row.employee.email), wording: row.wording, status_label: row.status_label,
            route: tracker.w4_route(row.employee))
        end
      end
      { recipients: recipients, excluded: excluded, max_size: MAX_SIZE, daily_remaining: daily_remaining(company),
        online_open: W4Request.online_open?(company) || W4Delivery.link_enabled?(company) }
    end

    # form_kind "w9" also needs email_binding_confirmed and the preview's
    # confirmation_key (W9Batch.verify_confirmation!).
    def start!(company:, actor:, employee_ids:, request_key:, request: nil, form_kind: "w4", email_binding_confirmed: nil,
      confirmation_key: nil)
      Guard.prevent_impersonated_writes!
      form_kind = w9?(form_kind) ? "w9" : "w4"
      EmployeeLinks.require_invitation_management!(actor, company)
      ids = normalize_ids!(employee_ids)
      batch = nil
      replayed = false
      with_company_lock(company) do
        if (existing = OnboardingFormBatch.find_by(company_id: company.id, request_key: request_key))
          raise Refused, "Refresh the page and try again." unless existing.form_kind == form_kind
          W9Batch.require_inviter!(actor, company) if form_kind == "w9"
          batch = existing
          replayed = true
          next
        end
        running = OnboardingFormBatch.where(company_id: company.id, status: "running").lock.first
        if running
          raise Refused, ALREADY_RUNNING unless stalled?(running)

          finish!(running)
        end

        plan = if form_kind == "w9"
          W9Batch.plan(company: company, actor: actor, employee_ids: ids, tracker: Tracker.new(company, staff: actor.staff_member?))
        else
          preview(company: company, actor: actor, employee_ids: ids)
        end
        recipients = plan[:recipients]
        raise Refused, "Nobody in this selection can get an invite now. See the reasons in the preview." if recipients.empty?
        if recipients.size > plan[:daily_remaining]
          if form_kind == "w9"
            raise Refused, "This company has #{plan[:daily_remaining]} bulk W-9 sends left today (#{W9Batch::DAILY_CAP} a day in bulk). " \
              "Send single W-9s from the contractor's page."
          end
          raise Refused, "This company can send #{plan[:daily_remaining]} more W-4 invites today (#{DAILY_CAP} a day)."
        end
        if form_kind == "w9"
          W9Batch.verify_confirmation!(plan, email_binding_confirmed: email_binding_confirmed, confirmation_key: confirmation_key)
          digests = W9Batch.recipient_digests(company, plan.fetch(:emails))
        end

        batch = OnboardingFormBatch.create!(
          company: company, form_kind: form_kind, request_key: request_key, status: "running", started_by: actor,
          started_by_staff: actor.staff_member?, selected_count: recipients.size, excluded_count: plan[:excluded].size,
          exclusions: plan[:excluded].map { |exclusion| stored_exclusion(exclusion) }, started_at: Time.current, request_id: request&.request_id
        )
        recipients.each do |recipient|
          OnboardingFormSend.create!(company_id: company.id, employee_id: recipient.employee_id, batch: batch,
            form_kind: form_kind, wording: recipient.wording, status: "queued", sent_by: actor,
            recipient_email_digest: digests&.fetch(recipient.employee_id))
        end
        AuditLog.record!(
          user: actor, organization_id: company.organization_id, company_id: company.id,
          action: "onboarding_form#batch_started", record_type: "OnboardingFormBatch", record_id: batch.id,
          subject_name: company.name, event_category: "compliance",
          metadata: { form_kind: form_kind, selected: recipients.size, excluded: plan[:excluded].size,
            employee_ids: recipients.map(&:employee_id), email_binding_confirmed: (true if form_kind == "w9") }.compact,
          ip_address: request&.remote_ip, user_agent: request&.user_agent, request_id: request&.request_id
        )
      end
      job_for(batch).perform_later(company.id, batch.id) unless replayed
      [ batch, replayed ]
    end

    # Stops what hasn't gone out and revokes the open invites this batch sent.
    def cancel!(batch:, actor:, request: nil)
      Guard.prevent_impersonated_writes!
      company = batch.company
      EmployeeLinks.require_invitation_management!(actor, company)
      W9Batch.require_inviter!(actor, company) if batch.form_kind == "w9"
      owed = []
      with_company_lock(company) do
        # Lock order: company, then batch, then sends (then a W-4 link's
        # invite rows, in W4Routes). W9InviteService.create! holds the company
        # (FOR UPDATE) when W9Batch.record_issue! locks a send, and signing a
        # W-4 link holds the company, then its link (W4ReviewSubmission); this
        # transaction's audit row takes the company (KEY SHARE, its foreign
        # key) after the sends. Taking the company first means a cancel waits
        # for an issue or signing in flight instead of each waiting on the other.
        EmployeeLinks.lock_company!(company.id)
        locked = OnboardingFormBatch.where(company_id: company.id).lock.find(batch.id)
        raise Refused, "This batch already finished. Cancel single requests from the tracker." unless locked.running?

        now = Time.current
        locked.update!(status: "cancelled", cancelled_at: now, cancelled_by: actor, finished_at: now)
        # Locked, so an invite mid-issue (W4Invite#record_issue!) finishes
        # first and is read with its link, or sees this cancel and rolls back.
        queued = locked.sends.where(status: "queued").order(:id).lock.to_a
        OnboardingFormSend.where(id: queued.reject { |send| send.employee_account_link_id || send.employee_w9_invite_id || send.employee_w4_invite_id }.map(&:id))
          .update_all(status: "cancelled", message: "Batch cancelled", updated_at: now)
        # Emailed W-4 links close now: they are Payroll's own, with no login to
        # end (W4Routes). Sent ones read revoked; one whose email never
        # confirmed reads cancelled.
        link_sends = locked.sends.where(status: %w[queued sent failed], channel: "w4_link").where.not(employee_w4_invite_id: nil).to_a
        closed = W4Routes.close_for_cancelled_batch!(link_sends.map(&:employee_w4_invite_id), company_id: company.id, actor: actor, at: now)
        # Only sends whose link this closed: a link already signed, replaced or
        # closed keeps its send as it was.
        link_sends.select { |send| closed.include?(send.employee_w4_invite_id) }.group_by { |send| send.status == "sent" }.each do |sent, rows|
          OnboardingFormSend.where(id: rows.map(&:id)).update_all(
            sent ? { status: "revoked", message: "Link closed after the batch was cancelled", updated_at: now } :
              { status: "cancelled", sent_at: nil, reason_code: "unconfirmed", message: CANCELLED_UNCONFIRMED, updated_at: now }
          )
        end
        # A queued link send whose link this didn't close (signed, replaced or
        # closed before the cancel, after its run recorded the link and
        # stopped) never confirmed its email: settled the same way.
        OnboardingFormSend.where(id: link_sends.select { |send| send.status == "queued" && !closed.include?(send.employee_w4_invite_id) }.map(&:id))
          .update_all(status: "cancelled", sent_at: nil, reason_code: "unconfirmed", message: CANCELLED_UNCONFIRMED, updated_at: now)
        # An app user's email recorded but never confirmed (its run stopped):
        # settled here, never revoked. Their app login stays.
        OnboardingFormSend.where(id: queued.select { |send| send.employee_account_link_id && send.channel == "app_request" }.map(&:id))
          .update_all(status: "cancelled", reason_code: "unconfirmed", message: CANCELLED_UNCONFIRMED, updated_at: now)
        # Every link this batch issued is owed a revoke, recorded in this
        # commit: a stop after it leaves the sweep to finish.
        owed = locked.sends.where(status: %w[queued sent failed], channel: %w[invite resend])
          .where.not(employee_account_link_id: nil).where.not(invite_generation: nil).order(:id).pluck(:id)
        # A W-9 send's emailed link, recorded before its email.
        owed += locked.sends.where(form_kind: "w9", status: %w[queued sent failed skipped]).where.not(employee_w9_invite_id: nil)
          .order(:id).pluck(:id)
        # reason_code cleared: an earlier "unconfirmed" no longer describes the row.
        OnboardingFormSend.where(id: owed).update_all(status: "revoke_pending", revoke_due_at: now, revoke_attempts: 0,
          reason_code: nil, message: "Closing this invite after the batch was cancelled", updated_at: now)
        AuditLog.record!(
          user: actor, organization_id: company.organization_id, company_id: company.id,
          action: "onboarding_form#batch_cancelled", record_type: "OnboardingFormBatch", record_id: locked.id,
          subject_name: company.name, event_category: "compliance",
          metadata: { revoking: owed.size },
          ip_address: request&.remote_ip, user_agent: request&.user_agent, request_id: request&.request_id
        )
      end
      owed.each { |send_id| CancelRevocation.attempt!(send_id, actor: actor, request: request) }
      batch.reload
    end

    # The job's step: every queued send, one at a time, until the batch ends.
    def process!(batch)
      return unless batch.running?

      batch.sends.where(status: "queued").order(:id).each do |send|
        break unless OnboardingFormBatch.where(id: batch.id, company_id: batch.company_id, status: "running").exists?
        next W9Batch.deliver!(send, batch) if send.form_kind == "w9"

        # An earlier run recorded this send's email attempt and stopped before
        # its result (a recovered batch): don't send a second email.
        if send.employee_account_link_id || send.employee_w4_invite_id
          settle_queued_send!(send, status: "failed", message: UNCONFIRMED, reason_code: "unconfirmed")
          next
        end

        begin
          # A fresh read for each person (W4Invite builds its own tracker, in
          # client wording): someone who signed while earlier invites went out
          # is held back, not emailed from a stale snapshot.
          W4Invite.call(employee: send.employee, actor: batch.started_by, batch_send: send, ignore_open_request: false)
        rescue W4Invite::Refused, EmployeeLinks::Forbidden => error
          # W4Invite has usually recorded its own refusal already; this covers
          # the rest (the starter lost access) without the staff detail.
          settle_queued_send!(send, status: "skipped", message: client_safe_message(error.message, batch.started_by),
            reason_code: error.is_a?(EmployeeLinks::Forbidden) ? "forbidden" : "not_sendable",
            staff_message: error.message.truncate(500))
        rescue StandardError => error
          Rails.logger.error("[OnboardingForms::Batch] send #{send.id} failed: #{error.class}")
          settle_queued_send!(send, status: "failed", message: "Couldn't send this invite. Check the employee's app status.",
            reason_code: "error")
        end
      end
      finish!(batch) if batch.reload.running? && !batch.sends.where(status: "queued").exists?
    end

    # Records how a send ended, only while it is still queued: a cancel (or
    # a result) committed meanwhile stays. Locks in cancel!'s order, batch
    # then send. True when it wrote.
    def settle_queued_send!(send, status:, message:, **attributes)
      ApplicationRecord.transaction do
        if send.onboarding_form_batch_id
          OnboardingFormBatch.where(company_id: send.company_id).lock.find(send.onboarding_form_batch_id)
        end
        send.reload.lock!
        next false unless send.status == "queued"

        send.update!(status: status, message: message.to_s.truncate(500), **attributes)
        true
      end
    end

    def finish!(batch)
      batch.with_lock do
        next unless batch.running?

        now = Time.current
        batch.sends.where(status: "queued")
          .where("employee_account_link_id IS NOT NULL OR employee_w9_invite_id IS NOT NULL OR employee_w4_invite_id IS NOT NULL")
          .update_all(status: "failed", message: UNCONFIRMED, reason_code: "unconfirmed", updated_at: now)
        batch.sends.where(status: "queued").update_all(status: "failed", message: "Stopped before sending", updated_at: now)
        batch.update!(status: "finished", finished_at: now)
        AuditLog.record!(
          user: batch.started_by, organization_id: batch.company.organization_id, company_id: batch.company_id,
          action: "onboarding_form#batch_finished", record_type: "OnboardingFormBatch", record_id: batch.id,
          subject_name: batch.company.name, event_category: "compliance", metadata: counts(batch)
        )
      end
    end

    def stalled?(batch)
      last = [ batch.started_at, batch.sends.maximum(:updated_at) ].compact.max
      last < STALLED_AFTER.ago
    end

    # Queues the job again for a running batch with no recent progress.
    def nudge!(batch)
      # No writes from any impersonated session (view-as or Clerk), even when a caller forgets to check.
      return unless batch.running? && !Current.impersonated_session?
      return finish!(batch) if stalled?(batch)

      last = [ batch.started_at, batch.sends.maximum(:updated_at) ].compact.max
      return if last > NUDGE_AFTER.ago
      return unless Rails.cache.write("onboarding_form_batch:nudge:#{batch.id}", true, unless_exist: true, expires_in: NUDGE_AFTER)

      job_for(batch).perform_later(batch.company_id, batch.id)
    end

    # A W-9 batch runs on its own job class, so a worker still on code from
    # before W-9 batches can't load it (the job fails and a nudge queues it
    # again) instead of working its sends through the W-4 path.
    def job_for(batch)
      batch.form_kind == "w9" ? OnboardingFormW9BatchJob : OnboardingFormBatchJob
    end

    # form_kind: the latest batch of that form only ("w4" or "w9").
    def latest(company, form_kind: nil)
      scope = OnboardingFormBatch.where(company_id: company.id, started_at: 1.day.ago..)
      scope = scope.where(form_kind: form_kind) if form_kind
      scope.order(started_at: :desc, id: :desc).first
    end

    # sends, links and invites: pass the batch's loaded sends, its
    # revoke_failed_links and W9Batch.revoke_owed_invites to share them with
    # the results (one query each, however many sends).
    def counts(batch, sends: nil, links: nil, invites: nil)
      sends ||= batch.sends.to_a
      links ||= revoke_failed_links(sends)
      invites ||= W9Batch.revoke_owed_invites(sends)
      by = sends.map(&:status).tally
      stuck = sends.select { |send| REVOKE_OWED.include?(send.status) }
        .map { |send| live_status(send, links: links, invites: invites) }.tally
      { selected: batch.selected_count, excluded: batch.excluded_count,
        sent: by["sent"].to_i + by["revoked"].to_i + by["revoke_failed"].to_i + by["revoke_pending"].to_i,
        queued: by["queued"].to_i, skipped: by["skipped"].to_i, failed: by["failed"].to_i,
        cancelled: by["cancelled"].to_i, revoked: by["revoked"].to_i + stuck["revoked"].to_i,
        revoke_pending: stuck["revoke_pending"].to_i, revoke_failed: stuck["revoke_failed"].to_i }
    end

    # A send still owed a revoke (pending or given up) is read from its link
    # as it is now: once someone revokes the link (or it ends, or the worker
    # signs up), the warning is over. Read-time, so nothing writes on a read.
    REVOKE_OWED = %w[revoke_pending revoke_failed].freeze
    RESOLVED_MESSAGES = {
      "revoked" => "Invite closed after the batch was cancelled",
      "sent" => "Signed up after the batch was cancelled. Their app login stays.",
      "superseded" => "A newer invite replaced this one before the cancel, so the newer one stays open."
    }.freeze

    # links and invites: revoke_failed_links and W9Batch.revoke_owed_invites
    # of the sends being read, so a page of them costs one query, not one each.
    def live_status(send, links: nil, invites: nil)
      return send.status unless REVOKE_OWED.include?(send.status)
      return W9Batch.live_status(send, invites: invites) if send.form_kind == "w9"

      links ||= revoke_failed_links([ send ])
      link = links[send.employee_account_link_id]
      link = nil unless link && link.company_id == send.company_id && link.employee_id == send.employee_id
      if link&.invited?
        # A newer resend rotated the link: this send's invite is closed, and
        # the newer one stays open, not this cancel's to close.
        return send.status if send.invite_generation.nil? || link.invite_generation == send.invite_generation

        return "superseded"
      end

      link&.active? || link&.former? ? "sent" : "revoked"
    end

    # The company's links behind these sends' owed revokes, by id, in one query.
    def revoke_failed_links(sends)
      wanted = sends.select { |send| REVOKE_OWED.include?(send.status) && send.employee_account_link_id }
      return {} if wanted.empty?

      wanted.group_by(&:company_id).flat_map do |company_id, rows|
        EmployeeAccountLink.where(company_id: company_id, id: rows.map(&:employee_account_link_id).uniq).to_a
      end.index_by(&:id)
    end

    # for_staff: false shows "Cornerstone" for a batch a staff member started.
    def payload(batch, for_staff:)
      sends = batch.sends.order(:id).to_a
      links = revoke_failed_links(sends)
      invites = W9Batch.revoke_owed_invites(sends)
      names = batch.company.employees.where(id: sends.map(&:employee_id).uniq).index_by(&:id)
      {
        id: batch.id, form_kind: batch.form_kind, status: batch.status, started_at: batch.started_at.iso8601, finished_at: batch.finished_at&.iso8601,
        started_by: for_staff || !batch.started_by_staff ? batch.started_by.name : "Cornerstone",
        counts: counts(batch, sends: sends, links: links, invites: invites),
        excluded: batch.exclusions.map do |row|
          reason = for_staff ? row["staff_reason"] || row["reason"] : client_reason(row["reason"])
          row.slice("employee_id", "name").merge("reason" => reason)
        end,
        results: sends.map do |send|
          status = live_status(send, links: links, invites: invites)
          message = if status != send.status then (send.form_kind == "w9" ? W9Batch::RESOLVED_MESSAGES : RESOLVED_MESSAGES).fetch(status)
          elsif for_staff then send.staff_message || send.message
          else send.message
          end
          { employee_id: send.employee_id, name: names[send.employee_id]&.display_name || "Employee", status: status,
            email_status: send.email_status, message: message }.compact
        end
      }
    end

    # A refusal's text for clients: a staff actor's EmployeeLinks or
    # EmployeeContactValidator wording is staff-only, so clients get a
    # generic line; a client actor's wording was already written for them.
    def client_safe_message(detail, actor)
      actor&.staff_member? ? REFUSED_FOR_CLIENT : detail.to_s
    end

    def client_reason(reason)
      reason == Tracker::STAFF_LOGIN_BLOCK ? EmployeeContactValidator::CLIENT_GENERIC_LOGIN_EMAIL_ERROR : reason
    end

    # Stored with client-safe text; the staff wording only when it differs.
    def stored_exclusion(exclusion)
      reason = client_reason(exclusion.reason)
      { "employee_id" => exclusion.employee_id, "name" => exclusion.name, "reason" => reason,
        "reason_code" => exclusion.reason_code, "staff_reason" => (exclusion.reason if exclusion.reason != reason) }.compact
    end

    def already_asked(date)
      "Already asked on #{date.strftime('%b %-d')}. Open request."
    end

    # Batches count everyone they selected; single invites count each send.
    # W-4 only: W-9 invites have their own cap (W9Batch.daily_remaining).
    def daily_remaining(company, form_kind: "w4")
      return W9Batch.daily_remaining(company) if w9?(form_kind)

      day = PayrollBusinessClock.today
      start = day.in_time_zone(EmployeeEmails::Message::GUAM_TIME_ZONE).beginning_of_day
      used = OnboardingFormBatch.where(company_id: company.id, form_kind: "w4", started_at: start..).sum(:selected_count) +
        OnboardingFormSend.where(company_id: company.id, onboarding_form_batch_id: nil, created_at: start..).count
      [ DAILY_CAP - used, 0 ].max
    end

    def w9?(form_kind)
      form_kind.to_s == "w9"
    end

    def normalize_ids!(employee_ids)
      unless employee_ids.is_a?(Array) && employee_ids.all? { |id| id.to_s.match?(/\A[1-9]\d{0,17}\z/) }
        raise Refused, "Select between 1 and #{MAX_SIZE} people."
      end
      ids = employee_ids.map(&:to_i).uniq
      raise Refused, "Select between 1 and #{MAX_SIZE} people." unless ids.size.between?(1, MAX_SIZE)

      ids
    end

    def mask_email(email)
      local, domain = email.to_s.strip.split("@", 2)
      return "" if local.blank? || domain.blank?

      "#{local[0]}#{'•' * [ [ local.length - 1, 1 ].max, 4 ].min}@#{domain}"
    end

    def with_company_lock(company)
      ApplicationRecord.transaction do
        ApplicationRecord.connection.execute(
          ApplicationRecord.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, ?)", LOCK_NAMESPACE, company.id ])
        )
        yield
      end
    end

    # Ends the link only if it is still an open invite, decided under the
    # same login-then-link locks EmployeeLinks::Revoke takes: a worker who
    # finishes signing up meanwhile keeps their login (Revoke itself would
    # end an active link, and possibly the login). generation: the
    # invite_generation this send issued; a later resend rotated the link to a
    # new one, which this cancel must not end. :revoked, :superseded,
    # :signed_up or :ended; :not_owed when the block (run after the link's
    # locks, for the caller's own row) returns false. No actor: the sweep,
    # acting for a cancel already authorized, audited as audit_actor.
    def revoke_open_invite!(link, actor, request, generation: nil, audit_actor: nil)
      raise ArgumentError, "an actor or an audit_actor is required" unless actor || audit_actor

      EmployeeLinks.require_access_management!(actor, link.company) if actor
      ApplicationRecord.transaction do
        # Step 0 of EmployeeLinks's lock order: the company before the login
        # and the link. Close.revoke!'s audit row takes it anyway (its foreign
        # key), and a path holding the company FOR UPDATE then locking the link
        # (an email change, retire, the demo stop) would deadlock with us.
        EmployeeLinks.lock_company!(link.company_id)
        unless EmployeeLinks::Close.lock_link_and_login!(link)
          raise EmployeeLinks::Error, "This employee's app access changed while it was being ended. Try again."
        end
        next :not_owed if block_given? && !yield
        next(link.active? || link.former? ? :signed_up : :ended) unless link.invited?
        next :superseded if generation && link.invite_generation != generation

        EmployeeLinks::Close.revoke!(link, reason: CANCEL_REVOKE_REASON, actor: actor, audit_actor: audit_actor, request: request)
        Current.domain_audit_recorded = true
        :revoked
      end
    end
  end
end
