# frozen_string_literal: true

# Closes the invite links a cancelled W-4 batch still owes
# (OnboardingForms::CancelRevocation). The recurring sweep runs it with no
# argument. It takes ids only, and its logs and errors name no person and no
# address.
class OnboardingFormCancelRevocationJob < ApplicationJob
  self.rls_mode = :system
  self.log_arguments = false

  queue_as :default

  def perform(send_id = nil)
    return OnboardingForms::CancelRevocation.attempt!(send_id) if send_id

    OnboardingForms::CancelRevocation.retry_due!
  end
end
