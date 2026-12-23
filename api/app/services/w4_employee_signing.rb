# frozen_string_literal: true

# W4-4 self-service flow. The link and draft are re-read under the lock used
# by the review pipeline. Review and confirmation bind the final signature
# to the same data, form edition, employee account link, and Clerk session.
class W4EmployeeSigning
  KEY = W4PaperEntryService::KEY
  Error = W4EmployeeEntries::Error
  class SecondFactorRequired < StandardError; end

  DRAFT_VERSION = "self-service-2026-12-draft"
  DRAFT_NOTICE = "When you select Sign W-4, you are making the declaration above. Your electronic signature counts the same as signing the paper form. You can still give your employer a paper Form W-4 instead."
  DRAFT_TEXT = [ W4FormEdition.fetch(2026).jurat, DRAFT_NOTICE ].join("\n\n").freeze
  STEPS = W4EmployeeEntries::STEPS.keys.freeze
  SSN_ATTEMPT_LIMIT = 5
  SSN_MISMATCH_ACTION = "employee_w4#ssn_mismatch"

  # A 1099 contractor has no W-4, so W-4 history and signing stay closed.
  def self.history_open?(link)
    link && link.employee&.w2_employee? &&
      CompanyFeatures.for(link.company).employee_portal_feature?(:tax_forms) && ModuleSwitch.on?(link.company, KEY)
  end

  def self.signing_open?(link)
    signing_blocker(link).nil?
  end

  def self.signing_blocker(link)
    unavailable = -> { Error.new("w4_signing_unavailable", "Online W-4 signing is unavailable.", status: :not_found) }
    return unavailable.call unless link&.active? && link.user&.portal_employee?

    employee = link.employee
    company = link.company
    return unavailable.call unless employee.w2_employee? && employee.active? &&
      (employee.termination_date.nil? || employee.termination_date > PayrollBusinessClock.today) &&
      CompanyFeatures.for(company).employee_portal_feature?(:w4_requests)

    failure = W4GoLiveGates.for(company).first_failure(W4GoLiveGates::SELF_SERVICE)
    Error.new(failure.code, failure.detail, status: :forbidden) if failure
  end

  def self.has_draft?(link)
    offered_drafts(link).exists?
  end

  def self.offered_drafts(link)
    EmployeeW4Draft.for_link(link).unexpired.where(form_year: W4FormEdition.offered_on.map(&:year))
  end

  def initialize(link:, user:, claims:)
    @link = link
    @employee = link.employee
    @user = user
    @claims = claims
    @entry_rules = W4EmployeeEntries.new(@employee)
  end

  def draft_state
    verify_signer!
    current = offered_drafts.first
    {
      legal_name: entry_rules.safe_prefill("legal_name", employee.legal_name).to_s,
      ssn_on_file: employee.ssn_encrypted.present?,
      suggested_entries: shown_suggestions,
      editions: W4FormEdition.offered_on.map { |edition| { year: edition.year, source_url: edition.source_url, text: edition.employee_text } },
      draft: serialize_draft(current)
    }
  end

  def save_step!(step:, year:, draft_id:, entries:, ssn:, payload_sha256:)
    result = with_locked_link do |company|
      draft = draft_id.present? ? drafts.unexpired.lock.first : offered_drafts.lock.first
      if draft_id.present?
        require_draft!(draft, draft_id)
      elsif draft
        conflict!("w4_draft_changed", "There is already a draft. Reopen it to continue.")
      end
      edition = edition!(year)
      new_draft = draft.nil?
      if new_draft
        unvisited! unless step == STEPS.first
        draft = drafts.new(form_year: edition.year)
      end
      conflict!("w4_draft_changed", "Restart the draft to use a different form year.") unless draft.form_year == edition.year

      step_index = STEPS.index(step)
      unvisited! unless step_index && STEPS.take(step_index).all? { |previous| draft.visited_steps.key?(previous) }
      ensure_ceremony!(company, edition: edition) unless company.demo?
      ensure_ssn_on_file! if step == "identity"
      previous = new_draft ? suggested_entries : draft.entries
      values = entry_rules.update(step, entries, previous: previous)
      if step == "identity"
        if new_draft || !ssn.nil?
          mismatch = verify_ssn_attempt(draft, ssn)
          next mismatch if mismatch
        else
          recheck_ssn!(draft)
        end
      end
      if step == "review"
        recheck_ssn!(draft)
        check_lock_in!(values, draft.form_year)
        unless matches_digest?(review(draft).fetch(:payload_sha256), payload_sha256)
          conflict!("w4_payload_changed", "The W-4 entries changed. Review the form again before signing.")
        end
      end
      ensure_ceremony!(company, create_demo_draft: true, edition: edition) if company.demo?
      drafts.delete_all if new_draft
      visits = draft.visited_steps.slice(*STEPS.take(step_index)).merge(step => Time.current.utc.iso8601(6))
      visits = visits.slice("identity") if step == "exempt" && !values["withholding_exempt"] && values["filing_status"].blank?
      draft.update!(entries: values, visited_steps: visits, expires_at: 24.hours.from_now, confirmation_session_sha256: nil)
      serialize_draft(draft)
    end
    # The failed match is recorded under the link lock and survives the error response.
    raise result if result.is_a?(Error)

    result
  end

  def discard!
    with_locked_link { drafts.delete_all }
  end

  def confirm!(draft_id:, payload_sha256:)
    with_locked_link do |company|
      now = Time.current
      verify_factor!(now)
      draft = require_draft!(drafts.unexpired.lock.first, draft_id)
      validate_review!(draft, payload_sha256)
      edition = edition!(draft.form_year)
      ceremony = ensure_ceremony!(company, create_demo_draft: company.demo?, edition: edition)
      draft.update!(confirmation_session_sha256: session_hash,
        visited_steps: draft.visited_steps.merge("confirm" => now.utc.iso8601(6)), expires_at: 24.hours.from_now)
      {
        review: review(draft),
        ceremony: { id: ceremony.id.to_s, digest: ceremony.digest, text: ceremony.text },
        legal_name: entry_rules.safe_prefill("legal_name", employee.legal_name).to_s
      }
    end
  end

  def sign!(draft_id:, entries:, payload_sha256:, ceremony_id:, ceremony_digest:, typed_name:, ip_address:, user_agent:)
    Current.prevent_view_as_side_effects!
    company = employee.company
    verify_signer!
    verify_factor!(Time.current)
    received_on = PayrollBusinessClock.today
    draft = drafts.unexpired.first
    preflight_edition = edition!(draft.form_year, date: received_on) if draft && same_id?(draft.id, draft_id)
    signing_ceremony!(company, ceremony_id, ceremony_digest, edition: preflight_edition)
    draft = require_draft!(draft, draft_id)
    edition = preflight_edition || edition!(draft.form_year, date: received_on)
    payload = validate_signature!(draft, entries, payload_sha256)
    signer_name = entry_rules.validate_typed_name!(typed_name)
    pdf = W4OfficialPdf.new(form_year: edition.year, entries: payload, signed_on: received_on, typed_name: signer_name).generate
    storage_key = StagingStoragePolicy.new_key("signed_w4/company_#{company.id}/#{SecureRandom.uuid}.pdf")
    storage.upload_immutable_private(storage_key, pdf, content_type: "application/pdf")
    pdf_sha256 = Digest::SHA256.hexdigest(pdf)

    # A savepoint lets cleanup query safely after any failed INSERT, even
    # if the caller already opened a transaction.
    EmployeeW4Signature.transaction(requires_new: true) do
      W4ReviewSubmission.signed!(employee: employee, actor: submission_actor, link: link, keep_invite: signing_invite) do
        company = employee.company
        verify_locked_link!(company)
        now = Time.current
        second_factor_verified_at = verify_factor!(now)
        draft = require_draft!(drafts.unexpired.lock.first, draft_id)
        ceremony = signing_ceremony!(company, ceremony_id, ceremony_digest, edition: edition)
        validate_signature!(draft, entries, payload_sha256)
        entry_rules.validate_typed_name!(typed_name)
        if now.in_time_zone(PayrollBusinessClock::TIME_ZONE).to_date != received_on
          conflict!("w4_draft_changed", "The signing date changed. Reopen Withholding to continue.")
        end
        signature = EmployeeW4Signature.create!(
          company: company, employee: employee, **signer_attributes, ceremony_version: ceremony,
          form_year: edition.year, form_template_sha256: edition.template_sha256, payload: payload, typed_name: signer_name,
          ssn_matched_record: true, signed_at: now, received_on: received_on, ip_address: ip_address,
          user_agent: user_agent.to_s.scrub.truncate(1024), session_ref_sha256: session_hash,
          second_factor_verified_at: second_factor_verified_at,
          visited_steps: draft.visited_steps, pdf_storage_key: storage_key, pdf_sha256: pdf_sha256,
          renderer_version: W4OfficialPdf::VERSION
        )
        draft.destroy!
        AuditLog.record!(**audit_signer, company_id: company.id, action: "employee_w4#signed",
          record_type: "EmployeeW4Signature", record_id: signature.id, event_category: "compliance",
          metadata: { employee_id: employee.id, **signer_metadata, payload_sha256: signature.payload_sha256 })
        after_signed!(signature, now, ip_address: ip_address, user_agent: user_agent)
        signature
      end
    end
  rescue StandardError
    reconcile_upload!(storage_key) if storage_key
    raise
  end

  private

  attr_reader :link, :employee, :user, :claims, :entry_rules

  # ---- The signer. W4LinkSigning (an emailed W-4 link) overrides these. ----

  def offered_drafts
    drafts.unexpired.where(form_year: W4FormEdition.offered_on.map(&:year))
  end

  # What draft_state suggests before a draft exists.
  def shown_suggestions
    suggested_entries
  end

  def gate_mode
    W4GoLiveGates::SELF_SERVICE
  end

  def submission_actor
    user
  end

  # The emailed link this signature completes, if any.
  def signing_invite
    nil
  end

  def signer_attributes
    { user: user, employee_account_link: link }
  end

  def signer_metadata
    { employee_account_link_id: link.id }
  end

  # Who the audit names as signer: the signed-in login.
  def audit_signer
    { user: user }
  end

  def after_signed!(_signature, _now, ip_address:, user_agent:); end

  # Where wrong SSN tries are counted.
  def ssn_attempt_subject
    [ "EmployeeAccountLink", link.id ]
  end

  # ---- end of the signer hooks ----

  def with_locked_link
    EmployeeW4Draft.transaction do
      company = Company.lock.find(employee.company_id)
      employee.lock!
      ModuleSwitch.with_open!(company, KEY) do
        verify_locked_link!(company)
        yield company
      end
    end
  end

  def verify_locked_link!(company)
    link.lock!
    link.company = company
    link.employee = employee
    link.association(:user).reset
    verify_signer!
  end

  def verify_signer!
    unless link.user_id == user.id && !link.activation_locked? && link.user&.payroll_access_allowed?(deactivate_closed_practice: false) &&
        self.class.history_open?(link)
      raise Error.new("w4_signing_unavailable", "Online W-4 signing is unavailable.", status: :not_found)
    end
    blocker = self.class.signing_blocker(link)
    raise blocker if blocker
  end

  def require_enforced_mfa!
    unless MfaPolicy.enabled?
      raise Error.new("w4_mfa_not_enforced", "Online W-4 signing requires two-step sign-in.", status: :forbidden)
    end
  end

  def verify_factor!(now)
    require_enforced_mfa!
    raise SecondFactorRequired unless MfaPolicy.recently_verified_second_factor?(claims, now: now)

    session_hash
    # Clerk floors fva to whole minutes. Record the earliest possible verification time.
    now - (MfaPolicy.factor_age_minutes(claims, 1, now: now) + 1).minutes
  end

  def session_hash
    sid = claims["sid"]
    unless sid.is_a?(String) && sid.match?(/\Asess_[A-Za-z0-9_]{1,128}\z/)
      raise Error.new("w4_session_unavailable", "Sign in again before signing the W-4.", status: :forbidden)
    end
    Digest::SHA256.hexdigest(sid)
  end

  def drafts
    EmployeeW4Draft.for_link(link)
  end

  def require_draft!(draft, id)
    return draft if draft && same_id?(draft.id, id)

    conflict!("w4_draft_changed", "This draft has expired or changed. Reopen Withholding to continue.")
  end

  def same_id?(actual, given)
    given.is_a?(String) && actual.to_s == given
  end

  def edition!(year, date: PayrollBusinessClock.today)
    edition = W4FormEdition.offered_on(date).find { |candidate| candidate.year.to_s == year.to_s }
    return edition if edition

    raise Error.new("w4_edition_unavailable", "This W-4 edition is unavailable. Choose an available form year.")
  end

  def ensure_ceremony!(company, create_demo_draft: false, edition: nil)
    ceremony = W4GoLiveGates.for(company).ceremony_for(
      gate_mode,
      create_demo_draft: create_demo_draft,
      edition: edition
    )
    return ceremony if ceremony

    raise Error.new("w4_ceremony_unavailable", "The W-4 signing text is unavailable. You can give your employer a paper W-4.", status: :forbidden)
  end

  def check_ssn!(draft, ssn)
    digits = W4SsnFingerprint.digits(ssn) if ssn.is_a?(String) && ssn.bytesize <= 16
    ssn_mismatch! unless digits && ssn_number?(digits)

    version = W4SsnFingerprint::CURRENT_VERSION
    draft.assign_attributes(ssn_last4: digits.last(4), ssn_fingerprint: W4SsnFingerprint.compute(digits, version: version),
      ssn_fingerprint_key_version: version, ssn_checked_at: Time.current)
  end

  def verify_ssn_attempt(draft, ssn)
    record_type, record_id = ssn_attempt_subject
    if AuditLog.where(company_id: employee.company_id, action: SSN_MISMATCH_ACTION, record_type: record_type, record_id: record_id)
        .where("created_at > ?", 24.hours.ago).limit(SSN_ATTEMPT_LIMIT).count >= SSN_ATTEMPT_LIMIT
      raise Error.new("w4_ssn_attempt_limit", "We couldn't verify your SSN. Ask your manager for a paper W-4.",
        status: :too_many_requests)
    end

    check_ssn!(draft, ssn)
    recheck_ssn!(draft)
    nil
  rescue Error => error
    raise unless error.code == "w4_ssn_mismatch"

    AuditLog.record!(**audit_signer, company_id: employee.company_id, action: SSN_MISMATCH_ACTION,
      record_type: record_type, record_id: record_id, event_category: "security", metadata: { employee_id: employee.id })
    error
  end

  def ssn_number?(digits)
    !digits.start_with?("000", "666") && digits[3, 2] != "00" && digits.last(4) != "0000" &&
      !(digits.start_with?("9") && (50..99).cover?(digits[3, 2].to_i))
  end

  def recheck_ssn!(draft)
    ensure_ssn_on_file!
    unless draft.ssn_checked_at && draft.ssn_last4 == employee.ssn_last_four &&
        W4SsnFingerprint.matches?(employee.ssn_encrypted, fingerprint: draft.ssn_fingerprint, version: draft.ssn_fingerprint_key_version)
      ssn_mismatch!
    end
  end

  def ensure_ssn_on_file!
    if employee.ssn_encrypted.blank?
      raise Error.new("w4_ssn_missing", "Your SSN isn't on file. Give your manager a paper W-4.")
    end
  end

  def ssn_mismatch!
    raise Error.new("w4_ssn_mismatch", W4EmployeeEntries::SSN_MESSAGE)
  end

  def validate_review!(draft, hash)
    edition!(draft.form_year)
    unvisited! unless STEPS.all? { |step| draft.visited_steps.key?(step) }
    recheck_ssn!(draft)
    entry_rules.update("review", {}, previous: draft.entries)
    check_lock_in!(draft.entries, draft.form_year)
    unless matches_digest?(EmployeeW4Signature.digest_for(entry_rules.canonical(draft)), hash)
      conflict!("w4_payload_changed", "The W-4 entries changed. Review the form again before signing.")
    end
  end

  def check_lock_in!(values, form_year)
    W4LockInGuard.check!(employee: employee, values: values.merge("w4_form_version" => form_year))
  rescue W4LockInGuard::Decrease => error
    raise Error.new(W4LockInGuard::CODE, error.message)
  end

  def validate_signature!(draft, entries, hash)
    validate_review!(draft, hash)
    unless matches_digest?(draft.confirmation_session_sha256, session_hash)
      conflict!("w4_confirmation_required", "Confirm your identity before signing.")
    end
    submitted_payload!(draft, entries, hash)
  end

  def signing_ceremony!(company, id, digest, edition: nil)
    ceremony = ensure_ceremony!(company, edition: edition)
    return ceremony if same_id?(ceremony.id, id) && matches_digest?(ceremony.digest, digest)

    conflict!("w4_ceremony_changed", "The signing text changed. Confirm your identity again to see the current text.")
  end

  def submitted_payload!(draft, entries, hash)
    expected_fields = W4EmployeeEntries::PUBLIC_FIELDS
    if entries.is_a?(Hash) && entries.keys.sort == expected_fields.sort
      payload = entry_rules.canonical(draft, entries)
      return payload if matches_digest?(EmployeeW4Signature.digest_for(payload), hash)
    end
    conflict!("w4_payload_changed", "The W-4 entries changed. Review the form again before signing.")
  end

  def matches_digest?(expected, actual)
    expected.present? && actual.is_a?(String) && EmployeeW4Signature::HEX_DIGEST.match?(actual) &&
      ActiveSupport::SecurityUtils.secure_compare(expected, actual)
  end

  def review(draft)
    payload = entry_rules.canonical(draft)
    { entries: payload.slice(*W4EmployeeEntries::PUBLIC_FIELDS), ssn_last4: draft.ssn_last4,
      payload_sha256: EmployeeW4Signature.digest_for(payload) }
  end

  def serialize_draft(draft)
    return unless draft

    summary = { id: draft.id.to_s, year: draft.form_year, entries: draft.entries, steps: draft.visited_steps.keys & STEPS,
      ssn_verified: draft.ssn_checked_at.present? }
    if STEPS.take(STEPS.size - 1).all? { |step| draft.visited_steps.key?(step) }
      summary[draft.visited_steps.key?("review") ? :review : :preview] = review(draft)
    end
    summary
  end

  def suggested_entries
    election = employee.w4_election_on(PayrollBusinessClock.today)
    identity = employee.attributes.slice(*EmployeeW4Signature::SIGNER_FIELDS).merge("middle_initial" => employee.middle_name.to_s[0])
    identity = identity.to_h { |field, value| [ field, entry_rules.safe_prefill(field, value) ] }
    return identity unless election && election.source != "default_withholding"

    if election.withholding_exempt?
      return identity.merge("withholding_exempt" => true, "exempt_intent" => true, "nonresident_alien" => false)
        .merge(W4EmployeeEntries::ADJUSTABLE.index_with(nil))
    end

    entries = election.attributes.slice(*W4EmployeeEntries::ADJUSTABLE, "nonresident_alien")
    EmployeeW4Signature::MONEY_FIELDS.each do |field|
      amount = entries[field]
      entries[field] = amount&.positive? ? format("%.2f", amount) : nil
    end
    entries["filing_status"] = "single" if entries["filing_status"] == "married_separate"
    identity.merge(entries)
  end

  def unvisited!
    conflict!("w4_unvisited_step", "Complete each step of the form before reviewing and signing.")
  end

  def conflict!(code, message)
    raise Error.new(code, message, status: :conflict)
  end

  def storage
    @storage ||= R2StorageService.new
  end

  def reconcile_upload!(key)
    return if EmployeeW4Signature.where(company_id: employee.company_id, pdf_storage_key: key).exists?

    storage.delete(key)
  rescue StandardError => error
    begin
      PortalUploadCleanup.find_or_create_by!(company_id: employee.company_id, file_key: key)
    rescue StandardError => persistence_error
      Rails.logger.error("W-4 copy cleanup intent failed: #{persistence_error.class.name}")
    end
    Rails.logger.error("W-4 copy cleanup scheduled: #{error.class.name}")
  end
end
