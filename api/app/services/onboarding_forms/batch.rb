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
  # - Cancel stops unsent rows and revokes the invite links already sent.
  #
  # Approval of what comes back stays staff-only, whoever sent the batch.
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

    module_function

    Exclusion = Data.define(:employee_id, :name, :reason, :reason_code)
    # What a client reads for a refusal made as a staff member.
    REFUSED_FOR_CLIENT = "This invite couldn't be sent. Ask Cornerstone why."
    Recipient = Data.define(:employee_id, :name, :masked_email, :wording, :status_label)

    # What a batch for these people would do, without sending anything.
    def preview(company:, actor:, employee_ids:, tracker: Tracker.new(company, staff: actor.staff_member?))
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
            masked_email: mask_email(row.employee.email), wording: row.wording, status_label: row.status_label)
        end
      end
      { recipients: recipients, excluded: excluded, max_size: MAX_SIZE, daily_remaining: daily_remaining(company),
        online_open: W4Request.online_open?(company) }
    end

    def start!(company:, actor:, employee_ids:, request_key:, request: nil)
      Guard.prevent_impersonated_writes!
      EmployeeLinks.require_invitation_management!(actor, company)
      ids = normalize_ids!(employee_ids)
      batch = nil
      replayed = false
      with_company_lock(company) do
        if (existing = OnboardingFormBatch.find_by(company_id: company.id, request_key: request_key))
          batch = existing
          replayed = true
          next
        end
        running = OnboardingFormBatch.where(company_id: company.id, status: "running").lock.first
        if running
          raise Refused, ALREADY_RUNNING unless stalled?(running)

          finish!(running)
        end

        plan = preview(company: company, actor: actor, employee_ids: ids)
        recipients = plan[:recipients]
        raise Refused, "Nobody in this selection can get an invite now. See the reasons in the preview." if recipients.empty?
        if recipients.size > plan[:daily_remaining]
          raise Refused, "This company can send #{plan[:daily_remaining]} more W-4 invites today (#{DAILY_CAP} a day)."
        end

        batch = OnboardingFormBatch.create!(
          company: company, form_kind: "w4", request_key: request_key, status: "running", started_by: actor,
          started_by_staff: actor.staff_member?, selected_count: recipients.size, excluded_count: plan[:excluded].size,
          exclusions: plan[:excluded].map { |exclusion| stored_exclusion(exclusion) }, started_at: Time.current, request_id: request&.request_id
        )
        recipients.each do |recipient|
          OnboardingFormSend.create!(company_id: company.id, employee_id: recipient.employee_id, batch: batch,
            form_kind: "w4", wording: recipient.wording, status: "queued", sent_by: actor)
        end
        AuditLog.record!(
          user: actor, organization_id: company.organization_id, company_id: company.id,
          action: "onboarding_form#batch_started", record_type: "OnboardingFormBatch", record_id: batch.id,
          subject_name: company.name, event_category: "compliance",
          metadata: { form_kind: "w4", selected: recipients.size, excluded: plan[:excluded].size,
            employee_ids: recipients.map(&:employee_id) },
          ip_address: request&.remote_ip, user_agent: request&.user_agent, request_id: request&.request_id
        )
      end
      OnboardingFormBatchJob.perform_later(company.id, batch.id) unless replayed
      [ batch, replayed ]
    end

    # Stops what hasn't gone out and revokes the open invites this batch sent.
    def cancel!(batch:, actor:, request: nil)
      Guard.prevent_impersonated_writes!
      company = batch.company
      EmployeeLinks.require_invitation_management!(actor, company)
      revoke = []
      with_company_lock(company) do
        locked = OnboardingFormBatch.where(company_id: company.id).lock.find(batch.id)
        raise Refused, "This batch already finished. Cancel single requests from the tracker." unless locked.running?

        now = Time.current
        locked.update!(status: "cancelled", cancelled_at: now, cancelled_by: actor, finished_at: now)
        locked.sends.where(status: "queued").update_all(status: "cancelled", message: "Batch cancelled", updated_at: now)
        revoke = locked.sends.where(status: "sent", channel: %w[invite resend]).where.not(employee_account_link_id: nil).to_a
        AuditLog.record!(
          user: actor, organization_id: company.organization_id, company_id: company.id,
          action: "onboarding_form#batch_cancelled", record_type: "OnboardingFormBatch", record_id: locked.id,
          subject_name: company.name, event_category: "compliance",
          metadata: { revoking: revoke.size },
          ip_address: request&.remote_ip, user_agent: request&.user_agent, request_id: request&.request_id
        )
      end
      revoke.each { |send| revoke_link!(send, actor, request) }
      batch.reload
    end

    # The job's step: every queued send, one at a time, until the batch ends.
    def process!(batch)
      return unless batch.running?

      batch.sends.where(status: "queued").order(:id).each do |send|
        break unless OnboardingFormBatch.where(id: batch.id, company_id: batch.company_id, status: "running").exists?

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

      OnboardingFormBatchJob.perform_later(batch.company_id, batch.id)
    end

    def latest(company)
      OnboardingFormBatch.where(company_id: company.id, started_at: 1.day.ago..).order(started_at: :desc, id: :desc).first
    end

    # sends and links: pass the batch's loaded sends and revoke_failed_links
    # to share them with the results (one query each, however many sends).
    def counts(batch, sends: nil, links: nil)
      sends ||= batch.sends.to_a
      links ||= revoke_failed_links(sends)
      by = sends.map(&:status).tally
      stuck = sends.select { |send| send.status == "revoke_failed" }.map { |send| live_status(send, links: links) }.tally
      { selected: batch.selected_count, excluded: batch.excluded_count,
        sent: by["sent"].to_i + by["revoked"].to_i + by["revoke_failed"].to_i,
        queued: by["queued"].to_i, skipped: by["skipped"].to_i, failed: by["failed"].to_i,
        cancelled: by["cancelled"].to_i, revoked: by["revoked"].to_i + stuck["revoked"].to_i,
        revoke_failed: stuck["revoke_failed"].to_i }
    end

    # A send whose revoke failed is read from its link as it is now: once
    # someone revokes the link (or it ends, or the worker signs up), the
    # warning is over. Read-time, so nothing writes on a read.
    RESOLVED_MESSAGES = {
      "revoked" => "Invite closed after the batch was cancelled",
      "sent" => "Signed up after the batch was cancelled. Their app login stays."
    }.freeze

    # links: revoke_failed_links of the sends being read, so a page of them
    # costs one query, not one each.
    def live_status(send, links: nil)
      return send.status unless send.status == "revoke_failed"

      links ||= revoke_failed_links([ send ])
      link = links[send.employee_account_link_id]
      link = nil unless link && link.company_id == send.company_id && link.employee_id == send.employee_id
      return "revoke_failed" if link&.invited?

      link&.active? || link&.former? ? "sent" : "revoked"
    end

    # The company's links behind these sends' failed revokes, by id, in one query.
    def revoke_failed_links(sends)
      wanted = sends.select { |send| send.status == "revoke_failed" && send.employee_account_link_id }
      return {} if wanted.empty?

      wanted.group_by(&:company_id).flat_map do |company_id, rows|
        EmployeeAccountLink.where(company_id: company_id, id: rows.map(&:employee_account_link_id).uniq).to_a
      end.index_by(&:id)
    end

    # for_staff: false shows "Cornerstone" for a batch a staff member started.
    def payload(batch, for_staff:)
      sends = batch.sends.order(:id).to_a
      links = revoke_failed_links(sends)
      names = batch.company.employees.where(id: sends.map(&:employee_id).uniq).index_by(&:id)
      {
        id: batch.id, status: batch.status, started_at: batch.started_at.iso8601, finished_at: batch.finished_at&.iso8601,
        started_by: for_staff || !batch.started_by_staff ? batch.started_by.name : "Cornerstone",
        counts: counts(batch, sends: sends, links: links),
        excluded: batch.exclusions.map do |row|
          reason = for_staff ? row["staff_reason"] || row["reason"] : client_reason(row["reason"])
          row.slice("employee_id", "name").merge("reason" => reason)
        end,
        results: sends.map do |send|
          status = live_status(send, links: links)
          message = if status != send.status then RESOLVED_MESSAGES.fetch(status)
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
    def daily_remaining(company)
      day = PayrollBusinessClock.today
      start = day.in_time_zone(EmployeeEmails::Message::GUAM_TIME_ZONE).beginning_of_day
      used = OnboardingFormBatch.where(company_id: company.id, started_at: start..).sum(:selected_count) +
        OnboardingFormSend.where(company_id: company.id, onboarding_form_batch_id: nil, created_at: start..).count
      [ DAILY_CAP - used, 0 ].max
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
    # :signed_up or :ended.
    def revoke_open_invite!(link, actor, request, generation: nil)
      EmployeeLinks.require_access_management!(actor, link.company)
      ApplicationRecord.transaction do
        unless EmployeeLinks::Close.lock_link_and_login!(link)
          raise EmployeeLinks::Error, "This employee's app access changed while it was being ended. Try again."
        end
        next(link.active? || link.former? ? :signed_up : :ended) unless link.invited?
        next :superseded if generation && link.invite_generation != generation

        EmployeeLinks::Close.revoke!(link, reason: CANCEL_REVOKE_REASON, actor: actor, request: request)
        Current.domain_audit_recorded = true
        :revoked
      end
    end

    # Marks the send revoked only when an open invite was actually revoked.
    # A link already used to sign up, or already ended, stays as it is, and
    # the send says so.
    def revoke_link!(send, actor, request)
      link = EmployeeAccountLink.where(company_id: send.company_id, employee_id: send.employee_id).find_by(id: send.employee_account_link_id)
      case link && revoke_open_invite!(link, actor, request, generation: send.invite_generation)
      when :revoked
        send.update!(status: "revoked", message: "Invite revoked when the batch was cancelled")
      when :superseded
        send.update!(message: "A newer invite replaced this one before the cancel, so the newer one stays open.")
      when :signed_up
        send.update!(message: "Already signed up when the batch was cancelled. Their app login stays.")
      else
        send.update!(message: "The invite link had already ended when the batch was cancelled.")
      end
    rescue EmployeeLinks::Error, EmployeeLinks::Forbidden => error
      # Never silent: the invite may still be open, and the tracker and the
      # batch say so until someone revokes it from the employee page.
      Rails.logger.warn("[OnboardingForms::Batch] revoke failed for send #{send.id}: #{error.class}")
      send.update!(status: "revoke_failed", reason_code: "revoke_failed",
        message: "Couldn't revoke this invite. Revoke it from the employee page.",
        staff_message: "Couldn't revoke this invite: #{error.message}".truncate(500))
      AuditLog.record!(
        user: actor, organization_id: send.company.organization_id, company_id: send.company_id,
        action: "onboarding_form#revoke_failed", record_type: "OnboardingFormSend", record_id: send.id,
        subject_name: send.employee.display_name, event_category: "compliance",
        metadata: { batch_id: send.onboarding_form_batch_id, error: error.class.name },
        ip_address: request&.remote_ip, user_agent: request&.user_agent, request_id: request&.request_id
      )
    end
  end
end
