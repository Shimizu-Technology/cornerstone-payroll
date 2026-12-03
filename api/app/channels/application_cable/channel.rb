# frozen_string_literal: true

module ApplicationCable
  class Channel < ActionCable::Channel::Base
    delegate :current_company, to: :connection

    private

    def session_fenced?(user_id)
      session_ref = connection.respond_to?(:current_session_ref_sha256) ? connection.current_session_ref_sha256 : nil
      return false if session_ref.blank?

      W4AssistedSigning.facilitator_session_digest_fenced?(user_id: user_id, session_ref_sha256: session_ref)
    end
  end
end
