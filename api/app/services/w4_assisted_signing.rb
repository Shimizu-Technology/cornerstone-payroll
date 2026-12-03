# frozen_string_literal: true

# W4-4b: In-person assisted W-4 signing and ID-checked masked copy issuance.
#
# Reuses W4EmployeeEntries, W4FormEdition, W4OfficialPdf, W4ReviewSubmission,
# and W4SsnFingerprint from W4-3/W4-4. Assisted entries never touch
# employee_w4_drafts.
class W4AssistedSigning
  SWITCH_KEY = "hr.w4_assisted_signing"
  DRAFT_VERSION = "assisted-in-person-2026-12-draft"
  DRAFT_NOTICE = W4EmployeeSigning::DRAFT_NOTICE
  DRAFT_TEXT = [ W4FormEdition.fetch(2026).jurat, DRAFT_NOTICE ].join("\n\n").freeze
  ASSISTED_GENERAL_NOTICE = "You are completing and signing this form yourself in person. Nobody else may enter your withholding choices or sign for you. You can still give your employer a paper Form W-4 instead."
  STEPS = W4EmployeeEntries::STEPS.keys.freeze
  SSN_ATTEMPT_LIMIT = W4EmployeeSigning::SSN_ATTEMPT_LIMIT
  SSN_MISMATCH_ACTION = "employee_w4#assisted_ssn_mismatch"
  Error = W4EmployeeEntries::Error

  class AccessDenied < StandardError
    attr_reader :code

    def initialize(message, code: nil)
      @code = code
      super(message)
    end
  end

  class CopyUnavailable < StandardError; end

  class << self
    def enabled_for?(company)
      ModuleSwitch.w4_assisted_signing_allowed?(company) &&
        ModuleSwitch.on?(company, W4PaperEntryService::KEY) &&
        ModuleSwitch.on?(company, SWITCH_KEY)
    end

    def require_assisted_enabled!(company)
      unless ModuleSwitch.w4_assisted_signing_allowed?(company)
        raise ModuleSwitch::Off, ModuleSwitch::W4_ASSISTED_REAL_COMPANY_BLOCKER
      end
      return if enabled_for?(company)

      raise ModuleSwitch::Off, "Assisted in-person W-4 signing is not enabled for this company"
    end

    def client_w4_pdf_access_enabled?(company)
      ModuleSwitch.on?(company, "hr.w4_summary") && ModuleSwitch.on?(company, "hr.checklists.client_view")
    end

    # Fences any facilitator JWT whose bound Clerk `sid` has already entered
    # assisted-signing handoff redemption so an already-issued token in another
    # tab is immediately refused by Payroll even before JWT expiry.
    def facilitator_session_fenced?(user:, claims:)
      return false unless user && claims.is_a?(Hash)

      sid = claims["sid"]
      return false unless sid.is_a?(String) && sid.present?

      facilitator_session_digest_fenced?(user_id: user.id, session_ref_sha256: Digest::SHA256.hexdigest(sid))
    end

    def facilitator_session_digest_fenced?(user_id:, session_ref_sha256:)
      return false unless user_id.present? && session_ref_sha256.is_a?(String) && session_ref_sha256.present?

      TenantScope.as_system(reason: "Check assisted W-4 facilitator session fence") do
        EmployeeW4AssistedSession.where(assisted_by_user_id: user_id, manager_session_ref_sha256: session_ref_sha256)
          .where.not(redemption_attempted_at: nil)
          .exists?
      end
    end

    def facilitator_fenced_since?(user_id:, since:)
      resolved_user_id = user_id.is_a?(User) ? user_id.id : user_id
      return false unless resolved_user_id.present? && since.present?

      TenantScope.as_system(reason: "Check assisted W-4 legacy facilitator session fence") do
        EmployeeW4AssistedSession.where(assisted_by_user_id: resolved_user_id)
          .where("redemption_attempted_at IS NOT NULL AND redemption_attempted_at >= ?", since)
          .exists?
      end
    end

    def eligible_second_reviewer_exists?(company:, employee:, facilitator:)
      client_managed = CompanyFeatures.for(company).client_managed_employee_lifecycle?
      candidates = User.where(active: true)
        .where("organization_id = ? OR role = ?", company.organization_id, User.roles.fetch("super_admin"))
        .where.not(id: facilitator.id)
      candidates.any? do |candidate|
        own = client_managed ?
          EmployeeProfileIdentity.own_record_for_client_managed?(employee, candidate) :
          EmployeeProfileIdentity.own_record?(employee, candidate)
        candidate.payroll_access_allowed?(deactivate_closed_practice: false) &&
          candidate.can_access_company?(company.id) &&
          StaffRolePolicy.allowed?(candidate, :manage_client_configuration, company: company) &&
          !own
      end
    end

    def eligibility(company:, employee:, actor:)
      reasons = []
      require_assisted_enabled!(company)

      authorize_facilitator!(company: company, actor: actor)

      unless eligible_worker?(employee)
        reasons << "Assisted W-4 signing is available only for active W-2 employees."
      end
      ssn_on_file = employee.ssn_encrypted.present?
      reasons << "This employee's SSN isn't on file. Collect a paper Form W-4 instead." unless ssn_on_file

      second_reviewer_available = if actor.client?
        true
      else
        eligible_second_reviewer_exists?(company: company, employee: employee, facilitator: actor)
      end
      unless second_reviewer_available
        reasons << "Another active Cornerstone reviewer with client configuration access is required before staff can start assisted W-4 signing. Collect a paper Form W-4 or have a client manager facilitate instead."
      end

      ceremony_available = usable_ceremony(company).present? || company.demo?
      unless ceremony_available
        reasons << "Assisted W-4 signing wording is not approved for this company yet. Collect a paper Form W-4 instead."
      end

      offered_years = W4FormEdition.offered_on.map(&:year)
      reasons << "No Form W-4 edition is currently available." if offered_years.empty?

      {
        eligible: reasons.empty?,
        reasons: reasons,
        ssn_on_file: ssn_on_file,
        second_reviewer_available: second_reviewer_available,
        ceremony_available: ceremony_available,
        has_open_session: EmployeeW4AssistedSession.open_sessions.where(company_id: company.id, employee_id: employee.id).exists?,
        offered_years: offered_years,
        id_types: EmployeeW4AssistedSession::ID_TYPES.map { |value, label| { value: value, label: label } },
        client_w4_pdf_access_enabled: client_w4_pdf_access_enabled?(company)
      }
    end

    def launch!(company:, employee:, actor:, claims:, form_year:, assisted_id_type:, attestation_confirmed:, ip_address:, user_agent:, on_company_locked: nil)
      Current.prevent_view_as_side_effects!
      EmployeeW4AssistedSession.transaction do
        locked_company = Company.lock.find(company.id)
        employee.lock!
        with_assisted_module_open!(locked_company) do
          fresh_actor = revalidate_locked_actor!(company: locked_company, actor: actor, on_company_locked: on_company_locked)
          role = authorize_facilitator!(company: locked_company, actor: fresh_actor)
          unless eligible_worker?(employee)
            raise Error.new("w4_employee_ineligible", "Assisted W-4 signing is available only for active W-2 employees.")
          end
          unless employee.ssn_encrypted.present?
            raise Error.new("w4_ssn_missing", "Your SSN isn't on file. Give your manager a paper W-4.")
          end
          if role == "cornerstone_staff" && !eligible_second_reviewer_exists?(company: locked_company, employee: employee, facilitator: fresh_actor)
            raise Error.new(
              "w4_second_reviewer_required",
              "Another active Cornerstone reviewer with client configuration access is required before staff can start assisted W-4 signing. Collect a paper Form W-4 or have a client manager facilitate instead."
            )
          end
          unless EmployeeW4AssistedSession::ID_TYPES.key?(assisted_id_type.to_s)
            raise Error.new("w4_invalid_id_type", "Choose the type of government photo ID you checked.")
          end
          unless attestation_confirmed == true
            raise Error.new("w4_attestation_required", "Confirm the in-person photo ID check attestation before handing over the device.")
          end

          edition = edition!(form_year)
          ensure_ceremony!(locked_company, create_demo_draft: true)

          now = Time.current
          sid = facilitator_session_id!(claims)
          auth_level, step_up_at = facilitator_step_up!(claims, now: now)

          replaced_ids = []
          EmployeeW4AssistedSession.open_sessions
            .where(company_id: locked_company.id, employee_id: employee.id)
            .lock.each do |prior|
              prior.update!(status: "replaced", revoked_at: now, ended_at: now, end_reason: "replaced", manager_clerk_session_id: nil)
              replaced_ids << prior.id
            end

          launch_grant = SecureRandom.urlsafe_base64(32)
          session = EmployeeW4AssistedSession.create!(
            company: locked_company,
            employee: employee,
            form_kind: "w4",
            form_year: edition.year,
            assisted_by_user: fresh_actor,
            assisted_by_role: role,
            launch_grant_digest: Digest::SHA256.hexdigest(launch_grant),
            launch_grant_expires_at: now + EmployeeW4AssistedSession::LAUNCH_GRANT_TTL,
            assisted_id_type: assisted_id_type.to_s,
            assisted_id_attested_at: now,
            manager_step_up_at: step_up_at,
            manager_auth_level: auth_level,
            manager_clerk_session_id: sid,
            manager_session_ref_sha256: Digest::SHA256.hexdigest(sid),
            device_ip_address: ip_address,
            device_user_agent: user_agent.to_s.scrub.truncate(1024),
            status: "pending_handoff",
            started_at: now,
            expires_at: now + EmployeeW4AssistedSession::HARD_TTL,
            visited_steps: {}
          )

          AuditLog.record!(
            user: fresh_actor, company_id: locked_company.id, action: "employee_w4#assisted_launched",
            record_type: "EmployeeW4AssistedSession", record_id: session.id,
            subject_name: employee.full_name, event_category: "compliance", ip_address: ip_address,
            metadata: {
              employee_id: employee.id, form_year: edition.year,
              assisted_by_role: role, assisted_id_type: assisted_id_type.to_s,
              replaced_session_ids: replaced_ids.presence
            }.compact
          )

          {
            launch_grant: launch_grant,
            launch_grant_expires_at: session.launch_grant_expires_at.utc.iso8601,
            form_year: edition.year,
            employee_name: employee.full_name,
            company_name: locked_company.name,
            facilitator_name: fresh_actor.name,
            assisted_id_type: assisted_id_type.to_s,
            assisted_id_type_label: EmployeeW4AssistedSession.id_type_label(assisted_id_type)
          }
        end
      end
    end

    def abort_grant!(session_id:, company_id:, reason: "signout_failed")
      allowed_reason = %w[signout_failed cancelled].include?(reason.to_s) ? reason.to_s : "signout_failed"
      EmployeeW4AssistedSession.transaction do
        Company.lock.find(company_id)
        session = EmployeeW4AssistedSession.where(company_id: company_id).lock.find_by(id: session_id)
        return unless session&.open? && !session.acknowledged?

        now = Time.current
        session.update!(status: "cancelled", revoked_at: now, ended_at: now, end_reason: allowed_reason, manager_clerk_session_id: nil)
        AuditLog.record!(
          user: session.assisted_by_user, company_id: session.company_id,
          action: "employee_w4#assisted_aborted",
          record_type: "EmployeeW4AssistedSession", record_id: session.id,
          event_category: "security",
          metadata: { employee_id: session.employee_id, end_reason: allowed_reason }
        )
      end
    end

    def redeem!(session_id:, company_id:, clerk_client: ClerkInvitationService.new)
      # Phase A: atomically claim the single-use launch grant before external I/O.
      claim = nil
      expired_error = nil
      revocation_confirmed = false
      facilitator_user = nil
      EmployeeW4AssistedSession.transaction do
        company = Company.lock.find(company_id)
        require_assisted_enabled!(company)

        session = EmployeeW4AssistedSession.where(company_id: company_id).lock.find_by(id: session_id)
        if session.nil? || !session.pending_handoff? || session.redemption_attempted_at.present? || session.launch_grant_redeemed_at.present?
          raise Error.new("w4_assisted_grant_invalid", "This assisted W-4 handoff link is no longer valid.", status: :gone)
        end

        now = Time.current
        if session.grant_expired?(now: now)
          session.update!(status: "expired", revoked_at: now, ended_at: now, end_reason: "grant_expired", manager_clerk_session_id: nil)
          expired_error = Error.new("w4_assisted_grant_expired", "This assisted W-4 handoff link has expired. Start a new session.", status: :gone)
          next
        end

        session.update!(redemption_attempted_at: now)
        facilitator_user = session.assisted_by_user
        claim = {
          clerk_session_id: session.manager_clerk_session_id,
          expected_digest: session.manager_session_ref_sha256,
          expected_clerk_user_id: facilitator_user&.clerk_id
        }
      end
      raise expired_error if expired_error

      # Phase B: revoke the facilitator's bound Clerk session server-side and read it back.
      revocation = verify_facilitator_signout!(
        clerk_client: clerk_client,
        clerk_session_id: claim[:clerk_session_id],
        expected_digest: claim[:expected_digest],
        expected_clerk_user_id: claim[:expected_clerk_user_id]
      )
      unless revocation[:confirmed]
        EmployeeW4AssistedSession.transaction do
          session = EmployeeW4AssistedSession.where(company_id: company_id).lock.find_by(id: session_id)
          if session&.pending_handoff?
            now = Time.current
            session.update!(status: "cancelled", revoked_at: now, ended_at: now,
              end_reason: "facilitator_session_not_revoked", manager_clerk_session_id: nil)
            AuditLog.record!(
              user: session.assisted_by_user, company_id: session.company_id,
              action: "employee_w4#assisted_signout_unverified",
              record_type: "EmployeeW4AssistedSession", record_id: session.id,
              event_category: "security",
              metadata: { employee_id: session.employee_id, reason: revocation[:error].to_s.truncate(200) }
            )
          end
        end
        raise Error.new(
          "facilitator_session_not_revoked",
          "Manager sign-out could not be verified. The handoff was cancelled and no employee screen was opened.",
          status: :forbidden
        )
      end
      revocation_confirmed = true

      # Phase C: atomically rotate into a server-scoped assisted session credential.
      activation = nil
      terminal_error = nil
      EmployeeW4AssistedSession.transaction do
        company = Company.lock.find(company_id)
        session = EmployeeW4AssistedSession.where(company_id: company_id).includes(:employee, :assisted_by_user).lock.find_by(id: session_id)
        if session.nil? || !session.pending_handoff?
          raise Error.new("w4_assisted_grant_invalid", "This assisted W-4 handoff link is no longer valid.", status: :gone)
        end

        employee = session.employee
        employee.lock!
        with_assisted_module_open!(company) do
          now = Time.current
          if session.grant_expired?(now: now)
            session.update!(status: "expired", revoked_at: now, ended_at: now, end_reason: "grant_expired", manager_clerk_session_id: nil)
            terminal_error = Error.new("w4_assisted_grant_expired", "This assisted W-4 handoff link has expired. Start a new session.", status: :gone)
            next
          end

          unless eligible_worker?(employee)
            session.update!(status: "cancelled", revoked_at: now, ended_at: now, end_reason: "cancelled", manager_clerk_session_id: nil)
            AuditLog.record!(
              user: session.assisted_by_user, company_id: company.id,
              action: "employee_w4#assisted_aborted",
              record_type: "EmployeeW4AssistedSession", record_id: session.id,
              subject_name: employee.full_name, event_category: "compliance",
              metadata: { employee_id: employee.id, end_reason: "cancelled", detail: "employee_ineligible" }
            )
            terminal_error = Error.new("w4_employee_ineligible", "This employee is no longer eligible for assisted W-4 signing.", status: :conflict)
            next
          end

          ensure_ceremony!(company, create_demo_draft: true)
          edition = edition!(session.form_year)
          session_token = SecureRandom.urlsafe_base64(32)
          idle_expires_at = [ now + EmployeeW4AssistedSession::IDLE_TTL, session.expires_at ].min

          session.update!(
            status: "active",
            launch_grant_redeemed_at: now,
            handoff_locked_at: now,
            last_activity_at: now,
            idle_expires_at: idle_expires_at,
            session_token_digest: Digest::SHA256.hexdigest(session_token),
            manager_clerk_session_id: nil
          )

          AuditLog.record!(
            user: session.assisted_by_user, company_id: company.id,
            action: "employee_w4#assisted_redeemed",
            record_type: "EmployeeW4AssistedSession", record_id: session.id,
            subject_name: employee.full_name, event_category: "compliance",
            metadata: { employee_id: employee.id, form_year: edition.year }
          )

          entry_rules = W4EmployeeEntries.new(employee)
          id_label = EmployeeW4AssistedSession.id_type_label(session.assisted_id_type)
          activation = {
            facilitator_user: session.assisted_by_user,
            payload: {
              session_token: session_token,
              company_name: company.name,
              legal_name: entry_rules.safe_prefill("legal_name", employee.legal_name).to_s,
              ssn_on_file: employee.ssn_encrypted.present?,
              facilitator_name: session.assisted_by_user.name,
              assisted_id_type: session.assisted_id_type,
              assisted_id_type_label: id_label,
              identity_note: identity_note_for(session.assisted_by_user.name, id_label),
              assisted_notice: ASSISTED_GENERAL_NOTICE,
              form_year: edition.year,
              edition: { year: edition.year, source_url: edition.source_url, text: edition.employee_text },
              suggested_entries: suggested_entries(employee, entry_rules),
              ack_expires_at: session.ack_expires_at.utc.iso8601,
              idle_expires_at: idle_expires_at.utc.iso8601,
              expires_at: session.expires_at.utc.iso8601
            }
          }
        end
      end
      raise terminal_error if terminal_error

      activation[:payload]
    ensure
      disconnect_facilitator_sockets(activation&.dig(:facilitator_user) || facilitator_user) if revocation_confirmed
    end

    def acknowledge!(session_id:, company_id:)
      result = nil
      EmployeeW4AssistedSession.transaction do
        company = Company.lock.find(company_id)
        session = EmployeeW4AssistedSession.where(company_id: company_id).lock.find_by(id: session_id)
        raise Error.new("w4_assisted_session_invalid", "This assisted W-4 session has ended.", status: :gone) unless session

        with_assisted_module_open!(company) do
          now = Time.current
          expiry_error = enforce_active_session!(session, now: now)
          if expiry_error
            result = expiry_error
            next
          end

          if session.acknowledged_at.nil?
            idle_expires_at = [ now + EmployeeW4AssistedSession::IDLE_TTL, session.expires_at ].min
            session.update!(
              acknowledged_at: now,
              last_activity_at: now,
              idle_expires_at: idle_expires_at
            )
          end

          result = {
            acknowledged_at: session.acknowledged_at.utc.iso8601,
            idle_expires_at: session.idle_expires_at.utc.iso8601,
            expires_at: session.expires_at.utc.iso8601
          }
        end
      end
      raise result if result.is_a?(Error)

      result
    end

    def save_step!(session_id:, company_id:, step:, entries:, ssn:)
      result = nil
      EmployeeW4AssistedSession.transaction do
        company = Company.lock.find(company_id)
        session = EmployeeW4AssistedSession.where(company_id: company_id).includes(:employee, :assisted_by_user).lock.find_by(id: session_id)
        raise Error.new("w4_assisted_session_invalid", "This assisted W-4 session has ended.", status: :gone) unless session

        employee = session.employee
        employee.lock!
        with_assisted_module_open!(company) do
          now = Time.current
          expiry_error = enforce_active_session!(session, now: now)
          if expiry_error
            result = expiry_error
            next
          end

          unless eligible_worker?(employee)
            conflict!("w4_employee_ineligible", "This employee is no longer eligible to sign a W-4.")
          end

          edition = edition!(session.form_year)
          step_index = STEPS.index(step.to_s)
          unvisited! unless step_index && STEPS.take(step_index).all? { |previous| session.visited_steps.key?(previous) }

          ensure_ceremony!(company) unless company.demo?
          ensure_ssn_on_file!(employee) if step == "identity"

          entry_rules = W4EmployeeEntries.new(employee)
          validated = validate_entries_through_step(entry_rules, employee: employee, step_index: step_index, raw_entries: entries)

          if step == "identity"
            if session.ssn_checked_at.nil? || !ssn.nil?
              mismatch = verify_ssn_attempt(session, employee, ssn)
              if mismatch
                result = mismatch
                next
              end
            else
              recheck_ssn!(session, employee)
            end
          end

          review_payload = nil
          ceremony_payload = nil
          if step == "review"
            recheck_ssn!(session, employee)
            canonical = entry_rules.canonical(session, validated)
            check_lock_in!(employee, canonical, form_year: session.form_year, on: PayrollBusinessClock.today)
            review_payload = {
              entries: canonical.slice(*W4EmployeeEntries::PUBLIC_FIELDS),
              ssn_last4: session.ssn_last4,
              payload_sha256: EmployeeW4Signature.digest_for(canonical)
            }
            ceremony = ensure_ceremony!(company, create_demo_draft: true)
            ceremony_payload = { id: ceremony.id.to_s, digest: ceremony.digest, text: ceremony.text }
          end

          visits = session.visited_steps.slice(*STEPS.take(step_index)).merge(step => now.utc.iso8601(6))
          visits = visits.slice("identity") if step == "exempt" && !validated["withholding_exempt"] && validated["filing_status"].blank?
          idle_expires_at = [ now + EmployeeW4AssistedSession::IDLE_TTL, session.expires_at ].min
          session.update!(
            acknowledged_at: session.acknowledged_at || now,
            visited_steps: visits,
            reviewed_payload_sha256: review_payload ? review_payload.fetch(:payload_sha256) : nil,
            last_activity_at: now,
            idle_expires_at: idle_expires_at
          )

          id_label = EmployeeW4AssistedSession.id_type_label(session.assisted_id_type)
          result = {
            step: step,
            year: edition.year,
            entries: validated,
            steps: visits.keys & STEPS,
            ssn_verified: session.ssn_checked_at.present?,
            ssn_last4: session.ssn_checked_at.present? ? session.ssn_last4 : nil,
            idle_expires_at: idle_expires_at.utc.iso8601,
            expires_at: session.expires_at.utc.iso8601,
            **(review_payload ? {
              review: review_payload,
              ceremony: ceremony_payload,
              legal_name: entry_rules.safe_prefill("legal_name", employee.legal_name).to_s,
              identity_note: identity_note_for(session.assisted_by_user.name, id_label),
              assisted_notice: ASSISTED_GENERAL_NOTICE
            } : {})
          }
        end
      end
      raise result if result.is_a?(Error)

      result
    end

    def sign!(session_id:, company_id:, entries:, payload_sha256:, ceremony_id:, ceremony_digest:, typed_name:, ip_address:, user_agent:)
      # Pre-flight validation before generating and uploading the PDF to R2.
      company = Company.find(company_id)
      require_assisted_enabled!(company)

      session = EmployeeW4AssistedSession.where(company_id: company_id).includes(:employee, :assisted_by_user).find_by(id: session_id)
      raise Error.new("w4_assisted_session_invalid", "This assisted W-4 session has ended.", status: :gone) unless session

      expiry_error = check_and_persist_expiry_outside_sign!(session)
      raise expiry_error if expiry_error

      employee = session.employee
      unless eligible_worker?(employee)
        conflict!("w4_employee_ineligible", "This employee is no longer eligible to sign a W-4.")
      end
      entry_rules = W4EmployeeEntries.new(employee)
      received_on = PayrollBusinessClock.today
      edition = edition!(session.form_year, date: received_on)
      signing_ceremony!(company, ceremony_id, ceremony_digest)
      payload = validate_signature_inputs!(session, employee, entry_rules, entries, payload_sha256, as_of: received_on)
      signer_name = entry_rules.validate_typed_name!(typed_name)

      pdf = W4OfficialPdf.new(form_year: edition.year, entries: payload, signed_on: received_on, typed_name: signer_name).generate
      storage_key = StagingStoragePolicy.new_key("signed_w4/company_#{company.id}/#{SecureRandom.uuid}.pdf")
      storage = R2StorageService.new
      storage.upload_immutable_private(storage_key, pdf, content_type: "application/pdf")
      pdf_sha256 = Digest::SHA256.hexdigest(pdf)

      submission = nil
      expiry_during_sign = nil
      facilitator_name = nil
      EmployeeW4Signature.transaction(requires_new: true) do
        submission = W4ReviewSubmission.signed!(employee: employee, actor: session.assisted_by_user, link: nil) do
          locked_company = employee.company
          with_assisted_module_open!(locked_company) do
            locked_session = EmployeeW4AssistedSession.where(company_id: locked_company.id).lock.find(session.id)
            now = Time.current
            expiry_during_sign = enforce_active_session!(locked_session, now: now)
            raise ActiveRecord::Rollback if expiry_during_sign

            unless eligible_worker?(employee)
              conflict!("w4_employee_ineligible", "This employee is no longer eligible to sign a W-4.")
            end
            ceremony = signing_ceremony!(locked_company, ceremony_id, ceremony_digest)
            validate_signature_inputs!(locked_session, employee, entry_rules, entries, payload_sha256, as_of: received_on)
            entry_rules.validate_typed_name!(typed_name)
            if now.in_time_zone(PayrollBusinessClock::TIME_ZONE).to_date != received_on
              conflict!("w4_draft_changed", "The signing date changed. Start a new assisted W-4 session.")
            end

            locked_session.update!(
              status: "completed",
              revoked_at: now,
              ended_at: now,
              end_reason: "signed",
              last_activity_at: now
            )
            facilitator_name = locked_session.assisted_by_user.name

            signature = EmployeeW4Signature.create!(
              company: locked_company,
              employee: employee,
              user: nil,
              employee_account_link: nil,
              ceremony_version: ceremony,
              signing_mode: "assisted_in_person",
              auth_level: "assisted_in_person_id_check",
              second_factor_verified_at: nil,
              assisted_session: locked_session,
              assisted_by_user: locked_session.assisted_by_user,
              assisted_by_role: locked_session.assisted_by_role,
              assisted_id_type: locked_session.assisted_id_type,
              assisted_id_attested_at: locked_session.assisted_id_attested_at,
              assisted_handoff_at: locked_session.handoff_locked_at,
              form_year: edition.year,
              form_template_sha256: edition.template_sha256,
              payload: payload,
              typed_name: signer_name,
              ssn_matched_record: true,
              signed_at: now,
              received_on: received_on,
              ip_address: ip_address,
              user_agent: user_agent.to_s.scrub.truncate(1024),
              session_ref_sha256: locked_session.session_token_digest,
              visited_steps: locked_session.visited_steps,
              pdf_storage_key: storage_key,
              pdf_sha256: pdf_sha256,
              renderer_version: W4OfficialPdf::VERSION
            )

            AuditLog.record!(
              user: locked_session.assisted_by_user, company_id: locked_company.id,
              action: "employee_w4#signed",
              record_type: "EmployeeW4Signature", record_id: signature.id,
              subject_name: employee.full_name, event_category: "compliance",
              metadata: {
                employee_id: employee.id,
                signing_mode: "assisted_in_person",
                assisted_session_id: locked_session.id,
                assisted_by_user_id: locked_session.assisted_by_user_id,
                assisted_id_type: locked_session.assisted_id_type,
                payload_sha256: signature.payload_sha256
              }
            )
            signature
          end
        end
      end

      if expiry_during_sign
        reconcile_upload!(company.id, storage_key)
        raise expiry_during_sign
      end

      timing = submission.w4_timing
      {
        received_on: submission.employee_w4_signature.received_on.iso8601,
        facilitator_name: facilitator_name,
        expected_pay_date: timing.default_target&.pay_date&.iso8601,
        apply_by_pay_date: timing.timing.apply_by&.pay_date&.iso8601,
        due_on: timing.due_on.iso8601
      }
    rescue StandardError
      reconcile_upload!(company.id, storage_key) if storage_key
      raise
    end

    def cancel!(session_id:, company_id:)
      expiry_error = nil
      EmployeeW4AssistedSession.transaction do
        Company.lock.find(company_id)
        session = EmployeeW4AssistedSession.where(company_id: company_id).lock.find_by(id: session_id)
        return unless session&.open?

        now = Time.current
        if session.active?
          expiry_error = enforce_active_session!(session, now: now)
          next if expiry_error
        end

        session.update!(status: "cancelled", revoked_at: now, ended_at: now, end_reason: "cancelled", manager_clerk_session_id: nil)
        AuditLog.record!(
          user: session.assisted_by_user, company_id: session.company_id,
          action: "employee_w4#assisted_cancelled",
          record_type: "EmployeeW4AssistedSession", record_id: session.id,
          event_category: "compliance",
          metadata: { employee_id: session.employee_id }
        )
      end
      raise expiry_error if expiry_error
    end

    def list_copies(company:, employee:, actor:)
      authorize_copy_issuer!(company: company, actor: actor)
      signatures = EmployeeW4Signature.where(company_id: company.id, employee_id: employee.id)
        .order(signed_at: :desc, id: :desc).to_a
      reviews = EmployeeChangeRequest.w4.where(company_id: company.id, employee_id: employee.id,
        employee_w4_signature_id: signatures.map(&:id)).index_by(&:employee_w4_signature_id)
      electronic_items = signatures.map do |signature|
        review = reviews[signature.id]
        {
          id: signature.id,
          copy_kind: "electronic",
          signature_id: signature.id,
          election_id: nil,
          form_year: signature.form_year,
          received_on: signature.received_on.iso8601,
          signing_mode: signature.signing_mode,
          status: review&.status || "pending"
        }
      end

      paper_elections = EmployeeW4Election.where(company_id: company.id, employee_id: employee.id,
        employee_w4_signature_id: nil, source: EmployeeW4Election::SIGNED_FORM_SOURCES)
        .order(received_on: :desc, effective_on: :desc, id: :desc).to_a
      paper_items = paper_elections.map do |election|
        received = election.received_on || election.w4_signed_on || election.effective_on
        form_year = election.w4_form_version.to_i
        form_year = received.year unless form_year.positive?
        {
          id: election.id,
          copy_kind: "paper",
          signature_id: nil,
          election_id: election.id,
          form_year: form_year,
          received_on: received.iso8601,
          signing_mode: "paper",
          status: "approved"
        }
      end

      (electronic_items + paper_items).sort_by { |item| [ item[:received_on], item[:id] ] }.reverse
    end

    def issue_in_person_copy!(company:, employee:, actor:, signature_id: nil, election_id: nil, assisted_id_type:, id_checked_confirmed:, on_company_locked: nil)
      Current.prevent_view_as_side_effects!
      signature = nil
      election = nil
      EmployeeW4AssistedSession.transaction do
        locked_company = Company.lock.find(company.id)
        employee.lock!
        with_assisted_module_open!(locked_company) do
          fresh_actor = revalidate_locked_actor!(company: locked_company, actor: actor, on_company_locked: on_company_locked)
          authorize_copy_issuer!(company: locked_company, actor: fresh_actor)

          unless employee.w2_employee? && employee.company_id == locked_company.id
            raise Error.new("w4_employee_ineligible", "In-person W-4 copies are available only for W-2 employees of this company.")
          end
          unless EmployeeW4AssistedSession::ID_TYPES.key?(assisted_id_type.to_s)
            raise Error.new("w4_invalid_id_type", "Choose the type of government photo ID you checked.")
          end
          unless id_checked_confirmed == true
            raise Error.new("w4_attestation_required", "Confirm you checked the worker's government photo ID in person.")
          end

          sig_scope = EmployeeW4Signature.where(company_id: locked_company.id, employee_id: employee.id).order(signed_at: :desc, id: :desc)
          elec_scope = EmployeeW4Election.where(company_id: locked_company.id, employee_id: employee.id,
            employee_w4_signature_id: nil, source: EmployeeW4Election::SIGNED_FORM_SOURCES)
            .includes(:employee_change_request)
            .order(received_on: :desc, effective_on: :desc, id: :desc)

          signature = signature_id.present? ? sig_scope.find_by(id: signature_id) : (election_id.blank? ? sig_scope.first : nil)
          election = if signature.nil?
            if election_id.present?
              elec_scope.find_by(id: election_id)
            elsif signature_id.blank?
              elec_scope.first
            end
          end
          raise CopyUnavailable, "No Form W-4 copy is on file for this worker." unless signature || election
        end
      end

      if signature
        bytes = R2StorageService.new.download_with_limit(signature.pdf_storage_key, max_bytes: W4EvidenceCopy::MAX_PDF_BYTES)
        unless bytes && Digest::SHA256.hexdigest(bytes) == signature.pdf_sha256
          raise CopyUnavailable, "The signed W-4 copy could not be verified."
        end
        record_type = "EmployeeW4Signature"
        record_id = signature.id
        copy_kind = "electronic"
        filename = "w-4-#{signature.form_year}-#{signature.received_on}-masked.pdf"
      else
        entries = paper_copy_entries(employee, election)
        edition = W4FormEdition.for(election.w4_form_version)
        file_date = election.received_on || election.w4_signed_on || election.effective_on
        form_year = edition ? edition.year : (election.w4_form_version.to_i.positive? ? election.w4_form_version.to_i : file_date.year)
        bytes = if edition
          W4OfficialPdf.new(
            form_year: edition.year,
            entries: entries,
            signed_on: election.w4_signed_on
          ).generate
        else
          render_historical_paper_copy(company: company, election: election, entries: entries, form_year: form_year)
        end
        record_type = "EmployeeW4Election"
        record_id = election.id
        copy_kind = "paper"
        filename = "w-4-#{form_year}-#{file_date.iso8601}-masked.pdf"
      end

      EmployeeW4AssistedSession.transaction do
        locked_company = Company.lock.find(company.id)
        employee.lock!
        with_assisted_module_open!(locked_company) do
          fresh_actor = revalidate_locked_actor!(company: locked_company, actor: actor, on_company_locked: on_company_locked)
          authorize_copy_issuer!(company: locked_company, actor: fresh_actor)
          now = Time.current
          AuditLog.record!(
            user: fresh_actor, company_id: locked_company.id, action: "employee_w4#in_person_copy_issued",
            record_type: record_type, record_id: record_id,
            subject_name: employee.full_name, event_category: "compliance",
            metadata: {
              employee_id: employee.id,
              copy_kind: copy_kind,
              signature_id: signature&.id,
              election_id: election&.id,
              assisted_id_type: assisted_id_type.to_s,
              issued_at: now.utc.iso8601,
              worker_status: employee.active? ? "active" : "former",
              issuer_role: fresh_actor.client? ? "client_manager" : "cornerstone_staff"
            }.compact
          )
        end
      end

      {
        bytes: bytes,
        filename: filename,
        signature: signature,
        election: election
      }
    rescue R2StorageService::DownloadError, R2StorageService::ConfigurationError, OfficialPdfOverlay::TemplateUnavailableError
      raise CopyUnavailable, "The signed W-4 copy is unavailable."
    end

    def ensure_ceremony!(company, create_demo_draft: false)
      ceremony = usable_ceremony(company)
      return ceremony if ceremony

      if company.demo? && create_demo_draft
        ceremonies = W4CeremonyVersion.where(company_id: company.id).for_kind("assisted_in_person")
        demo_draft = ceremonies.find_by(version: DRAFT_VERSION, status: "draft") ||
          ceremonies.create!(version: DRAFT_VERSION, ceremony_kind: "assisted_in_person", status: "draft", text: DRAFT_TEXT)
        return demo_draft if valid_ceremony_text?(demo_draft.text)
      end

      raise Error.new(
        "w4_ceremony_unavailable",
        "Assisted W-4 signing text is unavailable for this company. Give your employer a paper Form W-4 instead.",
        status: :forbidden
      )
    end

    def usable_ceremony(company)
      ceremonies = W4CeremonyVersion.where(company_id: company.id).for_kind("assisted_in_person")
      approved = ceremonies.where(status: "approved", approved_at: ..Time.current).order(approved_at: :desc, id: :desc).first
      return approved if approved && valid_ceremony_text?(approved.text)

      if company.demo? && !approved
        draft = ceremonies.find_by(version: DRAFT_VERSION, status: "draft")
        return draft if draft && valid_ceremony_text?(draft.text)
      end

      nil
    end

    private

    def with_assisted_module_open!(locked_company)
      unless ModuleSwitch.w4_assisted_signing_allowed?(locked_company)
        raise ModuleSwitch::Off, ModuleSwitch::W4_ASSISTED_REAL_COMPANY_BLOCKER
      end

      ModuleSwitch.with_open_family!(locked_company, parent_key: W4PaperEntryService::KEY,
        required_keys: [ W4PaperEntryService::KEY, SWITCH_KEY ]) do |activations|
        unless ModuleSwitch.w4_assisted_signing_allowed?(locked_company)
          raise ModuleSwitch::Off, ModuleSwitch::W4_ASSISTED_REAL_COMPANY_BLOCKER
        end

        yield activations
      end
    end

    def revalidate_locked_actor!(company:, actor:, on_company_locked:)
      return on_company_locked.call if on_company_locked
      return nil unless actor

      fresh_actor = User.lock.find_by(id: actor.id)
      company.company_assignments.where(user_id: actor.id).lock.load
      fresh_actor
    end

    def authorize_facilitator!(company:, actor:)
      raise AccessDenied.new("Exit Sign in as before using assisted W-4 signing.") if Current.view_as_grant
      raise AccessDenied.new("You do not have access to this company.") unless actor&.payroll_access_allowed?(deactivate_closed_practice: false) &&
        actor.can_access_company?(company.id)

      if actor.client?
        if actor.client_viewer? || company.test_workspace_read_only?
          raise AccessDenied.new("Client viewers cannot launch assisted W-4 signing.")
        end
        "client_manager"
      else
        unless StaffRolePolicy.allowed?(actor, :payroll_operations, company: company)
          raise AccessDenied.new("Payroll operations access is required to launch assisted W-4 signing.")
        end
        "cornerstone_staff"
      end
    end

    def authorize_copy_issuer!(company:, actor:)
      require_assisted_enabled!(company)
      raise AccessDenied.new("Exit Sign in as before issuing an in-person W-4 copy.") if Current.view_as_grant
      raise AccessDenied.new("You do not have access to this company.") unless actor&.payroll_access_allowed?(deactivate_closed_practice: false) &&
        actor.can_access_company?(company.id)

      if actor.client?
        if actor.client_viewer? || company.test_workspace_read_only?
          raise AccessDenied.new("Client viewers cannot issue W-4 copies.")
        end
        unless client_w4_pdf_access_enabled?(company)
          raise AccessDenied.new(
            "Client-manager W-4 PDF access is off for this company. Ask Cornerstone staff to fulfill this in-person copy request.",
            code: "client_w4_pdf_access_disabled"
          )
        end
      else
        unless StaffRolePolicy.allowed?(actor, :payroll_operations, company: company)
          raise AccessDenied.new("Payroll operations access is required to issue in-person W-4 copies.")
        end
      end
    end

    def eligible_worker?(employee)
      employee.w2_employee? && employee.active? &&
        (employee.termination_date.nil? || employee.termination_date > PayrollBusinessClock.today)
    end

    def edition!(year, date: PayrollBusinessClock.today)
      edition = W4FormEdition.offered_on(date).find { |candidate| candidate.year.to_s == year.to_s }
      return edition if edition

      raise Error.new("w4_edition_unavailable", "This W-4 edition is unavailable. Choose an available form year.")
    end

    def valid_ceremony_text?(text)
      jurat, notice = text.to_s.split(/\n\s*\n/, 2)
      notice.present? && W4FormEdition.offered_on.any? { |edition| edition.jurat == jurat }
    end

    def facilitator_session_id!(claims)
      sid = claims.is_a?(Hash) ? claims["sid"] : nil
      return sid if sid.is_a?(String) && ClerkInvitationService::SESSION_PATTERN.match?(sid)

      raise Error.new("w4_session_unavailable", "Sign in again before starting assisted W-4 signing.", status: :forbidden)
    end

    def facilitator_step_up!(claims, now:)
      if MfaPolicy.recently_verified_second_factor?(claims, now: now)
        age = MfaPolicy.factor_age_minutes(claims, 1, now: now) || 0
        [ "second_factor", now - (age + 1).minutes ]
      elsif MfaPolicy.recently_step_up_verified?(claims, now: now)
        age = MfaPolicy.factor_age_minutes(claims, 0, now: now) || 0
        [ "first_factor", now - (age + 1).minutes ]
      else
        raise Error.new("w4_step_up_required", "Confirm your identity before starting assisted W-4 signing.", status: :forbidden)
      end
    end

    def verify_facilitator_signout!(clerk_client:, clerk_session_id:, expected_digest:, expected_clerk_user_id:)
      unless clerk_session_id.is_a?(String) && Digest::SHA256.hexdigest(clerk_session_id) == expected_digest
        return { confirmed: false, error: "Bound facilitator session ID missing or mismatched" }
      end

      clerk_client.revoke_and_confirm_session(clerk_session_id, expected_user_id: expected_clerk_user_id)
    rescue StandardError => error
      { confirmed: false, error: error.class.name }
    end

    def disconnect_facilitator_sockets(user)
      PayrollAccess::SessionRevoker.disconnect_user(user) if user
    rescue StandardError => error
      Rails.logger.warn("[W4AssistedSigning] ActionCable disconnect failed: #{error.class.name}")
    end

    def enforce_active_session!(session, now:)
      unless session.active?
        return Error.new("w4_assisted_session_invalid", "This assisted W-4 session has ended.", status: :gone)
      end

      if session.hard_expired?(now: now)
        session.update!(status: "expired", revoked_at: now, ended_at: now, end_reason: "hard_timeout")
        return Error.new("w4_assisted_session_expired", "This assisted W-4 session timed out. Ask your manager to start a new session.", status: :gone)
      end

      if session.ack_expired?(now: now)
        session.update!(status: "expired", revoked_at: now, ended_at: now, end_reason: "handoff_unacknowledged")
        return Error.new("w4_assisted_session_unacknowledged", "This assisted W-4 session expired before the device confirmed handoff. Ask your manager to start a new session.", status: :gone)
      end

      if session.idle_expired?(now: now)
        session.update!(status: "expired", revoked_at: now, ended_at: now, end_reason: "idle_timeout")
        return Error.new("w4_assisted_session_idle", "This assisted W-4 session timed out due to inactivity. Ask your manager to start a new session.", status: :gone)
      end

      nil
    end

    def check_and_persist_expiry_outside_sign!(session)
      now = Time.current
      return nil if session.active? && !session.hard_expired?(now: now) && !session.ack_expired?(now: now) && !session.idle_expired?(now: now)

      EmployeeW4AssistedSession.transaction do
        locked = EmployeeW4AssistedSession.where(company_id: session.company_id).lock.find(session.id)
        enforce_active_session!(locked, now: now)
      end
    end

    ALL_ENTRY_FIELDS = W4EmployeeEntries::STEPS.values.flatten.uniq.freeze
    OPTIONAL_BOOLEAN_FIELDS = %w[exempt_intent w4_step2_multiple_jobs nra_notation step3_total_manual].freeze

    def validate_entries_through_step(entry_rules, employee:, step_index:, raw_entries:)
      unless raw_entries.is_a?(Hash) && (raw_entries.keys - ALL_ENTRY_FIELDS).empty?
        raise Error.new("w4_invalid_entries", "Enter only the fields on this form.")
      end

      accumulated = suggested_entries(employee, entry_rules)
      STEPS.take(step_index + 1).each do |current_step|
        fields = W4EmployeeEntries::STEPS.fetch(current_step)
        step_input = if current_step == "jobs" && accumulated["exempt_intent"] == true
          {}
        else
          raw_entries.slice(*fields).reject { |key, value| value.nil? && OPTIONAL_BOOLEAN_FIELDS.include?(key) }
        end
        accumulated = entry_rules.update(current_step, step_input, previous: accumulated)
      end
      accumulated
    end

    def verify_ssn_attempt(session, employee, ssn)
      recent_mismatches = AuditLog.where(company_id: session.company_id, action: SSN_MISMATCH_ACTION)
        .where("created_at > ?", 24.hours.ago)
        .where("metadata->>'employee_id' = ?", employee.id.to_s)
        .limit(SSN_ATTEMPT_LIMIT).count
      if recent_mismatches >= SSN_ATTEMPT_LIMIT
        raise Error.new("w4_ssn_attempt_limit", "We couldn't verify your SSN. Ask your manager for a paper W-4.", status: :too_many_requests)
      end

      digits = W4SsnFingerprint.digits(ssn) if ssn.is_a?(String) && ssn.bytesize <= 16
      ssn_mismatch! unless digits && ssn_number?(digits)

      version = W4SsnFingerprint::CURRENT_VERSION
      session.assign_attributes(
        ssn_last4: digits.last(4),
        ssn_fingerprint: W4SsnFingerprint.compute(digits, version: version),
        ssn_fingerprint_key_version: version,
        ssn_checked_at: Time.current
      )
      recheck_ssn!(session, employee)
      nil
    rescue Error => error
      raise unless error.code == "w4_ssn_mismatch"

      session.restore_attributes(%w[ssn_last4 ssn_fingerprint ssn_fingerprint_key_version ssn_checked_at])
      AuditLog.record!(
        user: session.assisted_by_user, company_id: session.company_id,
        action: SSN_MISMATCH_ACTION,
        record_type: "EmployeeW4AssistedSession", record_id: session.id,
        event_category: "security",
        metadata: { employee_id: employee.id }
      )
      error
    end

    def ssn_number?(digits)
      !digits.start_with?("000", "666") && digits[3, 2] != "00" && digits.last(4) != "0000" &&
        !(digits.start_with?("9") && (50..99).cover?(digits[3, 2].to_i))
    end

    def recheck_ssn!(session, employee)
      ensure_ssn_on_file!(employee)
      unless session.ssn_checked_at && session.ssn_last4 == employee.ssn_last_four &&
          W4SsnFingerprint.matches?(employee.ssn_encrypted, fingerprint: session.ssn_fingerprint, version: session.ssn_fingerprint_key_version)
        ssn_mismatch!
      end
    end

    def ensure_ssn_on_file!(employee)
      if employee.ssn_encrypted.blank?
        raise Error.new("w4_ssn_missing", "Your SSN isn't on file. Give your manager a paper W-4.")
      end
    end

    def ssn_mismatch!
      raise Error.new("w4_ssn_mismatch", W4EmployeeEntries::SSN_MESSAGE)
    end

    def signing_ceremony!(company, id, digest)
      ceremony = ensure_ceremony!(company)
      if id.is_a?(String) && ceremony.id.to_s == id && matches_digest?(ceremony.digest, digest)
        return ceremony
      end

      conflict!("w4_ceremony_changed", "The signing text changed. Review the form again before signing.")
    end

    def validate_signature_inputs!(session, employee, entry_rules, entries, hash, as_of:)
      unvisited! unless STEPS.all? { |step| session.visited_steps.key?(step) }
      recheck_ssn!(session, employee)
      unless session.reviewed_payload_sha256.present? && matches_digest?(session.reviewed_payload_sha256, hash)
        conflict!("w4_payload_changed", "The W-4 entries changed. Review the form again before signing.")
      end
      unless entries.is_a?(Hash) && entries.keys.sort == W4EmployeeEntries::PUBLIC_FIELDS.sort
        conflict!("w4_payload_changed", "The W-4 entries changed. Review the form again before signing.")
      end

      normalized_for_validation = entries.merge("exempt_intent" => entries["withholding_exempt"] == true)
      validated = validate_entries_through_step(entry_rules, employee: employee, step_index: STEPS.length - 1, raw_entries: normalized_for_validation)
      canonical = entry_rules.canonical(session, validated)
      unless matches_digest?(EmployeeW4Signature.digest_for(canonical), hash)
        conflict!("w4_payload_changed", "The W-4 entries changed. Review the form again before signing.")
      end
      check_lock_in!(employee, canonical, form_year: session.form_year, on: as_of)
      canonical
    end

    def check_lock_in!(employee, values, form_year:, on: PayrollBusinessClock.today)
      W4LockInGuard.check!(employee: employee, values: values.merge("w4_form_version" => form_year), on: on)
    rescue W4LockInGuard::Decrease => error
      raise Error.new(W4LockInGuard::CODE, error.message)
    end

    def paper_copy_entries(employee, election)
      current_identity = employee.attributes.slice(*EmployeeW4Signature::SIGNER_FIELDS)
        .merge("middle_initial" => employee.middle_name.to_s[0], "ssn_last4" => employee.ssn_last_four)
      recorded_identity = election.employee_change_request&.original_values&.dig("paper_identity")
      identity = recorded_identity.is_a?(Hash) ? current_identity.merge(recorded_identity.stringify_keys) : current_identity

      proposed = election.employee_change_request&.proposed_changes
      proposed_fields = proposed.is_a?(Hash) ? proposed.stringify_keys.slice("step3_children_credit", "step3_other_dependents_credit") : {}
      fields = election.attributes.slice(
        "filing_status", "w4_step2_multiple_jobs", "w4_dependent_credit",
        "w4_step4a_other_income", "w4_step4b_deductions", "additional_withholding",
        "withholding_exempt", "nonresident_alien"
      )
      fields["filing_status"] = "single" if fields["filing_status"] == "married_separate"
      identity.merge(proposed_fields).merge(fields)
    end

    def render_historical_paper_copy(company:, election:, entries:, form_year:)
      pdf = PdfUnicodeFont.document(cjk: false, page_size: W4OfficialPdf::PAGE_SIZE, margin: 48)
      pdf.text "Paper transcription - see the signed original", size: 9, align: :right
      pdf.move_down 10
      pdf.text "Form W-4 (#{form_year}) — Masked Paper Summary", size: 16, style: :bold
      pdf.move_down 14

      full_name = [ entries["first_name"], entries["middle_initial"], entries["last_name"] ].compact_blank.join(" ")
      address = [
        [ entries["address_line1"], entries["address_line2"] ].compact_blank.join(", "),
        [ entries["city"], [ entries["state"], entries["zip"] ].compact_blank.join(" ") ].compact_blank.join(", ")
      ].compact_blank.join(" · ")
      last4 = entries["ssn_last4"].to_s
      masked_ssn = last4.match?(/\A[0-9]{4}\z/) ? "***-**-#{last4}" : "Not on file"

      rows = [
        [ "Employer", company.name ],
        [ "Employee name", full_name ],
        [ "Address", address.presence || "Not recorded" ],
        [ "Social Security number", masked_ssn ],
        [ "Form W-4 edition year", form_year.to_s ],
        [ "Filing status", entries["withholding_exempt"] == true ? "Exempt from withholding" : entries["filing_status"].to_s.humanize ],
        [ "Step 2(c) Multiple jobs", entries["w4_step2_multiple_jobs"] == true ? "Yes" : "No" ],
        [ "Step 3 Dependents total", format("$%.2f", entries["w4_dependent_credit"].to_d) ],
        [ "Step 4(a) Other income", format("$%.2f", entries["w4_step4a_other_income"].to_d) ],
        [ "Step 4(b) Deductions", format("$%.2f", entries["w4_step4b_deductions"].to_d) ],
        [ "Step 4(c) Extra withholding", format("$%.2f", entries["additional_withholding"].to_d) ],
        [ "Nonresident alien", entries["nonresident_alien"] == true ? "Yes" : "No" ],
        [ "Date signed (as recorded)", election.w4_signed_on ? election.w4_signed_on.iso8601 : "Not recorded" ],
        [ "Date received", election.received_on ? election.received_on.iso8601 : "Not recorded" ],
        [ "Effective on", election.effective_on.iso8601 ]
      ]
      rows.each do |label, value|
        pdf.text "#{label}: #{value}", size: 10
        pdf.move_down 5
      end
      pdf.render
    end

    def suggested_entries(employee, entry_rules)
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

    def identity_note_for(facilitator_name, id_type_label)
      "Identity verified in person by #{facilitator_name} using #{id_type_label}."
    end

    def matches_digest?(expected, actual)
      expected.present? && actual.is_a?(String) && EmployeeW4Signature::HEX_DIGEST.match?(actual) &&
        ActiveSupport::SecurityUtils.secure_compare(expected, actual)
    end

    def unvisited!
      conflict!("w4_unvisited_step", "Complete each step of the form before reviewing and signing.")
    end

    def conflict!(code, message)
      raise Error.new(code, message, status: :conflict)
    end

    def reconcile_upload!(company_id, key)
      return if EmployeeW4Signature.where(company_id: company_id, pdf_storage_key: key).exists?

      R2StorageService.new.delete(key)
    rescue StandardError => error
      begin
        PortalUploadCleanup.find_or_create_by!(company_id: company_id, file_key: key)
      rescue StandardError => persistence_error
        Rails.logger.error("W-4 copy cleanup intent failed: #{persistence_error.class.name}")
      end
      Rails.logger.error("W-4 copy cleanup scheduled: #{error.class.name}")
    end
  end
end
