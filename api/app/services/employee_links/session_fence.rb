# frozen_string_literal: true

module EmployeeLinks
  # Compatibility shim preserving the portal_employee-scoped session fence
  # contract (M4-2, D12) while delegating deactivation cutoff and Clerk session
  # lookup to SharedIdentity::SessionFence. Dual-role time_supervisor (#874) and
  # tax_only (p2.12) logins are fenced on the employee app, PhoneClock, and
  # TimeOnly too, so a pre-deactivation session never works there after
  # reactivation.
  module SessionFence
    SESSION_SKEW_ALLOWANCE = SharedIdentity::SessionFence::SESSION_SKEW_ALLOWANCE
    CACHE_PREFIX = SharedIdentity::SessionFence::CACHE_PREFIX
    FAILED_PREFIX = SharedIdentity::SessionFence::FAILED_PREFIX
    CACHE_TTL = SharedIdentity::SessionFence::CACHE_TTL
    NEGATIVE_CACHE_TTL = SharedIdentity::SessionFence::NEGATIVE_CACHE_TTL
    SIGN_IN_AGAIN = SharedIdentity::SessionFence::SIGN_IN_AGAIN
    Evaluation = SharedIdentity::SessionFence::Evaluation

    module_function

    def evaluate(user, payload, clerk: nil)
      sid = payload["sid"] if payload.is_a?(Hash) && payload["sid"].is_a?(String) && payload["sid"].present?
      unless fenced_role?(user) && user.deactivated_at
        return Evaluation.new(
          fenced: false,
          user_id: user&.id,
          deactivated_at: user&.deactivated_at,
          session_created_at: nil,
          session_id: sid
        )
      end

      SharedIdentity::SessionFence.evaluate(user, payload, clerk: clerk)
    end

    def fenced?(user, payload, clerk: nil)
      evaluate(user, payload, clerk: clerk).fenced
    end

    def fenced_for_locked_user?(user, verified_session:)
      return false unless fenced_role?(user) && user.deactivated_at

      SharedIdentity::SessionFence.fenced_for_locked_user?(user, verified_session: verified_session)
    end

    def fenced_role?(user)
      user.present? && (user.portal_employee? || user.time_supervisor? || user.website_editor? || user.tax_only?)
    end

    def cutoff(closed_at)
      SharedIdentity::SessionFence.cutoff(closed_at)
    end

    def session_created_at(payload, clerk: nil)
      SharedIdentity::SessionFence.session_created_at(payload, clerk: clerk)
    end
  end
end
