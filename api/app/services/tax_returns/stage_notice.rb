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
  # Concurrency: enqueue_for_many locks the returns' rows in id order (a
  # no-op for rows the caller already holds) and re-reads their stage and
  # latest stage entry under those locks, so a stale caller records nothing
  # and two callers for one entry take turns. Call it in the stage change's
  # own transaction, after the stages are saved and their status_changed
  # events recorded, inside the Tax staff scope. Each return gets its own
  # savepoint, so one bad row never undoes the others or the move. Delivery
  # jobs are enqueued together after the outermost commit, and a queue
  # failure there is reported, not raised.
  module StageNotice
    KIND = "return_update"
    CHANNEL = "tax_stage_notice"
    DEDUPE_PREFIX = "stage-entry-"
    HOLD = 5.minutes
    RETRY_BACKOFF = [ 1.minute, 5.minutes, 30.minutes, 2.hours ].freeze
    MAX_ATTEMPTS = RETRY_BACKOFF.size + 1
    HISTORY_LIMIT = 50
    # Returns locked and read together in a bulk move.
    CHUNK_SIZE = 200
    # The portal's email choices, the one that sends least first.
    QUIETEST_FIRST = %w[none action_needed email].freeze
    # Why a notice wasn't sent, in words staff read on the return page.
    SKIP_REASONS = {
      "staff_skipped" => "Staff chose not to email the client",
      "client_emails_off" => "The client is set to no email",
      "client_portal_emails_off" => "The client turned off emails in their portal",
      "client_portal_action_only" => "The client only wants emails when they need to do something or their return is ready",
      "return_emails_off" => "This return is set to no client email",
      "no_email_on_file" => "The client has no email address on file",
      "email_address_unusable" => "The client's email address can't be used",
      "not_recorded" => "The email couldn't be prepared",
      "client_archived" => "The client is archived",
      "replaced_by_later_move" => "The return moved again, so only the latest email goes",
      "stage_changed_again" => "The return moved again before the email went out",
      "stage_emails_off" => "This stage no longer emails the client",
      "document_request_covers_it" => "The email asking for documents already covers this",
      "nothing_still_needed" => "Everything asked for is already in or no longer needed",
      "replaced_by_later_ask" => "Sending it failed, and a newer email asks for this too",
      "documents_came_in" => "The client sent documents before the email went out",
      "email_on_hold" => "Client emails are on hold for this practice",
      "email_not_set_up" => "Email sending isn't set up",
      "demo_address_refused" => "A demo practice only emails approved addresses",
      "not_delivered_here" => "This copy of the app doesn't send email",
      "bill_no_longer_owed" => "There’s nothing left to bill on this return",
      "bill_in_invoices" => "This return has an invoice in Invoices",
      "bill_changed" => "The bill changed before the email went out",
      "bill_no_longer_shown" => "The client can no longer see this bill online",
      "bill_email_changed" => "The client’s email address changed before the bill went out",
      "bill_replaced" => "Replaced by a newer bill",
      "bill_pdf_attachments_off" => "This copy of the app doesn’t send PDF attachments"
    }.freeze

    Preview = Data.define(:will_email, :subject, :skip_reason, :skip_label, :hold_minutes)

    module_function

    # Records the client email for one stage change. from and to are stages
    # or stage IDs; skip: true records the notice as skipped by staff.
    # real_skip_reason: with skip, a reason the preview would have given for
    # not sending it is recorded instead, when there is one.
    # Returns the notice, or nil when the stage doesn't email the client or
    # the return is no longer in that stage.
    def enqueue_for(tax_return, from:, to:, actor:, skip: false, real_skip_reason: false, now: Time.current)
      enqueue_for_many([ [ tax_return, from ] ], to: to, actor: actor, skip: skip, real_skip_reason: real_skip_reason, now: now).first
    end

    # The bulk form: moves is a list of [tax_return, from_stage_or_id], all
    # entering the same stage to. Built for up to 2,000 returns:
    #
    # - Returns are taken in CHUNK_SIZE chunks, each locked with one query in
    #   id order, so two bulk moves can't deadlock (AB-BA), and each chunk's
    #   entry events, existing notices, waiting notices and portal
    #   preferences are read with one query each, not one per return.
    # - Each return gets its own savepoint: a row that can't be recorded as
    #   it is (an address the notification table refuses, say) is recorded
    #   as skipped with its reason, or reported and left out, and never
    #   undoes the other returns' notices or the move itself.
    # - One hold check, one hold audit entry, and one perform_all_later for
    #   the delivery jobs after the outermost commit.
    #
    # Returns the notices (nil where none was recorded) in the caller's order.
    # A return listed more than once gets the same notice at each place, and
    # one delivery job.
    def enqueue_for_many(moves, to:, actor:, skip: false, real_skip_reason: false, now: Time.current)
      return [] if moves.empty?

      first_return = moves.find { |move| move&.first }&.first
      return Array.new(moves.size) if first_return.nil?

      organization_id = first_return.organization_id
      to_stage = to.is_a?(TaxWorkflowStage) ? to : TaxWorkflowStage.for_organization(organization_id).find_by(id: to)
      return Array.new(moves.size) if to_stage.nil?

      organization = Organization.find_by(id: organization_id)
      gate = to_stage.notify_client ? gate_reason(organization) : nil
      results = Array.new(moves.size)
      order = moves.each_index.reject { |index| moves[index].first.nil? }.sort_by { |index| moves[index].first.id }
      order.each_slice(CHUNK_SIZE) do |indexes|
        TaxReturn.transaction do
          chunk = Chunk.load(organization_id, indexes.map { |index| moves[index].first.id }, to_stage)
          indexes.each do |index|
            tax_return, from = moves[index]
            results[index] = record_in_savepoint(chunk, tax_return, stage_id(from), to_stage,
              actor: actor, skip: skip, real_skip_reason: real_skip_reason, now: now, gate: gate)
          end
        end
      end
      audit_hold!(organization, results, actor) if gate == "email_on_hold"
      schedule_deliveries(results.select { |notice| notice&.status == "pending" && notice.previously_new_record? }.uniq(&:id))
      results
    end

    # The notice recorded when the return entered the stage it is in, or nil.
    def recorded_for(tax_return)
      event = entry_event(tax_return, tax_return.stage) if tax_return.stage
      event && TaxPracticeNotification.for_organization(tax_return.organization_id).find_by(dedupe_key: dedupe_key(event))
    end

    # What one chunk of a bulk move reads up front, under the returns' locks.
    Chunk = Data.define(:stage_ids, :events, :existing, :waiting, :clients, :portal_choices) do
      def self.load(organization_id, return_ids, to_stage)
        # One locking query, in id order.
        stage_ids = TaxReturn.for_organization(organization_id).where(id: return_ids).order(:id).lock
          .pluck(:id, :tax_workflow_stage_id).to_h
        events = TaxReturnWorkflowEvent.for_organization(organization_id)
          .where(tax_return_id: return_ids, event_type: "status_changed")
          .select("DISTINCT ON (tax_return_id) tax_return_workflow_events.*")
          .order(:tax_return_id, occurred_at: :desc, id: :desc).index_by(&:tax_return_id)
        keys = events.values.select { |event| StageNotice.entered?(event, to_stage) }.map { |event| StageNotice.dedupe_key(event) }
        existing = TaxPracticeNotification.for_organization(organization_id).where(dedupe_key: keys).index_by(&:dedupe_key)
        waiting = StageNotice.waiting_scope(organization_id).where(tax_return_id: return_ids).order(:id).lock.to_a
          .group_by(&:tax_return_id)
        client_ids = TaxReturn.for_organization(organization_id).where(id: return_ids).distinct.pluck(:tax_client_id)
        clients = TaxClient.for_organization(organization_id).where(id: client_ids).index_by(&:id)
        new(stage_ids: stage_ids, events: events, existing: existing, waiting: waiting, clients: clients,
          portal_choices: StageNotice.portal_email_choices(organization_id, client_ids))
      end
    end

    def record_in_savepoint(chunk, tax_return, from_id, to_stage, actor:, skip:, real_skip_reason:, now:, gate:)
      TaxReturn.transaction(requires_new: true) do
        record_notice(chunk, tax_return, from_id, to_stage, actor: actor, skip: skip, real_skip_reason: real_skip_reason, now: now, gate: gate)
      end
    rescue ActiveRecord::ActiveRecordError => error
      Rails.error.report(error, handled: true, context: { tax_return_id: tax_return.id, source: "tax_stage_notice" })
      record_unrecordable(chunk, tax_return, from_id, to_stage, actor: actor, now: now)
    end

    def record_notice(chunk, tax_return, from_id, to_stage, actor:, skip:, real_skip_reason:, now:, gate:)
      return nil if to_stage.id == from_id
      # A stale caller (the return has moved on) records nothing.
      return nil unless chunk.stage_ids[tax_return.id] == to_stage.id

      event = chunk.events[tax_return.id]
      return nil unless entered?(event, to_stage)

      key = dedupe_key(event)
      existing = chunk.existing[key]
      return existing if existing

      supersede!(chunk.waiting.fetch(tax_return.id, []).reject { |notice| notice.dedupe_key == key })
      return nil unless to_stage.notify_client

      client = chunk.clients[tax_return.tax_client_id]
      reason = unless skip && !real_skip_reason
        recipient_skip_reason(tax_return, client, client_must_act: client_must_act?(to_stage),
          portal_choice: chunk.portal_choices.fetch(client&.id, "email")) || gate
      end
      # These two are settled at delivery for an email that waits. This one never will.
      reason ||= asked_already_reason(tax_return, to_stage) || demo_reason(tax_return.organization, client) if skip && real_skip_reason
      reason ||= "staff_skipped" if skip
      # Kept with the chunk, so a return listed twice gets this notice back.
      chunk.existing[key] = create_notice!(tax_return, client, from_id, to_stage, event, actor: actor, now: now,
        status: reason ? "skipped" : "pending", skip_reason: reason, recipient_email: usable_address(client))
    end

    # The row couldn't be recorded as it was: record it as skipped, with no
    # address, so the return page says so and nothing is sent. If even that
    # fails it has been reported, and the return simply gets no email.
    def record_unrecordable(chunk, tax_return, from_id, to_stage, actor:, now:)
      return nil unless to_stage.notify_client && chunk.stage_ids[tax_return.id] == to_stage.id

      event = chunk.events[tax_return.id]
      return nil unless entered?(event, to_stage)

      key = dedupe_key(event)
      return chunk.existing[key] if chunk.existing[key]

      chunk.existing[key] = TaxReturn.transaction(requires_new: true) do
        create_notice!(tax_return, chunk.clients[tax_return.tax_client_id], from_id, to_stage, event, actor: actor, now: now,
          status: "skipped", skip_reason: "not_recorded", recipient_email: nil)
      end
    rescue ActiveRecord::ActiveRecordError => error
      Rails.error.report(error, handled: true, context: { tax_return_id: tax_return.id, source: "tax_stage_notice_fallback" })
      nil
    end

    def create_notice!(tax_return, client, from_id, to_stage, event, actor:, now:, status:, skip_reason:, recipient_email:)
      TaxPracticeNotification.create!(
        organization_id: tax_return.organization_id, tax_client: client, tax_return: tax_return, kind: KIND,
        channel: "email", status: status, skip_reason: skip_reason, recipient_email: recipient_email,
        subject: StageNoticeEmail.subject_for(to_stage, tax_return), deliver_after: now + HOLD,
        dedupe_key: dedupe_key(event), created_by: (actor if actor.is_a?(User)),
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
      reason = recipient_skip_reason(tax_return, tax_return.tax_client, client_must_act: client_must_act?(to)) ||
        gate_reason(organization) || asked_already_reason(tax_return, to) || demo_reason(organization, tax_return.tax_client)
      Preview.new(will_email: reason.nil?, subject: subject, skip_reason: reason, skip_label: SKIP_REASONS[reason],
        hold_minutes: (HOLD / 60).to_i)
    end

    # Asking for a document and moving to "documents needed" are one message
    # to the client. The preview and the delivery (since: when the stage's
    # email was recorded) both ask this.
    def asked_already_reason(tax_return, stage, since: Time.current)
      return unless stage.portal_action_kind == "documents_needed"

      "document_request_covers_it" if DocumentRequestNotice.covers?(tax_return, since: since)
    end

    # Staff stop a notice that is still waiting. Returns true if it was.
    def skip!(notice)
      return false unless notice.status == "pending" && client_email?(notice)

      notice.update!(status: "skipped", skip_reason: "staff_skipped")
      true
    end

    def history(tax_return, limit: HISTORY_LIMIT)
      client_emails(tax_return).order(created_at: :desc, id: :desc).limit(limit).to_a
    end

    # Every email to the client about this return: the rows history lists.
    def client_emails(tax_return)
      TaxPracticeNotification.for_organization(tax_return.organization_id)
        .where(tax_return_id: tax_return.id, kind: [ KIND, DocumentRequestNotice::KIND, BillDelivery::KIND ], channel: "email")
        .where.not(dedupe_key: nil)
    end

    def payload(notice)
      {
        id: notice.id, status: notice.status, subject: notice.subject, skip_reason: notice.skip_reason,
        skip_label: SKIP_REASONS[notice.skip_reason], failure_reason: notice.failure_reason, attempts: notice.attempts,
        stage_id: notice.metadata&.dig("to_stage_id"), sent_to_portal: notice.metadata&.dig("portal_link"),
        created_by_id: notice.created_by_id, deliver_after: notice.deliver_after&.iso8601,
        sent_at: notice.sent_at&.iso8601, skipped_at: notice.skipped_at&.iso8601, created_at: notice.created_at.iso8601,
        test_capture: notice.metadata["test_capture"] == true || notice.metadata["captured"] == true
      }
    end

    def stage_notice?(notice)
      notice.kind == KIND && notice.dedupe_key.to_s.start_with?(DEDUPE_PREFIX)
    end

    # An email this service or DocumentRequestNotice sends by itself.
    def client_email?(notice)
      stage_notice?(notice) || DocumentRequestNotice.notice?(notice) || BillDelivery.notice?(notice)
    end

    # After the outermost commit, so the jobs never see an uncommitted
    # notice. By then the move has committed and its response is on its way,
    # so a queue failure is reported, never raised: the notices stay pending
    # and TaxStageNoticeSweepJob enqueues them later.
    def schedule_deliveries(notices)
      return if notices.empty?

      jobs = -> do
        ActiveJob.perform_all_later(notices.map do |notice|
          TaxStageNoticeDeliveryJob.new(notice.organization_id, notice.id).set(wait_until: notice.deliver_after)
        end)
      rescue StandardError => error
        Rails.error.report(error, handled: true, context: { source: "tax_stage_notice_enqueue", notices: notices.size })
        nil
      end
      ActiveRecord.respond_to?(:after_all_transactions_commit) ? ActiveRecord.after_all_transactions_commit(&jobs) : jobs.call
    end

    def waiting_scope(organization_id)
      TaxPracticeNotification.for_organization(organization_id)
        .where(kind: KIND, status: "pending").where("dedupe_key LIKE ?", "#{DEDUPE_PREFIX}%")
    end

    def supersede!(notices)
      notices.each { |notice| notice.update!(status: "skipped", skip_reason: "replaced_by_later_move") if notice.status == "pending" }
    end

    def dedupe_key(event)
      "#{DEDUPE_PREFIX}#{event.id}"
    end

    def entered?(event, stage)
      event.present? && event.metadata&.dig("to_stage_id").to_i == stage.id
    end

    # The status_changed event that put the return in this stage: the latest one.
    def entry_event(tax_return, stage)
      event = TaxReturnWorkflowEvent.for_organization(tax_return.organization_id)
        .where(tax_return_id: tax_return.id, event_type: "status_changed")
        .order(occurred_at: :desc, id: :desc).first
      event if entered?(event, stage)
    end

    # client_must_act: whether the email is about something the client has to
    # do or a return that is ready; a client who chose only those emails gets
    # no others. portal_choice: the client's own portal email choice, when
    # the caller has already read it (a bulk move); nil reads it here.
    def recipient_skip_reason(tax_return, client, client_must_act:, portal_choice: nil)
      return "client_archived" if client.nil? || client.archived_at.present?
      return "client_emails_off" if client.notification_preference == "none"

      choice = portal_choice || portal_email_choice(client)
      return "client_portal_emails_off" if choice == "none"
      return "client_portal_action_only" if choice == "action_needed" && !client_must_act
      return "return_emails_off" if tax_return.client_emails_off
      return "no_email_on_file" if client.email.blank?
      return "email_address_unusable" unless usable_address(client)

      nil
    end

    # The address to record: the client's, when the email table can take it.
    def usable_address(client)
      address = client&.email.to_s.strip
      address if address.length <= 320 && address.match?(TaxPracticeNotification::EMAIL_FORMAT)
    end

    # Whether the stage leaves the client something to do or a return to
    # collect: its portal action, whatever the firm calls the stage.
    def client_must_act?(stage)
      stage&.portal_action_kind.to_s.in?(StageNoticeEmail::PORTAL_ACTION_TEMPLATES.keys)
    end

    # The client's own portal email choice: email, action_needed or none.
    def portal_email_choice(client)
      portal_email_choices(client.organization_id, [ client.id ]).fetch(client.id, "email")
    end

    # { client_id => choice }. A client with more than one own login gets the
    # quietest choice any of them made.
    def portal_email_choices(organization_id, client_ids)
      own_portal_logins(organization_id, client_ids).pluck(:tax_client_id, :notification_preference).group_by(&:first)
        .transform_values { |rows| QUIETEST_FIRST.find { |choice| rows.any? { |row| row.last == choice } } || "email" }
    end

    # The client's own active portal logins: the address the email goes to
    # is theirs. That is a self login, or an entity officer's login invited
    # at the client's address (a business's owner). The portal link in the
    # email and the portal's email choice both go by this.
    def own_portal_logins(organization_id, client_ids)
      TaxClientAccountLink.for_organization(organization_id).joins(:tax_client)
        .where(tax_client_id: client_ids, status: "active").where.not(user_id: nil)
        .where("tax_client_account_links.relationship = 'self' OR " \
               "(tax_client_account_links.authorization_basis = 'entity_officer' AND " \
               "lower(btrim(tax_client_account_links.invited_email)) = lower(btrim(tax_clients.email)))")
    end

    # Whether the practice can send at all: the Tax email hold, then the
    # deployment's email switch and transport.
    def gate_reason(organization)
      return "email_on_hold" if organization.nil? || TaxPortal::EmailHold.held?(organization)
      return "email_not_set_up" unless PortalNotifications.delivery_enabled? && PortalNotifications::Transport.configured?

      nil
    end

    # The demo rule delivery applies, for a preview: it records no refusal.
    def demo_reason(organization, client)
      "demo_address_refused" if DemoOutbound.organization_refuses?(organization: organization, email: client&.email)
    end

    def audit_hold!(organization, notices, actor)
      recorded = notices.compact.select { |notice| notice.skip_reason == "email_on_hold" && notice.previously_new_record? }.uniq(&:id)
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
