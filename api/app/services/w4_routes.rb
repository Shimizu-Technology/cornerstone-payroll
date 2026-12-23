# frozen_string_literal: true

# A W-2 employee can sign a W-4 in the employee app, in person with a manager,
# on paper, or on an emailed W-4 link (EmployeeW4Invite). When one route
# finishes, or the worker's record changes, the open links close here, with
# their drafts and sessions, so an older link can't sign afterwards
# (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md §2).
#
# Lock order, the same as W9Routes: company, employee, then links by id. The
# employee row serializes the routes, so every caller locks the company and
# then the employee before it calls this. Each public link action also
# rechecks the worker under those locks (W4LinkService.open_link?), so a
# change that skips this still closes the link the next time it's used.
module W4Routes
  CLEARED = {
    otp_digest: nil, otp_expires_at: nil, otp_session_digest: nil,
    exchange_session_digest: nil, exchange_session_expires_at: nil
  }.freeze

  module_function

  # keep: the link that just finished, which its caller completes.
  # actor: the User who caused this, or an AuditActor when nobody signed in did.
  # Returns the links it closed.
  def close_others!(employee:, reason:, keep: nil, actor: nil, at: Time.current)
    W9Routes.require_employee_lock!(employee)
    invites = EmployeeW4Invite.where(company_id: employee.company_id, employee_id: employee.id, status: "pending")
      .where.not(id: keep&.id).order(:id).lock.to_a
    close!(employee, invites, reason: reason, actor: actor, at: at)
  end

  # An app login that just activated or was claimed (EmployeeLinks::Bind,
  # EmployeeLinks::Claim) takes the W-4 route from the emailed links, when
  # the app takes W-4s now. Both callers already hold the company and the
  # employee lock (EmployeeLinks lock order); the links come after them.
  # open_link? would also close them the next time one is opened.
  def close_for_app_login!(employee, actor:)
    return [] unless EmployeeW4Invite.where(company_id: employee.company_id, employee_id: employee.id, status: "pending").exists?
    return [] unless OnboardingForms::W4Request.online_open?(employee.company)

    close_others!(employee: employee, reason: "app_route", actor: actor)
  end

  # One link, already locked after its employee.
  def close_invite!(invite, employee:, reason:, actor: nil, at: Time.current)
    close!(employee, [ invite ], reason: reason, actor: actor, at: at)
  end

  # The link that signed: completed, its sessions cleared, its draft gone.
  def complete!(invite, at: Time.current)
    invite.update_columns(status: "completed", completed_at: at, updated_at: at, **CLEARED)
    EmployeeW4Draft.for_invite(invite).delete_all
  end

  # A cancelled batch closes the links it sent (OnboardingForms::Batch.cancel!).
  # The batch holds its sends, so this takes no employee lock (W4Invite locks
  # the employee before the send); it closes only links still pending, and
  # returns their ids, so a link already signed, replaced or closed keeps its
  # send's status.
  def close_for_cancelled_batch!(invite_ids, company_id:, actor:, at: Time.current)
    return [] if invite_ids.empty?

    ids = EmployeeW4Invite.where(company_id: company_id, id: invite_ids, status: "pending").order(:id).lock.pluck(:id)
    return [] if ids.empty?

    EmployeeW4Invite.where(id: ids).update_all(status: "revoked", revoked_at: at, revoke_reason: "cancelled",
      revoked_by_id: actor&.id, updated_at: at, **CLEARED)
    EmployeeW4Draft.where(company_id: company_id, employee_w4_invite_id: ids).delete_all
    EmployeeLinks.side_effect_audit do
      AuditLog.record!(
        user: actor, company_id: company_id, organization_id: Company.where(id: company_id).pick(:organization_id),
        action: "employee_w4#links_closed", record_type: "Company", record_id: company_id, event_category: "compliance",
        metadata: { reason: "cancelled", invite_ids: ids }
      )
    end
    ids
  end

  def close!(employee, invites, reason:, actor:, at:)
    raise ArgumentError, "Unknown W-4 link close reason: #{reason}" unless EmployeeW4Invite::REVOKE_REASONS.include?(reason)
    return invites if invites.empty?

    user = actor if actor.is_a?(User)
    # The worker may no longer be a W-2 employee, and the link closes anyway.
    invites.each do |invite|
      invite.update_columns(status: "revoked", revoked_at: at, revoke_reason: reason, revoked_by_id: user&.id,
        updated_at: at, **CLEARED)
    end
    EmployeeW4Draft.where(company_id: employee.company_id, employee_w4_invite_id: invites.map(&:id)).delete_all

    EmployeeLinks.side_effect_audit do
      AuditLog.record!(
        user: user, actor: user ? AuditActor.for_user(user) : actor || AuditActor.system_job("Form W-4 links"),
        company_id: employee.company_id, organization_id: employee.company.organization_id,
        action: "employee_w4#links_closed", record_type: "Employee", record_id: employee.id, event_category: "compliance",
        metadata: { reason: reason, invite_ids: invites.map(&:id) }
      )
    end
    invites
  end
  private_class_method :close!
end
