# frozen_string_literal: true

class PayrollInvitation
  class BindingRefused < StandardError; end

  NONCE_LIFETIME = 30.days
  # A phone sign-up binds within this long of the last check that passed
  # (printed code, date of birth, SSN last 4): after that, holding the phone
  # alone (a SIM swap) can't finish someone's unfinished sign-up. Each retry
  # with the same phone and a passing check starts a new window.
  PHONE_NONCE_LIFETIME = 1.hour
  # A phone sign-up's Clerk user younger than this is never treated as
  # orphaned (remove_orphan_phone_user).
  ORPHAN_MIN_AGE = 15.minutes
  INVITATION_FIELDS = %w[email role organization_id company_id practice_company_id active clerk_id
    invitation_status clerk_invitation_id invite_nonce_digest invite_nonce_expires_at sign_in_phone_e164
    pending_clerk_user_id].freeze
  ADMIN_ROLES = %w[admin org_admin super_admin].freeze
  NONCE_PATTERN = /\A[0-9a-f]{64}\z/
  # Doesn't block a foreign-key check from a row that references the user
  # (see the lock order in EmployeeLinks).
  LOGIN_LOCK = "FOR NO KEY UPDATE"
  BIND_ATTEMPTS = 3
  PRIVILEGED_INVITATION_MESSAGE = "Only a super admin can invite, re-address or resend an Organization Admin or Super Admin."
  ACCEPTED_MESSAGE = "Clerk already accepted this invitation. Ask the recipient to sign in. If they still cannot sign in, an organization or platform admin can verify and bind their Clerk user ID."

  # Where a Payroll invitation lands: sign-in, naming the invited login in the
  # path (Clerk appends the ticket as a query), so the page can tell the
  # invitee's own session from a different account's. Only a hint for the
  # page: binding still checks the invitation's own metadata.
  def self.landing_url(user)
    frontend = ENV.fetch("FRONTEND_URL") { ENV.fetch("ALLOWED_ORIGINS", "http://localhost:5173").split(",").first.strip }
    "#{frontend.chomp('/')}/login/invite/#{user.id}"
  end

  def initialize(clerk: ClerkInvitationService.new)
    @clerk = clerk
  end

  # attributes: changes to the user (an employee sign-up's new email or
  # name) that are saved only together with the replacement invitation, after
  # Clerk confirmed the previous one closed. The block, if given, runs under
  # the user's lock just before that save; a false answer saves nothing and
  # revokes the new invitation.
  # A failure says what became of the login's previous invitation when it
  # matters to the caller: previous_invitation: :kept (still open, nothing
  # closed it) or :accepted (someone already accepted it).
  # actor: who sends it. An invitation for a privileged role needs a super
  # admin (StaffRolePolicy.privileged_role_write_allowed?), checked against
  # the locked row. The lock is held across that check, closing the previous
  # invitation and creating and saving the new one, so a concurrent role
  # change waits for this instead of landing between the check and Clerk.
  def send_invite(user, redirect_url:, actor: nil, ignore_existing: false, metadata: {}, attributes: {}, require_active: false, &commit)
    return { success: false, error: "Clerk API not configured", previous_invitation: :kept } unless @clerk.configured?

    invitation_id = email = nil
    saved = false
    # Drops unsaved changes, which with_lock refuses, as the caller's copy may hold.
    user.reload.with_lock(LOGIN_LOCK) do
      if user.tax_client?
        return { success: false, error: "Tax client portal accounts cannot use Payroll invitations", previous_invitation: :kept }
      end
      return invitation_changed.merge(previous_invitation: :kept) unless user.awaiting_clerk_binding?
      if require_active && !user.active?
        return { success: false, error: "Activate this account before sending an invitation.", previous_invitation: :kept }
      end

      snapshot = user.attributes.slice(*INVITATION_FIELDS)
      unless StaffRolePolicy.privileged_role_write_allowed?(actor, snapshot.fetch("role"))
        return { success: false, error: PRIVILEGED_INVITATION_MESSAGE, forbidden: :privileged_role, previous_invitation: :kept }
      end
      email = attributes.fetch(:email, snapshot.fetch("email"))
      # A demo login is invited only at an allow-listed address, checked before
      # any token or Clerk invitation exists and before an earlier one is closed.
      demo_company = DemoOutbound.demo_company_for(user)
      demo_organization = DemoOutbound.demo_organization_for(user)
      if (demo_company || demo_organization) && !DemoOutbound.permit?(company: demo_company, organization: demo_organization,
          email: email, channel: "payroll_invitation", user: user)
        return {
          success: false,
          error: DemoOutbound.refused_message(company: demo_company, organization: demo_organization),
          refused: :recipient_not_allowed
        }
      end
      if user.clerk_invitation_id.present?
        failure = close_previous_invitation(user.clerk_invitation_id)
        return failure if failure
      end

      nonce = SecureRandom.hex(32)
      result = DemoOutbound.scoped(demo_company, organization: demo_organization) do
        @clerk.create_invitation(
          email: email,
          redirect_url: redirect_url,
          public_metadata: metadata.merge(
            role: snapshot.fetch("role"),
            organization_id: snapshot.fetch("organization_id"),
            payroll_user_id: user.id,
            payroll_invite_nonce: nonce
          ),
          ignore_existing: ignore_existing
        )
      end
      return result unless result[:success]

      invitation_id = result.fetch(:invitation_id)
      # Other requests wait for the lock; this still catches a change made
      # inside this transaction while Clerk created the invitation.
      next invitation_changed unless user.reload.attributes.slice(*INVITATION_FIELDS) == snapshot
      next invitation_changed if commit && !commit.call(user)

      user.update!(attributes.merge(
        clerk_invitation_id: invitation_id,
        invite_nonce_digest: Digest::SHA256.hexdigest(nonce),
        invite_nonce_expires_at: NONCE_LIFETIME.from_now
      ))
      saved = true
      result
    end
  rescue ActiveRecord::RecordNotUnique
    { success: false, error: "That email address already has a login", conflict: :email_taken }
  rescue ActiveRecord::RecordInvalid
    { success: false, error: "Invitation could not be saved locally" }
  rescue ActiveRecord::RecordNotFound
    invitation_changed
  ensure
    revoke_best_effort(invitation_id, email: email) if invitation_id && !saved
  end

  # An employee phone sign-up (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md): instead of
  # an invitation, the Clerk user itself, with the phone, no email, and this
  # login's id and nonce in its public metadata. The person then signs in
  # with the password and a text code, which binds it (bind_from_metadata).
  #
  # Under the login's lock: a retry with the same phone and an unexpired
  # nonce keeps the Clerk user already made ({ success: true, existing: true });
  # a new phone first deletes the old one, which was never bound. The block,
  # if given, runs under the lock just before the save, as in send_invite.
  #
  # attach: the same person's earlier phone sign-up that closed unfinished
  # (inactive); the block re-checks and reattaches it under the locks, and it
  # turns active only together with its new Clerk user.
  # name: the employee's current name, for a reattached login.
  # password: the one the person chose, which goes to Clerk only. Payroll
  # never stores it.
  def start_phone_sign_up(user, phone:, password:, metadata: {}, attach: false, name: nil, &commit)
    return { success: false, error: "Clerk API not configured" } unless @clerk.configured?

    created_id = nil
    saved = false
    user.reload.with_lock(LOGIN_LOCK) do
      return invitation_changed unless user.portal_employee? && user.awaiting_clerk_binding? && (attach || user.active?)

      # A pending login that started as an email sign-up moves to the phone
      # only once Clerk confirms its invitation can't be accepted any more.
      if user.clerk_invitation_id.present?
        failure = close_previous_invitation(user.clerk_invitation_id)
        return failure if failure
      end

      previous_id = user.pending_clerk_user_id
      if previous_id.present?
        previous = @clerk.lookup_user(previous_id)
        return { success: false, error: "Could not check the earlier phone sign-up" } if previous.nil?

        previous = previous[:user]
        # The same phone again, after the check passed again: keep its Clerk
        # user, set the password just chosen (ending its other sessions) and
        # start a new binding window with a new nonce.
        if previous && !attach && user.email.blank? && user.sign_in_phone_e164 == phone
          # Clerk first, so the link's lock (taken by the block) is never
          # held across the call. A refused block leaves Clerk with a nonce
          # nobody saved, which only makes the person retry. Once someone
          # has signed in with it, the password stays theirs: only the
          # binding window is renewed.
          unless previous["last_sign_in_at"].present?
            password_set = @clerk.update_user_password(previous_id, password)
            return password_set unless password_set[:success]
          end

          nonce = SecureRandom.hex(32)
          unless @clerk.update_public_metadata(previous_id, payroll_invite_nonce: nonce)[:success]
            return { success: false, error: "Could not renew the phone sign-up" }
          end
          next invitation_changed if commit && !commit.call(user)

          user.update!(invite_nonce_digest: Digest::SHA256.hexdigest(nonce), invite_nonce_expires_at: PHONE_NONCE_LIFETIME.from_now)
          next { success: true, existing: true }
        end
        # Someone already signed in with it (they are finishing two-step
        # setup, say): like an accepted invitation, it finishes by signing
        # in or staff reset it; a retry never replaces it with another phone.
        return { success: false, error: ACCEPTED_MESSAGE, previous_invitation: :accepted } if previous&.dig("last_sign_in_at").present?
        if previous
          deleted = @clerk.delete_user(previous_id, email: nil)
          return { success: false, error: "Could not close the earlier phone sign-up" } unless deleted[:success]
        end
        # Gone from Clerk: nothing may point at it any more.
        user.update!(pending_clerk_user_id: nil)
      end

      snapshot = user.attributes.slice(*INVITATION_FIELDS)
      nonce = SecureRandom.hex(32)
      public_metadata = metadata.merge(role: snapshot.fetch("role"), organization_id: snapshot.fetch("organization_id"),
        payroll_user_id: user.id, payroll_invite_nonce: nonce, payroll_sign_in: "phone")
      result = @clerk.create_phone_user(phone_number: phone, password: password, public_metadata: public_metadata)
      if result[:conflict] == :phone_taken && remove_orphan_phone_user(phone)
        result = @clerk.create_phone_user(phone_number: phone, password: password, public_metadata: public_metadata)
      end
      return result unless result[:success]

      created_id = result.fetch(:user_id)
      # The text code to this phone is the second step after the password.
      unless @clerk.reserve_phone_for_second_factor(result[:phone_number_id])[:success]
        return { success: false, error: "Could not set up the text-code step" }
      end
      next invitation_changed unless user.reload.attributes.slice(*INVITATION_FIELDS) == snapshot
      next invitation_changed if commit && !commit.call(user)

      reopened = attach ? { active: true, deactivated_at: nil, name: name || user.name } : {}
      user.update!(email: nil, sign_in_phone_e164: phone, pending_clerk_user_id: created_id, clerk_invitation_id: nil,
        invite_nonce_digest: Digest::SHA256.hexdigest(nonce), invite_nonce_expires_at: PHONE_NONCE_LIFETIME.from_now, **reopened)
      saved = true
      result
    end
  rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
    { success: false, error: "That phone number already has a login", conflict: :phone_taken }
  rescue ActiveRecord::RecordNotFound
    invitation_changed
  ensure
    @clerk.delete_user(created_id, email: nil) if created_id && !saved
  end

  def bind_from_metadata(subject, request:, azp: nil, &mfa_check)
    clerk_user = @clerk.fetch_user(subject)
    metadata = clerk_user&.fetch("public_metadata", nil)
    return unless metadata.is_a?(Hash)

    id = metadata["payroll_user_id"]
    nonce = metadata["payroll_invite_nonce"]
    return unless id.is_a?(Integer) && id.between?(1, 2**63 - 1)
    return unless nonce.is_a?(String) && NONCE_PATTERN.match?(nonce)

    user = User.find_by(id: id)
    return unless user
    return if user.tax_client?

    return user if user.clerk_id == subject

    digest = Digest::SHA256.hexdigest(nonce)
    return unless nonce_matches?(user, digest)
    return unless user.payroll_access_allowed?

    phone = metadata["payroll_sign_in"] == "phone"
    # The MFA check and the phone rule under the lock below read these, not
    # Clerk again.
    if phone
      PhoneSecondFactor.remember(clerk_user)
      ClerkPhoneSignInGuard.safe?
    end
    if phone
      # Only the exact Clerk user Payroll made for this login's phone sign-up.
      return unless user.portal_employee? && user.pending_clerk_user_id.present? && user.pending_clerk_user_id == subject
    else
      invitation_id = user.clerk_invitation_id
      return unless @clerk.invitation_status(invitation_id) == "accepted"
    end

    binding = { subject: subject, digest: digest, invitation_id: invitation_id, metadata: metadata, phone: phone,
                identity: phone ? ClerkInvitationService.phone_summary(clerk_user) : ClerkInvitationService.email_summary(clerk_user),
                azp: azp, request: request }
    # The lock order is shared with every employee link path, so a deadlock
    # is only a backstop; the locked block re-checks everything on a retry.
    attempts = 0
    begin
      locked_bind(user, binding, &mfa_check)
    rescue ActiveRecord::Deadlocked
      attempts += 1
      retry if attempts < BIND_ATTEMPTS && retry_after_deadlock?
      nil
    end
  rescue ActiveRecord::RecordNotUnique
    # Only resume the exact same binding if it won the race.
    User.find_by(id: id, clerk_id: subject)
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound, BindingRefused
    # A refused binding answers like any other unbound account.
    nil
  end

  def self.recoverable_by?(user, actor)
    # Employee app logins bind only through their link (EmployeeLinks::Bind),
    # and tax_client logins bind only through Tax Client Portal invite redemption.
    user.awaiting_clerk_binding? && !user.platform_owner? && !user.portal_employee? && !user.tax_client? &&
      (actor.super_admin? || (actor.org_admin? && user.organization_id == actor.organization_id && ADMIN_ROLES.exclude?(user.role)))
  end

  def recovery_account(user, subject, actor:)
    ensure_recoverable!(user, actor)
    @clerk.recovery_account(subject) || raise(BindingRefused, "Clerk user ID could not be verified")
  end

  def recover!(user, subject, confirm_email:, actor:, request:)
    account = recovery_account(user, subject, actor: actor)
    unless confirm_email.is_a?(String) && account.fetch(:verified_emails).any? { |email| email.casecmp?(confirm_email.strip) }
      raise BindingRefused, "Confirm one of this Clerk account's verified email addresses"
    end

    refuse_demo_binding!(user, [ user.email, confirm_email, account[:primary_email] ], channel: "payroll_invitation_recovery")

    invitation_id = user.with_lock do
      ensure_recoverable!(user, actor)
      previous_id = user.clerk_invitation_id
      bind!(user, subject, actor: actor, request: request, source: "staff_recovery",
        clerk_primary_email: account.fetch(:primary_email))
      user.update!(clerk_invitation_id: nil) if previous_id.present?
      previous_id
    end
    revoke_best_effort(invitation_id) if invitation_id.present?
  rescue ActiveRecord::RecordNotUnique
    raise BindingRefused, "This Clerk user ID is already bound"
  end

  # Makes sure a Clerk invitation can't be accepted any more: :closed (it
  # expired, was revoked, is gone, or was revoked now), :accepted (someone
  # already created a Clerk account with it), or :unconfirmed (Clerk couldn't
  # be asked or refused). A pending invitation counts as closed only once
  # Clerk confirms its revocation, because acceptance can race this call.
  def close_invitation(invitation_id)
    case @clerk.invitation_status(invitation_id)
    when "accepted" then :accepted
    when "expired", "revoked", :not_found then :closed
    when "pending"
      result = @clerk.revoke_invitation(invitation_id)
      return :closed if result[:success]

      result[:error_code] == "invitation_already_accepted" ? :accepted : :unconfirmed
    else
      :unconfirmed
    end
  end

  private

  def locked_bind(user, binding)
    subject = binding.fetch(:subject)
    request = binding.fetch(:request)
    user.with_lock(LOGIN_LOCK) do
      next if user.tax_client?
      # A simultaneous request can complete this exact binding first.
      next user if user.clerk_id == subject
      if binding.fetch(:phone)
        next unless user.pending_clerk_user_id == subject && nonce_matches?(user, binding.fetch(:digest))
        next unless phone_identity?(user, binding.fetch(:identity))
      else
        next unless user.clerk_invitation_id == binding.fetch(:invitation_id) && nonce_matches?(user, binding.fetch(:digest))
      end
      next unless user.active? && (user.super_admin? || user.organization&.active?)
      next if user.practice_company_id? && !user.practice_portal_open?
      next if user.portal_employee? && !binding.fetch(:phone) && !invited_identity?(user, binding.fetch(:identity))
      unless binding.fetch(:phone)
        refuse_demo_binding!(user, [ user.email, verified_primary_email(binding.fetch(:identity)) ], channel: "payroll_invitation_bind")
      end

      # Check MFA against the locked invitation owner before binding or writing its audit.
      next if block_given? && !yield(user)

      # An employee app login binds only together with its still-open link,
      # in this one transaction (EmployeeLinks::Bind).
      bound = TenantScope.as_system(reason: "Bind authorized Clerk invitation") do
        link = EmployeeLinks::Bind.lock_link(user, binding.fetch(:metadata), azp: binding.fetch(:azp)) if user.portal_employee?
        next false if user.portal_employee? && !link

        if binding.fetch(:phone)
          bind!(user, subject, actor: user, request: request, source: "phone_sign_up",
            changes: { pending_clerk_user_id: nil, sign_in_phone_verified_at: Time.current })
        else
          bind!(user, subject, actor: user, request: request, source: "invitation_metadata")
        end
        EmployeeLinks::Bind.activate!(link, user, request: request, identity: binding.fetch(:identity)) if link
        true
      end
      user if bound
    end
  end

  # A demo login binds only when every address involved is allow-listed: the
  # login's own email and the Clerk account's verified primary email.
  def refuse_demo_binding!(user, emails, channel:)
    company = DemoOutbound.demo_company_for(user)
    organization = DemoOutbound.demo_organization_for(user)
    return unless company || organization

    allowed = emails.all? do |email|
      email.present? && DemoOutbound.permit?(company: company, organization: organization, email: email, channel: channel, user: user)
    end
    raise BindingRefused, DemoOutbound.refused_message(company: company, organization: organization) unless allowed
  end

  def verified_primary_email(identity)
    identity[:primary_email] if identity[:primary_verified]
  end

  # A deadlock rolled back the whole transaction, which is safe to run again
  # only when this method owns it (an /auth/me request does).
  def retry_after_deadlock?
    !ApplicationRecord.connection.transaction_open?
  end

  # An employee sign-up binds only the Clerk account made for its invited
  # address: the login's email must be that account's verified primary.
  def invited_identity?(user, identity)
    identity[:primary_verified] && EmployeeLinks.same_email?(identity[:primary_email], user.email)
  end

  # A phone sign-up binds only the Clerk user Payroll made for it, as it is:
  # this login's phone as its one verified phone, a password, and no email,
  # social, web3 or username login. Its second step is the MFA check's (the
  # block, MfaPolicy.verified_for?).
  def phone_identity?(user, identity)
    return false unless user.phone_sign_in? && identity.is_a?(Hash)
    return false unless identity[:verified_phones] == [ user.sign_in_phone_e164 ]

    identity[:password_enabled] == true && identity[:email_count].to_i.zero? && !identity[:other_logins]
  end

  # A Clerk user that holds this phone only because of a phone sign-up that
  # no longer exists: Payroll made it (its metadata says so), it has no email,
  # no Payroll login is bound to it, and the login it names no longer points
  # at it. Deleted so the phone can sign up again. Anything else keeps it.
  def remove_orphan_phone_user(phone)
    matches = @clerk.users_with_phone_number(phone)
    return false unless matches.is_a?(Array) && matches.size == 1

    clerk_user = matches.first
    metadata = clerk_user["public_metadata"]
    return false unless metadata.is_a?(Hash) && metadata["payroll_sign_in"] == "phone"
    # One made moments ago may belong to a sign-up that hasn't saved it yet.
    created = clerk_user["created_at"]
    return false unless created.is_a?(Integer) && Time.zone.at(created / 1000.0) < ORPHAN_MIN_AGE.ago
    return false if Array(clerk_user["email_addresses"]).any?
    return false if User.where(clerk_id: clerk_user["id"]).or(User.where(pending_clerk_user_id: clerk_user["id"])).exists?

    @clerk.delete_user(clerk_user["id"], email: nil)[:success] == true
  end

  def invitation_changed
    { success: false, error: "This account changed while preparing the invitation. Refresh and try again if it is still pending." }
  end

  def ensure_recoverable!(user, actor)
    return if self.class.recoverable_by?(user, actor)

    raise BindingRefused, "This account cannot be bound through invitation recovery"
  end

  def nonce_matches?(user, digest)
    user.awaiting_clerk_binding? && user.invite_nonce_expires_at && user.invite_nonce_expires_at > Time.current &&
      ActiveSupport::SecurityUtils.secure_compare(user.invite_nonce_digest.to_s, digest)
  end

  def revoke_best_effort(invitation_id, email: nil)
    result = email ? @clerk.revoke_invitation(invitation_id, email: email) : @clerk.revoke_invitation(invitation_id)
    return if result[:success]

    Rails.logger.warn("[PayrollInvitation] Could not revoke invitation #{invitation_id}: #{result[:error_code] || result[:status] || 'request failed'}")
  rescue StandardError => error
    Rails.logger.warn("[PayrollInvitation] Could not revoke invitation #{invitation_id}: #{error.class}")
  end

  def close_previous_invitation(invitation_id)
    case close_invitation(invitation_id)
    when :closed then nil
    when :accepted then { success: false, error: ACCEPTED_MESSAGE, previous_invitation: :accepted }
    else
      { success: false, error: "Could not confirm the previous invitation is closed. Its sign-in details were preserved. Try again or contact an administrator.",
        previous_invitation: :kept }
    end
  end

  # changes: further login columns saved with the binding (a phone sign-up's).
  def bind!(user, subject, actor:, request:, source:, changes: {}, **metadata)
    user.update!(clerk_id: subject, invitation_status: "accepted", invite_nonce_digest: nil, invite_nonce_expires_at: nil, **changes)
    AuditLog.record!(
      user: actor, organization_id: user.organization_id, company_id: user.company_id,
      action: "authentication#clerk_identity_bound", record_type: "users", record_id: user.id,
      subject_name: user.name, event_category: "security", metadata: metadata.merge(source: source, clerk_id: subject),
      ip_address: request.remote_ip, user_agent: request.user_agent, request_id: request.request_id
    )
  end
end
