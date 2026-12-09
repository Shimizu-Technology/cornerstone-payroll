# frozen_string_literal: true

module CloseoutChecklists
  # Lists, completes and reopens one pay run's custom checklist items.
  # Completion is always manual: a status hint that isn't met never blocks
  # it. Items on a voided run, and cancelled items, are read-only.
  class RunItemService
    class Invalid < StandardError; end
    class Forbidden < StandardError; end

    STATUSES = %w[pending completed].freeze

    class << self
      def allowed?(actor, company)
        actor.present? && company.present? && StaffRolePolicy.allowed?(actor, :payroll_operations) &&
          actor.payroll_access_allowed? && actor.can_access_company?(company.id)
      end

      def list(pay_period)
        signals = AutoCheckSignals.new(pay_period)
        items = PayPeriodCustomChecklistItem.where(company_id: pay_period.company_id, pay_period_id: pay_period.id)
          .ordered.includes(:assignee).to_a
        {
          pay_period_id: pay_period.id,
          editable: editable_run?(pay_period),
          items: items.map { |item| present(item, pay_period, signals) }
        }
      end

      # assignee: a caller that has already resolved the assignee (for
      # example, scoped to the company's organization) passes it to skip
      # loading the association.
      def present(item, pay_period, signals = AutoCheckSignals.new(pay_period), assignee: :from_item)
        assignee = item.assignee && { id: item.assignee.id, name: item.assignee.name.presence || item.assignee.email } if assignee == :from_item
        {
          id: item.id,
          item_key: item.item_key,
          label: item.label,
          category: item.category,
          status: item.status,
          assignee: assignee,
          due_on: item.due_on&.iso8601,
          proof_required: item.proof_required,
          proof_notes: item.proof_notes,
          completed_at: item.completed_at&.iso8601,
          completed_by_id: item.completed_by_id,
          completed_by_name: item.completed_by_name,
          auto_check_signal: item.auto_check_signal,
          editable: editable_run?(pay_period) && !item.cancelled?,
          **signals.evaluate(item.auto_check_signal).symbolize_keys
        }
      end

      def update!(pay_period:, item_id:, actor:, status:, proof_notes: :unchanged)
        Current.prevent_view_as_side_effects!
        raise Invalid, "Status must be completed or pending" unless STATUSES.include?(status)
        unless proof_notes == :unchanged || proof_notes.nil? || proof_notes.is_a?(String)
          raise Invalid, "Proof notes must be text"
        end

        PayPeriodCustomChecklistItem.transaction do
          # PayPeriod before item, the same order rollback cancellation uses.
          locked_period = PayPeriod.where(company_id: pay_period.company_id).lock("FOR SHARE").find(pay_period.id)
          raise Forbidden, StaffRolePolicy.error_message(:payroll_operations) unless allowed?(actor, locked_period.company)

          item = PayPeriodCustomChecklistItem.where(company_id: locked_period.company_id, pay_period_id: locked_period.id)
            .lock.find(item_id)
          raise Invalid, "This checklist item was cancelled when the pay run was voided or reopened, so it can't be changed." if item.cancelled?
          raise Invalid, "This pay run was voided, so its checklist is read-only." unless editable_run?(locked_period)

          before = snapshot(item)
          notes = proof_notes == :unchanged ? item.proof_notes : proof_notes&.strip.presence
          if status == "completed"
            if item.proof_required && notes.blank?
              raise Invalid, "This item needs proof. Add proof notes describing the confirmation before completing it."
            end
            next item if item.completed? && notes == item.proof_notes

            item.assign_attributes(proof_notes: notes)
            unless item.completed?
              item.assign_attributes(status: "completed", completed_at: Time.current, completed_by_id: actor.id,
                completed_by_name: actor.name.presence || actor.email)
            end
          else
            next item if item.pending? && notes == item.proof_notes

            item.assign_attributes(status: "pending", completed_at: nil, completed_by_id: nil, completed_by_name: nil, proof_notes: notes)
          end
          event = if before["status"] == item.status then "updated"
          elsif item.completed? then "completed"
          else "reopened"
          end
          item.save!
          AuditLog.record!(
            user: actor,
            organization_id: locked_period.company.organization_id,
            company_id: item.company_id,
            action: "pay_period_custom_checklist_item##{event}",
            record_type: "PayPeriodCustomChecklistItem",
            record_id: item.id,
            subject_name: item.label,
            event_category: "activity",
            metadata: {
              "pay_period_id" => locked_period.id,
              "item_key" => item.item_key,
              "before_values" => before,
              "after_values" => snapshot(item)
            }
          )
          item
        end
      end

      def editable_run?(pay_period)
        pay_period.status == "committed" && !pay_period.voided?
      end

      private

      def snapshot(item)
        item.attributes.slice("status", "completed_at", "completed_by_id", "completed_by_name", "proof_notes")
          .transform_values { |value| value.respond_to?(:iso8601) ? value.iso8601 : value }
      end
    end
  end
end
