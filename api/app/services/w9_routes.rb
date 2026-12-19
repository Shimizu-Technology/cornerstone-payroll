# frozen_string_literal: true

# A contractor can sign a W-9 through an emailed link, in the employee app, or
# on paper. When one route finishes, or the worker's record changes, the other
# open routes close here, so an older link or preview can't sign afterwards.
#
# Lock order, the same as EmployeeLinks: company, employee, invites by id, then
# app links by id. The employee row is what serializes the routes, so every
# caller locks the company and then the employee before it calls this.
#
# An email edit closes them here too, as "email_changed" (EmployeeLinks::
# EmailChange, inside the edit's transaction, whose UPDATE holds the employee).
module W9Routes
  class EmployeeNotLocked < StandardError; end

  # Everything that could still open, verify, preview or sign a link.
  CLEARED = {
    otp_digest: nil, otp_expires_at: nil, otp_session_digest: nil,
    exchange_session_digest: nil, exchange_session_expires_at: nil, w9_signing_preview: nil
  }.freeze

  module_function

  # keep: the invite that just finished, which its caller completes.
  # actor: the User who caused this, or an AuditActor when nobody signed in did.
  # Returns the links it closed.
  def close_others!(employee:, reason:, keep: nil, actor: nil, at: Time.current)
    require_employee_lock!(employee)
    invites = EmployeeW9Invite.where(company_id: employee.company_id, employee_id: employee.id, status: "pending")
      .where.not(id: keep&.id).order(:id).lock.to_a
    # Never waits for an app link: code that ends or unlocks app access holds
    # the link and then needs the company row this caller already has. A
    # skipped preview still can't sign, because W9SigningService ties each
    # preview to the newest W-9 and link it was made after and rechecks the
    # worker. A reason that adds neither (cancelled) needs its own check.
    links = EmployeeAccountLink.where(company_id: employee.company_id, employee_id: employee.id)
      .where.not(w9_signing_preview: nil).order(:id).lock("FOR UPDATE SKIP LOCKED").to_a
    close!(employee, invites: invites, links: links, reason: reason, actor: actor, at: at)
  end

  # One link, already locked after its employee.
  def close_invite!(invite, employee:, reason:, actor: nil, at: Time.current)
    close!(employee, invites: [ invite ], links: [], reason: reason, actor: actor, at: at)
  end

  # Takes the lock the caller must already hold. It never waits, so a caller
  # that skipped it fails instead of locking rows in the wrong order.
  def require_employee_lock!(employee)
    raise EmployeeNotLocked, "Lock the employee in a transaction first" unless Employee.connection.transaction_open?

    Employee.where(id: employee.id).lock("FOR NO KEY UPDATE NOWAIT").pick(:id)
  rescue ActiveRecord::LockWaitTimeout
    raise EmployeeNotLocked, "Another transaction holds this employee's lock"
  end
  private_class_method :require_employee_lock!

  def close!(employee, invites:, links:, reason:, actor:, at:)
    raise ArgumentError, "Unknown W-9 link close reason: #{reason}" unless EmployeeW9Invite::REVOKE_REASONS.include?(reason)
    return invites if invites.empty? && links.empty?

    user = actor if actor.is_a?(User)
    # The row may no longer be valid (a worker who is no longer a contractor),
    # and it must close anyway.
    invites.each do |invite|
      invite.update_columns(status: "revoked", revoked_at: at, revoke_reason: reason, revoked_by_id: user&.id,
        updated_at: at, **CLEARED)
    end
    EmployeeAccountLink.where(id: links.map(&:id)).update_all(w9_signing_preview: nil, updated_at: at) if links.any?

    EmployeeLinks.side_effect_audit do
      AuditLog.record!(
        user: user, actor: user ? AuditActor.for_user(user) : actor || AuditActor.system_job("Form W-9 links"),
        company_id: employee.company_id, organization_id: employee.company.organization_id,
        action: "employee_w9#routes_closed", record_type: "Employee", record_id: employee.id, event_category: "compliance",
        metadata: { reason: reason, invite_ids: invites.map(&:id), cleared_app_previews: links.size }
      )
    end
    invites
  end
  private_class_method :close!
end
