# frozen_string_literal: true

# Recovery sweep for client status emails (TaxReturns::StageNotice and
# DocumentRequestNotice) whose
# delivery job was lost: every waiting notice past its hold and retry time
# by more than GRACE gets a fresh TaxStageNoticeDeliveryJob. A notice is
# never sent twice: delivery re-reads it under a lock, and Resend's
# idempotency key covers a send whose outcome was lost.
class TaxStageNoticeSweepJob < ApplicationJob
  queue_as :default

  # Longer than draining a 2,000-return bulk move one email at a time (about
  # 20 minutes at the delivery job's throttle), so the sweep doesn't queue
  # duplicates of jobs that are only waiting their turn.
  GRACE = 45.minutes
  BATCH_SIZE = 200

  def perform(now: Time.current)
    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)

    cutoff = now - GRACE
    due = TenantScope.as_tax_system(reason: "Find client status emails whose delivery job was lost", actor: self.class.name,
      action: "tax_stage_notice_sweep", metadata: { due_before: cutoff.utc.iso8601, limit: BATCH_SIZE }) do
      TaxPracticeNotification.where(status: "pending").merge(client_emails)
        .where(deliver_after: ...cutoff)
        .where("next_attempt_at IS NULL OR next_attempt_at < ?", cutoff)
        .order(:deliver_after, :id).limit(BATCH_SIZE).pluck(:organization_id, :id)
    end
    due.each { |organization_id, id| TaxStageNoticeDeliveryJob.perform_later(organization_id, id) }
    due.size
  end

  private

  def client_emails
    [ TaxReturns::StageNotice, TaxReturns::DocumentRequestNotice, TaxReturns::BillDelivery ].map do |source|
      TaxPracticeNotification.where(kind: source::KIND).where("dedupe_key LIKE ?", "#{source::DEDUPE_PREFIX}%")
    end.reduce(:or)
  end
end
