# frozen_string_literal: true

class W9ReviewDecision
  class AccessDenied < StandardError; end
  class Conflict < StandardError; end
  class Invalid < StandardError; end
  # A check Apply needs can't run right now (the TIN fingerprint key can't be
  # read). Nothing changed; try again later (503).
  class Unavailable < StandardError; end

  # What a client manager sees when a W-9 needs staff to apply it.
  STAFF_REVIEW_ONLY = "Cornerstone will review this one."

  def initialize(review_request:, actor:)
    @review_request = review_request
    @actor = actor
  end

  # tin_replacement: { confirmed: true, reason: "...", on_file_version: "..." }
  # when the W-9's taxpayer ID replaces a different one on file
  # (W9ApplyGuards; on_file_version comes from the review details).
  def apply!(name: {}, profile_matches_scan: false, profile_version: nil, tin_replacement: nil, &revalidate_write_access)
    Current.prevent_view_as_side_effects!
    @tin_replacement = tin_replacement.to_h.symbolize_keys
    company = @review_request.company
    raise ModuleSwitch::Off, "Digital W-9 is not enabled for this company" unless ModuleSwitch.on?(company, W9Digital::KEY)

    now = Time.current
    EmployeeW9ReviewRequest.transaction(requires_new: true) do
      company = lock_company!(company)
      employee = Employee.where(company_id: company.id).lock.find(@review_request.employee_id)
      review = locked_review(company, employee)
      raise Conflict, "This W-9 review has already been decided." unless review.pending?
      revalidate_actor!(company, review, approve: true, &revalidate_write_access)
      # A client's new-hire request isn't a contractor until it's decided
      # (onboarding spec v3 §5.2), e.g. a paper W-9 uploaded before approval.
      raise Invalid, "Approve or reject the client's request first." if employee.portal_pending_approval?

      submission = review.submission
      ModuleSwitch.with_open!(company, W9Digital::KEY) do
        if submission.paper_upload?
          profile = W9ReviewIdentity.paper_profile(employee)
          unless profile_matches_scan == true && profile[:masked_tin].present? && profile_version == profile[:version]
            raise Invalid, "Confirm that the current contractor profile matches the signed scan."
          end
          apply_paper_upload!(employee: employee, review: review, now: now)
        elsif submission.applied_for?
          apply_applied_for!(employee: employee, review: review, submission: submission, now: now)
        else
          apply_complete_tin!(employee: employee, review: review, submission: submission, name: name, now: now)
        end
      end
      review
    end
  end

  def reject!(reason:, notes: nil, &revalidate_write_access)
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
    EmployeeW9ReviewRequest.transaction(requires_new: true) do
      company = lock_company!(company)
      employee = Employee.where(company_id: company.id).lock.find(@review_request.employee_id)
      review = locked_review(company, employee)
      raise Conflict, "This W-9 review has already been decided." unless review.pending?
      revalidate_actor!(company, review, &revalidate_write_access)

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
    W9ApplyGuards.check_paper!(employee: employee)
    before_on_file = employee.w9_on_file?
    employee.update!(w9_on_file: true)
    complete_review!(employee, review, now)
    ManagerActionVerification.w9_applied!(review: review, actor: @actor, changed_fields: %w[w9_on_file],
      before_values: { w9_on_file: before_on_file }, after_values: { w9_on_file: true })
    audit_applied!(review, action: "employee_w9#applied", extra: { source: "paper_upload", profile_matches_scan: true })
    record_decision_notifications!(review, event_type: "w9_applied", status_label: "on_file")
  end

  # Plan §3.10 & §5.10 "Applied For" rule: never sets w9_on_file = true; if a
  # complete W-9 was already on file, explicitly sets w9_on_file = false so
  # PAYEE_W9_MISSING re-raises and Form1099InputsFingerprint invalidates.
  def apply_applied_for!(employee:, review:, submission:, now:)
    before_on_file = employee.w9_on_file?
    employee.update!(w9_on_file: false) if employee.w9_on_file?
    employee.employee_document_requirements.linked_contractor_tax_forms.find_each do |requirement|
      requirement.update!(status: "missing", employee_w9_submission: nil, reviewed_by: nil, reviewed_at: nil, review_note: nil)
    end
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
    ManagerActionVerification.w9_applied!(review: review, actor: @actor, changed_fields: %w[w9_on_file],
      before_values: { w9_on_file: before_on_file }, after_values: { w9_on_file: false })
    record_decision_notifications!(review, event_type: "w9_status_changed", status_label: "applied_for_pending_tin")
  end

  def apply_complete_tin!(employee:, review:, submission:, name:, now:)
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

    if W9ReviewIdentity.proposed_name(employee, submission)
      attrs.merge!(W9ReviewIdentity.confirmed_name!(name, payload.fetch("line1_name")))
    end
    if classification == "individual_sole_proprietor" && tin_type.in?(%w[ssn itin])
      attrs.merge!(contractor_type: "individual", business_name: payload["line2_business_name"].presence, contractor_ein: nil)
    else
      attrs.merge!(contractor_type: "business", business_name: payload.fetch("line1_name"))
    end

    replacement = nil
    before_values = nil
    EmployeeTaxIdHistory.with_audited_w9_apply_tin(review, actor: @actor) do |verified_tin|
      replacement = W9ApplyGuards.check!(employee: employee, verified_tin: verified_tin, replacement: @tin_replacement)
      attrs[tin_type == "ein" ? :contractor_ein : :ssn_encrypted] = verified_tin
      before_values = Rails.logger.silence { attrs.keys.index_with { |field| employee.public_send(field) } }
      Rails.logger.silence { employee.update!(attrs) }
    end
    complete_review!(employee, review, now)
    audit_applied!(review, action: "employee_w9#applied", extra: {
      tin_type: tin_type,
      backup_withholding_item2_struck: submission.backup_withholding_item2_struck?,
      w9_on_file: true
    }.merge(replacement ? { tin_replaced: true, previous_tin_last4: replacement[:previous_last4],
      tin_replacement_reason: replacement[:reason] }.merge(W9Notifications::TinReplacedNotice.recipient_metadata(employee)) : {}))
    changed = attrs.keys.select { |field| before_values[field] != attrs[field] }
    ManagerActionVerification.w9_applied!(review: review, actor: @actor, changed_fields: changed.map(&:to_s),
      before_values: before_values.slice(*changed), after_values: attrs.slice(*changed))
    # The applied audit above (tin_replaced: true, with the recipient
    # snapshotted) is the durable record that the contractor's notice is
    # owed; the job sends it, and its recurring sweep retries any the job
    # missed (W9Notifications::TinReplacedNotice).
    W9Notifications::TinReplacedNotice.enqueue_after_commit(review) if replacement
    record_decision_notifications!(review, event_type: "w9_applied", status_label: "on_file")
  end

  # The company row, locked. A client manager's decision first takes the
  # organization lock FOR SHARE and checks the client portal entitlement again
  # inside it (PlatformEntitlements.with_portal_write_locks), so a plan change
  # that removes the portal can't land between the check and the write.
  def lock_company!(company)
    return Company.lock.find(company.id) unless @actor&.client?

    OrganizationLock.lock_all!([ company.organization_id ], mode: "FOR SHARE", return_records: false)
    locked = Company.lock.find(company.id)
    if locked.organization_id != company.organization_id
      raise ModuleSwitch::OrganizationChanged, "Company ##{locked.id} organization changed while acquiring locks"
    end
    PlatformEntitlements.require_module!(locked, PlatformEntitlements::CLIENT_PORTAL_MODULE)
    locked
  end

  # The review row, locked, bound to the locked company and employee so every
  # check after this reads the rows it locked.
  def locked_review(company, employee)
    review = EmployeeW9ReviewRequest.where(company_id: company.id).lock.find(@review_request.id)
    review.association(:company).target = company
    review.association(:employee).target = employee
    review
  end

  # Asked again under the company, employee and review locks. Marking a W-9
  # invalid needs a reviewer; applying one also needs evidence a client manager
  # can rely on (EmployeeW9ReviewRequest#approvable_by?).
  #
  # Every read here is fresh (no query cache, no profile cache), so the locked
  # actor's organization, assignments and identity checks come from the rows
  # as they stand now, not from earlier in the request.
  def revalidate_actor!(company, review, approve: false)
    allowed, reviewable = ActiveRecord::Base.uncached do
      CompanyFeatures.without_cache do
        @actor = if block_given?
          yield
        else
          actor = User.lock.find_by(id: @actor&.id)
          company.company_assignments.where(user_id: actor&.id).lock.load
          actor
        end
        reviewable = review.reviewable_by?(@actor)
        [ approve ? reviewable && review.approvable_by?(@actor) : reviewable, reviewable ]
      end
    end
    return if allowed
    raise AccessDenied, STAFF_REVIEW_ONLY if approve && reviewable

    raise AccessDenied, "Client configuration access required to decide Form W-9 reviews."
  end

  def complete_review!(employee, review, now)
    review.update!(status: "applied", reviewed_by: @actor, reviewed_at: now, applied_at: now)
    EmployeeW9ReviewRequest.where(company_id: employee.company_id, employee_id: employee.id).applied_for_follow_up.update_all(status: "superseded", updated_at: now)

    requirement = employee.employee_document_requirements.find_by(requirement_type: "contractor_tax_form")
    if requirement.nil? && employee.document_readiness_required?
      requirement = employee.employee_document_requirements.build(company_id: employee.company_id,
        requirement_type: "contractor_tax_form", label: "Signed contractor tax form", required_for_payroll: true,
        due_on: employee.hire_date, created_by: @actor)
    end
    return unless requirement && !requirement.satisfied?

    requirement.update!(status: "verified", employee_w9_submission: review.submission, reviewed_by: @actor,
      reviewed_at: now, review_note: "Verified via applied Form W-9 review ##{review.id}")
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
    raise Invalid, "Remove taxpayer IDs from the review note." if W9Digital.full_tin?(text)

    HrTaskEvidence.reject_identifiers!(text)
  rescue HrTaskWriter::Invalid => error
    raise Invalid, error.message
  end
end
