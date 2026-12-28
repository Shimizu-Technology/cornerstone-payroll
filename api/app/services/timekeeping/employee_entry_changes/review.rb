# frozen_string_literal: true

module Timekeeping
  class EmployeeEntryChanges
    # The reviewer's side of a worker's change request (AP-6): staff
    # reviewers of the shift's review group, company time supervisors in
    # their groups, and client managers. Client viewers, View As, Sign in as
    # (refused by the controllers) and the worker themselves can't decide.
    #
    # Approve applies the requested times through ShiftReview#correct_shift!
    # (the ordinary audited correction: reviewer scope, self-review ban,
    # period locks, the ownership fence, saved hours exports and overlap
    # checks all apply), then marks the request approved in the same
    # transaction. Reject records the reviewer's reason under the same
    # reviewer locks and leaves the shift exactly as it was.
    class Review
      include ManagementAudience

      Result = ShiftReview::Result
      ForbiddenError = ShiftReview::ForbiddenError
      NotFoundError = ShiftReview::NotFoundError
      ValidationError = ShiftReview::ValidationError
      ConflictError = ShiftReview::ConflictError

      LIST_LIMIT = 100
      STATUS_FILTERS = %w[pending approved rejected cancelled].freeze
      MAX_NOTE_LENGTH = 1000

      def initialize(audience: :staff)
        @audience = audience
      end

      def list(company:, actor:, status: "pending")
        require_module_on!(company)
        unless can_review?(company, actor, "GET", "index")
          raise ForbiddenError.new("review_unauthorized", "You are not authorized to review time for this company.")
        end

        filter = STATUS_FILTERS.include?(status.to_s) ? status.to_s : "pending"
        group_ids = ShiftReview.assigned_review_group_ids_for(audience: @audience, company: company, actor: actor)
        can_decide = can_review?(company, actor, "POST", "create_correction")
        base = { "status" => filter, "can_decide" => can_decide, "requests" => [] }
        return base if group_ids.empty? && !client_manager_company_scope?

        self_employee_ids = EmployeeAccountLink.where(company_id: company.id, user_id: actor.id).pluck(:employee_id).to_set
        rows = TimekeepingShiftChangeRequest.changes.where(company_id: company.id, status: filter)
          .where.not(employee_id: self_employee_ids.to_a)
          .preload(:employee, :decided_by_user, shift: :work_choice_record)
          .latest_first.limit(LIST_LIMIT * 2).to_a
        historical = preload_assignments(company, rows)
        visible = rows.select do |row|
          ShiftReview.shift_accessible_to_reviewer?(
            shift: row.shift, assigned_group_ids: group_ids, allow_unassigned: client_manager_company_scope?,
            historical_assignments_by_subject: historical
          )
        end
        reviewer = ShiftReview.new(audience: @audience)
        now = Time.current
        base.merge("requests" => visible.first(LIST_LIMIT).map do |row|
          serialize(row).merge("source_revision" => (source_revision_for(reviewer, company, row.shift, now) if row.pending?))
        end)
      end

      def approve!(company:, actor:, request_id:, action_key:, expected_correction_revision:, expected_decision_number:,
        expected_revision_token:, note: nil, export_acknowledged: false, locked_period_override: false)
        require_decider!(company, actor)
        key = normalize_action_key!(action_key)
        text = normalize_note(note)
        request = find_request!(company, request_id)
        refuse_own_request!(company, actor, request)
        fingerprint = Digest::SHA256.hexdigest(JSON.generate(
          { version: 1, action: "approve_change_request", request_id: request.id, note: text,
            expected: [ expected_correction_revision, expected_decision_number, expected_revision_token ] }
        ))
        return replay_decided!(company, actor, request, key, "approved", fingerprint) unless request.pending?

        # Refuse early when another reviewer already decided or corrected the
        # shift; checked again below under the shift lock.
        ensure_shift_unchanged!(company, request, correction_revision: original_correction_revision(request))
        reason = [ "Worker change request: #{request.reason}", text && "Reviewer note: #{text}" ].compact.join(" ")[0, MAX_NOTE_LENGTH]

        TimekeepingShift.transaction do
          # The correction refuses a source revision other than the one the
          # reviewer saw, and takes the reviewer locks (shift FOR UPDATE).
          correction_result = ShiftReview.new(audience: @audience).correct_shift!(
            company: company, actor: actor, shift_id: request.shift_id, action_key: key,
            corrected_clocked_in_at: request.requested_clocked_in_at.utc.iso8601(6),
            corrected_clocked_out_at: request.requested_clocked_out_at.utc.iso8601(6),
            corrected_unpaid_break_seconds: request.requested_unpaid_break_seconds,
            reason: reason, expected_correction_revision: expected_correction_revision,
            expected_decision_number: expected_decision_number, expected_revision_token: expected_revision_token,
            export_acknowledged: export_acknowledged, locked_period_override: locked_period_override
          )
          if correction_result.replayed
            raise ConflictError.new("action_key_conflict", "This action key was already used for a different decision.")
          end

          locked = TimekeepingShiftChangeRequest.where(company_id: company.id, id: request.id).lock("FOR UPDATE").first!
          # Again on the locked rows (shift, then request: the existing order). A
          # refusal here rolls back the correction made just above.
          refuse_own_request!(company, User.find(actor.id), locked)
          next decided_result!(locked, actor, key, "approved", fingerprint) unless locked.pending?

          correction = TimekeepingShiftCorrection.find_by!(company_id: company.id, clock_subject_id: locked.clock_subject_id, action_key: key)
          ensure_shift_unchanged!(company, locked, correction_revision: correction.revision_number - 1)
          now = Time.current.floor(6)
          locked.update!(
            status: "approved", decided_by_user: actor, decided_at: now, decision_reason: text, decision_action_key: key,
            decision_fingerprint: fingerprint, shift_correction: correction
          )
          audit!(actor, company, locked, "timekeeping_shift_change_request#approve",
            reason: text, shift_correction_id: correction.id, correction_revision: correction.revision_number)
          Result.new(
            status_code: 200,
            payload: { "change_request" => serialize(locked), "shift" => correction_result.payload["shift"] },
            replayed: false
          )
        end
      rescue ActiveRecord::RecordNotUnique
        raise ConflictError.new("action_key_conflict", "This action key was already used for a different decision.")
      end

      def reject!(company:, actor:, request_id:, action_key:, reason:)
        require_decider!(company, actor)
        key = normalize_action_key!(action_key)
        text = normalize_note(reason)
        raise ValidationError.new("invalid_reason", "Say why this change is rejected so the worker knows.") unless text

        request = find_request!(company, request_id)
        refuse_own_request!(company, actor, request)
        fingerprint = Digest::SHA256.hexdigest(JSON.generate({ version: 1, action: "reject_change_request", request_id: request.id, reason: text }))
        return replay_decided!(company, actor, request, key, "rejected", fingerprint) unless request.pending?

        ShiftReview.new(audience: @audience).with_shift_review_locks(
          company: company, actor: actor, shift_id: request.shift_id, request_method: "POST", action_name: "create_correction"
        ) do |ctx|
          locked_company = ctx.fetch(:company)
          fresh_actor = ctx.fetch(:actor)
          locked = TimekeepingShiftChangeRequest.where(company_id: locked_company.id, id: request.id).lock("FOR UPDATE").first!
          refuse_own_request!(locked_company, fresh_actor, locked)
          next decided_result!(locked, fresh_actor, key, "rejected", fingerprint) unless locked.pending?

          locked.update!(
            status: "rejected", decided_by_user: fresh_actor, decided_at: ctx.fetch(:now), decision_reason: text,
            decision_action_key: key, decision_fingerprint: fingerprint
          )
          audit!(fresh_actor, locked_company, locked, "timekeeping_shift_change_request#reject", reason: text)
          Result.new(status_code: 200, payload: { "change_request" => serialize(locked) }, replayed: false)
        end
      rescue ActiveRecord::RecordNotUnique
        raise ConflictError.new("action_key_conflict", "This action key was already used for a different decision.")
      end

      private

      def can_review?(company, actor, method, action)
        ShiftReview.can_review_company?(audience: @audience, user: actor, company: company, request_method: method, action_name: action)
      end

      def require_module_on!(company)
        raise ModuleSwitch::Off, ShiftReview::SWITCH_KEY unless ModuleSwitch.on?(company, ShiftReview::SWITCH_KEY)
      end

      # A named self-approver (Timekeeping::SelfApproval) still can't decide
      # their own change request: they fix their own time in Review shifts,
      # where each change is labeled and audited as their own.
      # Checked before the locks and again on the locked request. Their own
      # request means the shift's employee is theirs, or they sent it.
      def refuse_own_request!(company, actor, request)
        return unless request.requested_by_user_id == actor.id ||
          SelfApproval.own_shift?(company_id: company.id, employee_id: request.employee_id, actor_user_id: actor.id)

        raise ForbiddenError.new("self_review_forbidden", "You can't decide your own change request. Another reviewer must act.")
      end

      def find_request!(company, raw_id)
        id = Integer(raw_id.to_s, 10, exception: false)
        row = TimekeepingShiftChangeRequest.changes.find_by(company_id: company.id, id: id) if id&.positive? && id <= 2**63 - 1
        raise NotFoundError.new("change_request_not_found", "That change request wasn't found.") unless row

        row
      end

      # Module and decision rights come before any lookup, so a caller who
      # can't decide here (a client viewer, a revoked reviewer) gets the same
      # refusal whether or not the request exists, and never a replay.
      def require_decider!(company, actor)
        require_module_on!(company)
        return if actor.is_a?(User) && can_review?(company, actor, "POST", "create_correction")

        raise ForbiddenError.new("review_unauthorized", "You are not authorized to decide change requests for this company.")
      end

      # A decided request replays only for the reviewer who decided it with
      # this action key, under the reviewer locks (scope and self-review are
      # checked again) and only for the identical decision.
      def replay_decided!(company, actor, request, key, status, fingerprint)
        raise_decided! unless request.decided_by_user_id == actor.id && request.decision_action_key == key

        ShiftReview.new(audience: @audience).with_shift_review_locks(
          company: company, actor: actor, shift_id: request.shift_id, request_method: "POST", action_name: "create_correction"
        ) do |ctx|
          locked = TimekeepingShiftChangeRequest.where(company_id: ctx.fetch(:company).id, id: request.id).lock("FOR UPDATE").first!
          decided_result!(locked, ctx.fetch(:actor), key, status, fingerprint)
        end
      end

      def decided_result!(row, actor, key, status, fingerprint)
        raise_decided! unless row.decided_by_user_id == actor.id && row.decision_action_key == key
        unless row.status == status && ActiveSupport::SecurityUtils.secure_compare(row.decision_fingerprint.to_s, fingerprint)
          raise ConflictError.new("action_key_conflict", "This action key was already used for a different decision.")
        end

        Result.new(status_code: 200, payload: { "change_request" => serialize(row) }, replayed: true)
      end

      # The shift's revision as the reviewer sees it now. Approving sends it
      # back, so a decision or correction made since is refused (409), never
      # silently overwritten.
      def source_revision_for(reviewer, company, shift, now)
        snapshot = reviewer.material_snapshot_for_shift(company: company, shift: shift, now: now)
        {
          "correction_revision" => snapshot[:correction_revision],
          "decision_number" => snapshot[:decision_number],
          "revision_token" => snapshot[:revision_token]
        }
      rescue Timekeeping::PolicyEvaluator::AmbiguousCrossDateAllocationError
        nil
      end

      def original_correction_revision(request)
        request.original_snapshot.is_a?(Hash) ? request.original_snapshot["correction_revision"].to_i : 0
      end

      # The request was made on the shift as it stood: still undecided, with
      # no reviewer correction since. Anything else means someone else acted.
      def ensure_shift_unchanged!(company, request, correction_revision:)
        latest = TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: request.shift_id)
          .order(decision_number: :desc, id: :desc).first
        if latest && %w[approved denied].include?(latest.review_status)
          raise ConflictError.new("shift_already_decided",
            "This shift was already #{latest.review_status}, so the change can't be applied. Refresh to see the latest.")
        end
        return if correction_revision == original_correction_revision(request)

        raise ConflictError.new("stale_shift", "This shift was corrected after the worker asked for this change. Refresh to see the latest.")
      end

      def raise_decided!
        raise ConflictError.new("change_request_decided", "This change request was already decided. Refresh to see the latest.")
      end

      def audit!(actor, company, row, action, **metadata)
        AuditLog.record!(
          user: actor, organization_id: company.organization_id, company_id: company.id, action: action,
          record_type: "TimekeepingShiftChangeRequest", record_id: row.id, event_category: "timekeeping",
          metadata: metadata.merge(change_request_id: row.id, shift_id: row.shift_id, employee_id: row.employee_id,
            decision_action_key: row.decision_action_key, audience: @audience.to_s)
        )
      end

      def preload_assignments(company, rows)
        subject_ids = rows.map(&:clock_subject_id).uniq
        return {} if subject_ids.empty?

        TimekeepingWorkerAssignment.where(company_id: company.id, clock_subject_id: subject_ids).to_a.group_by(&:clock_subject_id)
      end

      def serialize(row)
        employee = row.employee
        {
          "id" => row.id.to_s,
          "shift_id" => row.shift_id.to_s,
          "employee_id" => row.employee_id.to_s,
          "worker_name" => employee&.display_name.presence || "Worker",
          "status" => row.status,
          "reason" => row.reason,
          "original" => row.original_snapshot,
          "requested_clocked_in_at" => iso(row.requested_clocked_in_at),
          "requested_clocked_out_at" => iso(row.requested_clocked_out_at),
          "requested_unpaid_break_seconds" => row.requested_unpaid_break_seconds,
          "requested_at" => iso(row.requested_at),
          "decided_at" => iso(row.decided_at),
          "decided_by_name" => row.decided_by_user&.name.presence,
          "decision_reason" => row.decision_reason
        }
      end

      def iso(time)
        time&.utc&.iso8601(6)
      end

      def normalize_action_key!(raw)
        value = raw.is_a?(String) ? raw.strip : ""
        return value if value.match?(TimekeepingShiftChangeRequest::ACTION_KEY_PATTERN)

        raise ValidationError.new("invalid_action_key", "Supply a valid action key.")
      end

      def normalize_note(raw)
        value = raw.is_a?(String) ? raw.strip : ""
        return nil if value.empty?
        raise ValidationError.new("invalid_reason", "Keep the note to #{MAX_NOTE_LENGTH} characters or fewer.") if value.length > MAX_NOTE_LENGTH

        value
      end
    end
  end
end
