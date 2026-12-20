# frozen_string_literal: true

# Uploads a signed paper Form W-9 supplemental scan behind hr.w9_digital +
# hr.signed_form_uploads (no counsel or DRT gate) and links an append-only
# EmployeeW9Submission (source = paper_upload) + pending review request.
class W9PaperUploadService
  Result = Data.define(:upload, :submission, :review_request)

  def initialize(
    company:,
    employee:,
    actor:,
    file:,
    received_on:,
    legibility_confirmed:,
    replaces_upload_id: nil,
    notes: nil,
    storage: R2StorageService.new,
    ip_address: nil,
    user_agent: nil
  )
    @company = company
    @employee = employee
    @actor = actor
    @file = file
    @received_on = received_on
    @legibility_confirmed = legibility_confirmed
    @replaces_upload_id = replaces_upload_id
    @notes = notes
    @storage = storage
    @ip_address = ip_address
    @user_agent = user_agent
  end

  def call!(&revalidate_write_access)
    refuse_closed_intake!
    submission = nil
    review_request = nil
    upload = SignedFormUploadService.new(
      company: @company,
      employee: @employee,
      actor: @actor,
      form_kind: "w9",
      file: @file,
      received_on: @received_on,
      legibility_confirmed: @legibility_confirmed,
      replaces_upload_id: @replaces_upload_id,
      notes: @notes,
      storage: @storage,
      ip_address: @ip_address,
      user_agent: @user_agent
    ).call!(after_record: ->(scan) { submission, review_request = record_submission!(scan) }, &revalidate_write_access)

    Result.new(upload: upload, submission: submission, review_request: review_request)
  end

  private

  # Close intake ends the W-9 request for good (onboarding spec v5 §4): like
  # sending and signing, a paper W-9 can't reopen it. Checked before the file
  # is stored, and again under the employee lock.
  def refuse_closed_intake!
    return unless @employee.w9_intake_closed?

    raise SignedFormUploadService::Error.new("This W-9 request was closed. Add the contractor again to record a W-9.",
      field: :employee_id, code: "w9_intake_closed")
  end

  # Runs inside SignedFormUploadService's transaction, which already holds the
  # company and then the employee.
  def record_submission!(upload)
    refuse_closed_intake!
    W9Routes.close_others!(employee: @employee, reason: "paper_received", actor: @actor)
    EmployeeW9ReviewRequest.where(company_id: @company.id, employee_id: @employee.id, status: "pending")
      .lock.find_each do |existing|
        existing.update!(status: "superseded")
      end

    payload = QuickbooksHistory::CanonicalJson.normalize(
      "form_revision" => W9Digital::FORM_REVISION,
      "paper_upload_id" => upload.id,
      "received_on" => upload.received_on.iso8601,
      "original_filename" => upload.original_filename,
      "sha256" => upload.sha256,
      "replaces_upload_id" => upload.replaces_upload_id
    )

    submission = EmployeeW9Submission.create!(
      company: @company,
      employee: @employee,
      source: "paper_upload",
      form_revision: W9Digital::FORM_REVISION,
      signed_form_upload: upload,
      upload_form_kind: "w9",
      payload: payload,
      payload_sha256: Digest::SHA256.hexdigest(JSON.generate(payload)),
      received_on: upload.received_on,
      ip_address: @ip_address,
      user_agent: @user_agent.to_s.truncate(500).presence,
      access_events: [
        {
          "event" => "paper_uploaded",
          "at" => Time.current.utc.iso8601,
          "uploaded_by_id" => @actor.id
        }
      ]
    )

    review_request = EmployeeW9ReviewRequest.create!(
      company: @company,
      employee: @employee,
      submission: submission,
      status: "pending"
    )

    PortalNotifications.record!(
      company: @company,
      actor: @actor,
      event_type: "w9_submitted",
      subject: review_request,
      dedupe_key: "w9_submitted:#{review_request.id}",
      metadata: { employee_id: @employee.id, review_request_id: review_request.id, paper_upload: true }
    )
    [ submission, review_request ]
  end
end
