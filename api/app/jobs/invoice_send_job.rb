# frozen_string_literal: true

# Runs as system: the Firm Operations check reads organization_entitlements,
# an RLS-protected table.
class InvoiceSendJob < ApplicationJob
  self.rls_mode = :system

  queue_as :default

  def perform(schedule_id)
    schedule = InvoiceSendSchedule.find_by(id: schedule_id)
    if schedule && !PlatformEntitlements::FirmOperations.permits?(schedule.organization)
      # Queued before Firm Operations left the plan: return it to pending,
      # unsent, so it resumes only if the module returns.
      InvoiceSendSchedule.where(id: schedule.id, status: "queued").update_all(status: "pending", updated_at: Time.current)
      Rails.logger.info("[InvoiceSend] schedule #{schedule.id} skipped: Firm Operations is not entitled")
      return
    end

    InvoiceScheduledSender.send!(schedule_id)
  end
end
