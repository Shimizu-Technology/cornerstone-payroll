# frozen_string_literal: true

module W9Notifications
  # The incident owner's notice that a W-9 was quarantined, handed off so it
  # can't be lost. Same pattern as TinReplacedNotice.
  #
  # The quarantined review itself is the record that a notice is owed: its
  # status and quarantined_at commit with the quarantine. The job sends the
  # email after commit, and the recurring sweep finds any review still owed
  # one, so a failed send, a lost job or a process that stops after commit is
  # retried. A failed notice never undoes the quarantine.
  #
  # Each attempt writes an "employee_w9#quarantined_notice" audit row: sent,
  # captured and skipped are final; failed is retried, waiting longer each
  # time, up to MAX_ATTEMPTS (about five days). The row names the admins
  # reached, by user id, so a retry goes only to the others. Rows older than
  # quarantined_at belong to an earlier quarantine that was undone.
  module QuarantinedNotice
    class DeliveryError < StandardError; end

    OUTCOME_ACTION = "employee_w9#quarantined_notice"
    RECORD_TYPE = "EmployeeW9ReviewRequest"
    FINAL_OUTCOMES = %w[sent captured skipped].freeze
    MAX_ATTEMPTS = 12
    JOB_ATTEMPTS = 2
    RETRY_AFTER = 10.minutes
    MAX_RETRY_AFTER = 24.hours
    # A quarantine this new still belongs to its own job.
    PENDING_GRACE = 2.minutes
    RECOVERY_WINDOW = 30.days

    module_function

    def enqueue_after_commit(review)
      review_id = review.id
      ActiveRecord.after_all_transactions_commit do
        SendW9QuarantinedNoticeJob.perform_later(review_id)
      rescue StandardError => error
        # The sweep sends it.
        Rails.logger.warn("[W9Notifications::QuarantinedNotice] Enqueue failed: #{error.class}")
      end
    end

    # Sends the notice for one quarantined review unless it's done. Raises
    # DeliveryError after recording a failed attempt, so the job retries.
    #
    # An advisory lock keeps two workers off the same notice. It isn't the
    # review row: undoing a quarantine locks the company and then the review,
    # and the audit row written here needs the company.
    def deliver_pending!(review_id, sweep: false)
      outcome = nil
      ApplicationRecord.transaction do
        next outcome = :busy unless claim(review_id)

        review = EmployeeW9ReviewRequest.find_by(id: review_id)
        next outcome = :not_owed unless review&.quarantined?

        rows = outcome_rows([ review.id ]).fetch(review.id, [])
        state = state_of(review.quarantined_at, rows)
        next outcome = state if state.in?(%i[done gave_up])
        next outcome = :not_due if sweep && state == :waiting

        outcome = attempt!(review, current_rows(review.quarantined_at, rows))
      end
      raise DeliveryError, "W-9 quarantine notice for review #{review_id} failed" if outcome == :failed

      outcome
    end

    def due_review_ids(now: Time.current, limit: 100)
      owed = EmployeeW9ReviewRequest.quarantined.where(quarantined_at: (now - RECOVERY_WINDOW)..)
        .order(:id).pluck(:id, :quarantined_at)
      return [] if owed.empty?

      rows = outcome_rows(owed.map(&:first))
      owed.select { |id, at| state_of(at, rows.fetch(id, []), now: now) == :due }.map(&:first).first(limit)
    end

    def retry_due!(limit: 100)
      due_review_ids(limit: limit).count do |review_id|
        deliver_pending!(review_id, sweep: true).in?(%i[sent captured skipped])
      rescue DeliveryError
        false
      end
    end

    def claim(review_id)
      ApplicationRecord.connection.select_value(ApplicationRecord.sanitize_sql_array(
        [ "SELECT pg_try_advisory_xact_lock(hashtextextended(?, 0))", "w9-quarantined-notice:#{review_id}" ]
      ))
    end
    private_class_method :claim

    # review id => [[metadata, created_at], ...], oldest first.
    def outcome_rows(review_ids)
      AuditLog.where(action: OUTCOME_ACTION, record_type: RECORD_TYPE, record_id: review_ids).order(:id)
        .pluck(:record_id, :metadata, :created_at).group_by(&:first).transform_values { |rows| rows.map { |row| row.drop(1) } }
    end
    private_class_method :outcome_rows

    def current_rows(quarantined_at, rows)
      rows.select { |_metadata, at| at >= quarantined_at }
    end
    private_class_method :current_rows

    def state_of(quarantined_at, rows, now: Time.current)
      rows = current_rows(quarantined_at, rows)
      return :done if rows.any? { |metadata, _at| metadata["outcome"].in?(FINAL_OUTCOMES) }
      return :gave_up if rows.length >= MAX_ATTEMPTS

      due_at = rows.empty? ? quarantined_at + PENDING_GRACE : rows.last.last + retry_after(rows.length)
      due_at <= now ? :due : :waiting
    end
    private_class_method :state_of

    def retry_after(failures)
      [ RETRY_AFTER * (2**(failures - 1)), MAX_RETRY_AFTER ].min
    end

    def attempt!(review, rows)
      reached = rows.flat_map { |metadata, _at| Array(metadata["notified_user_ids"]) }
      admins = QuarantinedEmail.recipients(review.company)
      results = admins.reject { |admin| admin.id.in?(reached) }.to_h do |admin|
        key = "w9-quarantined-#{review.id}-#{review.quarantined_at.to_i}-#{admin.id}"
        [ admin.id, QuarantinedEmail.deliver(company: review.company, to: admin.email, idempotency_key: key) ]
      end
      notified = results.select { |_id, status| status.in?(%i[sent captured]) }
      status = if results.value?(:failed) || admins.empty? then :failed
      elsif notified.any? || reached.any? then notified.values.first || :sent
      else :skipped
      end
      attempt = rows.length + 1

      AuditLog.record!(
        actor: AuditActor.system_job("W-9 quarantine notice"),
        company_id: review.company_id, organization_id: review.company.organization_id,
        action: OUTCOME_ACTION, record_type: RECORD_TYPE, record_id: review.id, event_category: "compliance",
        metadata: { employee_id: review.employee_id, outcome: status.to_s, attempt: attempt,
                    notified_user_ids: notified.keys, reason: ("no_recipients" if admins.empty?) }.compact
      )
      if status == :failed && attempt >= MAX_ATTEMPTS
        Rails.error.report(DeliveryError.new("W-9 quarantine notice for review #{review.id} gave up after #{attempt} attempts"),
          handled: true, severity: :error)
      end
      status
    end
    private_class_method :attempt!
  end
end
