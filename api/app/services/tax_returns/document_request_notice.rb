# frozen_string_literal: true

module TaxReturns
  # The email a client gets when staff ask for a document (p2.56). It is a
  # client status email like any other (TaxReturns::StageNotice): the same
  # five-minute wait, practice hold, address, demo and preference rules, the
  # same delivery job and retries, and the same list of what was sent and why
  # not. It names the return and links to the portal, never the document.
  #
  # Several asks go in one email: while a return's notice is still waiting,
  # another ask joins it. One whose send failed isn't joined: its retry may be
  # hours away, and the provider may have taken it already and would send
  # nothing more for it. The new ask's own email takes its place. Whether anything is
  # still needed is checked again when it is sent, so a request that came in
  # or was cancelled during the wait doesn't email the client.
  #
  # Call enqueue inside the ask's own transaction, with the return locked and
  # in the Tax staff scope.
  module DocumentRequestNotice
    KIND = "document_request"
    DEDUPE_PREFIX = "doc-request-"
    TEMPLATE = "documents_requested"

    module_function

    # Records (or joins) the email for these just-asked requests. Returns the
    # notice.
    def enqueue(tax_return, requests:, actor:, now: Time.current)
      joined, failed = waiting_scope(tax_return).order(:id).lock.partition { |notice| notice.attempts.zero? }
      return joined.first if joined.any?

      failed.each { |notice| notice.update!(status: "skipped", skip_reason: "replaced_by_later_ask") }
      organization = Organization.find_by(id: tax_return.organization_id)
      client = tax_return.tax_client
      reason = skip_reason(tax_return, client, organization)
      notice = TaxPracticeNotification.create!(
        organization_id: tax_return.organization_id, tax_client: client, tax_return: tax_return, kind: KIND, channel: "email",
        status: reason ? "skipped" : "pending", skip_reason: reason, recipient_email: StageNotice.usable_address(client),
        subject: subject_for(tax_return), deliver_after: now + StageNotice::HOLD, dedupe_key: dedupe_key(requests.first),
        created_by: (actor if actor.is_a?(User)), metadata: { document_request: true, template: TEMPLATE }
      )
      StageNotice.audit_hold!(organization, [ notice ], actor) if reason == "email_on_hold"
      StageNotice.schedule_deliveries([ notice ]) unless reason
      notice
    end

    # What asking now would email, and when, for the line staff see before they ask.
    def preview(tax_return, organization:)
      client = tax_return.tax_client
      reason = skip_reason(tax_return, client, organization) || StageNotice.demo_reason(organization, client)
      StageNotice::Preview.new(will_email: reason.nil?, subject: subject_for(tax_return), skip_reason: reason,
        skip_label: StageNotice::SKIP_REASONS[reason], hold_minutes: minutes_left(tax_return))
    end

    # Until the email this ask would join goes, or a new one's full wait.
    def minutes_left(tax_return, now: Time.current)
      joined = waiting_scope(tax_return).where(attempts: 0).minimum(:deliver_after)
      wait = joined ? joined - now : StageNotice::HOLD
      [ (wait / 60.0).ceil, 1 ].max
    end

    def notice?(notice)
      notice.kind == KIND && notice.dedupe_key.to_s.start_with?(DEDUPE_PREFIX)
    end

    # Why the email shouldn't go any more, read when it is sent.
    def currency_skip_reason(tax_return)
      "nothing_still_needed" unless still_needed?(tax_return)
    end

    # Whether this email already tells the client what a "documents needed"
    # stage email would: one is about to go for something still needed, or
    # went out since the stage email was recorded. One that went out just
    # before (within the usual wait) counts too, so an email that goes while
    # staff have the move open doesn't turn "already covered" into a second
    # one; but not if anything was asked for, changed or put back since, which
    # that email couldn't have told them.
    def covers?(tax_return, since:)
      return true if waiting_scope(tax_return).exists? && still_needed?(tax_return)

      last_sent = scope(tax_return).where(status: "sent", sent_at: (since - StageNotice::HOLD)..).maximum(:sent_at)
      return false unless last_sent

      last_sent >= since || (still_needed?(tax_return) && !still_needed?(tax_return, changed_since: last_sent))
    end

    def still_needed?(tax_return, changed_since: nil)
      TaxDocumentRequest.uncached do
        needed = TaxDocumentRequest.for_organization(tax_return.organization_id).where(tax_return_id: tax_return.id).needed
        needed = needed.where("updated_at > ?", changed_since) if changed_since
        needed.exists?
      end
    end

    def skip_reason(tax_return, client, organization)
      StageNotice.recipient_skip_reason(tax_return, client, client_must_act: true) || StageNotice.gate_reason(organization)
    end

    def subject_for(tax_return)
      StageNoticeEmail.content(TEMPLATE, tax_return: tax_return, stage_name: nil, office: nil).subject
    end

    def waiting_scope(tax_return)
      scope(tax_return).where(status: "pending")
    end

    def scope(tax_return)
      TaxPracticeNotification.for_organization(tax_return.organization_id)
        .where(tax_return_id: tax_return.id, kind: KIND).where("dedupe_key LIKE ?", "#{DEDUPE_PREFIX}%")
    end

    # One per ask: the first request asked for and when it was asked.
    def dedupe_key(request)
      "#{DEDUPE_PREFIX}#{request.id}-#{(request.asked_at.to_r * 1_000_000).to_i}"
    end
  end
end
