# frozen_string_literal: true

# Sends the incident owner's notice that a Form W-9 was quarantined
# (W9Notifications::QuarantinedNotice), retrying a failure once. The recurring
# sweep (this job with no argument) owns the later attempts. Its only argument
# is the review id; its errors name no person and no address.
class SendW9QuarantinedNoticeJob < ApplicationJob
  self.rls_mode = :system
  self.log_arguments = false

  queue_as :default
  retry_on W9Notifications::QuarantinedNotice::DeliveryError, wait: :polynomially_longer,
    attempts: W9Notifications::QuarantinedNotice::JOB_ATTEMPTS do |_job, error|
    Rails.logger.warn("[SendW9QuarantinedNoticeJob] #{error.message}; left for the sweep")
  end

  def perform(review_id = nil)
    return W9Notifications::QuarantinedNotice.deliver_pending!(review_id) if review_id

    W9Notifications::QuarantinedNotice.retry_due!
  end
end
