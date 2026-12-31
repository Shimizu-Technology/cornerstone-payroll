# frozen_string_literal: true

module PayrollSubmissions
  # Status changes, drafts and period messages. Each runs in one transaction
  # with the period row locked: status, history, audit entry and notification
  # are saved together or not at all.
  class Actions
    class Conflict < StandardError; end

    RETRY_KEY_REUSED = "This retry key was used for a different message"

    def initialize(company:, actor:, catalog:, request_context: {}, expected_organization_id: nil)
      @company = company
      @actor = actor
      @catalog = catalog
      @request_context = request_context
      @expected_organization_id = expected_organization_id
    end

    # Staff confirm they received this exact revision.
    def acknowledge!(period, submission_id:)
      locked(period) do
        submission = period.submissions.find_by(id: submission_id.to_s.to_i)
        raise ActiveRecord::RecordNotFound, "Submission not found" unless submission

        current = period.submissions.first
        raise Conflict, "A newer revision arrived. Review revision #{current.revision} instead." if submission != current
        next submission if submission.acknowledged?

        submission.update!(acknowledged_by: @actor, acknowledged_at: Time.current)
        period.transition!("acknowledge", actor: @actor, submission: submission)
        audit!(period, "payroll_submission_periods#acknowledge", submission_id: submission.id, revision: submission.revision)
        PortalNotifications.payroll_period!("payroll_submission_acknowledged", period: period, actor: @actor,
          dedupe: "submission:#{submission.id}", metadata: { submission_id: submission.id, revision: submission.revision })
        submission
      end
    end

    def start_review!(period, note: nil)
      locked(period) do
        raise PayrollSubmissionPeriod::TransitionError, "This pay run is committed. Continue the conversation in messages." if period.pay_period&.client_finished?
        next if period.status == "in_review"

        period.transition!("start_review", actor: @actor, note: note)
        audit!(period, "payroll_submission_periods#start_review")
      end
    end

    # A deduction or direct deposit change staff set up on the person's page.
    def mark_change!(period, key:, done:)
      locked(period) { HandChanges.new(period).mark!(key: key, done: done, actor: @actor, request_context: @request_context) }
    end

    def mark_paid!(period, note: nil)
      raise PayrollSubmissionPeriod::TransitionError, "Review the preview on the pay run. Payroll files finish when the pay run is committed."
    end

    # Retired write routes give older clients a clear recovery path.
    def decide!(period, decision:, draft_id:, note:)
      raise PayrollSubmissionPeriod::TransitionError, "Review the preview on the pay run. Payroll files finish when the pay run is committed."
    end

    def create_draft!(entry, params:)
      raise PayrollSubmissionPeriod::TransitionError, "Review the preview on the pay run. Payroll files finish when the pay run is committed."
    end

    def post_draft!(period, draft_id:)
      raise PayrollSubmissionPeriod::TransitionError, "Review the preview on the pay run. Payroll files finish when the pay run is committed."
    end

    # A question or answer about this period, in its own conversation. From a
    # view-only client login it never saves or changes the period
    # (viewer_message!).
    def post_message!(entry, body:, idempotency_key:, document_ids: [])
      body = body.to_s.strip
      documents = PortalMessages::Attachments.resolve!(company_id: @company.id, user: @actor, ids: document_ids)
      raise PayrollSubmissionPeriod::TransitionError, "Write a message first" if body.blank? && documents.empty?
      raise PayrollSubmissionPeriod::TransitionError, "Keep messages under 5,000 characters" if body.length > 5000

      message = nil
      replayed = false
      PlatformEntitlements.with_portal_write_locks(@company, actor: @actor, expected_organization_id: expected_organization_id) do
        key = idempotency_key.presence&.to_s&.first(128)
        if @actor.client_viewer?
          message, replayed = viewer_message!(entry, body, key)
          next
        end

        period = @catalog.materialize!(entry)
        period.lock!
        thread = period.client_portal_thread
        message, replayed = message_in_thread!(thread, body, key, documents: documents) { create_message!(period, body, key, documents: documents) }
      end
      ClientPortalThreadChannel.broadcast_thread(message.client_portal_thread, event: "message_created") unless replayed
      [ message, replayed ]
    end

    private

    def expected_organization_id
      @expected_organization_id || @company.organization_id
    end

    def locked(period)
      PlatformEntitlements.with_portal_write_locks(@company, actor: @actor, expected_organization_id: expected_organization_id) do
        period.lock!
        yield
      end
    end

    # The message and whether it's a retry: the one already sent under this
    # key, or the new one from the block.
    def message_in_thread!(thread, body, key, documents: [])
      sent = thread.messages.find_by(author_id: @actor.id, idempotency_key: key) if thread && key
      if sent
        return [ sent, true ] if sent.body.to_s == body && sent.attachment_ids == documents.map(&:id)

        raise Conflict, RETRY_KEY_REUSED
      end

      message = yield
      PortalNotifications.message_created!(message)
      [ message, false ]
    end

    # A view-only client writes in the period's conversation when there is one.
    # Otherwise it's an ordinary conversation whose subject names the dates:
    # saving the period would also match it to a pay run, and a view-only login
    # changes neither.
    def viewer_message!(entry, body, key)
      thread = ClientPortalThread.find_by(company_id: @company.id, created_by_id: @actor.id, idempotency_key: key) if key
      payload = { "subject" => "Payroll #{PeriodLabel.call(entry.start_date, entry.end_date)}", "body" => body }
      if thread
        raise Conflict, RETRY_KEY_REUSED unless thread.creation_payload == payload

        return [ thread.messages.order(:id).first!, true ]
      end

      period = PayrollSubmissionPeriod.find_by(company_id: @company.id, start_date: entry.start_date, end_date: entry.end_date)
      if (thread = period&.client_portal_thread)
        thread.lock!
        return message_in_thread!(thread, body, key) { create_message!(period, body, key) }
      end

      thread = ClientPortalThread.create!(company_id: @company.id, created_by: @actor, subject: payload["subject"],
        idempotency_key: key, creation_payload: payload)
      record_activity!(thread, "client_portal_threads#create", subject: thread.subject)
      message = ClientPortalMessage.create!(client_portal_thread: thread, company_id: @company.id, author: @actor, body: body)
      record_activity!(message, "client_portal_messages#create", PortalActivity.message_metadata(message))
      PortalNotifications.message_created!(message)
      [ message, false ]
    end

    def create_message!(period, body, key, documents: [])
      thread = ensure_thread!(period)
      message = ClientPortalMessage.create!(client_portal_thread: thread, company_id: period.company_id,
        author: @actor, body: body.presence, idempotency_key: key, attach_documents: documents)
      record_activity!(message, "client_portal_messages#create",
        PortalActivity.message_metadata(message).merge(payroll_submission_period_id: period.id))
      message
    end

    def ensure_thread!(period)
      return period.client_portal_thread if period.client_portal_thread

      thread = ClientPortalThread.create!(company_id: period.company_id, created_by: @actor, subject: "Payroll #{period.label}")
      period.update!(client_portal_thread: thread)
      record_activity!(thread, "client_portal_threads#create", subject: thread.subject, payroll_submission_period_id: period.id)
      thread
    end

    def record_activity!(record, action, metadata)
      PortalActivity.record!(user: @actor, record: record, action: action, metadata: metadata,
        **@request_context.slice(:ip_address, :user_agent))
    end

    def audit!(period, action, metadata = {})
      Audit.record!(actor: @actor, period: period, action: action, metadata: metadata, request_context: @request_context)
    end
  end
end
