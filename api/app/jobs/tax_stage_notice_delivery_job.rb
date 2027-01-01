# frozen_string_literal: true

# Sends one client status email once its hold has passed
# (TaxReturns::StageNoticeDelivery). Only one runs at a time, and each waits
# THROTTLE after a send, so a bulk stage move stays under Resend's rate
# limit (2 requests a second by default, shared with the app's other mail).
# A failed send re-enqueues itself with the notice's backoff;
# TaxStageNoticeSweepJob picks up any notice whose job was lost.
class TaxStageNoticeDeliveryJob < ApplicationJob
  queue_as :default

  THROTTLE = 0.6
  class_attribute :throttle_seconds, default: THROTTLE

  limits_concurrency to: 1, key: ->(*) { "tax-stage-notice-delivery" }, duration: 5.minutes

  def perform(organization_id, notice_id)
    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)

    outcome = TaxReturns::StageNoticeDelivery.run!(organization_id: organization_id, notice_id: notice_id)
    PayrollTelemetry.log(:info, "tax_stage_notice_delivery", organization_id: organization_id,
      tax_practice_notification_id: notice_id, outcome: outcome)
    # A failed send (a 429 included) waits too, so the provider gets room.
    sleep(throttle_seconds) if %i[sent failed retry].include?(outcome) && throttle_seconds.positive?
    reschedule(organization_id, notice_id) if %i[retry waiting].include?(outcome)
    outcome
  end

  private

  def reschedule(organization_id, notice_id)
    due = TenantScope.as_tax_system(reason: "Schedule a client status email retry", actor: self.class.name,
      organization_id: organization_id, action: "tax_stage_notice_reschedule",
      metadata: { tax_practice_notification_id: notice_id }) do
      notice = TaxPracticeNotification.for_organization(organization_id).find_by(id: notice_id, status: "pending")
      [ notice&.deliver_after, notice&.next_attempt_at ].compact.max
    end
    self.class.set(wait_until: [ due, 1.second.from_now ].max).perform_later(organization_id, notice_id) if due
  end
end
