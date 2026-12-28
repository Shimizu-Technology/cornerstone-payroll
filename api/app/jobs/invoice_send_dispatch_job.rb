# frozen_string_literal: true

# Runs as system: the Firm Operations check reads organization_entitlements,
# an RLS-protected table, for every organization with due sends.
class InvoiceSendDispatchJob < ApplicationJob
  self.rls_mode = :system

  queue_as :default

  STALE_SENDING_AFTER = 10.minutes

  def perform
    # A queue outage after a claim must not strand the schedule indefinitely.
    InvoiceSendSchedule.where(status: "queued").where("updated_at < ?", 10.minutes.ago)
                       .find_each do |schedule|
      next if queued_send_job_exists?(schedule.id)

      InvoiceSendSchedule.where(id: schedule.id, status: "queued")
                         .update_all(status: "pending", updated_at: Time.current)
    end

    # A worker can exit after claiming an email. Mark it interrupted, for an
    # explicit retry, rather than sending a second copy by itself. A live
    # worker holds the send lock, so its send is left alone; the lock ends by
    # itself after DedicatedAdvisoryLock::MAX_HOLD (20 minutes), so the wait
    # here stays well under it. A worker that finishes afterwards still
    # records its delivery (InvoiceScheduledSender).
    InvoiceSendSchedule.transaction do
      stale_ids = InvoiceSendSchedule.where(status: "sending").where("claimed_at < ?", STALE_SENDING_AFTER.ago)
                                     .order(:id).limit(100).lock("FOR UPDATE SKIP LOCKED").pluck(:id)
                                     .select { |id| InvoiceSendSchedule.recovery_lock_available?(id) }
      stale = InvoiceSendSchedule.where(id: stale_ids, status: "sending")
      stale.where(first_claimed_at: nil)
           .update_all(status: "failed", last_error: "#{InvoiceSendSchedule::INTERRUPTED_ERROR} before the email service had it",
                       updated_at: Time.current)
      stale.where.not(first_claimed_at: nil)
           .update_all(status: "failed", last_error: "#{InvoiceSendSchedule::INTERRUPTED_ERROR}; verify provider delivery before retrying",
                       updated_at: Time.current)
    end

    # Schedules of an organization enforced without Firm Operations stay
    # pending, unsent, and resume if the module returns.
    blocked = PlatformEntitlements::FirmOperations.blocked_organization_ids
    # A due schedule on a Tax Practice invoice or recipient (#976) is
    # cancelled unsent, with no invoice event, before the claim: claiming it
    # would fail validation and roll back every other due send. The database
    # refuses such a schedule, so this only stops one that predates the guard.
    InvoiceSendSchedule.due.where.not(invoice_id: Invoice.payroll_visible.select(:id))
                       .update_all(status: "cancelled", last_error: "Tax Practice invoices are never emailed on a schedule",
                                   updated_at: Time.current)
    ids = InvoiceSendSchedule.transaction do
      schedules = InvoiceSendSchedule.due.where.not(organization_id: blocked)
                                     .where(invoice_id: Invoice.payroll_visible.select(:id)).order(:send_at, :id).limit(100)
                                     .lock("FOR UPDATE SKIP LOCKED").to_a
      schedules.each { |schedule| schedule.update!(status: "queued") }
      schedules.map(&:id)
    end

    ids.each do |id|
      InvoiceSendJob.perform_later(id)
    rescue StandardError
      InvoiceSendSchedule.where(id: id, status: "queued").update_all(status: "pending", updated_at: Time.current)
      raise
    end
  end

  private

  def queued_send_job_exists?(schedule_id)
    SolidQueue::Job.where(class_name: "InvoiceSendJob", finished_at: nil)
                   .where.not(id: SolidQueue::FailedExecution.select(:job_id))
                   .where("arguments::jsonb -> 'arguments' @> ?::jsonb", [ schedule_id ].to_json)
                   .exists?
  end
end
