# frozen_string_literal: true

module PayrollReview
  class RevisionService
    VIEWER_CANNOT_DECIDE = "A Client viewer can't approve payroll or request changes. Choose a Client manager."
    class Error < StandardError; end
    class StaleRevisionError < Error; end

    # The client tried to take back a change request the firm has already
    # started on (a newer draft, or the payroll is back being edited). Nothing
    # is undone; the client is told what is true.
    class ChangeAlreadyStartedError < Error
      CODE = "change_already_started"

      # The client reads these, so they name the client's own payroll firm.
      def self.started(company)
        new("#{firm(company, start: true)} has already started on your change, so it can't be taken back here. " \
          "They'll share a new draft for you to look over. To stop the change, send them a message.")
      end

      # The firm already shared a newer draft: point at it, and promise nothing more.
      def self.newer_draft(company)
        new("#{firm(company, start: true)} already shared a new draft of this payroll. Look over that one: you can " \
          "approve it or ask for a change there.")
      end

      def self.payroll_changed(company)
        new("This payroll changed after it was shared with you, so #{firm(company)} will share a new draft " \
          "for you to look over. Your request stays with them.")
      end

      def self.firm(company, start: false)
        company.organization&.name.presence || (start ? "Your payroll firm" : "your payroll firm")
      end
      private_class_method :firm

      def code = CODE
    end

    # A take-back that can't happen because of where the request or the
    # payroll stands (already taken back, approved, finished, or no request).
    class TakeBackRefusedError < Error
      attr_reader :code

      def initialize(message, code:)
        super(message)
        @code = code
      end
    end

    # Staff asked to unapprove for a change request that is no longer the
    # open one on the current draft. Nothing is unapproved.
    class ChangeRequestNotOpenError < Error
      CODE = "change_request_not_open"

      def code = CODE
    end

    TAKE_BACK_VIEWER = "Only a client manager can take back a change request."
    CLIENT_DECIDER_REQUIRED = "Select an active client portal user assigned to this client."
    STAFF_UNAPPROVED_REASON = "Staff unapproved payroll; client review and any approval were withdrawn."
    TAKE_BACK_ANSWERS = {
      already_taken_back: [ "This request was already taken back.", "change_request_taken_back" ],
      approved: [ "This payroll is already approved, so there's no request to take back.", "payroll_already_approved" ],
      finalized: [ "This payroll is already finalized, so there's no request to take back.", "payroll_finalized" ],
      no_request: [ "There's no change request to take back on this draft.", "no_change_request" ]
    }.freeze

    # Native time changed after Cornerstone approved (p2.10). Staff recheck
    # the time; the client portal shows CLIENT_MESSAGE, never staff steps.
    class TimeChangedError < Error
      CODE = "payroll_time_changed"
      CLIENT_MESSAGE = "Employee time changed after this payroll was prepared. Cornerstone needs to recheck " \
        "the updated time before you can approve it."
      STAFF_GUIDANCE = "Open the time check on this pay run's Payroll tab to review the changes."

      def code = CODE

      def staff_message = "#{message} #{STAFF_GUIDANCE}"
    end

    def initialize(pay_period:, actor: nil)
      @pay_period = pay_period
      @actor = actor
    end

    def issue!(publishing: false)
      review_package = nil

      company = Company.find(pay_period.company_id)
      company.with_lock do
        # Every issuing caller takes Company before PayPeriod. with_lock reloads
        # the setting so publication and setting changes serialize.
        pay_period.with_lock do
          pay_period.reload
          raise Error, "Calculate payroll before preparing client review" unless pay_period.calculated? || (publishing && pay_period.approved?)
          next unless pay_period.payroll_items.exists?

          evidence = CalculationSnapshot.new(pay_period: pay_period).call
          current = pay_period.payroll_review_packages.current.order(revision: :desc).first
          if current&.calculation_checksum == evidence.fetch(:checksum)
            review_package = current
            next
          end

          now = Time.current
          current&.update!(
            status: "superseded",
            superseded_at: now,
            supersession_reason: "Payroll inputs or calculation changed; a new review revision was generated."
          )

          review_package = pay_period.payroll_review_packages.create!(
            company: pay_period.company,
            revision: pay_period.payroll_review_packages.maximum(:revision).to_i + 1,
            schema_version: CalculationSnapshot::SCHEMA_VERSION,
            calculation_checksum: evidence.fetch(:checksum),
            source_manifest: evidence.fetch(:source_manifest),
            calculation_snapshot: evidence.fetch(:snapshot),
            status: "pending",
            generated_by: actor,
            generated_at: now,
            sent_for_client_approval_at: nil,
            client_review_history_unknown: false
          )
        end
      end

      review_package
    rescue EmployeeYearFicaContext::UnreconciledLedgerError
      raise Error, EmployeeYearFicaContext::STALE_MESSAGE
    end

    # Called inside the lifecycle transaction, after staff approval. Legacy
    # approved runs can be explicitly republished without changing their pay.
    def publish!
      return unless approval_required?

      raise Error, "Only approved payroll can be published." unless pay_period.approved?
      package = pay_period.payroll_review_packages.current.first
      if package&.approved? && !package.published_at
        package.update!(status: "superseded", superseded_at: Time.current,
          supersession_reason: "Pre-publication client approval withdrawn; review the staff-approved preview.")
        audit!(package, "withdrawn")
      end
      package = issue!(publishing: true)
      raise Error, "No payroll is available to publish." unless package

      verify_current_checksum!(package)
      unless package.published_at
        package.update!(published_at: Time.current, sent_for_client_approval_at: package.sent_for_client_approval_at || Time.current)
        audit!(package, "published")
      end
      # record! deduplicates by package ID. Retry even after publication so a
      # previous notification failure never makes the missing event permanent.
      notify!(package, "payroll_review_published")
      package
    end

    def retry_publication_notification!
      return unless pay_period.approved? && approval_required?

      package = pay_period.payroll_review_packages.current.first
      # The same payroll shared again after a take-back is not news: the
      # client managers were told when it was first shared.
      return if package.nil? || package.published_at.nil? || package.shared_again_after_take_back?

      notify!(package, "payroll_review_published")
    end

    def withdraw!
      package = pay_period.payroll_review_packages.current.first
      return unless package

      package.update!(status: "superseded", superseded_at: Time.current,
        supersession_reason: STAFF_UNAPPROVED_REASON)
      audit!(package, "withdrawn")
    end

    def self.client_can_decide?(package, actor)
      package&.pending? && !package.change_request_open? && actor&.active? && actor.client? && !actor.client_viewer? &&
        package.generated_by_id != actor.id && Current.view_as_grant.nil?
    end

    # The open change request on the shared draft can be taken back by a
    # client manager, while the payroll still waits for the client.
    def self.client_can_take_back?(package, actor)
      package&.pending? && package.published_at.present? && package.change_request_open? &&
        actor&.active? && actor.client? && !actor.client_viewer? && actor.can_access_company?(package.company_id) &&
        Current.view_as_grant.nil?
    end

    # A client takes back their change request (piece 2a). The request stays
    # on its row, with who took it back and when, and the row is retired. The
    # same payroll (same calculation, same files) is shared again as the next
    # row, so approving it or asking again works the usual way and each
    # request and each take-back keeps a row of its own. A second click or a
    # retried request finds it done and returns the same result.
    def take_back_change_request!(revision_id:)
      raise Error, SupportSessionRefusal::SIGNING_MESSAGE if Current.view_as_grant

      shared_again = nil
      with_decision_lock do
        raise Error, "Client payroll review is disabled for this company." unless approval_required?
        raise Error, TAKE_BACK_VIEWER if actor&.client_viewer?

        validate_approver!(actor)
        pay_period.reload
        requested = pay_period.payroll_review_packages.lock.find_by(id: revision_id.to_s)
        unless requested&.published_at
          raise StaleRevisionError, "This draft changed. Reload the page to see the latest."
        end
        current = pay_period.payroll_review_packages.current.lock.order(revision: :desc).first

        case (state = take_back_state(requested, current))
        when :taken_back_and_waiting
          # Done once already. Record the firm's notice again under the same
          # key: one that failed the first time goes out now, never twice.
          notify!(requested, "payroll_review_decided", decision: "change_request_withdrawn", key_suffix: "take_back")
          shared_again = current
          next
        when :firm_started then raise ChangeAlreadyStartedError.started(pay_period.company)
        when :newer_draft_shared then raise ChangeAlreadyStartedError.newer_draft(pay_period.company)
        when :open then nil
        else
          message, code = TAKE_BACK_ANSWERS.fetch(state)
          raise TakeBackRefusedError.new(message, code: code)
        end

        begin
          verify_current_checksum!(requested)
        rescue StaleRevisionError
          raise ChangeAlreadyStartedError.payroll_changed(pay_period.company)
        end
        verify_source_freshness!

        now = Time.current
        requested.update!(
          status: "superseded", superseded_at: now, supersession_reason: PayrollReviewPackage::TAKE_BACK_SUPERSESSION_REASON,
          change_request_withdrawn_at: now, change_request_withdrawn_by: actor
        )
        shared_again = share_again!(requested)
        audit!(requested, "change_request_withdrawn", shared_again: shared_again)
        notify!(requested, "payroll_review_decided", decision: "change_request_withdrawn", key_suffix: "take_back")
      end
      shared_again
    rescue ActiveRecord::RecordInvalid => e
      raise Error, e.record.errors.full_messages.join(", ")
    end

    # Where a client's change request stands, from the requested row, the
    # current row and the pay period, all read under the decision lock.
    # Exactly one state; every answer to a take-back comes from here.
    #
    #   :open                    open on the current draft: take it back
    #   :taken_back_and_waiting  taken back, and that same draft still waits
    #   :already_taken_back      taken back, and things moved on since
    #   :finalized               the payroll is finished
    #   :approved                this row, or a newer draft, is approved
    #   :no_request              this row never had a request
    #   :newer_draft_shared      the firm shared a newer draft that waits
    #   :firm_started            the payroll is being edited, nothing newer shared
    #
    # "Payroll changed after it was shared" is the checksum check that follows
    # :open; a row of another pay period, or never shared, never gets here.
    def take_back_state(requested, current)
      if requested.change_request_withdrawn?
        waiting = pay_period.approved? && current&.pending? && current.published_at.present? &&
          current.shared_again_from&.id == requested.id && !current.change_request_open?
        return waiting ? :taken_back_and_waiting : :already_taken_back
      end
      return :finalized if pay_period.client_finished? || pay_period.committed?

      newer = current if current && current.id != requested.id && current.published_at.present?
      return :approved if requested.approved? || newer&.approved?
      return :no_request if requested.changes_requested_at.blank?
      return :open if pay_period.approved? && current&.id == requested.id && requested.change_request_open?
      return :newer_draft_shared if pay_period.approved? && newer

      :firm_started
    end

    # Staff pressed "Unapprove to make changes" for this request. Under the
    # unapprove lock it must still be the open request on the current draft;
    # if the client took it back meanwhile, say so and unapprove nothing.
    def verify_change_request_open!(revision_id)
      current = pay_period.payroll_review_packages.current.order(revision: :desc).first
      return true if current && current.id.to_s == revision_id.to_s && current.change_request_open?

      requested = pay_period.payroll_review_packages.includes(:change_request_withdrawn_by).find_by(id: revision_id.to_s)
      if requested&.change_request_withdrawn?
        name = requested.change_request_withdrawn_by&.name.presence || "The client"
        raise ChangeRequestNotOpenError, if current&.change_request_open?
          "#{name} took back this request and asked for a change again. Nothing was unapproved. Reload to see the new request."
        elsif current&.approved?
          "#{name} took back this request, and the payroll has been approved since. Nothing was unapproved. " \
            "Reload to see where it stands."
        elsif current&.pending? && current.shared_again_from&.id == requested.id
          "#{name} took back this request, so the payroll is waiting for their approval again. Nothing was unapproved. " \
            "Reload to see where it stands."
        else
          "#{name} took back this request. Nothing was unapproved. Reload to see where it stands."
        end
      end
      raise ChangeRequestNotOpenError, "This change request isn't open any more. Nothing was unapproved. Reload to see where it stands."
    end

    def request_changes!(revision_id:, note:)
      package = nil
      with_decision_lock do
        package = decision_package!(revision_id)
        validate_approver!(actor)
        deny_self_decision!(package, actor)
        note = note.to_s.strip
        raise Error, "Describe the change you need." if note.blank?
        raise Error, "Keep the note under 2,000 characters." if note.length > 2_000

        package.update!(changes_requested_at: Time.current, changes_requested_by: actor, change_request_note: note)
        audit!(package, "changes_requested")
        notify!(package, "payroll_review_decided", decision: "changes_requested")
      end
      package
    end

    def approve!(approver:, recorded_by:, method:, acknowledgement:, notes: nil, evidence_reference: nil, revision_id: nil)
      approval_method = method.to_s
      review_package = nil

      with_decision_lock do
        # A client approving in the portal is the actor, read again under the lock.
        if actor&.client?
          approver = actor if approver&.id == actor.id
          recorded_by = actor if recorded_by&.id == actor.id
        end
        review_package = decision_package!(revision_id)
        validate_approver!(approver)
        deny_self_decision!(review_package, approver) if approval_method == "client_portal"
        validate_recording_method!(approval_method, approver, recorded_by, evidence_reference)
        verify_source_freshness!
        yield pay_period if block_given?

        review_package.update!(
          status: "approved",
          approved_at: Time.current,
          approved_by: approver,
          approval_recorded_by: recorded_by,
          approval_method: approval_method,
          approval_acknowledgement: acknowledgement,
          approval_notes: notes.to_s.strip.presence,
          approval_evidence_reference: evidence_reference.to_s.strip.presence
        )
        seal_source_freshness!(review_package)
        audit!(review_package, "approved")
        notify!(review_package, "payroll_review_decided", decision: "approved")
      end

      review_package
    rescue ActiveRecord::RecordInvalid => e
      raise Error, e.record.errors.full_messages.join(", ")
    end

    def override!(revision_id:, acknowledgement:, override_reason:)
      raise Error, "Exit Sign in as before overriding client approval." if Current.view_as_grant
      reason = override_reason.is_a?(String) ? override_reason.strip : ""
      unless PayrollReviewPackage::OVERRIDE_REASON_LENGTH.cover?(reason.length)
        raise Error, "Enter an override reason of 10–500 characters."
      end

      with_decision_lock(client_decision: false) do
        @actor = validate_admin_recorder!(actor)
        package = decision_package!(revision_id)
        verify_source_freshness!
        self_override = actor.id.in?([ package.generated_by_id, pay_period.calculated_by_id, pay_period.approved_by_id ])
        package.update!(
          status: "approved", approved_at: Time.current, approved_by: actor, approval_recorded_by: actor,
          approval_method: "cornerstone_override", approval_acknowledgement: acknowledgement,
          override_reason: reason, self_override: self_override
        )
        seal_source_freshness!(package)
        audit!(package, "overridden")
        notify_override!(package)
        package
      end
    rescue ActiveRecord::RecordInvalid => e
      raise Error, e.record.errors.full_messages.join(", ")
    end

    def verify_required_approval!
      review_package = pay_period.payroll_review_packages.current.includes(:changes_requested_by).order(revision: :desc).first
      if review_package&.change_request_open?
        raise Error, "#{review_package.changes_requested_by&.name || 'Client'} requested changes: #{review_package.change_request_note}. Unapprove to make changes."
      end
      return true unless approval_required?

      raise Error, "Generate the current client payroll review revision before commit." unless review_package
      raise Error, "Client approval is still required for payroll review revision #{review_package.revision}." unless review_package.approved? && review_package.published_at

      verify_current_checksum!(review_package)
      true
    end

    def verify_current_checksum!(review_package)
      current_checksum = CalculationSnapshot.new(pay_period: pay_period).call.fetch(:checksum)
      return true if ActiveSupport::SecurityUtils.secure_compare(review_package.calculation_checksum, current_checksum)

      raise StaleRevisionError, "Payroll changed after client review revision #{review_package.revision}. Recalculate and request approval for the new revision."
    rescue EmployeeYearFicaContext::UnreconciledLedgerError
      raise Error, EmployeeYearFicaContext::STALE_MESSAGE
    end

    private

    attr_reader :pay_period, :actor

    # Organization before Company (FOR UPDATE), the order every payroll change
    # uses, so audit and notification inserts never invert it. A client decision
    # takes Organization FOR SHARE and re-reads the client portal entitlement
    # under the lock; staff-recorded approvals and overrides take FOR KEY SHARE.
    # client_decision: false for the firm's override, which checks its own
    # actor (validate_admin_recorder!) and must refuse a client with its own words.
    def with_decision_lock(client_decision: true)
      company = Company.find(pay_period.company_id)
      Company.transaction(requires_new: true) do
        OrganizationLock.acquire!(company.organization_id, mode: actor&.client? ? "FOR SHARE" : "FOR KEY SHARE")
        company.lock!
        PlatformEntitlements.require_module!(company, PlatformEntitlements::CLIENT_PORTAL_MODULE) if actor&.client?
        @actor = lock_client_decider!(actor) if client_decision && actor&.client?
        pay_period.with_lock { yield }
      end
    end

    # A client's decision (approve, ask, take back) reads the client and their
    # assignment to this company again under the lock, after Organization and
    # Company and before PayPeriod, in the user/company access lock order
    # (UserCompanyAccessLocks: User, then CompanyAssignment). FOR SHARE waits
    # for a removal, deactivation or role change in flight, so a manager
    # removed, deactivated or made view-only after signing in can't decide.
    # Each decision then checks the fresh row (validate_approver!).
    def lock_client_decider!(user)
      # Uncached: signing in already ran these same queries, and the request's
      # query cache would answer with what was true then.
      ApplicationRecord.uncached do
        fresh = User.lock("FOR SHARE").find_by(id: user.id)
        CompanyAssignment.where(user_id: user.id, company_id: pay_period.company_id).lock("FOR SHARE").load if fresh
        unless fresh&.client? && fresh.payroll_access_allowed?(deactivate_closed_practice: false) &&
            fresh.can_access_company?(pay_period.company_id)
          raise Error, CLIENT_DECIDER_REQUIRED
        end

        fresh
      end
    end

    # A client approves the same native time Cornerstone approved. A change
    # since then needs recalculation or an approved late-correction plan.
    def verify_source_freshness!
      PayrollSourceFreshness.new(pay_period).verify_for_client_approval!
    rescue PayrollSourceFreshness::StaleError => e
      raise TimeChangedError, e.message
    end

    def seal_source_freshness!(package)
      PayrollSourceFreshness.new(pay_period).seal!(stage: "client_approval", actor: package.approval_recorded_by,
        at: package.approved_at, review_package: package)
    end

    def approval_required?
      pay_period.client_approval_retained? || Company.find(pay_period.company_id).client_payroll_approval_required?
    end

    def decision_package!(revision_id)
      unless approval_required?
        raise Error, "Client payroll review is disabled for this company."
      end
      pay_period.reload
      raise Error, "Cornerstone must approve payroll before client review." unless pay_period.approved?

      package = pay_period.payroll_review_packages.current.lock.order(revision: :desc).first
      unless package && package.published_at
        raise Error, "Publish the current payroll preview before client review."
      end
      if revision_id.to_s != package.id.to_s
        raise StaleRevisionError, "This review revision changed. Reload the preview before deciding."
      end
      if package.approved? || package.change_request_open?
        raise Error, "This revision already has a client decision. Cornerstone must unapprove and publish a new revision."
      end
      verify_current_checksum!(package)
      package
    end

    # The retired row's payroll, unchanged, as the next row: still shared,
    # still the firm's calculation (so a preparer still can't approve it).
    def share_again!(requested)
      pay_period.payroll_review_packages.create!(
        company_id: requested.company_id,
        revision: pay_period.payroll_review_packages.maximum(:revision).to_i + 1,
        schema_version: requested.schema_version,
        calculation_checksum: requested.calculation_checksum,
        source_manifest: requested.source_manifest,
        calculation_snapshot: requested.calculation_snapshot,
        status: "pending",
        generated_by_id: requested.generated_by_id,
        generated_at: requested.generated_at,
        published_at: requested.published_at,
        sent_for_client_approval_at: requested.sent_for_client_approval_at,
        client_review_history_unknown: false
      )
    end

    def audit!(package, event, shared_again: nil)
      previous_domain_audit = Current.domain_audit_recorded
      metadata = { pay_period_id: pay_period.id, revision: package.revision }
      case event
      when "approved", "overridden"
        metadata.merge!(method: package.approval_method, notes: package.approval_notes)
      when "changes_requested"
        metadata.merge!(method: "client_portal", notes: package.change_request_note)
      when "change_request_withdrawn"
        metadata.merge!(method: "client_portal", notes: package.change_request_note,
          shared_again_revision: shared_again&.revision, shared_again_package_id: shared_again&.id)
      end
      if event == "overridden"
        metadata.merge!(override_reason: package.override_reason, self_override: package.self_override,
          checksum: package.calculation_checksum, approved_at: package.approved_at.iso8601)
      end
      AuditLog.record!(user: actor, actor: Current.actor || AuditActor.system_job(self.class.name),
        company_id: pay_period.company_id, action: "payroll_review##{event}", record_type: "PayrollReviewPackage", record_id: package.id,
        metadata: metadata)
    ensure
      # Publication/withdrawal accompany a separate lifecycle audit containing
      # the run's before/after values. Do not suppress that controller audit.
      Current.domain_audit_recorded = previous_domain_audit if event.in?(%w[published withdrawn])
    end

    # key_suffix keeps a second event on the same row (a take-back after
    # its request) from deduplicating into the first.
    def notify!(package, event, decision: nil, recipient_scope: nil, key_suffix: nil)
      # A savepoint prevents notification failures (including SQL errors) from
      # aborting the financial transaction or leaving a partial delivery ledger.
      ApplicationRecord.transaction(requires_new: true) do
        PortalNotifications.record!(event_type: event, company: pay_period.company, actor: actor, subject: pay_period,
          dedupe_key: [ event, package.id, recipient_scope, key_suffix ].compact.join(":"),
          metadata: { pay_period_id: pay_period.id, review_package_id: package.id, revision: package.revision,
                      decision: decision, recipient_scope: recipient_scope }.compact)
      end
    rescue StandardError => e
      Rails.logger.error("Payroll review notification failed: package=#{package.id} event=#{event} error=#{e.class}")
    end

    def deny_self_decision!(package, user)
      raise Error, "You cannot decide a payroll preview you prepared." if package.generated_by_id == user.id
    end

    def validate_approver!(approver)
      unless approver&.active? && approver.client? && approver.can_access_company?(pay_period.company_id)
        raise Error, CLIENT_DECIDER_REQUIRED
      end
      # A Client viewer is read-only, including approvals staff record for
      # them (email attestation).
      raise Error, VIEWER_CANNOT_DECIDE if approver.client_viewer?
    end

    def notify_override!(package)
      event = "payroll_review_decided"
      notify!(package, event, decision: "cornerstone_override")
      notify!(package, event, decision: "cornerstone_override", recipient_scope: "client_managers")
      notify!(package, event, decision: "cornerstone_override", recipient_scope: "client_viewers")
      notify!(package, event, decision: package.self_override? ? "self_override" : "cornerstone_override",
        recipient_scope: "super_admins")
    end

    def validate_admin_recorder!(user)
      fresh_user = User.lock.find_by(id: user&.id)
      unless fresh_user&.payroll_access_allowed? && fresh_user.can_access_company?(pay_period.company_id) &&
          StaffRolePolicy.allowed?(fresh_user, :override_client_approval)
        raise Error, "Admin access required."
      end

      fresh_user
    end

    def validate_recording_method!(method, approver, recorded_by, evidence_reference)
      case method
      when "client_portal"
        unless recorded_by&.id == approver.id && recorded_by.client?
          raise Error, "Client portal approval must be recorded by the approving client user."
        end
      when "email_attestation"
        raise Error, "Exit Sign in as before recording client approval." if Current.view_as_grant

        validate_admin_recorder!(recorded_by)
        if evidence_reference.to_s.strip.blank?
          raise Error, "Record the email message reference or retained evidence location."
        end
      else
        raise Error, "Choose a supported client approval method."
      end
    end
  end
end
