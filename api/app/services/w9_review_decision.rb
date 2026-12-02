# frozen_string_literal: true

class W9ReviewDecision
  class AccessDenied < StandardError; end
  class Conflict < StandardError; end
  class Invalid < StandardError; end

  def initialize(review_request:, actor:)
    @review_request = review_request
    @actor = actor
  end

  def apply!
    Current.prevent_view_as_side_effects!
    company = @review_request.company
    raise ModuleSwitch::Off, "Digital W-9 is not enabled for this company" unless ModuleSwitch.on?(company, W9Digital::KEY)

    now = Time.current
    EmployeeW9ReviewRequest.transaction do
      Company.lock.find(company.id)
      employee = Employee.where(company_id: company.id).lock.find(@review_request.employee_id)
      review = EmployeeW9ReviewRequest.where(company_id: company.id).lock.find(@review_request.id)
      raise Conflict, "This W-9 review has already been decided." unless review.pending?
      raise AccessDenied, "Client configuration access required to decide Form W-9 reviews." unless review.reviewable_by?(@actor)

      submission = review.submission
      ModuleSwitch.with_open!(company, W9Digital::KEY) do
        if submission.paper_upload?
          apply_paper_upload!(employee: employee, review: review, now: now)
        elsif submission.applied_for?
          apply_applied_for!(employee: employee, review: review, submission: submission, now: now)
        else
          apply_complete_tin!(employee: employee, review: review, submission: submission, now: now)
        end
      end
      review
    end
  end

  def reject!(reason:, notes: nil)
    Current.prevent_view_as_side_effects!
    company = @review_request.company
    raise ModuleSwitch::Off, "Digital W-9 is not enabled for this company" unless ModuleSwitch.on?(company, W9Digital::KEY)

    reason_code = reason.to_s.strip
    unless W9Digital::INVALID_REASONS.key?(reason_code)
      raise Invalid, "Select a valid reason for marking this Form W-9 invalid."
    end
    clean_notes = notes.to_s.strip.presence
    raise Invalid, "Enter a note explaining why this Form W-9 cannot be used." if reason_code == "other" && clean_notes.blank?
    raise Invalid, "Review note must be 500 characters or fewer." if clean_notes && clean_notes.length > 500
    validate_no_identifiers!(clean_notes) if clean_notes

    now = Time.current
    EmployeeW9ReviewRequest.transaction do
      Company.lock.find(company.id)
      Employee.where(company_id: company.id).lock.find(@review_request.employee_id)
      review = EmployeeW9ReviewRequest.where(company_id: company.id).lock.find(@review_request.id)
      raise Conflict, "This W-9 review has already been decided." unless review.pending?
      raise AccessDenied, "Client configuration access required to decide Form W-9 reviews." unless review.reviewable_by?(@actor)

      ModuleSwitch.with_open!(company, W9Digital::KEY) do
        review.update!(
          status: "rejected",
          reviewed_by: @actor,
          reviewed_at: now,
          review_reason_code: reason_code,
          review_notes: clean_notes
        )

        AuditLog.record!(
          user: @actor,
          company_id: company.id,
          organization_id: company.organization_id,
          action: "employee_w9#invalid",
          record_type: "EmployeeW9ReviewRequest",
          record_id: review.id,
          event_category: "compliance",
          metadata: {
            employee_id: review.employee_id,
            submission_id: review.employee_w9_submission_id,
            reason_code: reason_code
          }
        )

        record_decision_notifications!(review, event_type: "w9_invalid", status_label: "invalid")
      end
      review
    end
  end

  private

  def apply_paper_upload!(employee:, review:, now:)
    employee.update!(w9_on_file: true)
    mark_document_requirements_if_attached!(employee, review, now)
    review.update!(status: "applied", reviewed_by: @actor, reviewed_at: now, applied_at: now)
    audit_applied!(review, action: "employee_w9#applied", extra: { source: "paper_upload" })
    record_decision_notifications!(review, event_type: "w9_applied", status_label: "on_file")
  end

  # Plan §3.10 & §5.10 "Applied For" rule: never sets w9_on_file = true; if a
  # complete W-9 was already on file, explicitly sets w9_on_file = false so
  # PAYEE_W9_MISSING re-raises and Form1099InputsFingerprint invalidates.
  def apply_applied_for!(employee:, review:, submission:, now:)
    employee.update!(w9_on_file: false) if employee.w9_on_file?
    due_on = review.tin_follow_up_due_on || (submission.received_on + W9Digital::APPLIED_FOR_FOLLOW_UP_DAYS.days)
    review.update!(
      status: "applied_for_pending_tin",
      reviewed_by: @actor,
      reviewed_at: now,
      applied_at: now,
      tin_follow_up_due_on: due_on
    )
    audit_applied!(review, action: "employee_w9#applied_for_exception", extra: {
      tin_follow_up_due_on: due_on.iso8601,
      w9_on_file: false
    })
    record_decision_notifications!(review, event_type: "w9_status_changed", status_label: "applied_for_pending_tin")
  end

  def apply_complete_tin!(employee:, review:, submission:, now:)
    verified_tin = submission.read_verified_tin!
    raise Invalid, "Original TIN could not be verified against the signed Form W-9." if verified_tin.blank?

    payload = submission.payload
    classification = payload.fetch("line3a_tax_classification")
    tin_type = submission.tin_type
    attrs = {
      address_line1: payload.fetch("line5_address"),
      address_line2: nil,
      city: payload.fetch("line6_city"),
      state: payload.fetch("line6_state"),
      zip: payload.fetch("line6_zip"),
      w9_on_file: true
    }

    if classification == "individual_sole_proprietor" && tin_type.in?(%w[ssn itin])
      first_name, middle_name, last_name = split_individual_name(payload.fetch("line1_name"), employee)
      attrs.merge!(
        contractor_type: "individual",
        first_name: first_name,
        middle_name: middle_name,
        last_name: last_name,
        business_name: payload["line2_business_name"].presence,
        ssn_encrypted: verified_tin,
        contractor_ein: nil
      )
    else
      attrs.merge!(
        contractor_type: "business",
        business_name: payload["line2_business_name"].presence || payload.fetch("line1_name"),
        contractor_ein: verified_tin
      )
      # For corporations/LLCs/partnerships, Line 1 is the legal entity name.
      attrs[:business_name] = payload.fetch("line1_name") if classification != "individual_sole_proprietor"
    end

    Rails.logger.silence { employee.update!(attrs) }
    mark_document_requirements_if_attached!(employee, review, now)
    review.update!(status: "applied", reviewed_by: @actor, reviewed_at: now, applied_at: now)
    audit_applied!(review, action: "employee_w9#applied", extra: {
      tin_type: tin_type,
      backup_withholding_item2_struck: submission.backup_withholding_item2_struck?,
      w9_on_file: true
    })
    record_decision_notifications!(review, event_type: "w9_applied", status_label: "on_file")
  end

  def split_individual_name(line1, employee)
    parts = line1.to_s.strip.split(/\s+/)
    return [ employee.first_name, employee.middle_name, parts.first ] if parts.size == 1
    return [ parts.first, nil, parts.last ] if parts.size == 2

    [ parts.first, parts[1..-2].join(" "), parts.last ]
  end

  def mark_document_requirements_if_attached!(employee, review, now)
    employee.employee_document_requirements.where(requirement_type: "contractor_tax_form").unresolved.find_each do |req|
      next if req.client_document_id.blank?

      req.update!(
        status: "verified",
        reviewed_by: @actor,
        reviewed_at: now,
        review_note: "Verified via applied Form W-9 review ##{review.id}"
      )
    end
  end

  def audit_applied!(review, action:, extra: {})
    AuditLog.record!(
      user: @actor,
      company_id: review.company_id,
      organization_id: review.company.organization_id,
      action: action,
      record_type: "EmployeeW9ReviewRequest",
      record_id: review.id,
      event_category: "compliance",
      metadata: {
        employee_id: review.employee_id,
        submission_id: review.employee_w9_submission_id
      }.merge(extra)
    )
  end

  def record_decision_notifications!(review, event_type:, status_label:)
    PortalNotifications.record!(
      company: review.company,
      actor: @actor,
      event_type: "w9_status_changed",
      subject: review,
      dedupe_key: "w9_status_changed:#{review.id}:#{status_label}",
      metadata: { employee_id: review.employee_id, status: status_label }
    )
    if review.employee.employee_account_links.active.exists? && event_type.in?(%w[w9_applied w9_invalid])
      PortalNotifications.record!(
        company: review.company,
        actor: @actor,
        event_type: event_type,
        subject: review,
        dedupe_key: "#{event_type}:#{review.id}",
        metadata: { employee_id: review.employee_id, invalid_reason: review.review_reason_code }.compact
      )
    end
  rescue StandardError => error
    Rails.logger.warn("[W9ReviewDecision] Notification skipped: #{error.class}")
  end

  def validate_no_identifiers!(text)
    HrTaskEvidence.reject_identifiers!(text)
  rescue HrTaskWriter::Invalid => error
    raise Invalid, error.message
  end
end
