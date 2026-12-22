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
  # - A notice that staff skipped, or that can't go (the client, its portal
  #   login or the return set to no email, no address on file, archived
  #   client, the practice's Tax email still on hold), is recorded as skipped
  #   at once with its reason, so the return page shows why and nothing is
  #   sent later.
  #
  # Concurrency: enqueue_for locks the return row (a no-op when the caller
  # already holds it) and re-reads its stage and latest stage entry under
  # that lock, so a stale caller records nothing and two callers for one
  # entry serialize. Call it in the stage change's own transaction, after the
  # stage is saved and its status_changed event recorded, inside the Tax
  # staff scope. It opens no savepoint of its own: the single move wraps it in
  # one so a failure can't undo the move; a bulk move uses enqueue_for_many.
  # Delivery jobs are enqueued together after the outermost commit.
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
      "client_portal_emails_off" => "The client turned off emails in their portal",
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

    Preview = Data.define(:will_email, :subject, :skip_reason, :skip_label, :hold_minutes)

    module_function

    # Records the client email for one stage change. from and to are stages
    # or stage IDs; skip: true records the notice as skipped by staff.
    # Returns the notice, or nil when the stage doesn't email the client or
    # the return is no longer in that stage.
    def enqueue_for(tax_return, from:, to:, actor:, skip: false, now: Time.current)
      enqueue_for_many([ [ tax_return, from ] ], to: to, actor: actor, skip: skip, now: now).first
    end

    # The bulk form: moves is a list of [tax_return, from_stage_or_id], all
    # entering the same stage to. Set-based where it matters for 2,000
    # returns: one hold check (and one hold audit entry), no savepoints, and
    # one perform_all_later for the delivery jobs after commit. Returns the
    # notices (nil where none was recorded), in order.
    def enqueue_for_many(moves, to:, actor:, skip: false, now: Time.current)
      return [] if moves.empty?

      organization_id = moves.first.first.organization_id
      to_stage = to.is_a?(TaxWorkflowStage) ? to : TaxWorkflowStage.for_organization(organization_id).find_by(id: to)
      return Array.new(moves.size) if to_stage.nil?

      organization = Organization.find_by(id: organization_id)
      gate = to_stage.notify_client ? gate_reason(organization) : nil
      notices = TaxReturn.transaction do
        moves.map do |tax_return, from|
          record_notice(tax_return, stage_id(from), to_stage, actor: actor, skip: skip, now: now, gate: gate)
        end
      end
      audit_hold!(organization, notices, actor) if gate == "email_on_hold"
      schedule_deliveries(notices.select { |notice| notice&.status == "pending" && notice.previously_new_record? })
      notices
    end

    def record_notice(tax_return, from_id, to_stage, actor:, skip:, now:, gate:)
      return nil if to_stage.id == from_id

      # Under the return's lock: a stale caller (the return has moved on)
      # records nothing, and two callers for one entry take turns.
      current_stage_id = TaxReturn.for_organization(tax_return.organization_id).where(id: tax_return.id).lock
        .pick(:tax_workflow_stage_id)
      return nil unless current_stage_id == to_stage.id

      event = entry_event(tax_return, to_stage)
      return nil unless event

      key = "#{DEDUPE_PREFIX}#{event.id}"
      existing = TaxPracticeNotification.for_organization(tax_return.organization_id).find_by(dedupe_key: key)
      return existing if existing

      supersede_waiting!(tax_return, except_key: key)
      return nil unless to_stage.notify_client

      client = tax_return.tax_client
      reason = skip ? "staff_skipped" : recipient_skip_reason(tax_return, client) || gate
      TaxPracticeNotification.create!(
        organization_id: tax_return.organization_id, tax_client: client, tax_return: tax_return, kind: KIND,
        channel: "email", status: reason ? "skipped" : "pending", skip_reason: reason,
        recipient_email: client.email.presence, subject: StageNoticeEmail.subject_for(to_stage, tax_return),
        deliver_after: now + HOLD, dedupe_key: key, created_by: (actor if actor.is_a?(User)),
        metadata: { stage_notice: true, from_stage_id: from_id, to_stage_id: to_stage.id, workflow_event_id: event.id,
                    template: StageNoticeEmail.template_for(to_stage) }.compact
      )
    end

    # What a move to the stage would email, for the confirmation staff see.
    def preview(tax_return, to:, organization:)
      unless to&.notify_client
        return Preview.new(will_email: false, subject: nil, skip_reason: nil, skip_label: nil, hold_minutes: nil)
      end

      subject = StageNoticeEmail.subject_for(to, tax_return)
      reason = recipient_skip_reason(tax_return, tax_return.tax_client) || gate_reason(organization)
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

    def schedule_deliveries(notices)
      return if notices.empty?

      jobs = -> do
        ActiveJob.perform_all_later(notices.map do |notice|
          TaxStageNoticeDeliveryJob.new(notice.organization_id, notice.id).set(wait_until: notice.deliver_after)
        end)
      end
      ActiveRecord.respond_to?(:after_all_transactions_commit) ? ActiveRecord.after_all_transactions_commit(&jobs) : jobs.call
    end

    def supersede_waiting!(tax_return, except_key:)
      TaxPracticeNotification.for_organization(tax_return.organization_id)
        .where(tax_return_id: tax_return.id, kind: KIND, status: "pending").where("dedupe_key LIKE ?", "#{DEDUPE_PREFIX}%")
        .where.not(dedupe_key: except_key)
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
      return "client_portal_emails_off" if portal_emails_off?(client)
      return "return_emails_off" if tax_return.client_emails_off
      return "no_email_on_file" if client.email.blank?

      nil
    end

    # The client's own portal login says "Don't email me".
    def portal_emails_off?(client)
      TaxClientAccountLink.for_organization(client.organization_id)
        .where(tax_client_id: client.id, status: "active", relationship: "self", notification_preference: "none").exists?
    end

    # Whether the practice can send at all: the Tax email hold, then the
    # deployment's email switch and transport.
    def gate_reason(organization)
      return "email_on_hold" if organization.nil? || TaxPortal::EmailHold.held?(organization)
      return "email_not_set_up" unless PortalNotifications.delivery_enabled? && PortalNotifications::Transport.configured?

      nil
    end

    def audit_hold!(organization, notices, actor)
      recorded = notices.compact.select { |notice| notice.skip_reason == "email_on_hold" && notice.previously_new_record? }
      return if recorded.empty? || organization.nil?

      TaxPortal::EmailHold.audit_held!(organization: organization, action: "tax_stage_notice#held", actor: actor,
        resource_type: "TaxPracticeNotification", resource_id: recorded.first.id.to_s,
        tax_client_id: (recorded.first.tax_client_id if recorded.size == 1), channel: CHANNEL)
    end

    def stage_id(value)
      value.is_a?(TaxWorkflowStage) ? value.id : value.presence&.to_i
    end
  end
end
