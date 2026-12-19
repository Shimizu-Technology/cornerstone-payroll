# frozen_string_literal: true

# Sends the notice that an applied Form W-9 replaced a contractor's taxpayer
# ID (W9Notifications::TinReplacedNotice), retrying transport failures with
# the same idempotency key. With no argument it is the recurring sweep for
# notices whose job was lost or is due a retry. Its only argument is the
# review id; its errors never name the contractor or the address.
class SendW9TinReplacedNoticeJob < ApplicationJob
  self.rls_mode = :system
  self.log_arguments = false

  queue_as :default
  retry_on W9Notifications::TinReplacedNotice::DeliveryError, wait: :polynomially_longer,
    attempts: W9Notifications::TinReplacedNotice::MAX_ATTEMPTS

  def perform(review_id = nil)
    return W9Notifications::TinReplacedNotice.deliver_pending!(review_id) if review_id

    W9Notifications::TinReplacedNotice.retry_due!
  end
end
