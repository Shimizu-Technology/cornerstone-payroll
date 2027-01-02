# frozen_string_literal: true

class Current < ActiveSupport::CurrentAttributes
  attribute :real_user, :view_as_grant
  # The "Practice as" session this request was signed in by (PracticePassSignIn).
  # Current.user is then the practice person, signed in as themselves.
  attribute :practice_session
  attribute :user, :actor, :organization_id, :company_id, :request_id, :ip_address, :user_agent, :domain_audit_recorded, :company_features_cache, default: nil
  attribute :w2_duplicate_paycheck_cache
  # Clerk users already read in this request, by Clerk user id
  # (PhoneSecondFactor), so a sign-up's binding and its MFA denial don't ask
  # Clerk again, least of all under a row lock.
  attribute :clerk_user_snapshots
  # ClerkPhoneSignInGuard's answer for this request, so a later call under a
  # row lock never reaches Clerk.
  attribute :clerk_phone_sign_in_safe
  # True when this request's Clerk token carries an `act` claim (Sign in as).
  # Set once at authentication so a policy deep in a service (ClientManagerPolicy)
  # can refuse an impersonated session without the controller passing it down.
  attribute :clerk_impersonated, :clerk_sign_in_as
  # AuditChanges: what this request has saved so far, for its activity log
  # entries. Set by AuditRequestContext, only on a request that can change
  # something. Isolated actors and jobs start without one.
  attribute :audit_changes
  # The firm of each client this request has written an activity log entry for
  # (AuditLog.firm_of), so a batch doesn't ask once per entry.
  attribute :client_firms
  # In a background job, who started it and from where (AuditRequestOrigin).
  attribute :audit_origin
  # True inside a background job, so an entry with no address isn't mistaken
  # for one an operator wrote from a command line.
  attribute :background_job

  # A client is moving to another firm, or its move was undone.
  def self.forget_client_firms = self.client_firms = nil

  def self.impersonated_session?
    view_as_grant.present? || clerk_impersonated == true
  end

  def self.prevent_view_as_side_effects!
    raise ActiveRecord::ReadOnlyError, "Side effects are unavailable during a view-only support session" if view_as_grant
  end

  # The one company a View as or practice request may answer for, whatever its
  # headers say or the person is given while it runs. nil for everyone else.
  def self.pinned_company_id = (view_as_grant || practice_session)&.company_id

  # At the end of a controller action. A rescue_from handler runs after this and
  # may write the entry for what failed, so where the request came from and what
  # it saved stay until AuditRequestContext puts them back.
  def self.finish_action
    kept = attributes.slice(:request_id, :ip_address, :user_agent, :audit_changes, :practice_session)
    reset
    kept.each { |name, value| public_send("#{name}=", value) }
  end

  # Inline jobs and invoked tasks can share a thread with their caller. Restore
  # that caller's context on exit, including when work raises.
  def self.with_isolated_actor(actor, &block)
    # Background work stays marked as such, as whose click started it, and as practice.
    set(attributes.transform_values { nil }.merge(actor: actor, background_job: background_job, audit_origin: audit_origin,
      practice_session: practice_session), &block)
  end
end
