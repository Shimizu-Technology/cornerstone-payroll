# frozen_string_literal: true

module ApplicationCable
  class Channel < ActionCable::Channel::Base
    delegate :current_company, to: :connection

    private

    def session_fenced?(user_id)
      session_ref = connection.respond_to?(:current_session_ref_sha256) ? connection.current_session_ref_sha256 : nil
      if session_ref.present?
        return W4AssistedSigning.facilitator_session_digest_fenced?(user_id: user_id, session_ref_sha256: session_ref)
      end

      established_at = connection.respond_to?(:connected_at) ? connection.connected_at : nil
      return false if established_at.blank?

      W4AssistedSigning.facilitator_fenced_since?(user_id: user_id, since: established_at)
    end
  end
end
