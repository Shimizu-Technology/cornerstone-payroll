# frozen_string_literal: true

# Verification items for onboarding actions a client manager takes (onboarding
# spec v5 §8.1, §8.2). Each item affects pay, so PayPeriodUnverifiedChanges
# lists it before payroll is committed and staff must acknowledge it, whatever
# the company's lifecycle mode. Staff actions record nothing, so staff aren't
# asked to check their own work.
#
# Callers already hold the company lock (EmployeeVerificationItems::Recorder
# takes it again, in the same transaction).
module ManagerActionVerification
  W4_FIELDS = (EmployeeW4Election::PROFILE_ATTRIBUTES + EmployeeW4Election::ELECTION_ONLY_ATTRIBUTES).map(&:to_s).freeze

  module_function

  def client_manager_action?(actor)
    actor.is_a?(User) && actor.client?
  end

  def w4_applied!(request:, actor:, before:, election:)
    return unless client_manager_action?(actor)

    EmployeeVerificationItems::Recorder.record!(
      employee: request.employee, actor: actor, event_kind: "w4_change", source_record: election,
      changed_fields: W4_FIELDS,
      before_values: before ? before.profile_attributes.merge(before.election_only_attributes) : {},
      after_values: election.profile_attributes.merge(election.election_only_attributes),
      effective_on: election.effective_on, affects_pay: true,
      metadata: { source: "client_manager_w4_apply", change_request_id: request.id }
    )
  end

  # Tax IDs are masked by the recorder before they're stored.
  def w9_applied!(review:, actor:, changed_fields:, before_values:, after_values:)
    return unless client_manager_action?(actor)

    EmployeeVerificationItems::Recorder.record!(
      employee: review.employee, actor: actor, event_kind: "contractor_tax_change", source_record: review,
      changed_fields: changed_fields, before_values: before_values, after_values: after_values, affects_pay: true,
      metadata: { source: "client_manager_w9_apply", w9_review_request_id: review.id }
    )
  end

  # For Engage (slice 2): Cornerstone sees every contractor a manager engaged
  # before the payroll that pays them is committed.
  def contractor_engaged!(employee:, actor:, effective_on:)
    return unless client_manager_action?(actor)

    EmployeeVerificationItems::Recorder.record!(
      employee: employee, actor: actor, event_kind: "new_hire", source_record: employee,
      changed_fields: %w[w9_intake_pending status], before_values: { w9_intake_pending: true },
      after_values: { w9_intake_pending: false, status: "active" },
      effective_on: effective_on, affects_pay: true, metadata: { source: "client_manager_engage" }
    )
  end
end
