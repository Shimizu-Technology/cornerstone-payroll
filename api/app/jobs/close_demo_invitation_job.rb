# frozen_string_literal: true

# Closes the open Clerk invitation of a pending demo login whose address left
# the demo's list (Settings → Demo access), so it can't be accepted if the
# address is listed again later. Retried until Clerk confirms. Once the
# invitation is confirmed closed, the login's invitation and sign-in nonce
# are cleared; a later invite starts fresh.
class CloseDemoInvitationJob < ApplicationJob
  class NotConfirmed < StandardError; end

  self.rls_mode = :exempt_tables_only

  queue_as :default

  retry_on NotConfirmed, StandardError, wait: :polynomially_longer, attempts: 10 do |job, error|
    Rails.logger.error("[CloseDemoInvitationJob] GAVE UP closing the Clerk invitation for user #{job.arguments.first}: #{error.class}")
  end

  def perform(user_id)
    user = User.find_by(id: user_id)
    return unless user&.awaiting_clerk_binding? && user.clerk_invitation_id.present?
    # Listed again before this ran: the invitation is wanted after all.
    return if user.payroll_access_allowed?

    invitation_id = user.clerk_invitation_id
    case PayrollInvitation.new.close_invitation(invitation_id)
    when :closed
      user.with_lock do
        next unless user.clerk_invitation_id == invitation_id

        user.update_columns(clerk_invitation_id: nil, invite_nonce_digest: nil, invite_nonce_expires_at: nil)
      end
    when :accepted
      # A Clerk account exists, but binding it refuses an unlisted demo
      # address (PayrollInvitation#refuse_demo_binding!), and the session
      # fence refuses its earlier sessions.
      Rails.logger.info("[CloseDemoInvitationJob] invitation already accepted for user #{user.id}")
    else
      raise NotConfirmed, "Clerk did not confirm the invitation closed"
    end
  end
end
