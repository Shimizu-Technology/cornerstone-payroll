# frozen_string_literal: true

# "This reached the wrong person" (onboarding spec v5 §8.4).
#
# A staff member or client manager quarantines a pending W-9 review that a
# stranger signed. The review becomes quarantined (reason
# misdirected_recipient), any open W-9 request for the worker closes with the
# link, and the incident owner is emailed after commit, with retries until it
# goes out (W9Notifications::QuarantinedNotice).
#
# Afterwards the W-9 is closed to everyone: Apply, the masked and agency
# copies, the staff and client review screens, the company W-9 tab, the
# signed-scan download and the employee app. The only way back in is staff
# incident access (open_incident!): manage_client_configuration, their own
# session and a reason, audited. Only they can undo a mistaken quarantine.
#
# Lock order: a client manager's organization FOR SHARE
# (OnboardingFormAccess.lock_company!), company FOR UPDATE, employee FOR
# UPDATE, review FOR UPDATE.
module W9Quarantine
  class Error < StandardError; end
  class Conflict < Error; end
  class Invalid < Error; end
  class Denied < Error; end

  REASON_MAX = 500
  INCIDENT_CAPABILITY = :manage_client_configuration

  module_function

  def quarantine!(review:, actor:, &revalidate)
    Current.prevent_view_as_side_effects!
    OnboardingFormAccess.authorize!(actor, review.company, :quarantine)
    quarantined = nil

    EmployeeW9ReviewRequest.transaction do
      company = OnboardingFormAccess.lock_company!(review.company, actor)
      actor = OnboardingFormAccess.reauthorize!(actor, company, :quarantine, revalidate)
      employee = Employee.where(company_id: company.id).lock.find(review.employee_id)
      locked = EmployeeW9ReviewRequest.where(company_id: company.id).lock.find(review.id)
      raise Conflict, "Only a W-9 that's waiting for review can be quarantined." unless locked.pending?
      if actor.client? && locked.same_person_reviewer?(actor)
        raise OnboardingFormAccess::Denied.new("You can't quarantine your own W-9.", code: "own_record")
      end

      now = Time.current
      locked.update!(status: EmployeeW9ReviewRequest::QUARANTINED, quarantined_at: now, quarantined_by: actor,
        review_reason_code: W9Digital::QUARANTINE_REASON, reviewed_by: actor, reviewed_at: now)
      requests = OnboardingFormRequests.lock_open_w9(employee)
      W9Routes.close_others!(employee: employee, reason: "cancelled", actor: actor, at: now)
      AuditLog.record!(
        user: actor, company_id: company.id, organization_id: company.organization_id,
        action: "employee_w9#quarantined", record_type: "EmployeeW9ReviewRequest", record_id: locked.id,
        event_category: "compliance",
        metadata: { employee_id: employee.id, submission_id: locked.employee_w9_submission_id,
                    request_ids: requests.map(&:id), actor_kind: actor.client? ? "client_manager" : "staff" }
      )
      quarantined = locked
    end

    W9Notifications::QuarantinedNotice.enqueue_after_commit(quarantined)
    quarantined
  end

  # Staff incident access: whether this actor may see a quarantined review.
  # Only in their own session: never View As or Sign in as. Reads fresh.
  def incident_access?(actor, company)
    return false unless actor.is_a?(User) && actor.staff_member?
    return false if Current.view_as_grant || Current.impersonated_session?

    ActiveRecord::Base.uncached do
      CompanyFeatures.without_cache do
        actor.payroll_access_allowed? && actor.can_access_company?(company.id) &&
          StaffRolePolicy.allowed?(actor, INCIDENT_CAPABILITY, company: company)
      end
    end
  end

  # The company's quarantined reviews, for an incident. Access and the reason
  # are checked before any row is read, and the read is audited.
  def open_incident!(actor:, company:, reason:)
    raise Denied, "Client configuration access is required for W-9 incident review." unless incident_access?(actor, company)

    clean = clean_reason!(reason)
    reviews = EmployeeW9ReviewRequest.quarantined.where(company_id: company.id)
      .includes(:company, :employee, :reviewed_by, submission: :employee_account_link).recent_first.to_a
    AuditLog.record!(
      user: actor, company_id: company.id, organization_id: company.organization_id,
      action: "employee_w9#incident_access", record_type: "EmployeeW9ReviewRequest", record_id: reviews.first&.id,
      event_category: "compliance", metadata: { reason: clean, review_ids: reviews.map(&:id) }
    )
    reviews
  end

  def authorize_release!(actor, company)
    return if incident_access?(actor, company)

    raise Denied, "Client configuration access is required to undo a quarantine."
  end

  # Undo a mistaken quarantine: the review is pending again. Staff with
  # incident access only, with a reason. Access is checked before the reason
  # and again, with a fresh actor, under the lock.
  def release!(review:, actor:, reason:, &revalidate)
    Current.prevent_view_as_side_effects!
    authorize_release!(actor, review.company)
    clean = clean_reason!(reason)

    EmployeeW9ReviewRequest.transaction do
      company = Company.lock.find(review.company_id)
      actor = revalidate ? revalidate.call : User.uncached { User.find(actor.id) }
      authorize_release!(actor, company)

      employee = Employee.where(company_id: company.id).lock.find(review.employee_id)
      locked = EmployeeW9ReviewRequest.where(company_id: company.id).lock.find(review.id)
      raise Conflict, "This W-9 isn't quarantined." unless locked.quarantined?
      if EmployeeW9ReviewRequest.where(company_id: company.id, employee_id: employee.id).pending.exists?
        raise Conflict, "A newer W-9 for this contractor is waiting for review. Decide it first."
      end

      locked.update!(status: "pending", quarantined_at: nil, quarantined_by: nil, review_reason_code: nil,
        reviewed_by: nil, reviewed_at: nil)
      AuditLog.record!(
        user: actor, company_id: company.id, organization_id: company.organization_id,
        action: "employee_w9#quarantine_released", record_type: "EmployeeW9ReviewRequest", record_id: locked.id,
        event_category: "compliance", metadata: { employee_id: employee.id, reason: clean }
      )
      locked
    end
  end

  def clean_reason!(reason)
    clean = reason.to_s.strip
    raise Invalid, "Give a reason for opening this W-9 incident." if clean.blank?
    raise Invalid, "The reason must be #{REASON_MAX} characters or fewer." if clean.length > REASON_MAX
    raise Invalid, "Remove taxpayer IDs from the reason." if W9Digital.full_tin?(clean)

    begin
      HrTaskEvidence.reject_identifiers!(clean)
    rescue HrTaskWriter::Invalid => error
      raise Invalid, error.message
    end
    clean
  end
end
