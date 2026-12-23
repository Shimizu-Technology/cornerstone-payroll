# frozen_string_literal: true

module TaxPortal
  # Portal invites at scale. A Tax admin picks clients (some, a page, or every
  # client matching the list's filters who has an email and no portal access)
  # and TaxPortalInviteBatchJob invites them in the background, SLICE_SIZE at
  # a time, paced by InvitePace. Each client gets one result in the batch row
  # (TaxPortalInviteBatch#results) and one tax_audit_logs entry:
  #
  # - sent: a fresh single-use invitation was issued and emailed.
  # - skipped: no_email, has_access (someone already joined), invite_pending
  #   (an invitation is still waiting; a "resend" batch replaces it instead),
  #   already_sent (an invitation went out after this batch started: this
  #   batch's own before a restart, or someone's single invite), archived,
  #   internal (the firm's own client) or not_found.
  # - failed: invite_refused (the invitation rules said no), email_held,
  #   email_skipped, email_failed or email_rate_limited (the invitation was
  #   issued but its email didn't go out: resend it), stopped (the batch
  #   stopped first: the starter lost Tax admin access, the portal or its
  #   email was turned off, or a newer batch took over; every client still
  #   waiting gets this result) or error.
  #
  # Each client is checked again just before its invitation, holding the
  # client row: its email, archive and portal status as they are then, not
  # as the batch found them.
  #
  # Never two live invitations for one client: an expired invitation (or one
  # the migration staged) is replaced in place, a waiting one is skipped or,
  # with resend_pending, replaced (StaffPortalAccessService replace:). Never
  # sent twice: a repeated request key returns the batch it started, only one
  # bulk batch runs per organization at a time, the job skips clients that
  # already have a result, and an invitation issued after the batch started
  # is never replaced or sent again (already_sent).
  #
  # A single invite created on a client's Portal access page is a "single"
  # batch: the invitation exists already, and the job emails it. Its raw token
  # travels only in the job's arguments, encrypted (seal_token).
  #
  # Results and audit entries carry IDs, outcomes and reason codes, never an
  # email address or a token.
  class InviteBatch
    class Refused < StandardError
      attr_reader :code

      def initialize(message, code:)
        super(message)
        @code = code
      end
    end

    QUEUED = "tax_portal_invite_batch#queued"
    RESULT = "tax_portal_invite_batch#result"
    FINISHED = "tax_portal_invite_batch#finished"
    LOCK_NAMESPACE = 742_031_960
    SLICE_SIZE = 20
    # A running batch with no progress for this long has stopped (its job
    # died); starting another takes over.
    STALLED_AFTER = 10.minutes
    # A running batch with no progress for this long gets its job queued
    # again when someone looks at it; the job's lock and results make a
    # second run harmless.
    NUDGE_AFTER = 2.minutes
    # How long the Clients page keeps showing the latest batch.
    SHOWN_FOR = 1.day
    RATE_LIMIT_RETRIES = 3
    RATE_LIMIT_WAIT = 2.seconds
    # The longest Retry-After the job waits out; a longer one records the
    # send as rate limited, to resend later.
    MAX_RETRY_AFTER = 30.seconds
    STOP_CHUNK = 500
    RESULTS_PER_PAGE = 100
    OUTCOMES = %w[sent skipped failed].freeze
    SKIP_REASONS = %w[no_email has_access invite_pending already_sent archived internal not_found].freeze
    FAIL_REASONS = %w[
      invite_refused email_held email_skipped email_failed email_rate_limited stopped error link_changed
    ].freeze
    REASONS = (SKIP_REASONS + FAIL_REASONS).freeze
    DELIVERED = %i[sent captured].freeze
    # Refusals that mean the client changed under the batch (someone joined
    # or was invited meanwhile): a skip, not a failure.
    REFUSAL_SKIPS = {
      "portal_self_link_exists" => "has_access",
      "portal_self_invite_pending" => "invite_pending",
      "portal_invite_pending" => "invite_pending"
    }.freeze
    TOKEN_PURPOSE = "tax_portal_invite_batch"

    attr_reader :batch

    # Refuses (Refused) unless invitations can be emailed now: the client
    # portal on, the firm's email released from the hold, delivery set up,
    # and a portal address.
    def self.ensure_ready!(organization)
      unless TaxMigration::PortalOnboardingCampaign.client_portal_on?(organization)
        raise Refused.new("The tax portal is off for your firm.", code: "tax_portal_disabled")
      end
      if TaxPortal::EmailHold.held?(organization)
        raise Refused.new("Client emails are on hold for your firm, so invites can't be emailed yet.", code: "email_held")
      end
      unless TaxPortal::InviteEmail.delivery_configured?
        raise Refused.new("Portal email isn't set up yet, so invites can't be emailed.", code: "email_not_configured")
      end
      return if TaxPortalOriginRegistry.portal_origin(organization.portal_host_label)

      raise Refused.new("Your firm's portal address isn't set up yet.", code: "portal_address_missing")
    end

    # Counts of what a batch would do now, changing nothing:
    # { total:, ready:, no_email:, has_access:, invite_pending:, ... }.
    def self.preview(organization:, client_ids: nil, filter: nil, resend_pending: false)
      ids = resolve_ids(organization, client_ids: client_ids, filter: filter)
      counts = Hash.new(0)
      ids.each_slice(1_000) do |slice|
        clients = TaxClient.for_organization(organization).where(id: slice).index_by(&:id)
        statuses = ClientPortalStatus.for_clients(organization, slice)
        slice.each { |id| counts[classify(clients[id], statuses[id], resend_pending)] += 1 }
      end
      { total: ids.size, ready: counts["ready"], **SKIP_REASONS.to_h { |reason| [ reason.to_sym, counts[reason] ] } }
    end

    # [batch, replayed]. Raises Refused.
    def self.start!(organization:, actor:, request_key:, client_ids: nil, filter: nil, resend_pending: false)
      ensure_ready!(organization)
      record = nil
      replayed = false
      with_organization_lock(organization) do
        existing = TaxPortalInviteBatch.uncached do
          TaxPortalInviteBatch.for_organization(organization).find_by(request_key: request_key)
        end
        if existing
          record = existing
          replayed = true
          next
        end

        running = TaxPortalInviteBatch.uncached { TaxPortalInviteBatch.for_organization(organization).bulk.unfinished.order(:id).to_a }
        live = running.find { |candidate| new(candidate).running? }
        raise Refused.new("Invites are already going out. Wait for them to finish, then try again.", code: "already_running") if live

        running.each { |stalled| new(stalled).finish!(stopped_reason: "stalled") }
        ids = resolve_ids(organization, client_ids: client_ids, filter: filter)
        raise Refused.new("No clients to invite.", code: "nothing_to_send") if ids.empty?

        record = TaxPortalInviteBatch.create!(organization: organization, kind: "bulk", request_key: request_key,
          started_by: actor, tax_client_ids: ids, resend_pending: resend_pending == true, started_at: Time.current)
        audit_queued!(record, mode: client_ids.nil? ? "filter" : "selection")
      end
      batch = new(record)
      batch.enqueue! if !replayed || (batch.running? && record.results.empty?)
      [ batch, replayed ]
    end

    # Queues the email of an invitation just issued on the Portal access
    # page. Call it after that invitation commits.
    def self.start_single!(organization:, actor:, link:, raw_token:)
      record = TaxPortalInviteBatch.create!(organization: organization, kind: "single",
        request_key: "single-#{SecureRandom.hex(12)}", started_by: actor, tax_client_ids: [ link.tax_client_id ],
        tax_client_account_link: link, started_at: Time.current)
      audit_queued!(record, mode: "single")
      batch = new(record)
      batch.enqueue!(seal_token(link, raw_token))
      batch
    end

    def self.latest(organization)
      record = TaxPortalInviteBatch.uncached do
        TaxPortalInviteBatch.for_organization(organization).bulk.where(started_at: SHOWN_FOR.ago..).order(:id).last
      end
      record && new(record)
    end

    def self.find(organization, id)
      record = TaxPortalInviteBatch.uncached { TaxPortalInviteBatch.for_organization(organization).find_by(id: id) }
      record && new(record)
    end

    def self.resolve_ids(organization, client_ids:, filter:)
      unless client_ids.nil?
        ids = client_ids.uniq
        raise Refused.new("Choose up to #{TaxPortalInviteBatch::MAX_CLIENTS} clients at a time.", code: "too_many") if ids.size > TaxPortalInviteBatch::MAX_CLIENTS

        # Unknown IDs are kept, and come back as not_found.
        return ids
      end

      scope = TaxClient.for_organization(organization).active.where(system_kind: nil).search(filter[:q])
      scope = scope.where(client_type: filter[:client_type]) if filter[:client_type]
      scope = ClientPortalStatus.filter(scope, filter[:portal_status])
      scope = ClientPortalStatus.without_access(scope).where("tax_clients.email IS NOT NULL AND btrim(tax_clients.email) <> ''")
      ids = scope.ordered.limit(TaxPortalInviteBatch::MAX_CLIENTS + 1).pluck(:id)
      if ids.size > TaxPortalInviteBatch::MAX_CLIENTS
        raise Refused.new("That's more than #{TaxPortalInviteBatch::MAX_CLIENTS} clients. Narrow the list first.", code: "too_many")
      end

      ids
    end

    # ready, or the skip reason.
    def self.classify(client, status, resend_pending)
      return "not_found" unless client
      return "archived" if client.archived?
      return "internal" if client.internal?
      return "has_access" if status&.dig(:status) == "joined"
      return "no_email" unless valid_email?(client.email)
      return "invite_pending" if status&.dig(:status) == "invited" && !resend_pending

      "ready"
    end

    def self.valid_email?(value)
      email = value.to_s.strip
      email.length.between?(3, 320) && email.match?(URI::MailTo::EMAIL_REGEXP)
    end

    def self.with_organization_lock(organization, &)
      ApplicationRecord.transaction do
        ApplicationRecord.connection.execute(
          ApplicationRecord.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, ?)", LOCK_NAMESPACE, organization.id % 2**31 ])
        )
        yield
      end
    end

    def self.audit_queued!(record, mode:)
      TaxAuditLog.append!(
        organization_id: record.organization_id, actor_type: "staff", actor_user_id: record.started_by_id,
        event_category: "mutation", action: QUEUED, outcome: "success", resource_type: "TaxPortalInviteBatch",
        resource_id: record.id.to_s, tax_client_id: (record.tax_client_ids.first if record.single?),
        request_id: Current.request_id, ip_address: Current.ip_address, user_agent: Current.user_agent,
        metadata: { batch_id: record.id, kind: record.kind, mode: mode, total: record.tax_client_ids.size,
                    resend_pending: record.resend_pending }
      )
    end

    def self.encryptor
      ActiveSupport::MessageEncryptor.new(Rails.application.key_generator.generate_key("tax_portal_invite_batch", 32))
    end

    # The raw token, encrypted for this link until its invitation expires.
    def self.seal_token(link, raw_token)
      encryptor.encrypt_and_sign(raw_token, purpose: "#{TOKEN_PURPOSE}:#{link.id}", expires_at: link.invite_expires_at)
    end

    def self.unseal_token(link, sealed)
      sealed.is_a?(String) ? encryptor.decrypt_and_verify(sealed, purpose: "#{TOKEN_PURPOSE}:#{link.id}") : nil
    rescue ActiveSupport::MessageEncryptor::InvalidMessage, ActiveSupport::MessageVerifier::InvalidSignature
      nil
    end
    private_class_method :resolve_ids, :with_organization_lock, :audit_queued!, :encryptor

    def initialize(batch)
      @batch = batch
    end

    def id = batch.id
    def organization = batch.organization

    def enqueue!(sealed_token = nil)
      args = [ batch.organization_id, batch.id ]
      args << sealed_token if sealed_token
      TaxPortalInviteBatchJob.perform_later(*args)
    end

    # The results so far: the stored ones plus any this run recorded.
    def results
      @results ||= batch.results.dup
    end

    def remaining_ids
      done = results
      batch.tax_client_ids.reject { |client_id| done.key?(client_id.to_s) }
    end

    def last_progress_at
      [ batch.started_at, batch.updated_at, @recorded_at ].compact.max
    end

    def running?
      return false if batch.finished_at || remaining_ids.empty?

      last_progress_at > STALLED_AFTER.ago
    end

    def state
      return "finished" if batch.finished_at && batch.stopped_reason.nil?
      return "stopped" if batch.finished_at

      running? ? "running" : "stopped"
    end

    # Queues the job again for a bulk batch with no recent progress.
    def nudge!
      return unless batch.bulk? && running? && last_progress_at < NUDGE_AFTER.ago
      return unless Rails.cache.write("tax_portal_invite_batch:nudge:#{batch.id}", true, unless_exist: true, expires_in: NUDGE_AFTER)

      enqueue!
    end

    def summary
      counts = Hash.new(0)
      reasons = Hash.new(0)
      results.each_value do |entry|
        counts[entry["outcome"]] += 1
        reasons[entry["reason"]] += 1 if entry["reason"]
      end
      {
        id: batch.id, kind: batch.kind, state: state, total: batch.tax_client_ids.size, done: results.size,
        sent: counts["sent"], skipped: counts["skipped"], failed: counts["failed"], reasons: reasons.sort.to_h,
        resend_pending: batch.resend_pending, started_at: batch.started_at.iso8601, finished_at: batch.finished_at&.iso8601,
        stopped_reason: batch.stopped_reason, started_by: batch.started_by&.name.presence || "A Tax admin"
      }
    end

    # One page of per-client results, problems first, with client names.
    # outcome: sent, skipped, failed or nil for all.
    def result_page(outcome: nil, page: 1)
      order = { "failed" => 0, "skipped" => 1, "sent" => 2 }
      rows = results.map { |client_id, entry| [ client_id.to_i, entry ] }
      rows = rows.select { |_, entry| entry["outcome"] == outcome } if outcome
      rows.sort_by! { |client_id, entry| [ order.fetch(entry["outcome"], 3), client_id ] }
      shown = rows.slice((page - 1) * RESULTS_PER_PAGE, RESULTS_PER_PAGE) || []
      names = TaxClient.for_organization(batch.organization_id).where(id: shown.map(&:first)).index_by(&:id)
      items = shown.map do |client_id, entry|
        { tax_client_id: client_id, display_name: names[client_id]&.display_name || "Client ##{client_id}",
          outcome: entry["outcome"], reason: entry["reason"], template: entry["template"], at: entry["at"] }
      end
      [ items, rows.size ]
    end

    # The job's step: up to SLICE_SIZE clients still waiting. Returns whether
    # any are left after it. sleeper: how to wait (tests pass a fake).
    def process_slice!(sealed_token: nil, sleeper: ->(seconds) { sleep(seconds) })
      batch.reload
      @results = nil
      return false if batch.finished_at

      pending = remaining_ids.first(SLICE_SIZE)
      return finish! if pending.empty?

      Current.set(user: batch.started_by) do
        if (reason = stop_reason)
          record_stopped!(remaining_ids)
          return finish!(stopped_reason: reason)
        end

        batch.single? ? process_single!(sealed_token, sleeper) : process_clients!(pending, sleeper)
      end
      remaining_ids.empty? ? finish! : true
    end

    def finish!(stopped_reason: nil)
      batch.with_lock do
        next if batch.finished_at

        batch.update!(finished_at: Time.current, stopped_reason: stopped_reason)
        counts = summary.slice(:total, :done, :sent, :skipped, :failed)
        TaxAuditLog.append!(**audit_identity, event_category: "mutation", action: FINISHED,
          outcome: stopped_reason ? "error" : "success", resource_type: "TaxPortalInviteBatch", resource_id: batch.id.to_s,
          reason: stopped_reason, metadata: { batch_id: batch.id, kind: batch.kind, **counts })
      end
      false
    end

    private

    # Why the batch can't go on, or nil.
    def stop_reason
      actor = batch.started_by
      grant = actor && TaxStaffAccessGrant.lookup_active(user_id: actor.id, organization_id: batch.organization_id)
      return "starter_not_admin" unless grant&.admin?
      return "portal_off" unless TaxMigration::PortalOnboardingCampaign.client_portal_on?(organization)
      return "email_held" if TaxPortal::EmailHold.held?(organization)
      return "email_not_configured" unless TaxPortal::InviteEmail.delivery_configured?
      return "superseded" if batch.bulk? && newer_bulk_batch?

      nil
    end

    def newer_bulk_batch?
      TaxPortalInviteBatch.uncached do
        TaxPortalInviteBatch.for_organization(batch.organization_id).bulk.where("id > ?", batch.id).exists?
      end
    end

    def process_clients!(pending, sleeper)
      pending.each do |client_id|
        record!(client_id, **invite_client(client_id, sleeper))
      rescue StandardError => error
        PayrollTelemetry.log(:error, "tax_portal_invite_batch_client_failed", organization_id: batch.organization_id,
          batch_id: batch.id, tax_client_id: client_id, error_class: error.class.name)
        record!(client_id, outcome: "failed", reason: "error")
      end
    end

    # { outcome:, reason:, template:, link: }. Reads the client and its portal
    # status again holding the client row (StaffPortalAccessService holds it
    # too), so the invitation follows the client as it is now. The email goes
    # out after that transaction, so no row stays locked while it waits.
    def invite_client(client_id, sleeper)
      verdict = nil
      invitation = nil
      TaxClientAccountLink.transaction(requires_new: true) do
        client = TaxClient.uncached do
          TaxClient.for_organization(batch.organization_id).lock("FOR NO KEY UPDATE").find_by(id: client_id)
        end
        status = client && ClientPortalStatus.for_clients(batch.organization_id, [ client.id ])[client.id]
        verdict = self.class.classify(client, status, batch.resend_pending)
        verdict = "already_sent" if %w[ready invite_pending].include?(verdict) && invited_since_start?(client)
        next unless verdict == "ready"

        invitation = TaxPortal::StaffPortalAccessService.new(organization: organization, tax_client: client,
          actor: batch.started_by).invite({ relationship: "self", invited_email: client.email.strip.downcase },
            replace: batch.resend_pending ? :any : :expired)
        raise ActiveRecord::Rollback if invitation.is_a?(TaxPortal::StaffPortalAccessService::Refusal)
      end
      return { outcome: "skipped", reason: verdict } unless verdict == "ready"
      if invitation.is_a?(TaxPortal::StaffPortalAccessService::Refusal)
        skip = REFUSAL_SKIPS[invitation.code]
        return skip ? { outcome: "skipped", reason: skip } : { outcome: "failed", reason: "invite_refused", code: invitation.code }
      end

      deliver(invitation.link, invitation.raw_token, sleeper)
    end

    # Whether the client has a live taxpayer invitation issued since this
    # batch started: this batch's own, from a run that stopped before
    # recording it, or one staff sent meanwhile. Either way its email went
    # out (or is going out); replacing it would kill that link.
    def invited_since_start?(client)
      TaxClientAccountLink.uncached do
        TaxClientAccountLink.for_organization(batch.organization_id).invited
          .where(tax_client_id: client.id, relationship: "self", last_invited_at: batch.started_at..)
          .where(TaxClientAccountLink.arel_table[:invite_expires_at].gt(Time.current)).exists?
      end
    end

    def process_single!(sealed_token, sleeper)
      client_id = batch.tax_client_ids.first
      link = TaxClientAccountLink.uncached do
        TaxClientAccountLink.for_organization(batch.organization_id).find_by(id: batch.tax_client_account_link_id)
      end
      raw_token = link && self.class.unseal_token(link, sealed_token)
      live = raw_token && link.invited? && link.invite_token_digest == TaxClientAccountLink.digest_token(raw_token) &&
        link.invite_expires_at&.future?
      return record!(client_id, outcome: "failed", reason: "link_changed", link: link) unless live

      record!(client_id, **deliver(link, raw_token, sleeper))
    end

    # Paced; a rate-limited send waits (the mail service's Retry-After when
    # it gives one, up to MAX_RETRY_AFTER) and tries again, RATE_LIMIT_RETRIES
    # times at most.
    def deliver(link, raw_token, sleeper)
      template = TaxPortal::InviteEmail.template_for(link)
      delivery = nil
      (RATE_LIMIT_RETRIES + 1).times do |attempt|
        InvitePace.wait_for_slot!(sleeper: sleeper)
        retry_after = nil
        delivery = TaxPortal::InviteEmail.deliver(organization: organization, link: link, raw_token: raw_token, template: template,
          on_rate_limit: ->(seconds) { retry_after = seconds })
        break unless delivery == :rate_limited && attempt < RATE_LIMIT_RETRIES

        wait = retry_after.to_i.positive? ? retry_after.to_i : RATE_LIMIT_WAIT.to_f * (attempt + 1)
        break if wait > MAX_RETRY_AFTER.to_f

        sleeper.call(wait)
      end
      outcome = DELIVERED.include?(delivery) ? "sent" : "failed"
      { outcome: outcome, reason: (outcome == "sent" ? nil : "email_#{delivery}"), template: template, link: link,
        delivery: delivery.to_s }
    end

    def record!(client_id, outcome:, reason: nil, template: nil, link: nil, delivery: nil, code: nil)
      entry = { "outcome" => outcome, "reason" => reason, "template" => template, "at" => Time.current.utc.iso8601 }.compact
      ApplicationRecord.transaction(requires_new: true) do
        TaxAuditLog.append!(**audit_identity, event_category: "mutation", action: RESULT,
          outcome: outcome == "failed" ? "error" : (outcome == "skipped" ? "denied" : "success"),
          resource_type: link ? "TaxClientAccountLink" : "TaxClient", resource_id: (link&.id || client_id).to_s,
          tax_client_id: (client_id if client_exists?(client_id)),
          metadata: { batch_id: batch.id, kind: batch.kind, result: outcome, reason: reason, template: template,
                      delivery: delivery, refusal_code: code, invite_expires_at: link&.invite_expires_at&.iso8601 }.compact)
        TaxPortalInviteBatch.where(id: batch.id, organization_id: batch.organization_id).update_all([
          "results = results || jsonb_build_object(?::text, ?::jsonb), updated_at = ?", client_id.to_s, entry.to_json, Time.current
        ])
      end
      results[client_id.to_s] = entry
      @recorded_at = Time.current
      nil
    end

    # Every client still waiting when the batch stops: one result and one
    # audit entry each, written STOP_CHUNK at a time.
    def record_stopped!(client_ids)
      entry = { "outcome" => "failed", "reason" => "stopped", "at" => Time.current.utc.iso8601 }
      client_ids.each_slice(STOP_CHUNK) do |chunk|
        ApplicationRecord.transaction(requires_new: true) do
          chunk.each do |client_id|
            TaxAuditLog.append!(**audit_identity, event_category: "mutation", action: RESULT, outcome: "error",
              resource_type: "TaxClient", resource_id: client_id.to_s, tax_client_id: (client_id if client_exists?(client_id)),
              metadata: { batch_id: batch.id, kind: batch.kind, result: "failed", reason: "stopped" })
          end
          TaxPortalInviteBatch.where(id: batch.id, organization_id: batch.organization_id).update_all([
            "results = results || ?::jsonb, updated_at = ?", chunk.to_h { |client_id| [ client_id.to_s, entry ] }.to_json, Time.current
          ])
        end
        chunk.each { |client_id| results[client_id.to_s] = entry }
      end
      @recorded_at = Time.current
    end

    def client_exists?(client_id)
      @known_clients ||= TaxClient.for_organization(batch.organization_id).where(id: batch.tax_client_ids).pluck(:id).to_set
      @known_clients.include?(client_id)
    end

    def audit_identity
      { organization_id: batch.organization_id, actor_type: "staff", actor_user_id: batch.started_by_id,
        request_id: Current.request_id }
    end
  end
end
