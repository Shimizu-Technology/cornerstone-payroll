# frozen_string_literal: true

class W4ReviewDecision
  class Conflict < StandardError; end
  class AccessDenied < StandardError; end

  # What a client manager sees when a W-4 needs staff to apply it.
  STAFF_REVIEW_ONLY = "Cornerstone will review this one."

  INVALID_REASONS = {
    "employee_says_false" => "The employee said this form was incorrect",
    "identity_doubt" => "The signer's identity could not be verified",
    "not_current_edition" => "The form edition was out of date",
    "lock_in_decrease" => "The form does not increase agency-required withholding",
    "lock_in_release_requires_new_form" => "This form was signed or received before the agency release took effect",
    "other" => "The form could not be used"
  }.freeze

  def initialize(request)
    @request = request
  end

  def apply!(actor:, effective_on:, target_pay_date:, confirmed_election_id:)
    timing = request.w4_timing
    target = timing.selected_target!(effective_on: effective_on, target_pay_date: target_pay_date)
    date = target.pay_date || target.effective_on
    begin
      W4LockInGuard.check_payroll!(employee: request.employee, values: request.proposed_changes, on: date)
    rescue W4LockInGuard::InvalidElection => error
      return reject!(actor: actor, reason: error.reason, note: nil)
    end
    current = request.employee.w4_election_on(date)
    expected = original_election_on(date)
    confirmed = confirmed_election_id.present? && confirmed_election_id.to_s == (current&.id&.to_s || "none")
    if expected&.id != current&.id && !confirmed
      raise Conflict, "Withholding changed after this W-4 was received. Compare the current election and confirm before applying."
    end

    source = request.employee_w4_signature_id ? "employee_esigned" : "paper"
    before = current
    election = timing.append!(actor: actor, source: source, target: target)
    ManagerActionVerification.w4_applied!(request: request, actor: actor, before: before, election: election)
    request.update!(status: :approved, reviewed_by: actor, reviewed_at: Time.current)
    W4HrTasks.complete!(request.employee, on: timing.received_on)
    PortalNotifications.w4_decided!(request, actor: actor, pay_date: target.pay_date, effective_on: election.effective_on)
    election
  end

  def reject!(actor:, reason:, note:)
    note = note.to_s.strip.presence
    validate_rejection!(reason, note)
    request.update!(status: :rejected, reviewed_by: actor, reviewed_at: Time.current,
      review_notes: { reason: reason, note: note }.compact.to_json)
    prior = request.supersedes_w4_request
    reinstated = prior&.lock!&.superseded? && prior.w4?
    prior.update!(status: :pending, reviewed_by: nil, reviewed_at: nil) if reinstated
    apply_expired_lapse!
    AuditLog.record!(user: actor, company_id: request.company_id, action: "employee_w4#invalid",
      record_type: "EmployeeChangeRequest", record_id: request.id, event_category: "compliance",
      metadata: { employee_id: request.employee_id, reason: reason, reinstated_request_id: (prior.id if reinstated) }.compact)
    PortalNotifications.w4_decided!(request, actor: actor, invalid_reason: reason)
    request
  end

  def original_election_on(date)
    if request.original_values.key?("election_history_ids")
      ids = Array(request.original_values["election_history_ids"]).filter_map { |id| Integer(id, exception: false) }
      return nil if ids.empty?

      candidates = request.employee.employee_w4_elections.where(id: ids)
        .where("effective_on <= ?", date)
        .where("w4_signed_on IS NULL OR w4_signed_on <= ?", date)
        .index_by(&:id)
      return ids.lazy.filter_map { |id| candidates[id] }.first
    end

    history_through = request.original_values["election_history_through_id"]
    if request.original_values.key?("election_history_through_id")
      return nil unless history_through

      request.employee.employee_w4_elections.where(id: ..history_through).effective_on(date)
        .where("w4_signed_on IS NULL OR w4_signed_on <= ?", date).first
    else
      request.employee.employee_w4_elections.find_by(id: request.original_values["election_id"])
    end
  end

  private

  attr_reader :request

  def validate_rejection!(reason, note)
    unless INVALID_REASONS.key?(reason)
      raise W4PaperEntryService::Error.new("Choose an invalid W-4 reason", field: :reason)
    end
    if reason == "other" && note.blank?
      raise W4PaperEntryService::Error.new("Explain why the W-4 is invalid", field: :note)
    end
    if note.to_s.length > 500
      raise W4PaperEntryService::Error.new("The note must be 500 characters or fewer", field: :note)
    end
    HrTaskEvidence.reject_identifiers!(note)
  rescue HrTaskWriter::Invalid => error
    raise W4PaperEntryService::Error.new(error.message, field: :note)
  end

  def apply_expired_lapse!
    return unless request.proposed_changes["withholding_exempt"] == true

    W4ExemptLapseService.lapse_expired_employee!(employee: request.employee)
  end
end
