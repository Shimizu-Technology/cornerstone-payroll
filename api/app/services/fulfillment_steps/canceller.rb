# frozen_string_literal: true

module FulfillmentSteps
  # Cancels a pay run's unfinished fulfillment steps when the run is voided or
  # reopened unpaid. Runs whether or not payroll.firm_ops is on, so a voided
  # or reopened run never shows stale open steps if the switch is turned back
  # on. Done and not-applicable steps, and any proof they hold, stay as they
  # are. Callers hold the pay period row lock; the steps are locked here in
  # position order.
  class Canceller
    REASONS = {
      void: "Pay run voided",
      reopen_unpaid: "Pay run reopened unpaid"
    }.freeze

    def self.cancel_open!(pay_period:, reason:, actor: nil)
      note = REASONS.fetch(reason)
      steps = PayPeriodFulfillmentStep.where(company_id: pay_period.company_id, pay_period_id: pay_period.id)
        .open.ordered.lock.to_a
      return [] if steps.empty?

      now = Time.current
      PayPeriodFulfillmentStep.where(id: steps.map(&:id))
        .update_all([ "status = 'cancelled', updated_at = ?, lock_version = lock_version + 1", now ])
      PayPeriodFulfillmentStepEvent.insert_all!(steps.map do |step|
        {
          company_id: step.company_id, pay_period_fulfillment_step_id: step.id, actor_id: actor&.id, event_type: "cancelled",
          from_status: step.status, to_status: "cancelled", note: note, occurred_at: now, created_at: now, updated_at: now
        }
      end)

      step_keys = steps.map(&:step_key)
      AuditLog.record!(
        user: actor,
        actor: actor ? nil : AuditActor.operator("Pay run fulfillment steps"),
        organization_id: pay_period.company.organization_id,
        company_id: pay_period.company_id,
        action: "pay_period_fulfillment_steps#cancelled",
        record_type: "PayPeriod",
        record_id: pay_period.id,
        event_category: "configuration",
        metadata: { "pay_period_id" => pay_period.id, "step_keys" => step_keys, "reason" => reason.to_s }
      )
      step_keys
    end
  end
end
