# frozen_string_literal: true

class ClerkInvitationService
  BASE_URL = "https://api.clerk.com/v1"
  INVITATION_LOOKUP_OFFSET_LIMIT = 100
  SUBJECT_PATTERN = /\Auser_[a-zA-Z0-9_-]+\z/
  E164_PHONE_PATTERN = /\A\+\d{7,15}\z/
  DEADLINE_KEY = :clerk_pass_deadline

  # The most one Clerk call may take from connecting to its last byte, and
  # the most body it may send. Within a pass deadline the call gets only the
  # time left before it, if that is less.
  REQUEST_BUDGET = 30.seconds
  MAX_RESPONSE_BYTES = 5.megabytes
  SOCKET_TIMEOUT = 5

  # A pass ran out of time: raised instead of starting a Clerk call after
  # the deadline set by within_deadline, or when a call in flight runs into
  # it. Deliberately not one of the network errors the calls below rescue,
  # so it ends the whole pass.
  class DeadlineReached < StandardError; end
  # One Clerk call used up its own budget (REQUEST_BUDGET) or sent more
  # than MAX_RESPONSE_BYTES. Both are request failures the calls below
  # rescue and fail closed on.
  class RequestBudgetExceeded < Timeout::Error; end
  class ResponseTooLarge < IOError; end

  REQUEST_ERRORS = [ Timeout::Error, SystemCallError, SocketError, EOFError, ResponseTooLarge,
                     OpenSSL::SSL::SSLError, JSON::ParserError ].freeze

  # Runs the block with a deadline for this thread's Clerk calls (the
  # earlier one, when nested): a call that would start after it raises
  # DeadlineReached instead, and a call in flight is cut off at it (see
  # request_json), so a pass never runs past its deadline.
  def self.within_deadline(deadline)
    previous = Thread.current[DEADLINE_KEY]
    Thread.current[DEADLINE_KEY] = [ previous, deadline ].compact.min
    yield
  ensure
    Thread.current[DEADLINE_KEY] = previous
  end

  def initialize
    @secret_key = ENV["CLERK_SECRET_KEY"]
  end

  def configured?
    @secret_key.present?
  end

  def create_invitation(email:, redirect_url: nil, public_metadata: {}, ignore_existing: false)
    scope = DemoOutbound.scope_company
    organization_scope = DemoOutbound.scope_organization
    if (scope || organization_scope) &&
        !DemoOutbound.permit?(company: scope, organization: organization_scope, email: email, channel: "clerk_invitation")
      return {
        success: false,
        error: DemoOutbound.refused_message(company: scope, organization: organization_scope),
        refused: :recipient_not_allowed
      }
    end
    StagingOutboundPolicy.clerk_target!(email: email)
    raise "CLERK_SECRET_KEY not configured" unless configured?

    body = {
      email_address: email,
      notify: false,
      ignore_existing: ignore_existing
    }
    body[:redirect_url] = redirect_url if redirect_url.present?
    body[:public_metadata] = public_metadata if public_metadata.present?

    Rails.logger.info("[ClerkInvitation] Creating invitation for #{LogRedaction.email(email)}")

    response = post_json("/invitations", body)

    if response.is_a?(Net::HTTPSuccess)
      parsed = parse_body(response)
      return { success: false, error: "Clerk did not return an invitation ID" } if parsed["id"].blank?

      Rails.logger.info("[ClerkInvitation] Created for #{LogRedaction.email(email)}: id=#{parsed['id']} status=#{parsed['status']}")
      { success: true, invitation_id: parsed["id"], status: parsed["status"], url: parsed["url"] }
    else
      error_message = extract_error_message(response)
      nonce = public_metadata[:payroll_invite_nonce]
      error_message = error_message.gsub(nonce, "[FILTERED]") if nonce.present?
      error_code = extract_error_code(response)
      # Clerk's text can repeat the address, so the log keeps only its code.
      Rails.logger.error("[ClerkInvitation] Failed for #{LogRedaction.email(email)}: status=#{response.code} code=#{error_code || 'none'}")
      { success: false, error: error_message, status_code: response.code.to_i, error_code: error_code }
    end
  rescue *REQUEST_ERRORS => e
    Rails.logger.error("[ClerkInvitation] Clerk request failed: #{e.class}")
    { success: false, error: "Could not reach Clerk API" }
  end

  # An employee phone sign-up's Clerk user (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md):
  # made through the Backend API, which an invite-only instance allows, with
  # only the phone and the password the person chose. Clerk doesn't accept the
  # phone at sign-in (ClerkPhoneSignInGuard), which is also what lets it be
  # reserved for the second step (reserve_phone_for_second_factor): Payroll
  # starts every sign-in (EmployeeLinks::PhoneSignIn) and Clerk finishes it
  # with a text code. skip_user_requirement: the instance requires an email of
  # everyone else, and this person has none.
  #
  # Returns { success:, user_id:, phone_number_id: } or a failure; conflict:
  # :phone_taken when another Clerk user already holds the number, and
  # password_rejected: true (with Clerk's message) for a password Clerk won't take.
  PASSWORD_ERROR = /\Aform_password_/

  def create_phone_user(phone_number:, password:, public_metadata:)
    return { success: false, error: "Invalid phone number" } unless E164_PHONE_PATTERN.match?(phone_number.to_s)
    return { success: false, password_rejected: true, error: "Choose a password." } unless password.is_a?(String) && password.present?

    # Staging Clerk mutations go only to named testers, who are email addresses.
    StagingOutboundPolicy.clerk_target!(email: nil, id: nil)
    raise "CLERK_SECRET_KEY not configured" unless configured?

    response = post_json("/users", { phone_number: [ phone_number ], password: password, public_metadata: public_metadata,
      skip_user_requirement: true })
    if response.is_a?(Net::HTTPSuccess)
      body = parse_body(response)
      id = body["id"]
      phone = Array(body["phone_numbers"]).find { |entry| entry.is_a?(Hash) && entry["phone_number"] == phone_number }
      return { success: false, error: "Clerk did not return a user ID" } unless valid_subject?(id)

      Rails.logger.info("[ClerkInvitation] Created phone sign-up user #{id} for phone ending #{phone_number[-4..]}")
      return { success: true, user_id: id, phone_number_id: phone&.dig("id") }
    end

    clerk_failure(response, "Phone sign-up user", phone_number)
  rescue *REQUEST_ERRORS => e
    Rails.logger.error("[ClerkInvitation] Clerk request failed: #{e.class}")
    { success: false, error: "Could not reach Clerk API" }
  end

  # Makes a phone the user's text-code second step. Clerk then asks for a
  # code to it after the password at every sign-in. Returns { success: }.
  def reserve_phone_for_second_factor(phone_number_id)
    return { success: false, error: "Invalid phone number ID" } unless phone_number_id.is_a?(String) && CLERK_PHONE_ID.match?(phone_number_id)

    StagingOutboundPolicy.clerk_target!(email: nil, id: nil)
    return { success: false, error: "CLERK_SECRET_KEY not configured" } unless configured?

    response = request_json("/phone_numbers/#{phone_number_id}", Net::HTTP::Patch, { reserved_for_second_factor: true })
    body = parse_body(response) if response.is_a?(Net::HTTPSuccess)
    { success: body.is_a?(Hash) && body["reserved_for_second_factor"] == true }
  rescue *REQUEST_ERRORS => e
    { success: false, error: e.class.name }
  end

  # Sets a phone sign-up's password again (a retry before it binds) and
  # ends the user's other sessions. Returns { success: } or a failure with
  # password_rejected: true.
  def update_user_password(subject, password)
    return { success: false, error: "Invalid Clerk user ID" } unless valid_subject?(subject)
    return { success: false, password_rejected: true, error: "Choose a password." } unless password.is_a?(String) && password.present?

    StagingOutboundPolicy.clerk_target!(email: nil, id: nil)
    return { success: false, error: "CLERK_SECRET_KEY not configured" } unless configured?

    response = request_json("/users/#{subject}", Net::HTTP::Patch, { password: password, sign_out_of_other_sessions: true })
    return { success: true } if response.is_a?(Net::HTTPSuccess)

    clerk_failure(response, "Phone sign-up password", nil)
  rescue *REQUEST_ERRORS => e
    { success: false, error: e.class.name }
  end

  CLERK_PHONE_ID = /\Aidn_[a-zA-Z0-9]+\z/

  # Whether this is the user's password: :verified, :wrong (also for a user
  # Clerk doesn't have), or nil when Clerk couldn't say. Clerk neither counts
  # nor limits these, so the caller must (EmployeeLinks::PhoneSignInAttempts).
  def verify_password(subject, password)
    return unless valid_subject?(subject) && configured?
    return :wrong unless password.is_a?(String) && password.present?

    StagingOutboundPolicy.clerk_target!(email: nil, id: nil)
    response = post_json("/users/#{subject}/verify_password", { password: password })
    return parse_body(response)["verified"] == true ? :verified : :wrong if response.is_a?(Net::HTTPSuccess)

    :wrong if [ 400, 404, 422 ].include?(response.code.to_i)
  rescue *REQUEST_ERRORS => e
    Rails.logger.warn("[ClerkInvitation] Clerk password check failed: #{e.class}")
    nil
  end

  SIGN_IN_TICKET_SECONDS = 60

  # A single-use, short-lived ticket that starts this user's Clerk sign-in.
  # It stands for the first step only: Clerk still asks for the second.
  def create_sign_in_ticket(subject)
    return unless valid_subject?(subject) && configured?

    StagingOutboundPolicy.clerk_target!(email: nil, id: nil)
    response = post_json("/sign_in_tokens", { user_id: subject, expires_in_seconds: SIGN_IN_TICKET_SECONDS })
    parse_body(response)["token"].presence if response.is_a?(Net::HTTPSuccess)
  rescue *REQUEST_ERRORS => e
    Rails.logger.warn("[ClerkInvitation] Clerk sign-in ticket failed: #{e.class}")
    nil
  end

  # Merges into a Clerk user's public metadata (a phone sign-up's new nonce).
  # Only the backend can write it. Returns { success: }.
  def update_public_metadata(subject, public_metadata)
    return { success: false, error: "Invalid Clerk user ID" } unless valid_subject?(subject)

    StagingOutboundPolicy.clerk_target!(email: nil, id: nil)
    return { success: false, error: "CLERK_SECRET_KEY not configured" } unless configured?

    response = request_json("/users/#{subject}/metadata", Net::HTTP::Patch, { public_metadata: public_metadata })
    response.is_a?(Net::HTTPSuccess) ? { success: true } : { success: false, status: response.code.to_i }
  rescue *REQUEST_ERRORS => e
    { success: false, error: e.class.name }
  end

  # What a Clerk user can sign in with, for a phone sign-in login: its
  # verified phone numbers (and which are reserved for two-step sign-in),
  # whether it has any email, password, social, web3 or username login, or an
  # authenticator app.
  def self.phone_summary(user)
    return {} unless user.is_a?(Hash)

    phones = Array(user["phone_numbers"]).select { |entry| entry.is_a?(Hash) && entry["phone_number"].is_a?(String) }
    {
      verified_phones: phones.select { |entry| entry.dig("verification", "status") == "verified" }.map { |entry| entry["phone_number"] },
      sign_in_phones: phones.select { |entry| entry.dig("verification", "status") == "verified" && entry["reserved_for_second_factor"] != true }
        .map { |entry| entry["phone_number"] },
      # Phones Clerk sends second-step text codes to.
      second_factor_phones: phones.select { |entry| entry.dig("verification", "status") == "verified" && entry["reserved_for_second_factor"] == true }
        .map { |entry| entry["phone_number"] },
      email_count: Array(user["email_addresses"]).size,
      other_logins: Array(user["external_accounts"]).any? || Array(user["web3_wallets"]).any? ||
        Array(user["enterprise_accounts"]).any? || user["username"].present?,
      password_enabled: user["password_enabled"] == true,
      totp_enabled: user["totp_enabled"] == true
    }
  end

  def fetch_user(subject)
    return unless subject.is_a?(String) && SUBJECT_PATTERN.match?(subject)

    data = get_json("/users/#{subject}")
    data if data.is_a?(Hash) && data["id"] == subject
  end

  def recovery_account(subject)
    user = fetch_user(subject)
    return unless user

    { id: subject, name: user.values_at("first_name", "last_name").compact_blank.join(" ").presence }
      .merge(self.class.email_summary(user).slice(:verified_emails, :primary_email))
  end

  # A Clerk user's addresses: the primary one, the verified ones, and how
  # each verified one was verified (Clerk's strategy, e.g. "email_code" or
  # "ticket"), keyed by the lowercased address.
  def self.email_summary(user)
    entries = Array(user.is_a?(Hash) ? user["email_addresses"] : nil).select do |entry|
      entry.is_a?(Hash) && entry["email_address"].is_a?(String) && entry["email_address"].present?
    end
    primary_id = user["primary_email_address_id"] if user.is_a?(Hash)
    primary = entries.find { |entry| entry["id"] == primary_id } if primary_id.present?
    verified = entries.select { |entry| entry.dig("verification", "status") == "verified" }
    {
      primary_email: primary&.fetch("email_address"),
      primary_verified: primary.present? && primary.dig("verification", "status") == "verified",
      verified_emails: verified.map { |entry| entry["email_address"] },
      verification_strategies: verified.to_h { |entry| [ entry["email_address"].downcase, entry.dig("verification", "strategy").to_s ] }
    }
  end

  SESSION_PATTERN = /\Asess_[a-zA-Z0-9_-]+\z/
  SESSION_PAGE_LIMIT = 100
  # 20 pages of 100. A user with more active sessions than that is listed and
  # revoked a page cap at a time: the pass reports failure, so the caller
  # retries until a pass finds nothing left.
  SESSION_PAGE_CAP = 20

  # Sessions that can still be used or finished: active ones, and pending
  # ones (signed in, with a task such as setting up two-step sign-in left).
  # Listed pending first: a session that finishes its task between the two
  # listings moves to active and is still caught by the second.
  LIVE_SESSION_STATUSES = %w[pending active].freeze

  # Ends a user's active Clerk sessions (D12): every one, or with
  # created_before only those Clerk reports as created at or before that time
  # (a session without a creation time is ended too).
  #
  # Every page of the user's active sessions is listed before any is revoked.
  # A session that already ended (or is gone, 404) counts as revoked. Success
  # means one full pass: the whole list was read, every targeted session was
  # revoked, and a fresh listing finds none of them still active. Returns
  # { success:, revoked: } and never raises for a Clerk or network failure.
  #
  # email: in staging, the named tester address this user was made for (an
  # unbound sign-up has no tester binding yet).
  def revoke_user_sessions(subject, created_before: nil, email: nil)
    return { success: false, error: "Invalid Clerk user ID" } unless valid_subject?(subject)

    staging_target!(subject, email)
    return { success: false, error: "CLERK_SECRET_KEY not configured" } unless configured?

    cutoff = created_before && (created_before.to_f * 1000).floor
    listing = live_sessions(subject, %w[active])
    return { success: false, error: listing[:error] } if listing[:error]

    revoked = 0
    targeted(listing[:sessions], cutoff).each do |session|
      return { success: false, error: "Clerk refused a session revocation", revoked: revoked } unless end_session(session["id"])

      revoked += 1
    end
    return { success: false, error: "Too many Clerk sessions for one pass", revoked: revoked } unless listing[:complete]

    # The confirming pass must see every page too, or a targeted session
    # past the cap could still be active.
    recheck = live_sessions(subject, %w[active])
    return { success: false, error: recheck[:error], revoked: revoked } if recheck[:error]
    return { success: false, error: "Too many Clerk sessions to confirm in one pass", revoked: revoked } unless recheck[:complete]
    return { success: false, error: "Sessions were still active after revocation", revoked: revoked } if
      targeted(recheck[:sessions], cutoff).any?

    { success: true, revoked: revoked }
  rescue *REQUEST_ERRORS => e
    { success: false, error: e.class.name }
  end

  # A user's active and pending sessions, for showing an admin before they act:
  # { sessions: [{ id:, status:, last_active_at: }], complete: } or { error: }.
  def list_live_sessions(subject)
    return { error: "Invalid Clerk user ID" } unless valid_subject?(subject)
    return { error: "CLERK_SECRET_KEY not configured" } unless configured?

    listing = live_sessions(subject, LIVE_SESSION_STATUSES)
    return listing if listing[:error]

    { sessions: listing[:sessions].map { |session| session_summary(session) }, complete: listing[:complete] }
  rescue *REQUEST_ERRORS => e
    { error: e.class.name }
  end

  # Signs a user out everywhere (Users > Sign them out everywhere): tries to
  # end every active and pending session, carrying on past any that fails,
  # then lists them again. Each listed session, and any that appeared since,
  # gets a result: "still_live" (in the fresh listing), "ended", or
  # "unknown". A session Clerk revoked is "ended" once it's gone from the
  # fresh listing. One whose revoke failed is read by its ID instead, since
  # a listing can miss it: "ended" only when Clerk shows it ended, "unknown"
  # when it can't be read. Safe to run again.
  # { listed: false, error: } when the sessions couldn't be listed at all;
  # otherwise { listed: true, sessions:, complete: } where complete means
  # both listings read every page.
  def end_live_sessions(subject)
    return { listed: false, error: "Invalid Clerk user ID" } unless valid_subject?(subject)
    return { listed: false, error: "CLERK_SECRET_KEY not configured" } unless configured?

    listing = live_sessions(subject, LIVE_SESSION_STATUSES)
    return { listed: false, error: listing[:error] } if listing[:error]

    failed = listing[:sessions].reject { |session| end_session_quietly(session["id"]) }.pluck("id")
    recheck = begin
      live_sessions(subject, LIVE_SESSION_STATUSES)
    rescue *REQUEST_ERRORS => e
      { error: e.class.name }
    end
    live = recheck[:error] ? nil : recheck[:sessions].index_by { |session| session["id"] }
    results = listing[:sessions].map do |session|
      result = if live&.key?(session["id"]) then "still_live"
      elsif failed.include?(session["id"]) then confirmed_session_result(session["id"])
      elsif live.nil? then "unknown"
      else "ended"
      end
      session_summary(session).merge(result: result)
    end
    added = live ? live.except(*listing[:sessions].pluck("id")).values : []
    results.concat(added.map { |session| session_summary(session).merge(result: "still_live") })
    { listed: true, sessions: results, complete: listing[:complete] && recheck[:complete] == true }
  rescue *REQUEST_ERRORS => e
    { listed: false, error: e.class.name }
  end

  # A Clerk testing token: for a short while it skips Clerk's "prove you're
  # human" check, and nothing else. It belongs to the whole instance, not to a
  # person, so only QaAgents::TestingToken asks for one.
  def create_testing_token
    raise "CLERK_SECRET_KEY not configured" unless configured?

    response = post_json("/testing_tokens", {})
    return { success: false, error: "Clerk answered #{response.code}" } unless response.is_a?(Net::HTTPSuccess)

    body = parse_body(response)
    token, expires_at = body.values_at("token", "expires_at")
    unless token.is_a?(String) && token.present? && expires_at.is_a?(Integer)
      return { success: false, error: "Clerk's answer had no testing token" }
    end

    { success: true, token: token, expires_at: Time.zone.at(expires_at) }
  rescue *REQUEST_ERRORS => e
    { success: false, error: "Could not reach Clerk (#{e.class})" }
  end

  # A Clerk session (its id, user_id, status, created_at), or nil.
  def fetch_session(session_id)
    return unless session_id.is_a?(String) && SESSION_PATTERN.match?(session_id)

    data = get_json("/sessions/#{session_id}")
    data if data.is_a?(Hash) && data["id"] == session_id
  end

  # Whether this session is live in Clerk right now and belongs to subject:
  # true or false, or nil when Clerk can't be asked. Never cached.
  def session_active_for?(session_id, subject)
    return false unless session_id.is_a?(String) && SESSION_PATTERN.match?(session_id) && valid_subject?(subject)
    return unless configured?

    response = request_json("/sessions/#{session_id}", Net::HTTP::Get)
    return false if response.code.to_i == 404
    return unless response.is_a?(Net::HTTPSuccess)

    data = JSON.parse(response.body)
    return unless data.is_a?(Hash)

    data["id"] == session_id && data["user_id"] == subject && data["status"] == "active"
  rescue *REQUEST_ERRORS => e
    Rails.logger.warn("[ClerkInvitation] Clerk session check failed: #{e.class}")
    nil
  end

  # Revokes a single Clerk session and reads it back to confirm it is no longer
  # active. Fails closed on any API error, unexpected status, or mismatched sid.
  TERMINAL_SESSION_STATUSES = %w[revoked ended expired removed abandoned].freeze

  def revoke_and_confirm_session(session_id, expected_user_id: nil)
    unless session_id.is_a?(String) && SESSION_PATTERN.match?(session_id)
      return { confirmed: false, error: "Invalid Clerk session ID" }
    end
    return { confirmed: false, error: "CLERK_SECRET_KEY not configured" } unless configured?

    previous_target = Thread.current[:staging_clerk_session_target]
    begin
      if expected_user_id.present?
        Thread.current[:staging_clerk_session_target] = { session_id: session_id, clerk_user_id: expected_user_id }
      end

      revoke_response = post_json("/sessions/#{session_id}/revoke", {})
      unless revoke_response.is_a?(Net::HTTPSuccess) || revoke_response.code.to_i == 400
        return { confirmed: false, error: "Clerk session revoke failed (#{revoke_response.code})" }
      end

      readback_response = request_json("/sessions/#{session_id}", Net::HTTP::Get)
      unless readback_response.is_a?(Net::HTTPSuccess)
        return { confirmed: false, error: "Clerk session read-back failed (#{readback_response.code})" }
      end

      session = parse_body(readback_response)
      unless session["id"] == session_id
        return { confirmed: false, error: "Clerk session read-back returned a different session ID" }
      end
      if expected_user_id.present? && session["user_id"] != expected_user_id
        return { confirmed: false, error: "Clerk session read-back returned a different user ID" }
      end
      unless TERMINAL_SESSION_STATUSES.include?(session["status"].to_s)
        return { confirmed: false, error: "Clerk session is still #{session['status'].presence || 'active'}" }
      end

      { confirmed: true, status: session["status"] }
    ensure
      Thread.current[:staging_clerk_session_target] = previous_target
    end
  rescue *REQUEST_ERRORS => e
    { confirmed: false, error: e.class.name }
  end

  # The Clerk users that have this address, or nil when Clerk can't be asked.
  def users_with_email(email)
    return unless configured? && email.is_a?(String) && email.present?

    data = get_json("/users?#{URI.encode_www_form(email_address: email, limit: 100)}")
    data = data["data"] if data.is_a?(Hash)
    return unless data.is_a?(Array) && data.all? { |user| user.is_a?(Hash) && valid_subject?(user["id"]) }

    data
  end

  # The Clerk users that hold this phone number (E.164), or nil when Clerk can't be asked.
  def users_with_phone_number(phone_number)
    return unless configured? && phone_number.is_a?(String) && E164_PHONE_PATTERN.match?(phone_number)

    data = get_json("/users?#{URI.encode_www_form("phone_number[]" => phone_number, limit: 100)}")
    data = data["data"] if data.is_a?(Hash)
    return unless data.is_a?(Array) && data.all? { |user| user.is_a?(Hash) && valid_subject?(user["id"]) }

    data
  end

  # Deletes a Clerk user (one already gone counts as deleted). email: the
  # address it was made for, for the staging tester gate.
  def delete_user(subject, email:)
    return { success: false, error: "Invalid Clerk user ID" } unless valid_subject?(subject)

    StagingOutboundPolicy.clerk_target!(email: email)
    return { success: false, error: "CLERK_SECRET_KEY not configured" } unless configured?

    response = request_json("/users/#{subject}", Net::HTTP::Delete)
    return { success: true } if response.is_a?(Net::HTTPSuccess) || response.code.to_i == 404

    { success: false, error: extract_error_message(response), status: response.code.to_i }
  rescue *REQUEST_ERRORS => e
    { success: false, error: e.class.name }
  end

  # A Clerk user for the two-step reset: { user: }, { missing: true } when
  # Clerk has no user with this ID, or nil when Clerk can't be asked.
  def lookup_user(subject)
    return unless valid_subject?(subject) && configured?

    response = request_json("/users/#{subject}", Net::HTTP::Get)
    return { missing: true } if response.code.to_i == 404
    return unless response.is_a?(Net::HTTPSuccess)

    data = JSON.parse(response.body)
    { user: data } if data.is_a?(Hash) && data["id"] == subject
  rescue *REQUEST_ERRORS => e
    Rails.logger.warn("[ClerkInvitation] Clerk user lookup failed: #{e.class}")
    nil
  end

  # Turns off every second factor (text codes, authenticator app, backup
  # codes) on a Clerk user. True when Clerk confirms it.
  def disable_mfa(subject)
    delete_user_part(subject, "/mfa")
  end

  def delete_backup_codes(subject)
    delete_user_part(subject, "/backup_code")
  end

  PASSKEY_PATTERN = /\A[a-zA-Z0-9_-]+\z/
  PHONE_NUMBER_PATTERN = /\A[a-zA-Z0-9_-]+\z/

  # :deleted, :absent (already gone, so not deleted by this call), or false.
  def delete_passkey(subject, passkey_id)
    return false unless passkey_id.is_a?(String) && PASSKEY_PATTERN.match?(passkey_id)

    delete_user_part(subject, "/passkeys/#{passkey_id}", gone_ok: true)
  end

  # Deletes a Clerk phone number resource so the number can be used on another
  # sign-in (Clerk's DELETE /v1/mfa disables text codes but leaves the phone
  # number attached to the user). :deleted, :absent (404), or false.
  def delete_phone_number(phone_number_id)
    return false unless phone_number_id.is_a?(String) && PHONE_NUMBER_PATTERN.match?(phone_number_id) && configured?

    response = request_json("/phone_numbers/#{phone_number_id}", Net::HTTP::Delete)
    return :deleted if response.is_a?(Net::HTTPSuccess)

    response.code.to_i == 404 ? :absent : false
  rescue *REQUEST_ERRORS => e
    Rails.logger.warn("[ClerkInvitation] Clerk phone number delete failed: #{e.class}")
    false
  end

  def invitation_status(invitation_id)
    return if invitation_id.blank?

    # The unfiltered list excludes revoked invites. Also query expired explicitly
    # so a default response that omits expired invites still resolves their status.
    [ nil, "revoked", "expired" ].each do |status|
      invitation = find_invitation(invitation_id, status: status)
      return invitation&.fetch("status", nil) unless invitation == :not_found
    end
    :not_found
  end

  def revoke_invitation(invitation_id, email: nil)
    response = request_revocation(invitation_id, email: email)

    if response.is_a?(Net::HTTPSuccess)
      { success: true }
    else
      error = Array(parse_body(response)["errors"]).first
      { success: false, error: extract_error_message(response), status: response.code.to_i,
        error_code: error.is_a?(Hash) ? error["code"] : nil }
    end
  rescue *REQUEST_ERRORS => e
    { success: false, error: e.message }
  end

  private

  def valid_subject?(subject)
    subject.is_a?(String) && SUBJECT_PATTERN.match?(subject)
  end

  def delete_user_part(subject, suffix, gone_ok: false)
    return false unless valid_subject?(subject) && configured?

    response = request_json("/users/#{subject}#{suffix}", Net::HTTP::Delete)
    return (gone_ok ? :deleted : true) if response.is_a?(Net::HTTPSuccess)

    gone_ok && response.code.to_i == 404 ? :absent : false
  rescue *REQUEST_ERRORS => e
    Rails.logger.warn("[ClerkInvitation] Clerk two-step reset call failed: #{e.class}")
    false
  end

  def staging_target!(subject, email)
    return unless StagingOutboundPolicy.staging?

    email ? StagingOutboundPolicy.clerk_target!(email: email) : StagingOutboundPolicy.clerk_target!(id: subject)
  end

  def targeted(sessions, cutoff)
    sessions.reject { |session| cutoff && session["created_at"].is_a?(Integer) && session["created_at"] > cutoff }
  end

  # Every page of the user's sessions in each of these statuses, up to
  # SESSION_PAGE_CAP pages per status. { sessions:, complete: } or { error: }.
  def live_sessions(subject, statuses)
    sessions = []
    complete = true
    statuses.each do |status|
      listing = sessions_with_status(subject, status)
      return listing if listing[:error]

      sessions.concat(listing[:sessions])
      complete &&= listing[:complete]
    end
    { sessions: sessions.uniq { |session| session["id"] }, complete: complete }
  end

  def sessions_with_status(subject, status)
    sessions = []
    SESSION_PAGE_CAP.times do |page|
      query = { user_id: subject, status: status, limit: SESSION_PAGE_LIMIT }
      query[:offset] = page * SESSION_PAGE_LIMIT if page.positive?
      data = get_json("/sessions?#{URI.encode_www_form(query)}")
      data = data["data"] if data.is_a?(Hash)
      return { error: "Could not list Clerk sessions" } unless data.is_a?(Array)

      # Clerk accepts status=pending but has been seen to list every session
      # for it, revoked ones included, so a session reporting another status
      # is dropped. One with no status is kept as a candidate.
      sessions.concat(data.select do |session|
        session.is_a?(Hash) && SESSION_PATTERN.match?(session["id"].to_s) && [ nil, status ].include?(session["status"])
      end)
      return { sessions: sessions.uniq { |session| session["id"] }, complete: true } if data.length < SESSION_PAGE_LIMIT
    end
    Rails.logger.error("[ClerkInvitation] SESSION PAGE CAP HIT: Clerk user #{subject} has more than " \
      "#{SESSION_PAGE_CAP * SESSION_PAGE_LIMIT} #{status} sessions; revoking these and retrying")
    { sessions: sessions.uniq { |session| session["id"] }, complete: false }
  end

  # A session whose revoke failed, read by its ID: "ended", "still_live", or
  # "unknown" when Clerk can't say.
  def confirmed_session_result(session_id)
    status = fetch_session(session_id)&.dig("status")
    return "unknown" unless status.is_a?(String)

    LIVE_SESSION_STATUSES.include?(status) ? "still_live" : "ended"
  rescue *REQUEST_ERRORS => e
    Rails.logger.warn("[ClerkInvitation] Clerk session read failed: #{e.class}")
    "unknown"
  end

  def end_session_quietly(session_id)
    end_session(session_id)
  rescue *REQUEST_ERRORS => e
    Rails.logger.warn("[ClerkInvitation] Clerk session revocation failed: #{e.class}")
    false
  end

  def session_summary(session)
    last_active = session["last_active_at"]
    { id: session["id"], status: session["status"].is_a?(String) ? session["status"] : nil,
      last_active_at: last_active.is_a?(Integer) ? Time.zone.at(last_active / 1000.0).iso8601 : nil }
  end

  # True once the session can't be used any more: revoked now, already
  # ended, or gone.
  def end_session(session_id)
    response = post_json("/sessions/#{session_id}/revoke", {})
    return true if response.is_a?(Net::HTTPSuccess) || response.code.to_i == 404

    session = get_json("/sessions/#{session_id}")
    session.is_a?(Hash) && session["id"] == session_id && session["status"].is_a?(String) &&
      LIVE_SESSION_STATUSES.exclude?(session["status"])
  end

  def request_revocation(invitation_id, email:)
    previous = Thread.current[:staging_clerk_revoke_target]
    if StagingOutboundPolicy.staging?
      unless invitation_id.to_s.match?(/\Ainv_[a-zA-Z0-9_-]+\z/)
        raise StagingOutboundPolicy::Blocked, "Invalid staging Clerk invitation ID"
      end
      email ||= User.find_by(clerk_invitation_id: invitation_id)&.email
      StagingOutboundPolicy.clerk_target!(email: email)
      Thread.current[:staging_clerk_revoke_target] = { invitation_id: invitation_id, email: email }
    end
    raise "CLERK_SECRET_KEY not configured" unless configured?

    post_json("/invitations/#{invitation_id}/revoke", {})
  ensure
    Thread.current[:staging_clerk_revoke_target] = previous
  end

  def find_invitation(id, status:)
    limit = 10
    offset = 0
    while offset < INVITATION_LOOKUP_OFFSET_LIMIT
      filters = { query: id, limit: limit, status: status }.compact
      filters[:offset] = offset if offset.positive?
      data = get_json("/invitations?#{URI.encode_www_form(filters)}")
      invitations = data.is_a?(Hash) ? data["data"] : data
      return unless invitations.is_a?(Array) && invitations.all? { |invitation| invitation.is_a?(Hash) && invitation["id"].present? }

      match = invitations.find { |invitation| invitation["id"] == id }
      return match if match

      total = data["total_count"] if data.is_a?(Hash)
      offset += invitations.length
      return :not_found if invitations.empty? || (total.is_a?(Integer) ? offset >= total : invitations.length < limit)
    end
  end

  # A refused phone sign-up call, logged by code only (never the password).
  #
  # Every error in the answer counts. A taken phone wins over a refused
  # password (orphan cleanup runs, and the person hears only "sign in"), and
  # only the password errors' own messages are passed on.
  def clerk_failure(response, what, phone_number)
    errors = Array(parse_body(response)["errors"]).select { |error| error.is_a?(Hash) }
    codes = errors.filter_map { |error| error["code"] if error["code"].is_a?(String) && error["code"].match?(/\A[a-z0-9_]{1,64}\z/) }
    ending = phone_number ? " for phone ending #{phone_number[-4..]}" : ""
    Rails.logger.error("[ClerkInvitation] #{what} failed#{ending}: status=#{response.code} codes=#{codes.join(',').presence || 'none'}")
    result = { success: false, error: "Clerk refused the phone sign-up", status_code: response.code.to_i, error_code: codes.first }
    if codes.include?("form_identifier_exists")
      result[:conflict] = :phone_taken
    elsif (password_errors = errors.select { |error| error["code"].to_s.match?(PASSWORD_ERROR) }).any?
      result[:password_rejected] = true
      result[:error] = password_errors.map { |error| error["long_message"] || error["message"] }.compact.join(" ")
    end
    result
  end

  def get_json(path)
    return unless configured?

    response = request_json(path, Net::HTTP::Get)
    JSON.parse(response.body) if response.is_a?(Net::HTTPSuccess)
  rescue *REQUEST_ERRORS => e
    Rails.logger.warn("[ClerkInvitation] Clerk lookup failed: #{e.class}")
    nil
  end

  def post_json(path, body)
    request_json(path, Net::HTTP::Post, body)
  end

  # One Clerk call, bounded as a whole: the connection, the request, and
  # the response down to its last byte must finish within its budget (the
  # time left before the pass deadline, at most REQUEST_BUDGET), however
  # slowly Clerk trickles it in, and the body may not pass
  # MAX_RESPONSE_BYTES. Running out of the pass deadline raises
  # DeadlineReached so the pass is rescheduled; running out of the call's
  # own budget, or an oversized body, is a request failure.
  def request_json(path, method, body = nil)
    # Nothing done while practicing changes a real Clerk account or session.
    PracticeSession.refuse_sign_in_change! unless method == Net::HTTP::Get

    deadline = Thread.current[DEADLINE_KEY]
    raise DeadlineReached, "Clerk pass deadline reached" if deadline && Time.current >= deadline

    uri = URI("#{BASE_URL}#{path}")
    http = Net::HTTP.new(uri.hostname, uri.port)
    http.use_ssl = true

    req = method.new(uri)
    req["Authorization"] = "Bearer #{@secret_key}"
    req["Content-Type"] = "application/json"
    req.body = body.to_json if body

    pass_bound = false
    # Validate staging Clerk policy (which runs User.find_by queries in staging)
    # before entering Timeout.timeout so an async timeout cannot interrupt
    # ActiveRecord I/O. StagingHttpGuard still runs http_host! on every request
    # and connect, and skips only the duplicate clerk_request! DB query for
    # this exact request object.
    StagingOutboundPolicy.with_preauthorized_clerk_request(req) do
      started = Time.current
      raise DeadlineReached, "Clerk pass deadline reached" if deadline && started >= deadline

      budget = REQUEST_BUDGET.to_f
      pass_bound = deadline && (deadline - started) <= budget
      budget = (deadline - started).to_f if pass_bound
      http.open_timeout = http.read_timeout = http.write_timeout = [ SOCKET_TIMEOUT, budget ].min

      # The same shape as TimeTracking::Client#read_response: per-read timeouts
      # reset on each chunk, so the whole call is capped too, with a
      # Timeout::Error subclass the callers already rescue.
      Timeout.timeout(budget, RequestBudgetExceeded, "Clerk request budget exceeded") do
        http.request(req) do |response|
          declared = response["Content-Length"].presence&.to_i
          raise ResponseTooLarge, "Clerk response exceeded #{MAX_RESPONSE_BYTES} bytes" if declared&.>(MAX_RESPONSE_BYTES)

          response.read_body(BoundedBody.new(MAX_RESPONSE_BYTES))
        end
      end
    end
  rescue Timeout::Error => e
    # Cut off at the pass deadline (by the budget, or a socket timeout that
    # the deadline shortened): the pass ends and is rescheduled.
    raise DeadlineReached, "Clerk pass deadline reached" if
      pass_bound && (e.is_a?(RequestBudgetExceeded) || Time.current >= deadline)

    raise
  end

  # A response body that refuses to grow past its limit as it streams in.
  class BoundedBody < String
    def initialize(limit)
      super()
      @limit = limit
    end

    def <<(chunk)
      raise ResponseTooLarge, "Clerk response exceeded #{@limit} bytes" if bytesize + chunk.bytesize > @limit

      super
    end
  end
  private_constant :BoundedBody

  def parse_body(response)
    parsed = JSON.parse(response.body)
    parsed.is_a?(Hash) ? parsed : {}
  rescue JSON::ParserError
    {}
  end

  def extract_error_code(response)
    errors = parse_body(response)["errors"]
    code = errors.first["code"] if errors.is_a?(Array) && errors.first.is_a?(Hash)
    code if code.is_a?(String) && code.match?(/\A[a-z0-9_]{1,64}\z/)
  end

  def extract_error_message(response)
    parsed = parse_body(response)

    if parsed["errors"].is_a?(Array) && parsed["errors"].any?
      parsed["errors"].map { |e| e["long_message"] || e["message"] }.join("; ")
    else
      parsed["message"] || "Clerk API error (#{response.code})"
    end
  end
end
