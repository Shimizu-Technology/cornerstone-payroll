# frozen_string_literal: true

module CloseoutChecklists
  # Creates and cancels a pay run's custom checklist items.
  #
  # generate! runs inside the commit and corrective-paycheck transactions,
  # which already hold Organization FOR SHARE and the company lock, so the
  # entitlement and switch it reads cannot change underneath it. It adds only
  # missing items: a repeat call never duplicates an item or touches one that
  # exists, whatever its status.
  #
  # cancel_pending! runs on void and reopen_unpaid and does not depend on
  # Firm Operations: it cancels pending items and leaves completed ones as
  # they are.
  class RunGenerator
    UNIQUE_INDEX = :idx_pay_period_custom_checklist_items_key

    class << self
      def active_for?(company)
        organization = company.organization
        organization.present? &&
          PlatformEntitlements::FirmOperations.permits?(organization) &&
          OrganizationModuleSwitchService.on?(organization, OrganizationModuleSwitch::FIRM_OPS_KEY)
      end

      def generate!(pay_period:, company: pay_period.company, actor: nil)
        return [] unless active_for?(company)

        rows = EffectiveChecklist.for(company).select { |item| item["enabled"] }.map do |item|
          row_for(pay_period, company, item)
        end
        return [] if rows.empty?

        inserted = PayPeriodCustomChecklistItem.insert_all(rows, unique_by: UNIQUE_INDEX, returning: %w[id item_key])
        item_keys = inserted.rows.map(&:last)
        if item_keys.any?
          record_audit!(pay_period, actor, "pay_period_custom_checklist#generated", { "item_keys" => item_keys }, company: company)
        end
        item_keys
      end

      def cancel_pending!(pay_period:, actor: nil)
        now = Time.current
        cancelled = PayPeriodCustomChecklistItem.where(company_id: pay_period.company_id, pay_period_id: pay_period.id)
          .pending.order(:id).lock.pluck(:item_key)
        return [] if cancelled.empty?

        PayPeriodCustomChecklistItem.where(company_id: pay_period.company_id, pay_period_id: pay_period.id, item_key: cancelled)
          .pending.update_all(status: "cancelled", updated_at: now)
        record_audit!(pay_period, actor, "pay_period_custom_checklist#cancelled", { "item_keys" => cancelled })
        cancelled
      end

      private

      def row_for(pay_period, company, item)
        offset = item["due_offset_days_from_payday"]
        assignee_id = item["default_assignee_id"]
        if assignee_id && !CompanyStaffAccess.active_staff_for_company?(user_id: assignee_id, company: company)
          assignee_id = nil
        end
        {
          company_id: company.id,
          pay_period_id: pay_period.id,
          item_key: item.fetch("item_key"),
          label: item.fetch("label"),
          category: item.fetch("category"),
          auto_check_signal: item.fetch("auto_check_signal"),
          proof_required: item.fetch("proof_required"),
          assignee_id: assignee_id,
          due_on: offset.nil? || pay_period.pay_date.nil? ? nil : pay_period.pay_date + offset,
          position: item.fetch("position"),
          status: "pending"
        }
      end

      def record_audit!(pay_period, actor, action, metadata, company: pay_period.company)
        AuditLog.record!(
          user: actor,
          actor: actor ? nil : AuditActor.operator("Pay run close-out checklist"),
          organization_id: company.organization_id,
          company_id: pay_period.company_id,
          action: action,
          record_type: "PayPeriod",
          record_id: pay_period.id,
          event_category: "configuration",
          metadata: metadata.merge("pay_period_id" => pay_period.id)
        )
      end
    end
  end
end
