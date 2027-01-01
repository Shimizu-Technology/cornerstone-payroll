# frozen_string_literal: true

module TaxReturns
  # The caller holds the return lock and records its normal workflow changes
  # and audit entry in the same transaction as the review action.
  class Review
    SIGNATURE_WAIT = "Return approved. It will stay here until it’s signed or the signature is waived."

    class Refusal < StandardError
      attr_reader :code

      def initialize(code, message)
        @code = code
        super(message)
      end
    end

    # The stage returns are reviewed in, among the firm's stages: the seeded
    # review stage, or the last active one before review is required.
    def self.review_stage_in(stages)
      active = stages.select(&:is_active).sort_by { |stage| [ stage.position, stage.id ] }
      seeded = active.find { |stage| stage.platform_default_key == TaxWorkflowStage::REVIEW_STAGE_KEY }
      return seeded if seeded

      first_required = active.index(&:requires_review_before_entry)
      active[first_required - 1] if first_required&.positive?
    end

    # review_stage and self_approval_policy are read once by a caller that
    # asks about many returns (NextStep); otherwise they are looked up here.
    def initialize(tax_return, actor:, admin:, self_approval_policy: nil, **preloaded)
      @tax_return = tax_return
      @actor = actor
      @admin = admin
      @self_approval_policy = self_approval_policy
      @review_stage = preloaded.fetch(:review_stage) if preloaded.key?(:review_stage)
    end

    def payload
      event = tax_return.review_approval_event
      permissions = approval_permissions
      next_stage = next_review_stage if permissions[:can_approve]
      {
        expected_updated_at: tax_return.tax_review_version,
        approved_by: event&.actor_name, approved_at: event&.occurred_at&.iso8601,
        before_rule: !tax_return.notice? && tax_return.review_rule_exempt, in_review: in_review?, sent_back_note: sent_back_note,
        can_send_back: reviewer? && (in_review? || tax_return.stage&.requires_review_before_entry == true),
        next_stage: next_stage&.slice(:id, :name, :notify_client),
        signature_needed_to_move: signature_blocks?(next_stage),
        **permissions
      }
    end

    def approve!(version:, reason:, move_to_next_stage:, expected_stage_id: :unspecified)
      require_reviewer!
      refuse("already_approved", "This return is already approved.") if tax_return.review_approval_event_id
      require_current_version!(version)
      refuse("stage", "Move this return to review before approving it.") unless in_review?

      policy = TaxPracticeSetting.lock_for!(tax_return.organization_id).self_approval_policy
      if own_work?
        refuse("self_approval_denied", "Ask another reviewer to approve this return.") unless self_approval_allowed?(policy)

        checked = checked_note(reason, field: "reason", message: "Enter a reason between 3 and 300 characters.")
      end

      target = next_review_stage(lock: true) if move_to_next_stage
      if expected_stage_id != :unspecified && expected_stage_id != target&.id
        refuse("stale", "The next stage changed. Reload the page and review it again.")
      end
      event = TaxReturnWorkflowEvent.record!(tax_return, actor, "approved",
        checked ? "Approved their own work: #{checked}" : "Approved by #{actor.name.to_s.first(200)}",
        metadata: { return_version: version })
      tax_return.review_approval_event = event
      tax_return.review_rule_exempt = false
      wait_for_signature = signature_blocks?(target)
      tax_return.stage = target if target && !wait_for_signature
      tax_return.save!
      SIGNATURE_WAIT if wait_for_signature
    end

    def send_back!(version:, note:)
      require_reviewer!
      require_current_version!(version)
      unless in_review? || tax_return.stage&.requires_review_before_entry
        refuse("stage", "This return is already back with the preparer.")
      end

      checked = checked_note(note, field: "note", message: "Write what needs fixing in 480 characters or fewer.", length: 1..480)
      from = review_stage || tax_return.stage
      available = stages.active.where(requires_review_before_entry: false).lock("FOR SHARE")
      target = available.where("(position, id) < (?, ?)", from.position, from.id).order(position: :desc, id: :desc).first
      # An inferred review stage may also be the firm's only preparation stage.
      if !target && from.platform_default_key != TaxWorkflowStage::REVIEW_STAGE_KEY && from.id != tax_return.tax_workflow_stage_id
        target = available.find_by(id: from.id)
      end
      refuse("no_previous_stage", "Set an active stage before review to send this return back.") unless target

      tax_return.stage = target
      # A filed return going back for preparation has to be approved again.
      # The filing change is also captured in the normal return history.
      if tax_return.filed?
        tax_return.filing_status = "not_filed"
        tax_return.filed_at = nil
      end
      tax_return.suppress_stage_signature_request = true
      if tax_return.signature_status == "requested"
        tax_return.signature_status = "not_needed"
        tax_return.signature_requested_at = nil
      end
      tax_return.save!
      StageNotice.supersede!(StageNotice.waiting_scope(tax_return.organization_id).where(tax_return_id: tax_return.id).order(:id).lock)
      checked
    ensure
      tax_return.suppress_stage_signature_request = false
    end

    # What the actor may do with a return waiting for approval; empty when it isn't.
    def approval_permissions
      return {} unless in_review? && !tax_return.review_approval_event_id
      return { can_approve: false } unless reviewer?
      return { can_approve: true } unless own_work?

      allowed = self_approval_allowed?(self_approval_policy)
      { can_approve: allowed, requires_reason: allowed, is_own_work: true }
    end

    def in_review?
      review_stage.present? && tax_return.tax_workflow_stage_id == review_stage.id
    end

    private

    attr_reader :tax_return, :actor, :admin

    def self_approval_policy
      @self_approval_policy ||= TaxPracticeSetting.current_for(tax_return.organization).self_approval_policy
    end

    def sent_back_note
      return if in_review? || tax_return.stage&.requires_review_before_entry

      event = tax_return.workflow_events.where(event_type: %w[status_changed sent_back]).order(id: :desc).first
      event.description if event&.event_type == "sent_back"
    end

    def reviewer?
      admin || tax_return.reviewed_by_id == actor.id
    end

    def own_work?
      tax_return.own_work_for_review?(actor)
    end

    def self_approval_allowed?(policy)
      policy == "anyone_with_reason" || (policy == "admins_with_reason" && admin)
    end

    def review_stage
      return @review_stage if defined?(@review_stage)

      @review_stage = self.class.review_stage_in(stages.active.to_a)
    end

    def signature_blocks?(stage)
      stage&.requires_signature_before_entry == true && !tax_return.signature_complete?
    end

    def stages
      TaxWorkflowStage.for_organization(tax_return.organization_id)
    end

    def next_review_stage(lock: false)
      current = tax_return.stage
      scope = stages.active.where(requires_review_before_entry: true)
        .where("(position, id) > (?, ?)", current.position, current.id).ordered
      scope = scope.lock("FOR SHARE") if lock
      scope.first
    end

    def require_reviewer!
      return if reviewer?

      refuse("reviewer_required", "The assigned reviewer or a Tax admin can do this.")
    end

    def require_current_version!(version)
      return if version == tax_return.tax_review_version

      refuse("stale", "This return changed since you opened it. Reload the page and review it again.")
    end

    def checked_note(value, field:, message:, length: 3..300)
      checked = value.is_a?(String) ? value.strip : ""
      return checked if length.cover?(checked.length)

      refuse("#{field}_required", message)
    end

    def refuse(code, message)
      raise Refusal.new("tax_review_#{code}", message)
    end
  end
end
