# frozen_string_literal: true

class W4ReviewSubmission
  def self.call!(employee:, actor:, attributes:)
    new(employee: employee, actor: actor).paper!(attributes)
  end

  # W4-4 supplies the signing ceremony and writes the signature in this block
  # after the company, employee, and previous pending request are locked.
  # keep_invite: the emailed W-4 link that is signing; every other open link
  # for the worker closes (W4Routes), whichever route signed.
  def self.signed!(employee:, actor:, link:, keep_invite: nil, &create_signature)
    new(employee: employee, actor: actor).signed!(link, keep_invite: keep_invite, &create_signature)
  end

  def self.invalid_paper!(employee:, actor:, values:, reason:)
    new(employee: employee, actor: actor).record_invalid_paper!(values, reason:)
  end

  def record_invalid_paper!(values, reason:)
    values = values.stringify_keys
    prior = EmployeeChangeRequest.w4.rejected.where(company_id: employee.company_id, employee_id: employee.id,
      requested_by_id: actor.id).find_by(proposed_changes: values.as_json, review_notes: { reason: reason }.to_json)
    return prior if prior

    identity_fields = EmployeeW4Signature::SIGNER_FIELDS - [ "middle_initial" ]
    request = EmployeeChangeRequest.create!(company_id: employee.company_id, employee: employee, requested_by: actor,
      request_kind: "w4", status: :rejected, reviewed_by: actor, reviewed_at: Time.current,
      review_notes: { reason: reason }.to_json, proposed_changes: values,
      original_values: {
        "election_id" => employee.w4_election_on(values.fetch("received_on").to_date)&.id,
        "election_history_through_id" => employee.employee_w4_elections.maximum(:id),
        "paper_identity" => employee.slice(*identity_fields)
          .merge("middle_initial" => employee.middle_name.to_s.first, "ssn_last4" => employee.ssn_last_four)
      })
    AuditLog.record!(user: actor, company_id: employee.company_id, action: "employee_w4#invalid",
      record_type: "EmployeeChangeRequest", record_id: request.id, event_category: "compliance",
      metadata: { employee_id: employee.id, reason: reason })
    PortalNotifications.w4_decided!(request, actor: actor, invalid_reason: reason)
    request
  end

  def initialize(employee:, actor:)
    @employee = employee
    @actor = actor
  end

  def paper!(attributes)
    with_submission_lock do |company|
      current_actor = User.lock.find_by(id: actor.id)
      company.company_assignments.where(user_id: actor.id).lock.load
      unless current_actor&.client? && !current_actor.client_viewer? &&
          current_actor.payroll_access_allowed?(deactivate_closed_practice: false) &&
          current_actor.can_access_company?(employee.company_id) && !company.test_workspace_read_only?
        raise W4ReviewDecision::AccessDenied, "A client manager with access to this employee must submit the paper W-4."
      end
      values = W4PaperEntryService.new(employee: employee, attributes: attributes, actor: actor).prepare_for_review!
      begin
        W4LockInGuard.check!(employee: employee, values: values, on: values.fetch(:received_on).to_date)
      rescue W4LockInGuard::Decrease => error
        next record_invalid_paper!(values, reason: error.reason)
      end
      W4Routes.close_others!(employee: employee, reason: "paper_received", actor: current_actor)
      if CompanyFeatures.for(company).client_managed_employee_lifecycle? &&
          !EmployeeProfileIdentity.own_record_for_client_managed?(employee, current_actor)
        apply_client_managed!(values, attributes.to_h.symbolize_keys[:w4_effective_on])
      else
        submit!(values)
      end
    end
  end

  def signed!(link, keep_invite: nil)
    with_submission_lock do
      previous = supersede_pending!
      signature = yield employee
      # A W-4 signed on an emailed link was the employee's own act: the
      # manager who sent the link stays requested_by, but the closes, the
      # audit and the alerts name the employee.
      closer = signature.emailed_link? ? AuditActor.employee(employee) : actor
      W4Routes.close_others!(employee: employee, reason: "signed_elsewhere", keep: keep_invite, actor: closer)
      submit!(signature.election_attributes, previous: previous, signature: signature, link: link)
    end
  end

  private

  attr_reader :employee, :actor

  def with_submission_lock
    Current.prevent_view_as_side_effects!
    EmployeeChangeRequest.transaction do
      company = Company.lock.find(employee.company_id)
      employee.lock!
      ModuleSwitch.with_open!(company, W4PaperEntryService::KEY) { yield company }
    end
  end

  def supersede_pending!
    previous = EmployeeChangeRequest.w4.pending.lock.find_by(company_id: employee.company_id, employee_id: employee.id)
    previous&.update!(status: :superseded, reviewed_by: nil, reviewed_at: nil)
    previous
  end

  def submit!(values, previous: nil, signature: nil, link: nil)
    values = values.stringify_keys
    if signature.nil?
      previous = EmployeeChangeRequest.w4.pending.lock.find_by(company_id: employee.company_id, employee_id: employee.id)
      return previous if previous&.requested_by_id == actor.id && previous.proposed_changes == values.as_json

      previous&.update!(status: :superseded, reviewed_by: nil, reviewed_at: nil)
    end

    request = EmployeeChangeRequest.new(
      company_id: employee.company_id, employee: employee, requested_by: actor, request_kind: "w4",
      requested_by_link: link, employee_w4_signature: signature, supersedes_w4_request: previous,
      proposed_changes: values, original_values: {
        election_id: employee.w4_election_on(values.fetch("received_on").to_date)&.id,
        election_history_through_id: employee.employee_w4_elections.maximum(:id)
      }
    )
    unless signature
      identity_fields = EmployeeW4Signature::SIGNER_FIELDS - [ "middle_initial" ]
      request.original_values["paper_identity"] = employee.slice(*identity_fields)
        .merge("middle_initial" => employee.middle_name.to_s.first, "ssn_last4" => employee.ssn_last_four)
    end
    timing = request.w4_timing
    request.original_values = request.original_values.merge(
      "first_w4" => timing.timing.first_w4?, "due_on" => timing.due_on.iso8601,
      "exempt_renewal_deadline" => timing.renewal_deadline&.iso8601
    )
    request.save!
    # An emailed-link signature has no signed-in submitter. Naming the sender
    # as its actor would keep them out of their own "waiting for review" alert.
    emailed = signature&.emailed_link?
    PortalNotifications.w4_submitted!(request, actor: emailed ? nil : actor)
    submitter = emailed ? { user: nil, actor: AuditActor.employee(employee) } : { user: actor }
    AuditLog.record!(**submitter, company_id: employee.company_id, action: "employee_w4#submitted",
      record_type: "EmployeeChangeRequest", record_id: request.id, subject_name: employee.full_name,
      event_category: "compliance", metadata: { employee_id: employee.id, superseded_request_id: previous&.id }.compact)
    request
  end

  def apply_client_managed!(values, effective_on)
    timing = W4ReviewTiming.new(employee: employee, values: values)
    target = timing.selected_target!(effective_on: effective_on)
    begin
      W4LockInGuard.check_payroll!(employee: employee, values: values, on: target.pay_date || target.effective_on)
    rescue W4LockInGuard::InvalidElection => error
      return record_invalid_paper!(values, reason: error.reason)
    end
    before = employee.w4_election_on(target.pay_date || target.effective_on)
    election = timing.append!(actor: actor, source: "client_direct", target: target)
    W4HrTasks.complete!(employee, on: values.fetch(:received_on).to_date)
    PortalNotifications.w4_paper_applied!(employee, election, pay_date: target.pay_date)
    EmployeeVerificationItems::Recorder.record!(
      employee: employee, actor: actor, event_kind: "w4_change", source_record: election,
      changed_fields: (EmployeeW4Election::PROFILE_ATTRIBUTES + EmployeeW4Election::ELECTION_ONLY_ATTRIBUTES).map(&:to_s),
      before_values: before ? before.profile_attributes.merge(before.election_only_attributes) : {},
      after_values: election.profile_attributes.merge(election.election_only_attributes),
      effective_on: election.effective_on
    )
    election
  end
end
