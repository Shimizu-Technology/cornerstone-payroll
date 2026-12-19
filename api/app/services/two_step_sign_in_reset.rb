# frozen_string_literal: true

# Users > Reset two-step sign-in and Sign them out everywhere, for someone who
# lost their phone or backup codes. Authorization, the identity check, the
# actor's step-up and the check that the actor's own Clerk session is still
# live belong to the caller (Admin::UsersController).
#
# The admin first sees the person's live setup (.current_setup): text codes,
# authenticator app, backup codes, passkeys and open sessions, read from
# Clerk. A reset carries the setup_token of what they were shown: signed,
# good for SETUP_TOKEN_LIFETIME, and bound to the actor, the person, their
# organization, their Clerk login and the factor revision Clerk showed. It
# runs only while Clerk still shows exactly that revision. A reset is one shot: nothing
# looks up an earlier attempt to decide what to delete, so a second reset is
# a new, explicitly confirmed action against freshly read state. Signing out
# everywhere (the default inside a reset, or on its own) tries every active
# and pending session, carries on past one that fails, and is always safe to
# run again.
#
# Each action has an operation_id, chosen by the browser, that only ties its
# two append-only security events together: the intent, committed before the
# first Clerk change, and the outcome. Both are filed under the person's
# organization as read and validated under the first row lock. A refusal
# before the intent writes no event.
#
# One action per person at a time (a session advisory lock). Their
# organizations' rows and then the actor's and the person's rows are locked
# and re-read twice (organizations first, as OrganizationCompanyTransfer
# locks them): for the intent, and again right before the first Clerk
# change, which then runs under that lock. Each time the actor must still be
# an active admin allowed to do this, in an active organization, and the
# person the same Clerk login in the same organization. Right before the
# first Clerk change, Clerk must also say the actor's own session is still
# live.
class TwoStepSignInReset
  IDENTITY_CHECK_METHODS = {
    "phone_call_on_file" => "Phone call to a number already on file",
    "in_person" => "In person"
  }.freeze

  OPERATION_ID_PATTERN = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
  INTENT_ACTION = "users#two_step_reset_requested"
  OUTCOME_ACTION = "users#two_step_reset"
  SIGN_OUT_INTENT_ACTION = "users#sign_out_everywhere_requested"
  SIGN_OUT_OUTCOME_ACTION = "users#signed_out_everywhere"
  LOCK_NAMESPACE = 905_001
  LOCK_TIMEOUT = "5s"

  SECOND_FACTORS = %w[text_codes authenticator_app backup_codes].freeze
  CATEGORIES = (SECOND_FACTORS + %w[phone_numbers passkeys]).freeze
  # The Clerk IDs of phone numbers and passkeys.
  CLERK_ID_PATTERN = /\A[a-zA-Z0-9_-]+\z/
  SETUP_TOKEN_LIFETIME = 5.minutes
  SETUP_TOKEN_PURPOSE = "two_step_sign_in_reset_setup"

  # Nothing was changed in this attempt. setup: the person's live setup when
  # it changed since the admin was shown it.
  class Refused < StandardError
    attr_reader :code, :setup

    def initialize(code, setup: nil)
      @code = code
      @setup = setup
      super(code.to_s)
    end
  end

  # The intent couldn't be written, so nothing was changed.
  class IntentNotRecorded < StandardError; end

  # Clerk may have changed, but what happened couldn't be recorded.
  class MayHavePartlyRun < StandardError; end

  # factors: nil for Sign out everywhere alone.
  Result = Struct.new(:operation_id, :action, :outcome, :factors, :phone_numbers_removed, :passkeys_removed, :sign_out,
    keyword_init: true) do
    def completed? = outcome == :completed

    def as_json(*)
      { operation_id: operation_id, action: action.to_s, outcome: outcome.to_s, factors: factors,
        phone_numbers_removed: phone_numbers_removed, passkeys_removed: passkeys_removed, sign_out: sign_out }
    end
  end

  # Normalizes a staff-entered phone number to E.164 (defaulting 10-digit
  # NANP/Guam numbers to +1), or returns nil when invalid.
  def self.normalize_phone_number(raw)
    text = raw.to_s.strip
    return nil if text.empty?

    cleaned = text.gsub(/[\s().-]/, "")
    return nil unless /\A\+?\d+\z/.match?(cleaned)

    e164 = if cleaned.start_with?("+")
      cleaned
    elsif cleaned.length == 10
      "+1#{cleaned}"
    elsif cleaned.length == 11 && cleaned.start_with?("1")
      "+#{cleaned}"
    else
      nil
    end
    e164 if e164 && ClerkInvitationService::E164_PHONE_PATTERN.match?(e164)
  end

  # The actor may reset this person: an active platform or organization
  # admin, someone else, a person they manage (organization admins never
  # reach super admins or other firms), with a finished Clerk login.
  def self.resettable_by?(actor, user)
    return false unless actor&.active? && user && StaffRolePolicy.allowed?(actor, :reset_two_step_sign_in)
    return false if actor.id == user.id || user.awaiting_clerk_binding?

    actor.super_admin? || (user.organization_id == actor.organization_id && !user.super_admin?)
  end

  # What the actor is shown before acting, read from Clerk now:
  # { factors:, sessions:, setup_token:, read_at: }. setup_token is nil when
  # a category or the factor revision couldn't be read, and a reset then
  # can't run.
  def self.current_setup(user, actor:, clerk: ClerkInvitationService.new)
    raise Refused, :impersonated if Current.view_as_grant

    subject = clerk_subject!(user)
    describe(actor, user, subject, read_account!(clerk, subject), clerk.list_live_sessions(subject))
  end

  # What Clerk shows for each category: the sorted Clerk IDs (text-code
  # phones, all attached phone numbers, passkeys) or true/false, or nil when
  # the answer is missing or malformed. nil is unknown, never "not set up".
  #
  # keep_phone: a phone sign-in login's sign-in phone (kept_phone), never
  # listed for removal, since removing it would end the login rather than
  # its two-step sign-in (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md).
  def self.inventory(account, keep_phone: nil)
    {
      "text_codes" => listed_ids(account["phone_numbers"]) { |phone| boolean(phone["reserved_for_second_factor"]) },
      "phone_numbers" => listed_ids(account["phone_numbers"]) do |phone|
        reserved = boolean(phone["reserved_for_second_factor"])
        next nil if reserved.nil?

        # Kept even if it was (wrongly) reserved: disable_mfa un-reserves it.
        !(keep_phone && phone["phone_number"] == keep_phone)
      end,
      "authenticator_app" => boolean(account["totp_enabled"]),
      "backup_codes" => boolean(account["backup_code_enabled"]),
      "passkeys" => listed_ids(account["passkeys"]) { true }
    }
  end

  # Changes whenever Clerk changes the person's factors: their updated_at,
  # each factor flag, and the IDs and timestamps of their phone numbers and
  # passkeys. A replaced authenticator keeps totp_enabled true but moves
  # updated_at. nil when Clerk's answer lacks updated_at or either list.
  def self.factor_revision(account)
    return unless account["updated_at"].is_a?(Integer) && account["phone_numbers"].is_a?(Array) && account["passkeys"].is_a?(Array)

    entries = ->(list, keys) { list.map { |entry| entry.is_a?(Hash) ? entry.values_at(*keys) : entry }.sort_by(&:to_s) }
    Digest::SHA256.hexdigest(JSON.generate([
      account.values_at("updated_at", "two_factor_enabled", "totp_enabled", "backup_code_enabled", "primary_phone_number_id"),
      entries.call(account["phone_numbers"], %w[id reserved_for_second_factor default_second_factor created_at updated_at]),
      entries.call(account["passkeys"], %w[id created_at updated_at])
    ]))
  end

  # The sign-in phone of a login that signs in with a text code, or nil.
  def self.kept_phone(user)
    user.sign_in_phone_e164 if user.respond_to?(:phone_sign_in?) && user.phone_sign_in?
  end

  def self.describe(actor, user, subject, account, sessions)
    inventory = inventory(account, keep_phone: kept_phone(user))
    revision = factor_revision(account)
    {
      factors: CATEGORIES.index_with { |category| factor_state(inventory[category]) },
      sessions: if sessions[:error]
                  { state: "unknown", items: [] }
                else
                  { state: sessions[:complete] ? "known" : "partial", items: sessions[:sessions] }
                end,
      setup_token: (setup_token(actor, user, subject, revision) if revision && inventory.values.none?(&:nil?)),
      read_at: Time.current.iso8601
    }
  end

  # Signed with a key derived from secret_key_base, so the browser can only
  # hand back what Payroll gave this actor for this person in the last
  # SETUP_TOKEN_LIFETIME.
  def self.setup_token(actor, user, subject, revision)
    setup_verifier.generate(setup_claims(actor, user, subject, revision), expires_in: SETUP_TOKEN_LIFETIME,
      purpose: SETUP_TOKEN_PURPOSE)
  end

  # The token's claims, or nil when it's missing, tampered with or expired.
  def self.verified_setup_claims(token)
    setup_verifier.verified(token, purpose: SETUP_TOKEN_PURPOSE) if token.is_a?(String) && token.present?
  rescue ActiveSupport::MessageVerifier::InvalidSignature, JSON::ParserError, ArgumentError
    nil
  end

  def self.setup_claims(actor, user, subject, revision)
    { "actor_id" => actor.id, "user_id" => user.id, "organization_id" => user.organization_id, "subject" => subject,
      "revision" => revision }
  end

  def self.setup_verifier
    @setup_verifier ||= ActiveSupport::MessageVerifier.new(
      Rails.application.key_generator.generate_key("two_step_sign_in_reset/setup_token"), digest: "SHA256", serializer: JSON
    )
  end

  def self.factor_state(value)
    case value
    when nil then { state: "unknown" }
    when Array then { state: value.any? ? "set_up" : "not_set_up", count: value.size }
    else { state: value ? "set_up" : "not_set_up" }
    end
  end

  def self.present?(value) = value == true || (value.is_a?(Array) && value.any?)

  def self.boolean(value) = [ true, false ].include?(value) ? value : nil

  # The IDs of the entries the block picks, or nil unless every entry is a
  # hash with a well-formed ID and the block answers true or false for it.
  def self.listed_ids(entries)
    return unless entries.is_a?(Array)

    entries.each_with_object([]) do |entry, ids|
      return unless entry.is_a?(Hash) && entry["id"].is_a?(String) && CLERK_ID_PATTERN.match?(entry["id"])

      picked = yield(entry)
      return if picked.nil?

      ids << entry["id"] if picked
    end.sort
  end

  def self.clerk_subject!(user)
    subject = user.clerk_id.to_s
    raise Refused, :no_clerk_account if user.awaiting_clerk_binding? || !ClerkInvitationService::SUBJECT_PATTERN.match?(subject)

    subject
  end

  def self.read_account!(clerk, subject)
    raise Refused, :clerk_unavailable unless clerk.configured?

    lookup = clerk.lookup_user(subject)
    raise Refused, :clerk_unavailable if lookup.nil?
    raise Refused, :clerk_account_not_found if lookup[:missing]

    lookup.fetch(:user)
  end

  private_class_method :factor_state, :boolean, :listed_ids, :setup_verifier

  # action: :reset (with identity_check_method and setup_token) or :sign_out.
  # actor_session_id: the sid of the actor's token, checked with Clerk again
  # right before the first Clerk change.
  def initialize(actor:, user:, operation_id:, actor_session_id:, action: :reset, sign_out: true, identity_check_method: nil,
    setup_token: nil, clerk: ClerkInvitationService.new)
    @actor = actor
    @user = user
    @operation_id = operation_id
    @action = action
    @sign_out = action == :sign_out || sign_out
    @identity_check_method = identity_check_method
    @setup_token = setup_token
    @clerk = clerk
    @actor_subject = actor.clerk_id.to_s
    @actor_session_id = actor_session_id
  end

  def call
    # Sign in as files events under the client's company; this never runs there.
    raise Refused, :impersonated if Current.view_as_grant
    # A phone login's text code is its second step; it's replaced in person
    # instead (EmployeeLinks::ReplacePhoneLogin). Signing out stays allowed.
    raise Refused, :phone_login_use_replace if reset? && @user.phone_sign_in?

    @subject = self.class.clerk_subject!(@user)
    with_operation_lock do
      confirmed = confirmed_setup! if reset?
      intent = with_records_locked do |user|
        @organization_id = user.organization_id
        record_intent!(user, confirmed)
      end
      result = attempt!(intent, confirmed)
      record_outcome!(intent, result)
      result
    end
  end

  private

  def reset? = @action == :reset

  # The live setup, when it's still what the actor was shown: a valid token
  # Payroll gave this actor for this person, organization and Clerk login,
  # and the same factor revision.
  def confirmed_setup!
    account = self.class.read_account!(@clerk, @subject)
    live = self.class.inventory(account, keep_phone: self.class.kept_phone(@user))
    @revision = self.class.factor_revision(account)
    raise Refused, :setup_unreadable if @revision.nil? || live.values.any?(&:nil?)

    claims = self.class.verified_setup_claims(@setup_token)
    unless claims.is_a?(Hash) && claims.except("revision") == self.class.setup_claims(@actor, @user, @subject, nil).except("revision")
      raise Refused.new(:setup_stale, setup: fresh_setup(account))
    end
    raise Refused.new(:setup_changed, setup: fresh_setup(account)) unless claims["revision"] == @revision
    raise Refused, :nothing_enrolled if live.values.none? { |value| self.class.present?(value) } && !@sign_out

    @confirmed_organization_id = claims["organization_id"]
    live
  end

  def fresh_setup(account)
    self.class.describe(@actor, @user, @subject, account, @clerk.list_live_sessions(@subject))
  end

  def attempt!(intent, confirmed)
    changes = with_records_locked do |user|
      raise Refused, :changed unless user.organization_id == @organization_id

      change!(confirmed)
    end
    report(confirmed, changes)
  rescue Refused => e
    record_refusal(intent, e.code)
    raise
  rescue StandardError => e
    Rails.logger.error("[TwoStepSignInReset] #{@action} #{@operation_id} for user #{@user.id} stopped: #{e.class}")
    record_refusal(intent, :error)
    raise MayHavePartlyRun
  end

  # The Clerk changes, under the row locks. A reset first re-reads Clerk and
  # removes only what the admin confirmed: if anything or the factor
  # revision differs, nothing is changed. Then Clerk must say the actor's
  # own session is still live.
  def change!(confirmed)
    phone_numbers_removed = 0
    passkeys_removed = 0
    if reset?
      account = self.class.read_account!(@clerk, @subject)
      unless self.class.inventory(account, keep_phone: self.class.kept_phone(@user)) == confirmed && self.class.factor_revision(account) == @revision
        raise Refused.new(:setup_changed, setup: fresh_setup(account))
      end
    end
    actor_session_live!
    if reset?
      clear_second_factors!(confirmed) if SECOND_FACTORS.any? { |category| self.class.present?(confirmed[category]) }
      confirmed["phone_numbers"].each { |id| phone_numbers_removed += 1 if @clerk.delete_phone_number(id) == :deleted }
      confirmed["passkeys"].each { |id| passkeys_removed += 1 if @clerk.delete_passkey(@subject, id) == :deleted }
    end
    { phone_numbers_removed: phone_numbers_removed, passkeys_removed: passkeys_removed,
      sign_out: (@clerk.end_live_sessions(@subject) if @sign_out) }
  end

  # The actor's session may have ended while this request waited. Fails
  # closed when Clerk can't be asked.
  def actor_session_live!
    case @clerk.session_active_for?(@actor_session_id, @actor_subject)
    when true then nil
    when nil then raise Refused, :admin_session_unverified
    else raise Refused, :admin_session_ended
    end
  end

  # Clerk removes text codes, the authenticator app and backup codes in one call.
  def clear_second_factors!(confirmed)
    @clerk.disable_mfa(@subject)
    return unless confirmed["backup_codes"]

    # Clerk's MFA reset is expected to take the backup codes with it.
    left = @clerk.lookup_user(@subject)&.dig(:user)
    @clerk.delete_backup_codes(@subject) if left.is_a?(Hash) && left["backup_code_enabled"] == true
  end

  # The final read decides what is reported: removed, still_present,
  # not_set_up, or unknown when the read failed or the answer was malformed.
  def report(confirmed, changes)
    factors = if reset?
      final = @clerk.lookup_user(@subject)&.dig(:user)
      after = final.is_a?(Hash) ? self.class.inventory(final, keep_phone: self.class.kept_phone(@user)) : {}
      CATEGORIES.index_with { |category| factor_result(confirmed[category], after[category]) }
    end
    sign_out = sign_out_result(changes[:sign_out])
    done = (factors.nil? || factors.values.all? { |status| %w[removed not_set_up].include?(status) }) &&
      %w[signed_out kept].include?(sign_out[:status])
    Result.new(operation_id: @operation_id, action: @action, outcome: done ? :completed : :incomplete, factors: factors,
      phone_numbers_removed: changes[:phone_numbers_removed], passkeys_removed: changes[:passkeys_removed], sign_out: sign_out)
  end

  def factor_result(before, after)
    return "unknown" if after.nil?
    return "still_present" if self.class.present?(after)

    self.class.present?(before) ? "removed" : "not_set_up"
  end

  # signed_out (every session confirmed ended, or there were none), incomplete
  # (one is still live), unknown (Clerk couldn't confirm), failed (Clerk
  # couldn't list them, so none was tried), or kept.
  def sign_out_result(outcome)
    return { status: "kept", sessions: [] } unless @sign_out
    return { status: "failed", sessions: [] } unless outcome&.dig(:listed)

    sessions = outcome[:sessions]
    results = sessions.pluck(:result)
    status = if results.include?("still_live") then "incomplete"
    elsif results.include?("unknown") || !outcome[:complete] then "unknown"
    else "signed_out"
    end
    { status: status, sessions: sessions }
  end

  # The organizations' and then the actor's and the person's rows, locked
  # and re-read: the actor is still an active admin who may do this, in an
  # active organization, and the person is still the same Clerk login (and,
  # for a reset, in the organization the token was given for). Yields the
  # person's locked row.
  def with_records_locked
    User.transaction do
      User.connection.execute("SET LOCAL lock_timeout = #{User.connection.quote(LOCK_TIMEOUT)}")
      # Organizations before users, the order OrganizationCompanyTransfer
      # takes them in, so a transfer and a reset wait for each other instead
      # of deadlocking. A user who moved since this read is refused below.
      organization_ids = User.where(id: [ @actor.id, @user.id ]).pluck(:organization_id).compact.uniq
      statuses = OrganizationLock.lock_all!(organization_ids, mode: "FOR SHARE").to_h { |org| [ org.id, org.status ] }
      # FOR NO KEY UPDATE blocks role, status, organization and Clerk binding
      # changes, but not other requests' rows that merely reference these.
      rows = User.where(id: [ @actor.id, @user.id ]).order(:id).lock("FOR NO KEY UPDATE").index_by(&:id)
      actor = rows[@actor.id]
      user = rows[@user.id]
      unless actor && user && rows.values.all? { |row| row.organization_id.nil? || statuses.key?(row.organization_id) } &&
          actor_still_allowed?(actor, statuses) && self.class.resettable_by?(actor, user) &&
          actor.clerk_id.to_s == @actor_subject && user.clerk_id.to_s == @subject &&
          (!reset? || user.organization_id == @confirmed_organization_id)
        raise Refused, :changed
      end

      yield user
    end
  rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked
    raise Refused, :busy
  end

  def actor_still_allowed?(actor, statuses)
    actor.active? && StaffRolePolicy.allowed?(actor, :reset_two_step_sign_in) &&
      (actor.super_admin? || statuses[actor.organization_id] == "active")
  end

  def with_operation_lock
    connection = User.connection
    binds = [ LOCK_NAMESPACE, @user.id ].map.with_index do |value, index|
      ActiveRecord::Relation::QueryAttribute.new("lock_key_#{index}", value, ActiveRecord::Type::Integer.new)
    end
    locked = connection.exec_query("SELECT pg_try_advisory_lock($1, $2)", "TwoStepSignInReset lock", binds).rows.first.first
    raise Refused, :busy unless ActiveModel::Type::Boolean.new.cast(locked)

    begin
      yield
    ensure
      connection.exec_query("SELECT pg_advisory_unlock($1, $2)", "TwoStepSignInReset unlock", binds)
    end
  end

  def intent_action = reset? ? INTENT_ACTION : SIGN_OUT_INTENT_ACTION

  def outcome_action = reset? ? OUTCOME_ACTION : SIGN_OUT_OUTCOME_ACTION

  def record_intent!(user, confirmed)
    record!(intent_action, {
      actor_user_id: @actor.id,
      target_user_id: @user.id,
      target_organization_id: @organization_id,
      target_role: user.role,
      target_clerk_id: @subject,
      identity_verified: (true if reset?),
      identity_check_method: @identity_check_method,
      actor_session_check: "clerk_backend_api",
      sign_out_requested: @sign_out,
      confirmed_setup: confirmed,
      confirmed_factor_revision: @revision
    }.compact)
  rescue StandardError => e
    Rails.logger.error("[TwoStepSignInReset] Intent for #{@action} #{@operation_id} wasn't recorded for user #{@user.id}: #{e.class}")
    raise IntentNotRecorded
  end

  def record_outcome!(intent, result)
    record!(outcome_action, outcome_metadata(intent).merge(
      outcome: result.outcome.to_s,
      factors: result.factors,
      phone_numbers_removed: result.phone_numbers_removed,
      passkeys_removed: result.passkeys_removed,
      sessions: result.sign_out[:status],
      session_results: result.sign_out[:sessions].map { |session| session.slice(:id, :status, :result) }
    ).compact)
  rescue StandardError => e
    Rails.logger.error("[TwoStepSignInReset] Outcome of #{@action} #{@operation_id} wasn't recorded for user #{@user.id}: #{e.class}")
    raise MayHavePartlyRun
  end

  # Best effort: the attempt stopped before (refused) or during (error) its
  # Clerk changes, and the response says so either way.
  def record_refusal(intent, code)
    record!(outcome_action, outcome_metadata(intent).merge(outcome: code == :error ? "error" : "refused", refusal: code.to_s))
  rescue StandardError => e
    Rails.logger.error("[TwoStepSignInReset] Refusal of #{@action} #{@operation_id} wasn't recorded for user #{@user.id}: #{e.class}")
  end

  def outcome_metadata(intent)
    { intent_id: intent.id, target_user_id: @user.id, identity_check_method: @identity_check_method,
      sign_out_requested: @sign_out }.compact
  end

  # Always under the organization read and validated with the intent.
  def record!(action, metadata)
    AuditLog.record!(
      user: @actor,
      organization_id: @organization_id,
      company_id: nil,
      action: action,
      record_type: "users",
      record_id: @user.id,
      subject_name: @user.name.presence || @user.email,
      metadata: metadata.merge(operation_id: @operation_id),
      event_category: "security"
    )
  end
end
