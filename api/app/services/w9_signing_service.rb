# frozen_string_literal: true

class W9SigningService
  class Error < StandardError
    attr_reader :field, :code

    def initialize(message, field: :base, code: nil)
      super(message)
      @field = field
      @code = code
    end
  end

  class GateBlocked < Error; end
  class PayloadMismatch < Error; end
  class MissingPortalAccess < Error; end
  class PortalVerificationExpired < Error; end

  # receipt_emailed: the receipt email went to the provider (not skipped,
  # captured or failed), so the app can say it's on its way.
  Result = Data.define(:submission, :review_request, :receipt_emailed)

  def initialize(
    company:,
    employee:,
    entries:,
    payload_sha256: nil,
    preview_token: nil,
    typed_name: nil,
    signer_title: nil,
    ceremony_version_id: nil,
    invite: nil,
    employee_account_link: nil,
    auth_method:,
    session_ref_sha256: nil,
    portal_claims: nil,
    origin: nil,
    ip_address:,
    user_agent:,
    actor: nil,
    storage: R2StorageService.new
  )
    @company = company
    @employee = employee
    @entries = entries
    @payload_sha256 = payload_sha256.to_s.strip
    @preview_token = preview_token.to_s[W9Digital::TOKEN_PATTERN]
    @typed_name = typed_name.to_s.strip.gsub(/\s+/, " ")
    @signer_title = signer_title.to_s.strip.gsub(/\s+/, " ").presence
    @ceremony_version_id = ceremony_version_id
    @invite = invite
    @employee_account_link = employee_account_link
    @auth_method = auth_method.to_s
    @portal_claims = portal_claims
    @origin = origin
    @session_ref_sha256 = session_ref_sha256
    if @employee_account_link && (session_id = portal_claims&.fetch("sid", nil).presence)
      @session_ref_sha256 = Digest::SHA256.hexdigest(session_id)
    end
    @ip_address = ip_address.presence || "127.0.0.1"
    @user_agent = user_agent.to_s.truncate(500).presence || "unknown"
    @actor = actor
    @storage = storage
  end

  def preview!
    ceremony = usable_ceremony!
    built = W9PayloadBuilder.new(@entries, demo: @company.demo?).call!
    token = SecureRandom.urlsafe_base64(32)
    with_signing_context do |context, now, _verified_at|
      context.update!(w9_signing_preview: preview_binding(built, ceremony, token).merge("expires_at" => (now + W9Digital::PREVIEW_LIFETIME).to_i))
      @invite&.append_access_event!(event: "step_viewed", step: "review", ip_address: @ip_address, user_agent: @user_agent, at: now)
    end

    {
      canonical_payload: built.payload.except("tin_fingerprint", "tin_fingerprint_key_version"),
      payload_sha256: built.payload_sha256,
      masked_tin: W9TinFingerprint.mask_tin(built.tin_type, built.payload["tin_last4"]),
      preview_token: token,
      ceremony: {
        id: ceremony.id, version: ceremony.version, form_revision: ceremony.form_revision,
        certification_text: ceremony.certification_text, program_notice: ceremony.program_notice,
        digest: ceremony.digest, status: ceremony.status
      }
    }
  end

  def call!
    ceremony = usable_ceremony!
    built = W9PayloadBuilder.new(@entries, demo: @company.demo?).call!
    if @payload_sha256.blank? || !ActiveSupport::SecurityUtils.secure_compare(@payload_sha256, built.payload_sha256)
      raise PayloadMismatch.new("Your Form W-9 entries changed since review. Review your entries and sign again.", code: "payload_sha256_mismatch")
    end

    validate_signature_inputs!(built)

    validate_preview!((@invite || @employee_account_link)&.w9_signing_preview, built, ceremony, Time.current)
    received_on = PayrollBusinessClock.today
    requester = requester_text
    pdf_bytes = W9OfficialPdf.new(
      form_revision: ceremony.form_revision,
      payload: built.payload,
      signed_on: received_on,
      typed_name: @typed_name,
      signer_title: @signer_title,
      requester: requester
    ).generate
    pdf_sha256 = Digest::SHA256.hexdigest(pdf_bytes)
    pdf_storage_key = build_storage_key
    uploaded_key = nil

    @storage.upload_immutable_private(pdf_storage_key, pdf_bytes, content_type: "application/pdf")
    uploaded_key = pdf_storage_key

    submission = nil
    review_request = nil

    with_signing_context do |context, now, verified_at|
      validate_preview!(context.w9_signing_preview, built, ceremony, now)
      unless received_on == PayrollBusinessClock.date_for(now) && requester == requester_text
        raise PayloadMismatch.new("The request changed. Review the form again.", code: "preview_expired")
      end
      context.update!(w9_signing_preview: nil)
      events_snapshot = finalize_invite!(now)
      W9Routes.close_others!(employee: @employee, keep: @invite, reason: "signed_elsewhere",
        actor: AuditActor.employee(@employee), at: now)
      w9_tin_key = EmployeeTaxIdHistory.capture_w9_version!(@employee, built)

      EmployeeW9ReviewRequest.where(company_id: @company.id, employee_id: @employee.id, status: "pending")
        .lock.find_each do |existing|
          existing.update!(status: "superseded")
        end

      submission = Rails.logger.silence do
        EmployeeW9Submission.create!(
          company: @company,
          employee: @employee,
          source: "contractor_esigned",
          form_revision: ceremony.form_revision,
          ceremony_version: ceremony,
          ceremony_digest: ceremony.digest,
          invite: @invite,
          employee_account_link: @employee_account_link,
          payload: built.payload,
          payload_sha256: built.payload_sha256,
          w9_tin_key: w9_tin_key,
          requester_text: requester,
          typed_name: @typed_name,
          signer_title: @signer_title,
          signed_at: now,
          received_on: received_on,
          ip_address: @ip_address,
          user_agent: @user_agent,
          session_ref_sha256: @session_ref_sha256,
          auth_method: @auth_method,
          verified_at: verified_at,
          access_events: events_snapshot,
          pdf_storage_key: pdf_storage_key,
          pdf_sha256: pdf_sha256,
          renderer_version: W9OfficialPdf::VERSION
        )
      end

      review_request = EmployeeW9ReviewRequest.create!(
        company: @company,
        employee: @employee,
        submission: submission,
        status: "pending",
        tin_follow_up_due_on: submission.applied_for? ? (received_on + W9Digital::APPLIED_FOR_FOLLOW_UP_DAYS.days) : nil
      )

      AuditLog.record!(
        user: @actor,
        actor: @actor ? AuditActor.for_user(@actor) : AuditActor.employee(@employee),
        company_id: @company.id,
        organization_id: @company.organization_id,
        action: "employee_w9#signed",
        record_type: "EmployeeW9Submission",
        record_id: submission.id,
        event_category: "compliance",
        ip_address: @ip_address,
        user_agent: @user_agent,
        metadata: {
          employee_id: @employee.id,
          review_request_id: review_request.id,
          source: submission.source,
          tin_type: submission.tin_type,
          backup_withholding_item2_struck: submission.backup_withholding_item2_struck?,
          auth_method: submission.auth_method
        }
      )

      record_notifications!(review_request)
    end

    receipt = deliver_receipt_email(submission)
    Result.new(submission: submission, review_request: review_request, receipt_emailed: receipt == :sent)
  rescue StandardError
    reconcile_failed_upload!(uploaded_key) if uploaded_key
    raise
  end

  private

  def requester_text
    [ @company.name, @company.full_address ].compact_blank.join("\n")
  end

  def usable_ceremony!
    Current.prevent_view_as_side_effects!
    raise ModuleSwitch::Off, "Digital W-9 is not enabled for this company" unless ModuleSwitch.on?(@company, W9Digital::KEY)
    raise MissingPortalAccess, "Contractor not found." unless @employee.company_id == @company.id && (@invite || @employee.contractor?)
    # A link that can't be used says only that, before any answer about the
    # entries. It is checked again in the transaction that writes.
    with_signing_context { } if @invite

    ceremony = resolve_ceremony!
    unless ceremony.usable_for_company?(@company)
      raise GateBlocked.new("Electronic Form W-9 signing needs approved signing wording and a recorded Guam DRT answer or in-house position. Paper Form W-9 still works.",
        code: "w9_ceremony_not_approved")
    end
    ceremony
  end

  # Company, employee, then invite or app link, as in W9InviteService.on_link!
  # but with the stronger FOR UPDATE that signing needs.
  def with_signing_context
    refusal = nil
    EmployeeW9Submission.transaction(requires_new: true) do
      @company = Company.lock.find(@company.id)
      @employee.lock!
      raise MissingPortalAccess, "Contractor not found." unless @employee.company_id == @company.id

      ModuleSwitch.with_open!(@company, W9Digital::KEY) do
        if @invite
          @invite.lock!
          now = Time.current
          # Raised after the commit, so a stale link stays closed.
          refusal = invite_refusal(now)
          yield @invite, now, @invite.otp_verified_at unless refusal
        else
          if !@employee.contractor? || @employee.status == "terminated" || @employee.w9_intake_closed?
            raise MissingPortalAccess, "Contractor not found."
          end

          locked_link, now, verified_at = lock_portal!
          yield locked_link, now, verified_at
        end
      end
    end
    raise refusal if refusal
  end

  def invite_refusal(now)
    unless @invite.employee_id == @employee.id && W9InviteService.open_link?(@invite, @employee, at: now)
      return W9InviteService.unavailable
    end

    W9InviteService.session_refusal(@invite, @session_ref_sha256, at: now)
  end

  def lock_portal!
    authenticated_actor = @actor
    @actor = User.lock.find_by(id: authenticated_actor&.id)
    link = @employee_account_link
    link&.lock!
    unless @actor&.payroll_access_allowed?(deactivate_closed_practice: false) &&
        @actor.deactivated_at == authenticated_actor.deactivated_at && link&.active? && !link.activation_locked? && link.user_id == @actor.id &&
        link.company_id == @company.id && link.employee_id == @employee.id &&
        CompanyFeatures.for(@company).employee_portal_feature?(:tax_forms) &&
        EmployeeLinks.openable?(@actor, link, azp: @portal_claims&.fetch("azp", nil), origin: @origin)
      raise MissingPortalAccess, "Contractor access is unavailable."
    end

    now = Time.current
    second = MfaPolicy.enabled? || MfaPolicy.phone_login?(@actor)
    age = MfaPolicy.factor_age_minutes(@portal_claims, second ? 1 : 0, now: now) if @portal_claims
    expires_at = @portal_claims&.fetch("exp", nil)
    unless @session_ref_sha256.present? && expires_at.is_a?(Integer) && expires_at > now.to_i &&
        age && MfaPolicy.recently_step_up_verified?(@portal_claims, now: now, user: @actor)
      raise PortalVerificationExpired, "Verify your sign-in again."
    end

    [ link, now, now - age.minutes ]
  end

  # Uncached: the check under the lock must see what committed since the first.
  def preview_binding(built, ceremony, token)
    EmployeeW9Submission.uncached { build_preview_binding(built, ceremony, token) }
  end

  def build_preview_binding(built, ceremony, token)
    {
      "token_digest" => EmployeeW9Invite.digest_token(token),
      "session_digest" => @session_ref_sha256,
      "payload_sha256" => built.payload_sha256,
      "ceremony_id" => ceremony.id,
      "ceremony_digest" => ceremony.digest,
      # A W-9 received or a link sent since the review ends this preview.
      "after_submission_id" => EmployeeW9Submission.where(company_id: @company.id, employee_id: @employee.id).maximum(:id),
      "after_invite_id" => EmployeeW9Invite.where(company_id: @company.id, employee_id: @employee.id).maximum(:id)
    }.merge(withdrawn_since)
  end

  # Cancelling a request or quarantining a W-9 ends earlier previews, even one
  # W9Routes couldn't clear because its app link was locked. Counts, left out
  # while zero, so a preview made before either exists keeps the same shape.
  def withdrawn_since
    worker = { company_id: @company.id, employee_id: @employee.id }
    {
      "after_cancelled_requests" => OnboardingFormRequest.w9.where(worker.merge(status: "cancelled")).count.nonzero?,
      "after_quarantined_reviews" => EmployeeW9ReviewRequest.quarantined.where(worker).count.nonzero?
    }.compact
  end

  def validate_preview!(saved, built, ceremony, now)
    binding = preview_binding(built, ceremony, @preview_token)
    return if @preview_token && saved && saved["expires_at"].to_i > now.to_i &&
      saved.slice(*binding.keys) == binding

    raise PayloadMismatch.new("Review the form again before signing.", code: "preview_expired")
  end

  def resolve_ceremony!
    if @ceremony_version_id.present?
      W9CeremonyVersion.find_by(id: @ceremony_version_id) ||
        raise(Error.new("The Form W-9 signing ceremony version could not be found.", field: :ceremony_version_id))
    else
      W9CeremonyVersion.ensure_draft!
    end
  end

  def validate_signature_inputs!(built)
    raise Error.new("Type your full legal name to sign Form W-9.", field: :typed_name) if @typed_name.blank?
    raise Error.new("Typed name must be 120 characters or fewer.", field: :typed_name) if @typed_name.length > 120
    if W9Digital::ENTITY_TAX_CLASSIFICATIONS.include?(built.payload["line3a_tax_classification"]) && @signer_title.blank?
      raise Error.new("Enter your title (for example Owner, Member, or Officer) when signing for a business entity.", field: :signer_title)
    end
    raise Error.new("Signer title must be 80 characters or fewer.", field: :signer_title) if @signer_title && @signer_title.length > 80
    { typed_name: @typed_name, signer_title: @signer_title }.each do |field, value|
      next unless W9Digital.full_tin?(value)

      raise Error.new("Enter the taxpayer ID only in Part I.", field: field)
    end
  end

  def finalize_invite!(now)
    if @invite
      signed_event = {
        "event" => "signed",
        "at" => now.utc.iso8601,
        "ip" => @ip_address.to_s.presence,
        "user_agent" => @user_agent.to_s.truncate(250).presence
      }.compact
      events = Array(@invite.access_events) + [ signed_event ]
      @invite.update!(status: "completed", completed_at: now, access_events: events, **W9Routes::CLEARED)
      return events
    end

    [
      {
        "event" => "signed",
        "at" => now.utc.iso8601,
        "ip" => @ip_address.to_s.presence,
        "user_agent" => @user_agent.to_s.truncate(250).presence,
        "auth_method" => @auth_method
      }.compact
    ]
  end

  def build_storage_key
    date_segment = Time.current.utc.strftime("%Y/%m")
    StagingStoragePolicy.new_key("w9_evidence/company_#{@company.id}/#{date_segment}/#{SecureRandom.uuid}.pdf")
  end

  def reconcile_failed_upload!(storage_key)
    return if storage_key.blank?
    return if EmployeeW9Submission.where(company_id: @company.id, pdf_storage_key: storage_key).exists?

    @storage.delete(storage_key)
  rescue StandardError => error
    begin
      PortalUploadCleanup.find_or_create_by!(company_id: @company.id, file_key: storage_key)
    rescue StandardError => persistence_error
      Rails.logger.error("W-9 PDF cleanup intent unavailable: #{persistence_error.class.name}")
    end
    Rails.logger.error("Rolled back W-9 PDF cleanup scheduled: #{error.class.name}")
  end

  def record_notifications!(review_request)
    PortalNotifications.record!(
      company: @company,
      actor: @actor,
      event_type: "w9_submitted",
      subject: review_request,
      dedupe_key: "w9_submitted:#{review_request.id}",
      metadata: {
        employee_id: @employee.id,
        review_request_id: review_request.id,
        backup_withholding_item2_struck: review_request.submission.backup_withholding_item2_struck?,
        applied_for: review_request.submission.applied_for?
      }
    )
    PortalNotifications.record!(
      company: @company,
      actor: @actor,
      event_type: "w9_status_changed",
      subject: review_request,
      dedupe_key: "w9_status_changed:#{review_request.id}:received",
      metadata: { employee_id: @employee.id, status: "received" }
    )
  rescue StandardError => error
    Rails.logger.warn("[W9SigningService] Notification skipped: #{error.class}")
  end

  def deliver_receipt_email(submission)
    recipient = @invite&.recipient_email || @employee.email
    W9Notifications::InviteEmail.deliver_receipt(
      company: @company,
      email: recipient,
      received_on: submission.received_on,
      submission_id: submission.id
    )
  end
end
