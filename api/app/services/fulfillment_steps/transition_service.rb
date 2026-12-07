# frozen_string_literal: true

module FulfillmentSteps
  # Changes one post-commit fulfillment step: its status, assignee, blocker
  # reason or receipt reference. Every change is serialized through the
  # canonical lock chain (ModuleSwitch.with_open_locks: Organization ->
  # Company -> open payroll.firm_ops switch FOR SHARE), then the pay period
  # row, then all of the run's steps in (position, id) order, so a
  # prerequisite and its dependent step can never race each other.
  #
  # The caller sends the lock_version it last read; a stale one is refused
  # with Conflict. Prerequisites run both ways: a dependent step can't start
  # or finish before its prerequisite is done (or not applicable), and a
  # prerequisite can't be reopened while its dependent step is in progress
  # or done. A step that needs proof can't be done without a proof file or
  # a receipt reference. A proof file that failed its safety check (infected
  # or error) never counts. One whose check is still pending does: a fresh
  # upload is pending until the scanner finishes, every read of it stays
  # gated until it is clean, and if it fails later the step shows the failed
  # proof so staff can replace it.
  #
  # Steps track operational handoff only. Nothing here writes payroll
  # items, check events, non-employee checks, remittance settlements, wage
  # delivery attestations, Form 500 filings or filing records.
  class TransitionService
    class Invalid < StandardError; end
    class Forbidden < StandardError; end
    class Off < StandardError; end
    class Conflict < StandardError; end

    # Statuses staff may set. not_applicable and cancelled are set only by
    # generation and by void / reopen_unpaid.
    SETTABLE_STATUSES = %w[not_started in_progress blocked done].freeze
    STARTED_STATUSES = %w[in_progress done].freeze
    CHANGE_KEYS = %w[status assigned_to_id blocker_reason proof_note].freeze
    OFF_MESSAGE = "Turn on Run deadlines & cycle reminders for this client before changing fulfillment steps."
    STALE_MESSAGE = "This step changed since you opened it. Reload to see the latest and try again."
    PROOF_MESSAGE = "This step needs proof. Upload or link a receipt, or enter a receipt reference, before marking it done."
    FAILED_PROOF_MESSAGE = "Attached proof file failed the safety check. Attach a replacement file or add a receipt reference before marking it done."
    FAILED_SCAN_STATUSES = %w[infected error].freeze

    class << self
      def update!(pay_period:, step_id:, actor:, expected_lock_version:, changes:)
        changes = normalize_changes(changes)
        with_step_locks(pay_period: pay_period, step_id: step_id, actor: actor, expected_lock_version: expected_lock_version) do |context|
          new(actor: actor, **context).apply!(changes)
        end
      end

      # Yields { company:, period:, step:, steps_by_key: } with every lock held.
      def with_step_locks(pay_period:, step_id:, actor:, expected_lock_version:)
        Current.prevent_view_as_side_effects!
        expected = parse_lock_version(expected_lock_version)

        ModuleSwitch.with_open_locks(pay_period.company, [ ModuleSwitch::FIRM_OPS_KEY ], organization_lock: "FOR SHARE") do |locked|
          company = locked.fetch(:company)
          raise Forbidden, StaffRolePolicy.error_message(:payroll_operations) unless ActorAccess.allowed?(actor, company, :payroll_operations)
          raise Off, OFF_MESSAGE unless locked.fetch(:activations).key?(ModuleSwitch::FIRM_OPS_KEY)

          period = PayPeriod.where(company_id: company.id).lock.find(pay_period.id)
          unless period.committed? && !period.voided?
            raise Invalid, "This pay run is no longer committed, so its fulfillment steps are read-only."
          end

          steps = PayPeriodFulfillmentStep.where(company_id: company.id, pay_period_id: period.id).ordered.lock.to_a
          step = steps.find { |candidate| candidate.id.to_s == step_id.to_s }
          raise ActiveRecord::RecordNotFound, "Fulfillment step not found" unless step
          raise Conflict, STALE_MESSAGE unless step.lock_version == expected
          if step.status == "cancelled"
            raise Invalid, "This step was cancelled when the pay run was voided or reopened, so it can't be changed."
          end
          raise Invalid, "This step doesn't apply to this pay run, so it can't be changed." if step.status == "not_applicable"

          yield company: company, period: period, step: step, steps_by_key: steps.index_by(&:step_key)
        end
      end

      def record_events!(step, actor, events, now: Time.current)
        return if events.empty?

        PayPeriodFulfillmentStepEvent.insert_all!(events.map do |event|
          {
            company_id: step.company_id, pay_period_fulfillment_step_id: step.id, actor_id: actor&.id,
            event_type: event.fetch(:event_type), from_status: event[:from_status], to_status: event[:to_status],
            note: event[:note], client_document_id: event[:client_document_id], occurred_at: now, created_at: now, updated_at: now
          }
        end)
      end

      private

      def parse_lock_version(value)
        Integer(value.to_s, 10).tap { |version| raise ArgumentError if version.negative? }
      rescue ArgumentError, TypeError
        raise Invalid, "Reload the step and try again: its version is missing."
      end

      def normalize_changes(changes)
        changes = changes.to_unsafe_h if changes.respond_to?(:to_unsafe_h)
        raise Invalid, "Send the step changes as a JSON object" unless changes.is_a?(Hash)

        changes = changes.to_h.transform_keys(&:to_s).slice(*CHANGE_KEYS)
        raise Invalid, "Choose a change to make" if changes.empty?

        %w[status blocker_reason proof_note].each do |key|
          next unless changes.key?(key)
          raise Invalid, "#{key.humanize} must be text" unless changes[key].nil? || changes[key].is_a?(String)
        end
        changes
      end
    end

    def initialize(actor:, company:, period:, step:, steps_by_key:)
      @actor = actor
      @company = company
      @period = period
      @step = step
      @steps_by_key = steps_by_key
    end

    def apply!(changes)
      from = step.status
      to = changes.key?("status") ? changes["status"].to_s : from
      raise Invalid, "Choose one of: #{SETTABLE_STATUSES.join(', ')}" unless SETTABLE_STATUSES.include?(to)

      blocker = to == "blocked" ? text(changes.fetch("blocker_reason", step.blocker_reason)) : nil
      raise Invalid, "Add a reason this step is blocked." if to == "blocked" && blocker.blank?

      proof_note = changes.key?("proof_note") ? text(changes["proof_note"]) : step.proof_note
      assignee_id = changes.key?("assigned_to_id") ? assignee_id!(changes["assigned_to_id"]) : step.assigned_to_id

      if to != from
        check_prerequisite!(to)
        check_reopen!(from, to)
      end
      # Checked when a step is completed or its receipt reference changes, so
      # reassigning a done step never trips over proof that failed later.
      check_proof!(proof_note) if to == "done" && step.proof_required && (from != "done" || proof_note != step.proof_note)

      before = snapshot
      events = []
      now = Time.current
      if to != from
        step.status = to
        step.started_at ||= now if STARTED_STATUSES.include?(to)
        if to == "done"
          step.assign_attributes(completed_at: now, completed_by_id: actor.id)
          events << { event_type: "completed", from_status: from, to_status: to, note: proof_note,
                      client_document_id: step.proof_document_id }
        elsif from == "done"
          step.assign_attributes(completed_at: nil, completed_by_id: nil)
          events << { event_type: "reopened", from_status: from, to_status: to, note: blocker }
        else
          events << { event_type: "status_changed", from_status: from, to_status: to, note: blocker }
        end
      elsif blocker != step.blocker_reason
        events << { event_type: "status_changed", from_status: from, to_status: to, note: "Blocker updated: #{blocker}" }
      end
      step.blocker_reason = blocker

      if proof_note != step.proof_note
        unless to == "done" && from != "done"
          note = proof_note ? "Receipt reference: #{proof_note}" : "Receipt reference removed"
          events << { event_type: "status_changed", from_status: to, to_status: to, note: note }
        end
        step.proof_note = proof_note
      end

      if assignee_id != step.assigned_to_id
        step.assigned_to_id = assignee_id
        events << { event_type: "assigned", note: assignee_id ? nil : "Unassigned" }
      end

      return step if events.empty?

      step.save!
      self.class.record_events!(step, actor, events, now: now)
      record_audit!(before)
      step
    end

    private

    attr_reader :actor, :company, :period, :step, :steps_by_key

    def text(value)
      value.to_s.strip.presence&.then do |cleaned|
        raise Invalid, "Keep notes under #{PayPeriodFulfillmentStep::TEXT_MAX_LENGTH} characters" if cleaned.length > PayPeriodFulfillmentStep::TEXT_MAX_LENGTH

        cleaned
      end
    end

    def assignee_id!(value)
      return nil if value.nil? || value == ""

      id = Integer(value.to_s, 10)
      raise ArgumentError unless id.positive?
      unless CompanyStaffAccess.active_staff_for_company?(user_id: id, company: company)
        raise Invalid, "Choose an active staff member with payroll access to this client."
      end

      id
    rescue ArgumentError, TypeError
      raise Invalid, "Choose a staff member from the list."
    end

    def check_proof!(proof_note)
      return if proof_note.present?
      raise Invalid, PROOF_MESSAGE if step.proof_document_id.nil?
      raise Invalid, FAILED_PROOF_MESSAGE if FAILED_SCAN_STATUSES.include?(step.proof_document.scan_status)
    end

    def check_prerequisite!(to)
      return unless STARTED_STATUSES.include?(to)

      prerequisite = steps_by_key[PayPeriodFulfillmentStep::PREREQUISITES[step.step_key]]
      return if prerequisite.nil? || %w[done not_applicable].include?(prerequisite.status)

      raise Invalid, "Finish “#{prerequisite.label}” before starting “#{step.label}”."
    end

    def check_reopen!(from, to)
      return unless from == "done" && to != "done"

      dependent = steps_by_key[PayPeriodFulfillmentStep::DEPENDENTS[step.step_key]]
      return unless dependent && STARTED_STATUSES.include?(dependent.status)

      raise Invalid, "Reopen “#{dependent.label}” first: it is #{dependent.status.humanize(capitalize: false)} and depends on this step."
    end

    def snapshot
      step.attributes.slice("status", "assigned_to_id", "blocker_reason", "proof_note", "proof_document_id", "completed_at", "completed_by_id")
        .transform_values { |value| value.respond_to?(:iso8601) ? value.iso8601 : value }
    end

    def record_audit!(before)
      AuditLog.record!(
        user: actor,
        organization_id: company.organization_id,
        company_id: company.id,
        action: "pay_period_fulfillment_step#updated",
        record_type: "PayPeriodFulfillmentStep",
        record_id: step.id,
        subject_name: step.label,
        event_category: "activity",
        metadata: { "pay_period_id" => period.id, "step_key" => step.step_key, "before_values" => before, "after_values" => snapshot }
      )
    end
  end
end
