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
    serializer = ClientPortalThreadSerializer.new(current_user: nil, broadcast: true)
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
      transmit(visible_message(message, user))
    else
      revoke_subscription
    end
  rescue ActiveRecord::RecordNotFound
    revoke_subscription
  end

  # The stream carries one payload for the whole company. A client recipient
  # gets only the files ClientDocumentAccess shows them, checked at delivery.
  def visible_message(message, user)
    return message if user.staff_member? || message["thread"].blank?

    thread = message["thread"].deep_dup
    messages = [ thread["latest_message"], *thread["messages"] ].compact
    ids = messages.flat_map { |item| [ item["document"], *item["documents"] ] }.compact.pluck("id").uniq
    return message if ids.empty?

    visible = visible_document_ids(ids, user)
    messages.each do |item|
      item["documents"] = Array(item["documents"]).select { |document| visible.include?(document["id"]) }
      item["document"] = item["documents"].first
    end
    message.merge("thread" => thread)
  end

  def visible_document_ids(ids, user)
    read = lambda do
      ClientDocumentAccess.new(company: current_company, user: user).scope(ClientDocument.where(id: ids)).pluck(:id).to_set
    end
    return read.call if TenantScope.current&.mode == "system"

    TenantScope.with_company(current_company.id, &read)
  end

  def revoke_subscription
    stop_all_streams
    connection.close(reason: "Payroll access revoked", reconnect: false)
  end
end
