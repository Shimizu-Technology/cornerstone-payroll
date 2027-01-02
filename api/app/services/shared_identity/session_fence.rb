# frozen_string_literal: true

module SharedIdentity
  # Generalized deactivation session fence for any Payroll User identity
  # (staff, client, employee-app, tax_only, or tax_client). Sessions created at
  # or before users.deactivated_at + SESSION_SKEW_ALLOWANCE remain refused even
  # if the user is later reactivated, on ClerkAuthenticatable, Tax Practice,
  # and Tax Client Portal verification.
  module SessionFence
    SESSION_SKEW_ALLOWANCE = 5.minutes
    # Retain the employee_links/... cache key prefix for cache continuity across deploys.
    CACHE_PREFIX = "employee_links/session_created_at/v1"
    FAILED_PREFIX = "employee_links/session_created_at_failed/v1"
    # Longer than any Clerk session lives; the value never changes.
    CACHE_TTL = 90.days
    NEGATIVE_CACHE_TTL = 30.seconds
    SIGN_IN_AGAIN = { error: "Sign in again to continue", code: "session_predates_reactivation" }.freeze
    Evaluation = Data.define(:fenced, :user_id, :deactivated_at, :session_created_at, :session_id)

    module_function

    def enforced_for?(user)
      return false unless user.present?

      user.portal_employee? || user.tax_only? || user.tax_client? || user.time_supervisor? || user.website_editor? || user.demo_client?
    end

    def evaluate(user, payload, clerk: nil)
      sid = payload["sid"] if payload.is_a?(Hash) && payload["sid"].is_a?(String) && payload["sid"].present?
      unless user&.deactivated_at
        return Evaluation.new(
          fenced: false,
          user_id: user&.id,
          deactivated_at: nil,
          session_created_at: nil,
          session_id: sid
        )
      end

      created_at = session_created_at(payload, clerk: clerk)
      fenced = created_at.nil? || created_at <= cutoff(user.deactivated_at)
      Evaluation.new(
        fenced: fenced,
        user_id: user.id,
        deactivated_at: user.deactivated_at,
        session_created_at: created_at,
        session_id: sid
      )
    end

    def fenced?(user, payload, clerk: nil)
      evaluate(user, payload, clerk: clerk).fenced
    end

    def fenced_for_locked_user?(user, verified_session:)
      return false unless user&.deactivated_at
      return true unless verified_session.is_a?(Evaluation) && !verified_session.fenced && verified_session.user_id == user.id
      return true if verified_session.deactivated_at != user.deactivated_at

      created_at = verified_session.session_created_at
      created_at.nil? || created_at <= cutoff(user.deactivated_at)
    end

    def cutoff(closed_at)
      closed_at + SESSION_SKEW_ALLOWANCE
    end

    def session_created_at(payload, clerk: nil)
      return unless payload.is_a?(Hash)

      # A practice session isn't Clerk's to ask about. It began when it was
      # started, so closing the person's login still ends it.
      practice = Current.practice_session
      return practice.created_at if practice && payload["sid"] == practice.session_ref

      sid = payload["sid"]
      subject = payload["sub"]
      return unless sid.is_a?(String) && ClerkInvitationService::SESSION_PATTERN.match?(sid) && subject.is_a?(String)

      key = "#{CACHE_PREFIX}/#{sid}"
      cached = Rails.cache.read(key)
      millis = cached["created_at"] if cached.is_a?(Hash) && cached["user_id"] == subject
      return Time.zone.at(Rational(millis, 1000)) if millis

      failed_key = "#{FAILED_PREFIX}/#{sid}/#{Digest::SHA256.hexdigest(subject)}"
      return if Rails.cache.read(failed_key)

      millis = fetch_created_at(sid, subject, key, clerk || ClerkInvitationService.new)
      return Time.zone.at(Rational(millis, 1000)) if millis

      remember_failure(failed_key)
      nil
    end

    def fetch_created_at(sid, subject, key, clerk)
      session = clerk.fetch_session(sid)
      return unless session.is_a?(Hash) && session["id"] == sid && session["user_id"] == subject
      return unless session["created_at"].is_a?(Integer) && session["created_at"].positive?

      Rails.cache.write(key, { "user_id" => subject, "created_at" => session["created_at"] }, expires_in: CACHE_TTL)
      session["created_at"]
    rescue StandardError => error
      Rails.logger.warn("[SharedIdentity::SessionFence] Could not read session #{sid}: #{error.class}")
      nil
    end

    def remember_failure(failed_key)
      Rails.cache.write(failed_key, true, expires_in: NEGATIVE_CACHE_TTL)
    rescue StandardError => error
      Rails.logger.warn("[SharedIdentity::SessionFence] Could not cache a failed session lookup: #{error.class}")
    end
    private_class_method :fetch_created_at, :remember_failure
  end
end
