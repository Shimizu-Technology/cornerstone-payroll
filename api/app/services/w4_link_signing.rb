# frozen_string_literal: true

# A W-4 filled in and signed on an emailed W-4 link
# (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md §4). Everything about the form
# is W4EmployeeSigning's: the steps, the entry rules, the SSN match, the
# lock-in guard, the review digest, the ceremony and the PDF. Only the signer
# differs: the link's verified session stands in for the app login and its
# second factor, the draft belongs to the link, and the signature names the
# link (auth_level "email_code").
class W4LinkSigning < W4EmployeeSigning
  # The name on record only, until the SSN matches: an emailed code proves
  # mailbox control, not identity, so the address on file and the current
  # election are used only once Step 1's SSN check passes.
  PRE_SSN_SUGGESTIONS = %w[first_name middle_initial last_name].freeze

  def initialize(invite:, session_digest:)
    @invite = invite
    @session_digest = session_digest
    @employee = invite.employee
    @link = nil
    @user = nil
    @claims = {}
    @entry_rules = W4EmployeeEntries.new(@employee)
  end

  private

  attr_reader :invite, :session_digest

  def drafts
    EmployeeW4Draft.for_invite(invite)
  end

  def shown_suggestions
    suggested_entries.slice(*PRE_SSN_SUGGESTIONS)
  end

  def gate_mode
    W4GoLiveGates::EMAIL_LINK
  end

  # The person who sent the link asked for this W-4 (the change request's
  # requested_by); the worker signed it.
  def submission_actor
    invite.invited_by
  end

  def signing_invite
    invite
  end

  def signer_attributes
    { employee_w4_invite: invite, auth_level: "email_code" }
  end

  def signer_metadata
    { employee_w4_invite_id: invite.id }
  end

  # Nobody is signed in: the audit names the employee the link was sent to.
  def audit_signer
    { actor: AuditActor.employee(employee) }
  end

  def after_signed!(_signature, now, ip_address:, user_agent:)
    invite.append_access_event!(event: "signed", ip_address: ip_address, user_agent: user_agent, at: now)
    W4Routes.complete!(invite, at: now)
  end

  def ssn_attempt_subject
    [ "EmployeeW4Invite", invite.id ]
  end

  # The unlocked check first, so a stale link closes in its own committed
  # transaction (verify_signer!) before the locked one can only roll it back.
  def with_locked_link(&)
    verify_signer!
    super
  end

  # Under the company and employee locks (with_locked_link, or
  # W4ReviewSubmission when signing): the link, then the worker, again.
  def verify_locked_link!(company)
    invite.lock!
    invite.company = company
    invite.employee = employee
    raise unavailable unless W4LinkService.link_open_for?(company) && W4LinkService.open_link?(invite, employee)

    refusal = W4LinkService.session_refusal(invite, session_digest)
    raise refusal if refusal
  end

  # Unlocked, before any work: the same answers the locked check gives.
  def verify_signer!
    current = EmployeeW4Invite.find_by(id: invite.id, company_id: employee.company_id)
    raise unavailable unless current && current.usable? && !current.otp_locked_out? &&
      W4LinkService.link_open_for?(employee.company)
    if W4LinkService.stale_reason(current, employee)
      # The locked recheck would close it inside the signing transaction,
      # which the refusal rolls back, so it closes here first, committed.
      W4LinkService.close_stale!(current)
      raise unavailable
    end

    refusal = W4LinkService.session_refusal(current, session_digest)
    raise refusal if refusal
  end

  # The link has no app second factor: the time its code was verified is
  # recorded instead, and the session must still be open.
  def verify_factor!(now)
    refusal = W4LinkService.session_refusal(invite, session_digest, at: now)
    raise refusal if refusal

    invite.otp_verified_at
  end

  def session_hash
    session_digest
  end

  def unavailable
    Error.new("w4_signing_unavailable", "Online W-4 signing is unavailable.", status: :not_found)
  end
end
