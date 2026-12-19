# frozen_string_literal: true

module W9Notifications
  # The contractor's notice that an applied Form W-9 replaced their taxpayer
  # ID (onboarding spec v5 §8.1), handed off so it can't be lost.
  #
  # The Apply's own audit row ("employee_w9#applied" with tin_replaced: true),
  # written in the Apply transaction, is the record that a notice is owed. It
  # also holds the recipient (tin_replaced_notice_to), the contractor's email
  # at Apply time, so every attempt goes to the same address under the same
  # idempotency key, and an email edited after Apply can't redirect or drop
  # the alert.
  #
  # The job sends it after commit and retries a transport failure once
  # (JOB_ATTEMPTS). The recurring sweep (every 15 minutes) owns the rest of
  # the budget: it finds any applied replacement in the last RECOVERY_WINDOW
  # without a final outcome, at least PENDING_GRACE old if never tried and
  # RETRY_AFTER since its last failure, so a provider outage of about an hour
  # and a half, a lost job or a process that stops after commit is retried.
  # Each attempt writes an "employee_w9#tin_replaced_notice" audit row with
  # its outcome: sent, captured and skipped are final; failed is retried up
  # to MAX_ATTEMPTS in all. The provider idempotency key (per review) keeps a
  # retry after an unrecorded send from emailing twice. Same pattern as
  # DeliveryConsents::WithdrawalConfirmation.
  module TinReplacedNotice
    class DeliveryError < StandardError; end

    APPLIED_ACTION = "employee_w9#applied"
    OUTCOME_ACTION = "employee_w9#tin_replaced_notice"
    RECORD_TYPE = "EmployeeW9ReviewRequest"
    RECIPIENT_KEY = "tin_replaced_notice_to"
    FINAL_OUTCOMES = %w[sent captured skipped].freeze
    # Attempts in all: the job's (JOB_ATTEMPTS, seconds apart) and then the
    # sweep's, at least RETRY_AFTER apart.
    MAX_ATTEMPTS = 8
    JOB_ATTEMPTS = 2
    RETRY_AFTER = 10.minutes
    # An applied replacement this new still belongs to its own job.
    PENDING_GRACE = 2.minutes
    RECOVERY_WINDOW = 30.days

    module_function

    # The audit metadata for an Apply that replaced a TIN: who the notice
    # goes to, snapshotted now. Blank when the contractor has no email.
    def recipient_metadata(employee)
      { RECIPIENT_KEY => employee.email.to_s.strip }
    end

    def enqueue_after_commit(review)
      review_id = review.id
      ActiveRecord.after_all_transactions_commit do
        SendW9TinReplacedNoticeJob.perform_later(review_id)
      rescue StandardError => error
        # The sweep sends it.
        Rails.logger.warn("[W9Notifications::TinReplacedNotice] Enqueue failed: #{error.class}")
      end
    end

    # Sends the notice for one applied replacement unless it already has a
    # final outcome or ran out of attempts. Raises DeliveryError after
    # recording a failed attempt, so the job retries.
    #
    # sweep: true skips a review another worker holds (SKIP LOCKED) and one
    # not yet due (sweep_due?, rechecked under the lock), so the sweep never
    # races the review's own job.
    def deliver_pending!(review_id, sweep: false)
      outcome = nil
      ApplicationRecord.transaction do
        review = EmployeeW9ReviewRequest.lock(sweep ? "FOR UPDATE SKIP LOCKED" : true).find_by(id: review_id)
        next outcome = (sweep ? :busy : :not_owed) unless review

        applied = applied_audit(review)
        next outcome = :not_owed unless applied

        outcomes = outcome_rows(review)
        next outcome = :done if outcomes.any? { |result, _at| result.in?(FINAL_OUTCOMES) }

        failures = outcomes.filter_map { |result, at| at if result == "failed" }
        next outcome = :gave_up if failures.length >= MAX_ATTEMPTS
        next outcome = :not_due if sweep && !sweep_due?(applied.created_at, failures)

        status = if applied.metadata.key?(RECIPIENT_KEY)
          TinReplacedEmail.deliver(company: review.company, to: applied.metadata[RECIPIENT_KEY], review: review)
        else
          # Written before the recipient was snapshotted: the address on
          # file now may not be the one the alert was owed to, so it isn't
          # sent. TIN_MATCH_ROLLBACK.md lists these for manual outreach.
          :skipped
        end
        record_outcome!(review, status, attempt: failures.length + 1,
          skip_reason: (status == :skipped ? skip_reason(applied, review) : nil))
        outcome = status
      end
      raise DeliveryError, "W-9 TIN replaced notice for review #{review_id} failed" if outcome == :failed

      outcome
    end

    # Applied replacements in the recovery window that still owe a notice:
    # never attempted and at least PENDING_GRACE old, or failed fewer than
    # MAX_ATTEMPTS times with the last failure at least RETRY_AFTER ago.
    def due_review_ids(now: Time.current, limit: 100)
      applied_at = AuditLog.where(action: APPLIED_ACTION, record_type: RECORD_TYPE, created_at: (now - RECOVERY_WINDOW)..)
        .where("audit_logs.metadata ->> 'tin_replaced' = 'true'").group(:record_id).minimum(:created_at)
      return [] if applied_at.empty?

      attempts = AuditLog.where(action: OUTCOME_ACTION, record_type: RECORD_TYPE, record_id: applied_at.keys)
        .pluck(:record_id, Arel.sql("audit_logs.metadata ->> 'outcome'"), :created_at).group_by(&:first)
      applied_at.keys.select do |review_id|
        rows = attempts.fetch(review_id, [])
        next false if rows.any? { |_id, result, _at| result.in?(FINAL_OUTCOMES) }

        failures = rows.filter_map { |_id, result, at| at if result == "failed" }
        failures.length < MAX_ATTEMPTS && sweep_due?(applied_at.fetch(review_id), failures, now: now)
      end.sort.first(limit)
    end

    def retry_due!(limit: 100)
      due_review_ids(limit: limit).count do |review_id|
        deliver_pending!(review_id, sweep: true).in?(%i[sent captured skipped])
      rescue DeliveryError
        false
      end
    end

    # Never tried: due PENDING_GRACE after Apply. Failed: due RETRY_AFTER
    # after the last failure.
    def sweep_due?(applied_at, failures, now: Time.current)
      return applied_at <= now - PENDING_GRACE if failures.empty?

      failures.max <= now - RETRY_AFTER
    end

    def applied_audit(review)
      return nil unless review.status == "applied"

      AuditLog.where(company_id: review.company_id, action: APPLIED_ACTION, record_type: RECORD_TYPE, record_id: review.id)
        .where("audit_logs.metadata ->> 'tin_replaced' = 'true'").order(:id).first
    end

    def owed?(review)
      applied_audit(review).present?
    end

    def outcome_rows(review)
      AuditLog.where(company_id: review.company_id, action: OUTCOME_ACTION, record_type: RECORD_TYPE, record_id: review.id)
        .pluck(Arel.sql("audit_logs.metadata ->> 'outcome'"), :created_at)
    end

    def outcomes_for(review)
      outcome_rows(review).map(&:first)
    end

    def skip_reason(applied, review)
      return "recipient_not_recorded" unless applied.metadata.key?(RECIPIENT_KEY)

      TinReplacedEmail.skip_reason(review.company, applied.metadata[RECIPIENT_KEY])
    end

    def record_outcome!(review, status, attempt:, skip_reason: nil)
      AuditLog.record!(
        actor: AuditActor.system_job("W-9 taxpayer ID change notice"),
        company_id: review.company_id,
        organization_id: review.company.organization_id,
        action: OUTCOME_ACTION,
        record_type: RECORD_TYPE,
        record_id: review.id,
        event_category: "compliance",
        metadata: { employee_id: review.employee_id, outcome: status.to_s, attempt: attempt, skip_reason: skip_reason }.compact
      )
    end
  end
end
