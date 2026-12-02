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

  Result = Data.define(:submission, :review_request)

  def initialize(
    company:,
    employee:,
    entries:,
    payload_sha256:,
    typed_name:,
    signer_title: nil,
    ceremony_version_id: nil,
    invite: nil,
    employee_account_link: nil,
    auth_method:,
    verified_at:,
    session_ref_sha256:,
    ip_address:,
    user_agent:,
    actor: nil,
    storage: R2StorageService.new
  )
    @company = company
    @employee = employee
    @entries = entries
    @payload_sha256 = payload_sha256.to_s.strip
    @typed_name = typed_name.to_s.strip.gsub(/\s+/, " ")
    @signer_title = signer_title.to_s.strip.gsub(/\s+/, " ").presence
    @ceremony_version_id = ceremony_version_id
    @invite = invite
    @employee_account_link = employee_account_link
    @auth_method = auth_method.to_s
    @verified_at = verified_at
    @session_ref_sha256 = session_ref_sha256
    @ip_address = ip_address.presence || "127.0.0.1"
    @user_agent = user_agent.to_s.truncate(500).presence || "unknown"
    @actor = actor
    @storage = storage
  end

  def call!
    Current.prevent_view_as_side_effects!
    raise ModuleSwitch::Off, "Digital W-9 is not enabled for this company" unless ModuleSwitch.on?(@company, W9Digital::KEY)
    raise Error.new("Digital Form W-9 applies only to 1099 contractors.", field: :employee_id) unless @employee.contractor?

    ceremony = resolve_ceremony!
    unless ceremony.usable_for_company?(@company)
      raise GateBlocked.new(
        "Electronic Form W-9 signing requires counsel-approved wording (tracker item 12c) and recorded Guam DRT confirmation.",
        code: "w9_ceremony_not_approved"
      )
    end

    built = W9PayloadBuilder.new(@entries).call!
    if @payload_sha256.blank? || !ActiveSupport::SecurityUtils.secure_compare(@payload_sha256, built.payload_sha256)
      raise PayloadMismatch.new("Your Form W-9 entries changed since review. Review your entries and sign again.", code: "payload_sha256_mismatch")
    end

    validate_signature_inputs!(built)

    now = Time.current
    received_on = PayrollBusinessClock.date_for(now)
    requester = [ @company.name, @company.full_address ].compact_blank.join("\n")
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

    EmployeeW9Submission.transaction do
      Company.lock.find(@company.id)
      @employee.lock!
      ModuleSwitch.with_open!(@company, W9Digital::KEY) do
        events_snapshot = finalize_invite!(now)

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
            tin_encrypted: built.formatted_tin,
            typed_name: @typed_name,
            signer_title: @signer_title,
            signed_at: now,
            received_on: received_on,
            ip_address: @ip_address,
            user_agent: @user_agent,
            session_ref_sha256: @session_ref_sha256,
            auth_method: @auth_method,
            verified_at: @verified_at,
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
    end

    deliver_receipt_email(submission)
    Result.new(submission: submission, review_request: review_request)
  rescue StandardError
    reconcile_failed_upload!(uploaded_key) if uploaded_key
    raise
  end

  private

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
    raise Error.new("Verification timestamp is required before signing.", field: :base) if @verified_at.blank?
  end

  def finalize_invite!(now)
    if @invite
      @invite.lock!
      W9InviteService.ensure_invite_usable!(@invite, at: now)
      signed_event = {
        "event" => "signed",
        "at" => now.utc.iso8601,
        "ip" => @ip_address.to_s.presence,
        "user_agent" => @user_agent.to_s.truncate(250).presence
      }.compact
      events = Array(@invite.access_events) + [ signed_event ]
      @invite.update!(status: "completed", completed_at: now, otp_session_digest: nil, access_events: events)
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
