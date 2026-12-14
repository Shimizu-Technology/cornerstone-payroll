# frozen_string_literal: true

# Replays a "next pay period not ready" email whose delivery failed or timed
# out, with the exact payload and idempotency key of the first attempt, while
# Resend still keeps that key (PayrollReminderService::REPLAY_WINDOW).
class PayrollReminderReplayJob < ApplicationJob
  self.rls_mode = :system

  queue_as :default

  def perform(log_id)
    PayrollReminderService.replay_pay_period_not_ready!(log_id)
  end
end
