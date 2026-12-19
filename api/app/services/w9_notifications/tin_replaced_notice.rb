# frozen_string_literal: true

module W9Notifications
  # The contractor's notice that an applied Form W-9 replaced their taxpayer
  # ID (onboarding spec v5 §8.1), handed off so it can't be lost.
  #
  # The Apply's own audit row ("employee_w9#applied" with tin_replaced: true),
  # written in the Apply transaction, is the record that a notice is owed. The
  # job sends it after commit; its recurring sweep finds any applied
  # replacement in the last RECOVERY_WINDOW without a final outcome, so a
  # process that stops after commit, a lost job or a transport failure is
  # retried. Each attempt writes an "employee_w9#tin_replaced_notice" audit
  # row with its outcome: sent, captured and skipped are final; failed is
  # retried RETRY_AFTER later, up to MAX_ATTEMPTS. The provider idempotency
  # key (per review) keeps a retry after an unrecorded send from emailing
  # twice.
  module TinReplacedNotice
    class DeliveryError < StandardError; end

    APPLIED_ACTION = "employee_w9#applied"
    OUTCOME_ACTION = "employee_w9#tin_replaced_notice"
    RECORD_TYPE = "EmployeeW9ReviewRequest"
    FINAL_OUTCOMES = %w[sent captured skipped].freeze
    MAX_ATTEMPTS = 5
    RETRY_AFTER = 10.minutes
    RECOVERY_WINDOW = 30.days

    module_function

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
    def deliver_pending!(review_id)
      outcome = nil
      ApplicationRecord.transaction do
        review = EmployeeW9ReviewRequest.lock.find_by(id: review_id)
        next outcome = :not_owed unless review && owed?(review)

        outcomes = outcomes_for(review)
        next outcome = :done if outcomes.any? { |entry| entry.in?(FINAL_OUTCOMES) }

        attempts = outcomes.count("failed")
        next outcome = :gave_up if attempts >= MAX_ATTEMPTS

        status = TinReplacedEmail.deliver(employee: review.employee, review: review)
        record_outcome!(review, status, attempt: attempts + 1)
        outcome = status
      end
      raise DeliveryError, "W-9 TIN replaced notice for review #{review_id} failed" if outcome == :failed

      outcome
    end

    # Applied replacements in the recovery window that still owe a notice:
    # never attempted, or failed fewer than MAX_ATTEMPTS times with the last
    # failure at least RETRY_AFTER ago.
    def due_review_ids(now: Time.current, limit: 100)
      owed = AuditLog.where(action: APPLIED_ACTION, record_type: RECORD_TYPE, created_at: (now - RECOVERY_WINDOW)..)
        .where("audit_logs.metadata ->> 'tin_replaced' = 'true'").distinct.pluck(:record_id)
      return [] if owed.empty?

      attempts = AuditLog.where(action: OUTCOME_ACTION, record_type: RECORD_TYPE, record_id: owed)
        .pluck(:record_id, Arel.sql("audit_logs.metadata ->> 'outcome'"), :created_at).group_by(&:first)
      owed.select do |review_id|
        rows = attempts.fetch(review_id, [])
        next true if rows.empty?
        next false if rows.any? { |_id, result, _at| result.in?(FINAL_OUTCOMES) }

        failures = rows.select { |_id, result, _at| result == "failed" }
        failures.length < MAX_ATTEMPTS && failures.map(&:last).max <= now - RETRY_AFTER
      end.sort.first(limit)
    end

    def retry_due!(limit: 100)
      due_review_ids(limit: limit).count do |review_id|
        deliver_pending!(review_id)
        true
      rescue DeliveryError
        false
      end
    end

    def owed?(review)
      review.status == "applied" &&
        AuditLog.where(company_id: review.company_id, action: APPLIED_ACTION, record_type: RECORD_TYPE, record_id: review.id)
          .where("audit_logs.metadata ->> 'tin_replaced' = 'true'").exists?
    end

    def outcomes_for(review)
      AuditLog.where(company_id: review.company_id, action: OUTCOME_ACTION, record_type: RECORD_TYPE, record_id: review.id)
        .pluck(Arel.sql("audit_logs.metadata ->> 'outcome'"))
    end

    def record_outcome!(review, status, attempt:)
      AuditLog.record!(
        actor: AuditActor.system_job("W-9 taxpayer ID change notice"),
        company_id: review.company_id,
        organization_id: review.company.organization_id,
        action: OUTCOME_ACTION,
        record_type: RECORD_TYPE,
        record_id: review.id,
        event_category: "compliance",
        metadata: { employee_id: review.employee_id, outcome: status.to_s, attempt: attempt }
      )
    end
  end
end
