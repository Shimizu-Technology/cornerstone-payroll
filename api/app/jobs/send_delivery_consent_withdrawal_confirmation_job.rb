# frozen_string_literal: true

# Sends the written confirmation of an electronic-delivery consent
# withdrawal (DeliveryConsents::WithdrawalConfirmation), retrying transport
# failures with the same idempotency key. With no argument it is the
# recurring sweep for confirmations whose job was lost or is due a retry.
# Its only argument is the consent id, and its errors never name the address.
class SendDeliveryConsentWithdrawalConfirmationJob < ApplicationJob
  self.rls_mode = :system
  self.log_arguments = false

  queue_as :default
  retry_on DeliveryConsents::WithdrawalConfirmation::DeliveryError, wait: :polynomially_longer,
    attempts: DeliveryConsents::WithdrawalConfirmation::MAX_ATTEMPTS

  def perform(consent_id = nil)
    return DeliveryConsents::WithdrawalConfirmation.deliver_pending!(consent_id) if consent_id

    DeliveryConsents::WithdrawalConfirmation.retry_unsent!
  end
end
