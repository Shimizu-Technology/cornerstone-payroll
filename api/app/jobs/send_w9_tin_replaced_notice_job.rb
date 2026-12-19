# frozen_string_literal: true

# Sends the notice that an applied Form W-9 replaced a contractor's taxpayer
# ID (W9Notifications::TinReplacedNotice), retrying a transport failure once
# with the same idempotency key. The recurring sweep (this job with no
# argument) owns the rest of the attempt budget, so a longer outage is
# retried every RETRY_AFTER instead of being used up in minutes. Its only
# argument is the review id; its errors never name the contractor or the
# address.
class SendW9TinReplacedNoticeJob < ApplicationJob
  self.rls_mode = :system
  self.log_arguments = false

  queue_as :default
  retry_on W9Notifications::TinReplacedNotice::DeliveryError, wait: :polynomially_longer,
    attempts: W9Notifications::TinReplacedNotice::JOB_ATTEMPTS do |_job, error|
    # Each failure is recorded; the sweep tries again after RETRY_AFTER.
    Rails.logger.warn("[SendW9TinReplacedNoticeJob] #{error.message}; left for the sweep")
  end

  def perform(review_id = nil)
    return W9Notifications::TinReplacedNotice.deliver_pending!(review_id) if review_id

    W9Notifications::TinReplacedNotice.retry_due!
  end
end
