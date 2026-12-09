# frozen_string_literal: true

module FulfillmentSteps
  # Creates any missing fulfillment steps on a recently committed pay run,
  # for runs committed before payroll.firm_ops was turned on. Takes the same
  # lock chain as commit (ModuleSwitch.with_open_locks with the payroll
  # lifecycle keys, then the pay period row) and is safe to repeat: a run
  # that already has steps returns them unchanged, however old it is.
  class Initializer
    class Invalid < StandardError; end
    class Forbidden < StandardError; end
    class Off < StandardError; end

    WINDOW_DAYS = 60
    OFF_MESSAGE = "Turn on Run deadlines & cycle reminders for this client before starting fulfillment steps."
    RECENCY_MESSAGE = "Fulfillment steps can be started only for pay runs paid or committed in the last #{WINDOW_DAYS} days."

    class << self
      def call(pay_period:, actor:)
        Current.prevent_view_as_side_effects!
        ModuleSwitch.with_open_locks(pay_period.company, ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS,
          organization_lock: "FOR SHARE") do |locked|
          company = locked.fetch(:company)
          raise Forbidden, StaffRolePolicy.error_message(:payroll_operations) unless ActorAccess.allowed?(actor, company, :payroll_operations)
          raise Off, OFF_MESSAGE unless locked.fetch(:activations).key?(ModuleSwitch::FIRM_OPS_KEY)

          period = PayPeriod.where(company_id: company.id).lock.find(pay_period.id)
          validate_run!(period)
          existing = steps_for(company, period)
          created = if existing.exists?
            []
          else
            validate_recent!(period)
            Generator.generate!(pay_period: period, company: company, activations: locked.fetch(:activations), actor: actor)
          end
          { created_step_keys: created, steps: existing.includes(:assigned_to).to_a }
        end
      end

      # Assignee names come only from the company's own organization.
      def present(step, company:)
        assignee = step.assigned_to if step.assigned_to&.organization_id == company.organization_id
        {
          id: step.id,
          pay_period_id: step.pay_period_id,
          step_key: step.step_key,
          position: step.position,
          status: step.status,
          assigned_to: step.assigned_to_id && { id: step.assigned_to_id, name: assignee && (assignee.name.presence || assignee.email) },
          due_on: step.due_on&.iso8601,
          calendar_warning: step.calendar_warning,
          proof_required: step.proof_required,
          lock_version: step.lock_version
        }
      end

      # Paid or committed within WINDOW_DAYS: the runs steps can start on.
      def recent?(period)
        cutoff = PayrollBusinessClock.today - WINDOW_DAYS
        return true if period.pay_date.present? && period.pay_date >= cutoff

        period.committed_at.present? && PayrollBusinessClock.date_for(period.committed_at) >= cutoff
      end

      private

      def steps_for(company, period)
        PayPeriodFulfillmentStep.where(company_id: company.id, pay_period_id: period.id).ordered
      end

      def validate_run!(period)
        raise Invalid, "Fulfillment steps start on committed pay runs only." unless period.committed?
        raise Invalid, "This pay run was voided, so it has no fulfillment steps." if period.voided?
      end

      def validate_recent!(period)
        raise Invalid, RECENCY_MESSAGE unless recent?(period)
      end
    end
  end
end
