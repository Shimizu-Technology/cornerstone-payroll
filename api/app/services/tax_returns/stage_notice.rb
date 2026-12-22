# frozen_string_literal: true

module TaxReturns
  # Automatic client status emails. When a return enters a stage flagged
  # notify_client, enqueue_for records one email notice (a
  # tax_practice_notifications row, kind return_update) that waits HOLD
  # before it is sent, so staff fixing a slip of the mouse never email the
  # client twice:
  #
  # - Every stage change, emailing or not, skips the return's notices still
  #   waiting (replaced_by_later_move), so only the latest one goes.
  # - A notice is keyed to the stage entry's workflow event (dedupe_key), so
  #   one entry is never emailed twice, however often it is enqueued; a
  #   return emails the same stage again only after leaving and re-entering it.
  # - A notice that staff skipped, or that can't go (the client or the
  #   return is set to no email, no address on file, archived client), is
  #   recorded as skipped with its reason, so the return page shows why.
  #
  # The single move (TaxReturnsController#transition) and bulk moves call
  # enqueue_for after the stage change is saved and its workflow event
  # recorded, inside the request's Tax staff scope. TaxStageNoticeDeliveryJob
  # sends it (deliver!).
  module StageNotice
    KIND = "return_update"
    CHANNEL = "tax_stage_notice"
    DEDUPE_PREFIX = "stage-entry-"
    HOLD = 5.minutes
    RETRY_BACKOFF = [ 1.minute, 5.minutes, 30.minutes, 2.hours ].freeze
    MAX_ATTEMPTS = RETRY_BACKOFF.size + 1
    HISTORY_LIMIT = 50
    # Why a notice wasn't sent, in words staff read on the return page.
    SKIP_REASONS = {
      "staff_skipped" => "Staff chose not to email the client",
      "client_emails_off" => "The client is set to no email",
      "return_emails_off" => "This return is set to no client email",
      "no_email_on_file" => "The client has no email address on file",
      "client_archived" => "The client is archived",
      "replaced_by_later_move" => "The return moved again, so only the latest email goes",
      "stage_changed_again" => "The return moved again before the email went out",
      "stage_emails_off" => "This stage no longer emails the client",
      "email_on_hold" => "Client emails are on hold for this practice",
      "email_not_set_up" => "Email sending isn't set up",
      "demo_address_refused" => "A demo practice only emails approved addresses",
      "not_delivered_here" => "This copy of the app doesn't send email"
    }.freeze
    # Checked before the move and again before sending.
    RECIPIENT_REASONS = %w[client_archived client_emails_off return_emails_off no_email_on_file].freeze

    Preview = Data.define(:will_email, :subject, :skip_reason, :skip_label, :hold_minutes)

    module_function

    # Records the client email for a stage change. Call it after the return's
    # stage is saved and its status_changed event recorded, inside the Tax
    # scope (and, ideally, the same transaction). from and to are stages or
    # stage IDs; skip: true records the notice as skipped by staff. Returns
    # the notice, or nil when the stage doesn't email the client.
    def enqueue_for(tax_return, from:, to:, actor:, skip: false, now: Time.current)
      from_id = stage_id(from)
      to_stage = to.is_a?(TaxWorkflowStage) ? to : TaxWorkflowStage.for_organization(tax_return.organization_id).find_by(id: to)
      return nil if to_stage.nil? || to_stage.id == from_id || tax_return.tax_workflow_stage_id != to_stage.id

      notice = TaxPracticeNotification.transaction(requires_new: true) do
        record_notice(tax_return, from_id, to_stage, actor: actor, skip: skip, now: now)
      end
      schedule_delivery(notice) if notice&.status == "pending" && notice.previously_new_record?
      notice
    end

    def record_notice(tax_return, from_id, to_stage, actor:, skip:, now:)
      event = entry_event(tax_return, to_stage)
      key = event && "#{DEDUPE_PREFIX}#{event.id}"
      existing = key && TaxPracticeNotification.for_organization(tax_return.organization_id).find_by(dedupe_key: key)
      return existing if existing

      supersede_waiting!(tax_return)
      return nil unless to_stage.notify_client && event

      client = tax_return.tax_client
      reason = skip ? "staff_skipped" : recipient_skip_reason(tax_return, client)
      notice = TaxPracticeNotification.new(
        organization_id: tax_return.organization_id, tax_client: client, tax_return: tax_return, kind: KIND,
        channel: "email", status: reason ? "skipped" : "pending", skip_reason: reason,
        recipient_email: client.email.presence, subject: StageNoticeEmail.subject_for(to_stage, tax_return),
        deliver_after: now + HOLD, dedupe_key: key, created_by: (actor if actor.is_a?(User)),
        metadata: { stage_notice: true, from_stage_id: from_id, to_stage_id: to_stage.id, workflow_event_id: event.id,
                    template: StageNoticeEmail.template_for(to_stage) }.compact
      )
      begin
        TaxPracticeNotification.transaction(requires_new: true) { notice.save! }
      rescue ActiveRecord::RecordNotUnique
        return TaxPracticeNotification.for_organization(tax_return.organization_id).find_by(dedupe_key: key)
      end
      notice
    end

    # What a move to the stage would email, for the confirmation staff see.
    def preview(tax_return, to:, organization:)
      unless to&.notify_client
        return Preview.new(will_email: false, subject: nil, skip_reason: nil, skip_label: nil, hold_minutes: nil)
      end

      subject = StageNoticeEmail.subject_for(to, tax_return)
      reason = recipient_skip_reason(tax_return, tax_return.tax_client) || delivery_skip_reason(organization)
      Preview.new(will_email: reason.nil?, subject: subject, skip_reason: reason, skip_label: SKIP_REASONS[reason],
        hold_minutes: (HOLD / 60).to_i)
    end

    # Staff stop a notice that is still waiting. Returns true if it was.
    def skip!(notice)
      return false unless notice.status == "pending" && stage_notice?(notice)

      notice.update!(status: "skipped", skip_reason: "staff_skipped")
      true
    end

    def history(tax_return, limit: HISTORY_LIMIT)
      TaxPracticeNotification.for_organization(tax_return.organization_id)
        .where(tax_return_id: tax_return.id, kind: KIND).where.not(dedupe_key: nil)
        .order(created_at: :desc, id: :desc).limit(limit).to_a
    end

    def payload(notice)
      {
        id: notice.id, status: notice.status, subject: notice.subject, skip_reason: notice.skip_reason,
        skip_label: SKIP_REASONS[notice.skip_reason], failure_reason: notice.failure_reason, attempts: notice.attempts,
        stage_id: notice.metadata&.dig("to_stage_id"), sent_to_portal: notice.metadata&.dig("portal_link"),
        created_by_id: notice.created_by_id, deliver_after: notice.deliver_after&.iso8601,
        sent_at: notice.sent_at&.iso8601, skipped_at: notice.skipped_at&.iso8601, created_at: notice.created_at.iso8601
      }
    end

    def stage_notice?(notice)
      notice.kind == KIND && notice.dedupe_key.to_s.start_with?(DEDUPE_PREFIX)
    end

    def schedule_delivery(notice)
      job = -> { TaxStageNoticeDeliveryJob.set(wait_until: notice.deliver_after).perform_later(notice.organization_id, notice.id) }
      ActiveRecord.respond_to?(:after_all_transactions_commit) ? ActiveRecord.after_all_transactions_commit(&job) : job.call
    end

    def supersede_waiting!(tax_return)
      TaxPracticeNotification.for_organization(tax_return.organization_id)
        .where(tax_return_id: tax_return.id, kind: KIND, status: "pending").where("dedupe_key LIKE ?", "#{DEDUPE_PREFIX}%")
        .lock.each { |notice| notice.update!(status: "skipped", skip_reason: "replaced_by_later_move") }
    end

    # The status_changed event that put the return in this stage: the latest one.
    def entry_event(tax_return, stage)
      event = TaxReturnWorkflowEvent.for_organization(tax_return.organization_id)
        .where(tax_return_id: tax_return.id, event_type: "status_changed")
        .order(occurred_at: :desc, id: :desc).first
      event if event && event.metadata&.dig("to_stage_id").to_i == stage.id
    end

    def recipient_skip_reason(tax_return, client)
      return "client_archived" if client.nil? || client.archived_at.present?
      return "client_emails_off" if client.notification_preference == "none"
      return "return_emails_off" if tax_return.client_emails_off
      return "no_email_on_file" if client.email.blank?

      nil
    end

    def delivery_skip_reason(organization)
      return "email_on_hold" if TaxPortal::EmailHold.held?(organization)
      return "email_not_set_up" unless PortalNotifications.delivery_enabled? && PortalNotifications::Transport.configured?

      nil
    end

    def stage_id(value)
      value.is_a?(TaxWorkflowStage) ? value.id : value.presence&.to_i
    end
  end
end
