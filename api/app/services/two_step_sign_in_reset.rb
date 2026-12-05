# frozen_string_literal: true

# Removes a person's two-step sign-in in Clerk after they lose their phone or
# backup codes (Users > Reset two-step sign-in): text codes, the authenticator
# app, backup codes and passkeys, and, when asked, every active or pending
# session. They set two-step sign-in up again at their next sign-in.
# Authorization, the identity check, the actor's step-up and the check that
# the actor's own session is still live belong to the caller
# (Admin::UsersController#reset_two_step).
#
# Each reset is one operation, named by an operation_id the browser chooses.
# Before the first change in Clerk, the attempt's intent is written as an
# append-only security event (INTENT_ACTION: actor, target, target
# organization, identity-check method, sign-out choice, and the factors
# found); afterwards its outcome is (OUTCOME_ACTION). Both are filed under the
# person's organization and share the operation_id. No intent, no change.
#
# A retry with the same operation_id finishes what earlier attempts left:
# sign-out included, and only the factors the first attempt found. A factor
# that wasn't there then, or that an earlier attempt already confirmed
# removed, was set up again since and is left alone, as are text codes, the
# authenticator app and backup codes whenever an earlier attempt's outcome
# was never recorded (Clerk removes those three together, so an unknown
# earlier result could hide a fresh setup). A new reset clears everything.
#
# One reset per person at a time (a session advisory lock). The Clerk changes
# run with the actor's and the person's rows locked, after re-reading both,
# so a role change, deactivation or new Clerk binding can't land mid-reset.
# The final read-back decides what is reported.
class TwoStepSignInReset
  IDENTITY_CHECK_METHODS = {
    "phone_call_on_file" => "Phone call to a number already on file",
    "in_person" => "In person"
  }.freeze

  OPERATION_ID_PATTERN = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
  INTENT_ACTION = "users#two_step_reset_requested"
  OUTCOME_ACTION = "users#two_step_reset"
  RETRY_WINDOW = 24.hours
  LOCK_NAMESPACE = 905_001
  LOCK_TIMEOUT = "5s"

  SECOND_FACTORS = %w[text_codes authenticator_app backup_codes].freeze
  CATEGORIES = (SECOND_FACTORS + %w[passkeys]).freeze
  # A category is done once it's gone, was never there, or was set up again
  # after the reset started.
  FINISHED = %w[removed not_set_up set_up_again].freeze
  # The categories Clerk lists by ID, and where inventory keeps the IDs.
  ID_KEYS = { "text_codes" => "text_code_phone_ids", "passkeys" => "passkey_ids" }.freeze

  # Nothing was changed in this attempt.
  class Refused < StandardError
    attr_reader :code

    def initialize(code)
      @code = code
      super(code.to_s)
    end
  end

  # The intent couldn't be written, so nothing was changed.
  class IntentNotRecorded < StandardError; end

  # Clerk may have changed, but what happened couldn't be recorded.
  class MayHavePartlyRun < StandardError; end

  Result = Struct.new(:operation_id, :outcome, :factors, :sessions, :passkeys_removed, :sessions_revoked, :resumed,
    :next_step, keyword_init: true) do
    def completed? = outcome == :completed

    def as_json(*)
      { operation_id: operation_id, outcome: outcome.to_s, factors: factors, sessions: sessions,
        passkeys_removed: passkeys_removed, sessions_revoked: sessions_revoked, resumed: resumed, next_step: next_step }
    end
  end

  # The actor may reset this person: an active platform or organization
  # admin, someone else, a person they manage (organization admins never
  # reach super admins or other firms), with a finished Clerk login.
  def self.resettable_by?(actor, user)
    return false unless actor&.active? && user && StaffRolePolicy.allowed?(actor, :reset_two_step_sign_in)
    return false if actor.id == user.id || user.awaiting_clerk_binding?

    actor.super_admin? || (user.organization_id == actor.organization_id && !user.super_admin?)
  end

  def initialize(actor:, user:, operation_id:, identity_check_method:, sign_out:, clerk: ClerkInvitationService.new)
    @actor = actor
    @user = user
    @operation_id = operation_id
    @identity_check_method = identity_check_method
    @sign_out = sign_out
    @clerk = clerk
    @subject = user.clerk_id.to_s
    @actor_subject = actor.clerk_id.to_s
    @organization_id = user.organization_id
  end

  def call
    # Sign in as files events under the client's company; this never runs there.
    raise Refused, :impersonated if Current.view_as_grant
    raise Refused, :no_clerk_account if @user.awaiting_clerk_binding? || !ClerkInvitationService::SUBJECT_PATTERN.match?(@subject)

    with_operation_lock do
      intents, outcomes = operation_events
      original = intents.first
      if original
        check_retry!(original)
        @sign_out = original.metadata["sign_out_requested"] == true
        found = original.metadata.fetch("found")
      else
        found = first_inventory!
      end

      @attempt = intents.size + 1
      # An attempt that stopped with an error left no result either.
      known = outcomes.reject { |outcome| outcome.metadata["outcome"] == "error" }
      unrecorded = intents.any? { |earlier| known.none? { |outcome| outcome.metadata["intent_id"] == earlier.id } }
      intent = record_intent!(found: original ? nil : found, resumed: original.present?)
      result = attempt!(intent, found, outcomes, unrecorded: unrecorded, resumed: original.present?)
      record_outcome!(intent, result)
      result
    end
  end

  private

  def attempt!(intent, found, outcomes, unrecorded:, resumed:)
    with_records_locked { reset!(found, outcomes, unrecorded: unrecorded, resumed: resumed) }
  rescue Refused => e
    record_refusal(intent, e.code)
    raise
  rescue StandardError => e
    Rails.logger.error("[TwoStepSignInReset] Reset #{@operation_id} for user #{@user.id} stopped: #{e.class}")
    record_refusal(intent, :error)
    raise MayHavePartlyRun
  end

  def reset!(found, outcomes, unrecorded:, resumed:)
    confirmed = outcomes.flat_map { |o| (o.metadata["factors"] || {}).select { |_, status| status == "removed" }.keys }.uniq
    lookup = @clerk.lookup_user(@subject)
    raise Refused, :clerk_account_not_found if lookup&.dig(:missing)

    passkeys_removed = 0
    if (account = lookup&.dig(:user))
      now = inventory(account)
      clear_second_factors!(found) if clear_second_factors?(now, found, confirmed, unrecorded)
      (now["passkey_ids"] & found["passkey_ids"]).each { |id| passkeys_removed += 1 if @clerk.delete_passkey(@subject, id) }
    end
    sessions, revoked = sign_out!(outcomes.any? { |o| o.metadata["sessions"] == "signed_out" })

    final = @clerk.lookup_user(@subject)&.dig(:user)
    final &&= inventory(final)
    factors = CATEGORIES.index_with { |category| status(final, found, category, confirmed, unrecorded) }
    done = factors.values.all? { |value| FINISHED.include?(value) } && %w[signed_out kept].include?(sessions)
    Result.new(operation_id: @operation_id, outcome: done ? :completed : :incomplete, factors: factors, sessions: sessions,
      passkeys_removed: passkeys_removed, sessions_revoked: revoked, resumed: resumed,
      next_step: (next_step(factors, unrecorded) unless done))
  end

  # Clerk removes text codes, the authenticator app and backup codes in one
  # call, so it's made only when everything there now is what the first
  # attempt found and no earlier attempt removed it already.
  def clear_second_factors?(now, found, confirmed, unrecorded)
    present = SECOND_FACTORS.select { |category| present?(now, category) }
    return false if present.empty? || unrecorded

    present.none? { |category| confirmed.include?(category) || set_up_since?(now, found, category) }
  end

  def clear_second_factors!(found)
    @clerk.disable_mfa(@subject)
    return unless found["backup_codes"]

    # Clerk's MFA reset is expected to take the backup codes with it.
    left = @clerk.lookup_user(@subject)&.dig(:user)
    @clerk.delete_backup_codes(@subject) if left&.dig("backup_code_enabled") == true
  end

  def sign_out!(already_signed_out)
    return [ "kept", 0 ] unless @sign_out
    return [ "signed_out", 0 ] if already_signed_out

    outcome = @clerk.revoke_user_sessions(@subject, statuses: ClerkInvitationService::LIVE_SESSION_STATUSES)
    [ outcome[:success] ? "signed_out" : "failed", outcome[:revoked].to_i ]
  end

  # removed, still_present, set_up_again, not_set_up, or unverified when the
  # read-back failed.
  def status(final, found, category, confirmed, unrecorded)
    return "unverified" unless final

    if (key = ID_KEYS[category])
      # A phone turned back on for text codes keeps its Clerk ID.
      return confirmed.include?(category) ? "set_up_again" : "still_present" if (final[key] & found[key]).any?
      return "set_up_again" if final[key].any?

      return found[key].any? ? "removed" : "not_set_up"
    end

    if final[category]
      found[category] && !confirmed.include?(category) ? "still_present" : "set_up_again"
    else
      found[category] ? "removed" : "not_set_up"
    end
  end

  def next_step(factors, unrecorded)
    blocked = SECOND_FACTORS.any? { |category| factors[category] == "still_present" } &&
      (unrecorded || SECOND_FACTORS.any? { |category| factors[category] == "set_up_again" })
    blocked ? "new_reset" : "retry"
  end

  def present?(inventory, category)
    key = ID_KEYS[category]
    key ? inventory[key].any? : inventory[category] == true
  end

  def set_up_since?(now, found, category)
    key = ID_KEYS[category]
    key ? (now[key] - found[key]).any? : now[category] && !found[category]
  end

  # What the person has set up, by Clerk ID where Clerk gives one.
  def inventory(account)
    {
      "text_code_phone_ids" => ids(account["phone_numbers"]) { |phone| phone["reserved_for_second_factor"] == true },
      "authenticator_app" => account["totp_enabled"] == true,
      "backup_codes" => account["backup_code_enabled"] == true,
      "passkey_ids" => ids(account["passkeys"]) { true }
    }
  end

  def ids(entries)
    Array(entries).filter_map { |entry| entry["id"] if entry.is_a?(Hash) && entry["id"].is_a?(String) && yield(entry) }
  end

  def first_inventory!
    raise Refused, :clerk_unavailable unless @clerk.configured?

    lookup = @clerk.lookup_user(@subject)
    raise Refused, :clerk_unavailable if lookup.nil?
    raise Refused, :clerk_account_not_found if lookup[:missing]

    found = inventory(lookup.fetch(:user))
    raise Refused, :nothing_enrolled if CATEGORIES.none? { |category| present?(found, category) } && !@sign_out

    found
  end

  def check_retry!(original)
    metadata = original.metadata
    unless metadata["actor_user_id"] == @actor.id && metadata["target_user_id"] == @user.id &&
        metadata["target_clerk_id"] == @subject && metadata["found"].is_a?(Hash)
      raise Refused, :operation_mismatch
    end
    raise Refused, :operation_expired if original.created_at < RETRY_WINDOW.ago
  end

  # This operation's earlier intents and outcomes, oldest first.
  def operation_events
    events = AuditLog.where(organization_id: @organization_id, record_type: "users", record_id: @user.id,
      action: [ INTENT_ACTION, OUTCOME_ACTION ]).where("metadata ->> 'operation_id' = ?", @operation_id).order(:id).to_a
    events.partition { |event| event.action == INTENT_ACTION }
  end

  # The actor's and the person's rows, locked and re-read: the actor is still
  # an active admin who may reset this person, and the person is still the
  # same Clerk login in the same organization.
  def with_records_locked
    User.transaction do
      User.connection.execute("SET LOCAL lock_timeout = #{User.connection.quote(LOCK_TIMEOUT)}")
      rows = User.where(id: [ @actor.id, @user.id ]).order(:id).lock.index_by(&:id)
      actor = rows[@actor.id]
      user = rows[@user.id]
      unless actor && user && self.class.resettable_by?(actor, user) && actor.clerk_id.to_s == @actor_subject &&
          user.clerk_id.to_s == @subject && user.organization_id == @organization_id
        raise Refused, :changed
      end

      yield
    end
  rescue ActiveRecord::LockWaitTimeout
    raise Refused, :busy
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

  def record_intent!(found:, resumed:)
    record!(INTENT_ACTION, {
      attempt: @attempt,
      resumed: resumed,
      actor_user_id: @actor.id,
      target_user_id: @user.id,
      target_organization_id: @organization_id,
      target_role: @user.role,
      target_clerk_id: @subject,
      identity_verified: true,
      identity_check_method: @identity_check_method,
      actor_session_check: "clerk_backend_api",
      sign_out_requested: @sign_out,
      found: found
    }.compact)
  rescue StandardError => e
    Rails.logger.error("[TwoStepSignInReset] Intent for reset #{@operation_id} wasn't recorded for user #{@user.id}: #{e.class}")
    raise IntentNotRecorded
  end

  def record_outcome!(intent, result)
    record!(OUTCOME_ACTION, outcome_metadata(intent).merge(
      outcome: result.outcome.to_s,
      factors: result.factors,
      sessions: result.sessions,
      sessions_revoked_count: result.sessions_revoked,
      passkeys_removed: result.passkeys_removed,
      resumed: result.resumed
    ))
  rescue StandardError => e
    Rails.logger.error("[TwoStepSignInReset] Outcome of reset #{@operation_id} wasn't recorded for user #{@user.id}: #{e.class}")
    raise MayHavePartlyRun
  end

  # Best effort: the attempt stopped before (refused) or during (error) its
  # Clerk changes, and the response says so either way.
  def record_refusal(intent, code)
    record!(OUTCOME_ACTION, outcome_metadata(intent).merge(outcome: code == :error ? "error" : "refused", refusal: code.to_s))
  rescue StandardError => e
    Rails.logger.error("[TwoStepSignInReset] Refusal of reset #{@operation_id} wasn't recorded for user #{@user.id}: #{e.class}")
  end

  def outcome_metadata(intent)
    { intent_id: intent.id, attempt: @attempt, target_user_id: @user.id,
      identity_check_method: @identity_check_method, sign_out_requested: @sign_out }
  end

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
