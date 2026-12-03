# frozen_string_literal: true

class ClientPortalThreadChannel < ApplicationCable::Channel
  def subscribed
    return reject unless current_user&.payroll_access_allowed?
    return reject unless current_user.can_access_company?(current_company.id)
    return reject if session_fenced?(current_user.id)

    stream_for current_company, coder: ActiveSupport::JSON do |message|
      transmit_if_authorized(message)
    end
  end

  def self.broadcast_thread(thread, event:)
    # The delivery caller may already hold a system scope for a batch.
    return broadcast_in_scope(thread, event: event) if TenantScope.current&.mode == "system"

    TenantScope.with_company(thread.company_id) { broadcast_in_scope(thread, event: event) }
  end

  def self.broadcast_in_scope(thread, event:)
    serializer = ClientPortalThreadSerializer.new(current_user: nil)
    payload = serializer.thread(thread, include_messages: true)
    payload.delete(:unread)

    broadcast_to(
      thread.company,
      {
        event: event,
        thread: payload
      }
    )
  end

  private_class_method :broadcast_in_scope

  private

  # Revocation jobs normally close existing sockets immediately. Rechecking at
  # the final delivery boundary prevents a stale socket from receiving payroll
  # data even if both the queue and Cable adapter are temporarily unavailable.
  def transmit_if_authorized(message)
    # Reloading the connection's user retains its memoized company access.
    user = User.find(current_user.id)
    if user.payroll_access_allowed? && user.can_access_company?(current_company.id) && !session_fenced?(user.id)
      transmit(message)
    else
      revoke_subscription
    end
  rescue ActiveRecord::RecordNotFound
    revoke_subscription
  end

  def revoke_subscription
    stop_all_streams
    connection.close(reason: "Payroll access revoked", reconnect: false)
  end
end
