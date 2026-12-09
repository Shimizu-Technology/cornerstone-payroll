# frozen_string_literal: true

module FulfillmentSteps
  # The full fulfillment view of one pay run for staff: its steps with their
  # event history and proof, the run's custom checklist items, live Payroll
  # signals and combined progress. Readable whether or not payroll.firm_ops
  # is on; editable only while it is on and the run is still committed.
  #
  # Names (assignees, who completed a step, event actors) come only from
  # users in the company's current organization, so after a company moves
  # to another organization its old staff show as ids without names.
  class Presenter
    def self.call(pay_period:)
      new(pay_period).as_json
    end

    def initialize(pay_period)
      @pay_period = pay_period
      @company = pay_period.company
    end

    def as_json(*)
      steps = PayPeriodFulfillmentStep.where(company_id: company.id, pay_period_id: pay_period.id).ordered.to_a
      events = PayPeriodFulfillmentStepEvent.where(company_id: company.id, pay_period_fulfillment_step_id: steps.map(&:id))
        .order(:occurred_at, :id).to_a.group_by(&:pay_period_fulfillment_step_id)
      items = PayPeriodCustomChecklistItem.where(company_id: company.id, pay_period_id: pay_period.id).ordered.to_a
      load_names(steps, events.values.flatten, items)
      load_documents(steps, events.values.flatten)
      auto_signals = CloseoutChecklists::AutoCheckSignals.new(pay_period)
      firm_ops = ModuleSwitch.on?(company, ModuleSwitch::FIRM_OPS_KEY)
      editable = firm_ops && run_open?
      steps_by_key = steps.index_by(&:step_key)

      {
        pay_period_id: pay_period.id,
        company_id: company.id,
        firm_ops_enabled: firm_ops,
        editable: editable,
        can_initialize: editable && steps.empty? && Initializer.recent?(pay_period),
        run: {
          status: pay_period.status,
          voided: pay_period.voided?,
          start_date: pay_period.start_date&.iso8601,
          end_date: pay_period.end_date&.iso8601,
          pay_date: pay_period.pay_date&.iso8601,
          committed_at: pay_period.committed_at&.iso8601
        },
        progress: Progress.call(steps, items),
        steps: steps.map { |step| present_step(step, events.fetch(step.id, []), steps_by_key, editable) },
        custom_items: present_items(items, auto_signals),
        custom_items_editable: CloseoutChecklists::RunItemService.editable_run?(pay_period),
        live_signals: LiveSignals.new(pay_period, auto_signals: auto_signals).as_json,
        eligible_assignees: editable ? eligible_assignees : []
      }
    end

    private

    attr_reader :pay_period, :company

    def run_open?
      pay_period.committed? && !pay_period.voided?
    end

    def load_names(steps, events, items)
      ids = steps.flat_map { |step| [ step.assigned_to_id, step.completed_by_id ] } + events.map(&:actor_id) + items.map(&:assignee_id)
      @names = User.where(id: ids.compact.uniq, organization_id: company.organization_id).pluck(:id, :name, :email)
        .to_h { |id, name, email| [ id, name.presence || email ] }
    end

    def load_documents(steps, events)
      ids = (steps.map(&:proof_document_id) + events.map(&:client_document_id)).compact.uniq
      @documents = ClientDocument.where(company_id: company.id, id: ids).index_by(&:id)
    end

    def person(user_id)
      user_id && { id: user_id, name: @names[user_id] }
    end

    def document(document_id, step)
      record = document_id && @documents[document_id]
      return nil unless record

      {
        id: record.id,
        title: record.title,
        file_name: record.file_name,
        archived: record.archived?,
        scan_status: record.scan_status,
        available: ClientDocumentScanner.usable_status?(record.scan_status),
        download_path: "/admin/pay_periods/#{pay_period.id}/fulfillment_steps/#{step.id}/proof_documents/#{record.id}"
      }
    end

    def present_step(step, events, steps_by_key, editable)
      prerequisite = steps_by_key[PayPeriodFulfillmentStep::PREREQUISITES[step.step_key]]
      dependent = steps_by_key[PayPeriodFulfillmentStep::DEPENDENTS[step.step_key]]
      {
        id: step.id,
        step_key: step.step_key,
        label: step.label,
        position: step.position,
        status: step.status,
        assigned_to: person(step.assigned_to_id),
        due_on: step.due_on&.iso8601,
        overdue: step.open? && step.due_on.present? && step.due_on < PayrollBusinessClock.today,
        calendar_warning: step.calendar_warning,
        proof_required: step.proof_required,
        proof_note: step.proof_note,
        proof_document: document(step.proof_document_id, step),
        blocker_reason: step.blocker_reason,
        started_at: step.started_at&.iso8601,
        completed_at: step.completed_at&.iso8601,
        completed_by: person(step.completed_by_id),
        lock_version: step.lock_version,
        editable: editable && step.applicable?,
        prerequisite: prerequisite && {
          step_key: prerequisite.step_key, label: prerequisite.label,
          satisfied: %w[done not_applicable].include?(prerequisite.status)
        },
        reopen_blocked_by: dependent && TransitionService::STARTED_STATUSES.include?(dependent.status) ? dependent.label : nil,
        events: events.map do |event|
          {
            id: event.id,
            event_type: event.event_type,
            from_status: event.from_status,
            to_status: event.to_status,
            note: event.note,
            occurred_at: event.occurred_at.iso8601,
            actor: person(event.actor_id),
            document: document(event.client_document_id, step)
          }
        end
      }
    end

    def present_items(items, auto_signals)
      items.map do |item|
        CloseoutChecklists::RunItemService.present(item, pay_period, auto_signals, assignee: person(item.assignee_id))
      end
    end

    def eligible_assignees
      DefaultsService.eligible_assignees(company).map { |user| { id: user.id, name: user.name.presence || user.email } }
    end
  end
end
