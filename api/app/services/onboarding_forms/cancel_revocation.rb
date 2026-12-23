# frozen_string_literal: true

module OnboardingForms
  # Closes the invites a cancelled W-4 batch still owes, so a cancel can't be
  # lost. Same pattern as W9Notifications::QuarantinedNotice.
  #
  # Batch.cancel! marks every send whose link has to be closed revoke_pending
  # in the cancel's own transaction, then tries each one right away. A
  # failure, or a process that stops after the cancel commits, leaves the row
  # revoke_pending with revoke_due_at set; the recurring sweep
  # (OnboardingFormCancelRevocationJob) tries again, waiting longer each time,
  # up to MAX_ATTEMPTS. Then the send becomes revoke_failed, the tracker and
  # the batch say the invite may still be open, and Rails.error is told.
  #
  # Each try decides under Batch.revoke_open_invite!'s login-then-link locks,
  # and then the send's own lock: only a link that is still invited, on the
  # generation this send issued, is revoked. The revoke and the send's new
  # status commit together, so nothing is revoked twice.
  #
  # A W-9 batch's send closes its Form W-9 link the same way, under
  # W9Batch.revoke_invite!'s locks (company, employee, link, request).
  #
  # Job arguments, logs and error reports carry ids and error classes only.
  module CancelRevocation
    class GaveUp < StandardError; end

    MAX_ATTEMPTS = 10
    RETRY_AFTER = 5.minutes
    MAX_RETRY_AFTER = 6.hours
    SWEEP_ACTOR = "Bulk W-4 invite cancel"
    FAILED_MESSAGE = "Couldn't revoke this invite. Revoke it from the employee page."
    W9_FAILED_MESSAGE = "Couldn't close this W-9 link. Send a new one from the employee page to replace it."

    module_function

    # actor: the person who cancelled, on the first try; the sweep passes
    # none and acts as the system for that same cancel. Returns :revoked,
    # :superseded, :signed_up, :ended, :not_owed, :not_due, :busy, :retrying or
    # :gave_up.
    # sweep: true rechecks, under the send's lock, that the try is due, so a
    # stale list never skips the backoff.
    def attempt!(send_id, actor: nil, request: nil, sweep: false)
      outcome = nil
      owed = lambda do |send|
        locked = send.lock!
        next :not_owed unless locked.status == "revoke_pending"

        sweep && locked.revoke_due_at > Time.current ? :not_due : :owed
      end
      # requires_new: a failure rolls back only this try, even inside a caller's transaction.
      ApplicationRecord.transaction(requires_new: true) do
        next outcome = :busy unless claim(send_id)

        send = OnboardingFormSend.find_by(id: send_id)
        next outcome = :not_owed unless send&.status == "revoke_pending"
        # Not due yet: stop before taking any company, login or link lock. The
        # check under the send's lock (owed) still decides.
        next outcome = :not_due if sweep && send.revoke_due_at > Time.current

        link = EmployeeAccountLink.where(company_id: send.company_id, employee_id: send.employee_id)
          .find_by(id: send.employee_account_link_id)
        skipped = nil
        outcome = if send.form_kind == "w9"
          W9Batch.revoke_invite!(send, actor: actor) do
            state = owed.call(send)
            skipped = state unless state == :owed
            skipped.nil?
          end
        elsif link
          Batch.revoke_open_invite!(link, actor, request, generation: send.invite_generation,
            audit_actor: (AuditActor.system_job(SWEEP_ACTOR) unless actor)) do
            state = owed.call(send)
            skipped = state unless state == :owed
            skipped.nil?
          end
        else
          state = owed.call(send)
          state == :owed ? :ended : state
        end
        outcome = skipped if skipped
        settle!(send, outcome) unless outcome.in?(%i[not_owed not_due])
      end
      outcome
    rescue EmployeeLinks::Error, EmployeeLinks::Forbidden, W9Routes::EmployeeNotLocked, ActiveRecord::ActiveRecordError => error
      record_failure!(send_id, error, actor, request)
    end

    def due_send_ids(now: Time.current, limit: 100)
      OnboardingFormSend.revoke_pending.where(revoke_due_at: ..now).order(:revoke_due_at, :id).limit(limit).pluck(:id)
    end

    def retry_due!(limit: 100)
      due_send_ids(limit: limit).count do |send_id|
        attempt!(send_id, sweep: true).in?(%i[revoked superseded signed_up signed ended])
      end
    end

    def claim(send_id)
      ApplicationRecord.connection.select_value(ApplicationRecord.sanitize_sql_array(
        [ "SELECT pg_try_advisory_xact_lock(hashtextextended(?, 0))", "onboarding-form-cancel-revoke:#{send_id}" ]
      ))
    end
    private_class_method :claim

    SETTLED_MESSAGES = {
      revoked: "Invite revoked when the batch was cancelled",
      superseded: "A newer invite replaced this one before the cancel, so the newer one stays open.",
      signed_up: "Already signed up when the batch was cancelled. Their app login stays.",
      signed: "Signed the W-9 before the batch was cancelled.",
      ended: "The invite link had already ended when the batch was cancelled."
    }.freeze

    # A closed link (revoked here, or already ended) reads revoked. A send
    # whose newer invite or login stays goes back to what it was: sent if its
    # email went out, otherwise failed.
    def settle!(send, outcome)
      status = if outcome.in?(%i[revoked ended]) then "revoked"
      elsif send.sent_at then "sent"
      else "failed"
      end
      send.update!(status: status, revoke_due_at: nil, reason_code: nil, message: SETTLED_MESSAGES.fetch(outcome))
    end
    private_class_method :settle!

    def record_failure!(send_id, error, actor, request)
      ApplicationRecord.transaction(requires_new: true) do
        send = OnboardingFormSend.lock.find_by(id: send_id)
        next :not_owed unless send&.status == "revoke_pending"

        attempts = send.revoke_attempts + 1
        Rails.logger.warn("[OnboardingForms::CancelRevocation] send #{send.id} try #{attempts} failed: #{error.class}")
        detail = "Couldn't revoke this invite (try #{attempts} of #{MAX_ATTEMPTS}): #{error.message}".truncate(500)
        next retry_later!(send, attempts, detail) if attempts < MAX_ATTEMPTS

        give_up!(send, attempts, detail, error, actor, request)
      end
    end
    private_class_method :record_failure!

    def retry_later!(send, attempts, detail)
      wait = [ RETRY_AFTER * (2**(attempts - 1)), MAX_RETRY_AFTER ].min
      send.update!(revoke_attempts: attempts, revoke_due_at: Time.current + wait, staff_message: detail)
      :retrying
    end
    private_class_method :retry_later!

    def give_up!(send, attempts, detail, error, actor, request)
      w9 = send.form_kind == "w9"
      send.update!(status: "revoke_failed", revoke_attempts: attempts, revoke_due_at: nil, reason_code: "revoke_failed",
        message: w9 ? W9_FAILED_MESSAGE : FAILED_MESSAGE, staff_message: detail)
      AuditLog.record!(
        user: actor, actor: (AuditActor.system_job(w9 ? W9Batch::AUDIT_ACTOR : SWEEP_ACTOR) unless actor),
        organization_id: send.company.organization_id, company_id: send.company_id,
        action: "onboarding_form#revoke_failed", record_type: "OnboardingFormSend", record_id: send.id,
        subject_name: send.employee.display_name, event_category: "compliance",
        metadata: { batch_id: send.onboarding_form_batch_id, error: error.class.name, attempts: attempts },
        ip_address: request&.remote_ip, user_agent: request&.user_agent, request_id: request&.request_id
      )
      Rails.error.report(GaveUp.new("Cancel revoke for onboarding form send #{send.id} gave up after #{attempts} tries"),
        handled: true, severity: :error, context: { onboarding_form_send_id: send.id, error_class: error.class.name })
      :gave_up
    end
    private_class_method :give_up!
  end
end
