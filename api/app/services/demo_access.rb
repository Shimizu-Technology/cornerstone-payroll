# frozen_string_literal: true

# Settings → Demo access: which addresses each demo company (and each
# immutable demo organization) accepts for its logins and outbound email.
#
# An address is listed for a demo when it's in DEMO_EMAIL_ALLOWLIST (set on
# the server, every demo) or on that demo's own list. A staff admin who can
# manage users automatically approves any address they type into an invite
# (org admin on org create, Add Admin, edit pending org admin email, resend
# invite, client portal invite, time supervisor invite, staff/tax_only invite).
# Nothing else approves: automatic outbound to untyped addresses (employee-record
# addresses, reminders, background notifications, or non-admin/client-portal
# invites) stays blocked unless the address is already listed.
#
# Each demo company keeps its list by company_id, so it moves with the company
# when OrganizationCompanyTransfer moves it to another organization. Each demo
# organization keeps its list by organization_id. Live companies and live
# organizations are never affected.
module DemoAccess
  NOT_APPROVED_MESSAGE = "isn't approved for this demo. Ask an admin to add this email under Settings → Demo access, or use an approved demo address."
  NOT_APPROVED_SENTENCE = "This email #{NOT_APPROVED_MESSAGE}".freeze
  # A demo's own logins: their addresses must be on its list.
  DEMO_LOGIN_ROLES = %w[client portal_employee time_supervisor].freeze

  class Error < StandardError; end

  class NotApproved < Error
    def initialize(message = NOT_APPROVED_SENTENCE)
      super
    end
  end

  module_function

  def listed?(company, email)
    DemoOutbound.listed?(company, email)
  end

  # Fails closed: an unreadable switch counts as on.
  def only_listed?(company)
    in_company_scope(company) { DemoAccessSetting.where(company_id: company.id).pick(:only_listed_addresses) == true }
  rescue StandardError => error
    Rails.logger.warn("[DemoAccess] switch unreadable, treated as on: #{error.class}")
    true
  end

  # A staff admin who can manage users, with access to this demo.
  def approver?(actor, company)
    actor.present? && company&.demo? && actor.staff_member? && actor.payroll_access_allowed? &&
      StaffRolePolicy.allowed?(actor, :manage_organization) &&
      (actor.super_admin? || actor.organization_id == company.organization_id) &&
      actor.can_access_company?(company.id)
  end

  # A staff admin who can manage users for this demo organization.
  def organization_approver?(actor, organization)
    actor.present? && organization&.demo? && actor.staff_member? && actor.payroll_access_allowed? &&
      StaffRolePolicy.allowed?(actor, :manage_organization) &&
      (actor.super_admin? || actor.organization_id == organization.id)
  end

  # Called by a staff-typed invite before it creates a login or sends anything
  # for a demo company. A listed address passes; otherwise a staff admin's
  # invite always approves the address for this demo (regardless of the legacy
  # only_listed_addresses switch), while non-admins still raise NotApproved.
  # Returns :not_demo, :listed or :approved.
  def authorize_invite!(company:, email:, actor:, source:)
    email = EmailInput.clean(email)
    return :not_demo unless company&.demo?
    return :listed if listed?(company, email)
    raise NotApproved unless approver?(actor, company)

    in_company_scope(company) do
      ApplicationRecord.transaction(requires_new: true) do
        lock_setting!(company)
        next :listed if DemoEmailApproval.exists?(company_id: company.id, email: DemoOutbound.normalize(email))

        approval = DemoEmailApproval.create!(company: company, email: email, source: source, created_by: actor)
        audit!(company, actor, "demo_access#email_approved", approval, email: approval.email, source: source)
        :approved
      end
    end
  end

  # Called by a staff-typed invite (org create, Add Admin, pending admin email
  # edit, resend invite, staff/tax_only invite) for an immutable demo
  # organization. Auto-approves the address for that demo organization and
  # audits the approval. Non-admins raise NotApproved.
  def authorize_organization_invite!(organization:, email:, actor:, source: "org_admin_invite")
    email = EmailInput.clean(email)
    return :not_demo unless organization&.demo?
    return :listed if DemoOutbound.organization_listed?(organization, email)
    raise NotApproved unless organization_approver?(actor, organization)

    in_organization_scope(organization) do
      ApplicationRecord.transaction(requires_new: true) do
        OrganizationLock.acquire!(organization.id, mode: "FOR KEY SHARE")
        normalized = DemoOutbound.normalize(email)
        next :listed if DemoOrganizationEmailApproval.exists?(organization_id: organization.id, email: normalized)

        approval = DemoOrganizationEmailApproval.create!(
          organization: organization,
          email: email,
          source: source,
          created_by: actor
        )
        audit_organization!(organization, actor, "demo_access#organization_email_approved", approval,
          email: approval.email, source: source)
        :approved
      rescue ActiveRecord::RecordNotUnique
        :listed
      end
    end
  end

  # Removes a demo organization's approved email entry by id, auditing the removal.
  def remove_organization_email!(organization:, approval_id:, actor:)
    raise Error, "This option is for demo organizations only." unless organization&.demo?
    raise Error, "Only an admin who manages users can change demo access." unless organization_approver?(actor, organization)

    in_organization_scope(organization) do
      ApplicationRecord.transaction(requires_new: true) do
        OrganizationLock.acquire!(organization.id, mode: "FOR KEY SHARE")
        approval = DemoOrganizationEmailApproval.find_by!(organization_id: organization.id, id: approval_id)
        approval.destroy!
        audit_organization!(organization, actor, "demo_access#organization_email_removed", approval,
          email: approval.email, source: approval.source)
        approval
      end
    end
  end

  # Revokes a demo organization's approved email when an org admin's pending
  # email is changed or an org admin is deleted, provided no other active or
  # pending staff login in that demo organization still uses that address.
  def revoke_organization_email_if_unused!(organization:, email:, actor:)
    normalized = DemoOutbound.normalize(EmailInput.clean(email))
    return nil unless organization&.demo? && normalized.present?
    return nil if User.where(organization_id: organization.id).where("LOWER(email) = ?", normalized).exists?

    in_organization_scope(organization) do
      ApplicationRecord.transaction(requires_new: true) do
        OrganizationLock.acquire!(organization.id, mode: "FOR KEY SHARE")
        approval = DemoOrganizationEmailApproval.find_by(organization_id: organization.id, email: normalized)
        next nil unless approval

        approval.destroy!
        audit_organization!(organization, actor, "demo_access#organization_email_removed", approval,
          email: approval.email, source: approval.source, reason: "no_remaining_user")
        approval
      end
    end
  end

  def add!(company:, email:, actor:)
    require_approver!(actor, company)
    in_company_scope(company) do
      ApplicationRecord.transaction do
        lock_setting!(company)
        approval = DemoEmailApproval.new(company: company, email: email, source: "admin_added", created_by: actor)
        approval.validate
        # Only a platform admin sees the server list, so only a platform
        # admin is told an address is already on it; anyone else gets the
        # same result as for any other address (a harmless demo entry).
        if approval.errors.empty? && actor.super_admin? && DemoOutbound.allowed?(approval.email)
          approval.errors.add(:email, "is already approved on the server")
        end
        raise ActiveRecord::RecordInvalid, approval if approval.errors.any?

        approval.save!
        audit!(company, actor, "demo_access#email_approved", approval, email: approval.email, source: "admin_added")
        approval
      end
    end
  end

  # Removing an address turns off any login that uses it on this demo (unless
  # it's also set on the server) and stops this demo's email to it. A login
  # left with no access at all is closed the way a deactivation is: its
  # sessions from before now are fenced in this transaction, and once it
  # commits its Clerk sessions and any open invitation are ended (retried
  # jobs, so a Clerk failure never undoes the removal).
  def remove!(company:, approval_id:, actor:)
    require_approver!(actor, company)
    in_company_scope(company) do
      ApplicationRecord.transaction do
        lock_setting!(company)
        approval = DemoEmailApproval.find_by!(company_id: company.id, id: approval_id)
        approval.destroy!
        audit!(company, actor, "demo_access#email_removed", approval, email: approval.email, source: approval.source,
          had_login: login_emails(company).include?(approval.email))
        closed_at = ApplicationRecord.database_now
        closed_ids = fence_closed_logins!(approval.email, closed_at)
        # Open sockets close once the change commits, if the login has lost
        # all access; channels also recheck each delivery, so a login that
        # keeps another demo stops getting this one's messages.
        ActiveRecord.after_all_transactions_commit do
          revoke_sessions!(approval.email)
          closed_ids.each { |user_id| end_clerk_access_later(user_id, closed_at) }
        end
        approval
      end
    end
  end

  # The demo logins with this address that have no access left (and aren't
  # on the server list): their sessions from before closed_at are refused
  # from now on (SharedIdentity::SessionFence), as after a deactivation.
  def fence_closed_logins!(email, closed_at)
    demo_logins(email).reject { |user| DemoOutbound.allowed?(user.email) || user.payroll_access_allowed? }.map do |user|
      user.update_columns(deactivated_at: closed_at)
      user.id
    end
  end

  def end_clerk_access_later(user_id, closed_at)
    RevokeEmployeeSessionsJob.perform_later(user_id, closed_at.iso8601(6))
    CloseDemoInvitationJob.perform_later(user_id)
  rescue StandardError => error
    # The fence already refuses these sessions; the sweep can be retried.
    Rails.logger.error("[DemoAccess] could not queue Clerk revocation for user=#{user_id}: #{error.class}")
  end

  def demo_logins(email)
    User.where(role: DEMO_LOGIN_ROLES, practice_company_id: nil).where("LOWER(email) = ?", email)
  end

  def revoke_sessions!(email)
    demo_logins(email).find_each { |user| PayrollAccess::RevocationDispatcher.call(user) }
  end

  def set_only_listed!(company:, value:, actor:)
    require_approver!(actor, company)
    raise Error, "Choose on or off." unless [ true, false ].include?(value)

    in_company_scope(company) do
      ApplicationRecord.transaction do
        setting = lock_setting!(company)
        before = setting.only_listed_addresses
        next setting if before == value

        setting.update!(only_listed_addresses: value, updated_by: actor)
        audit!(company, actor, "demo_access#only_listed_changed", setting, before: before, after: value)
        setting
      end
    end
  end

  # The page's view of one demo: the server list, the demo's own list (who
  # added each address and when) and the switch. The server list is private
  # configuration, so only a platform admin sees its addresses; anyone else
  # sees how many there are.
  def summary(company, viewer:)
    in_company_scope(company) do
      setting = DemoAccessSetting.find_by(company_id: company.id)
      logins = login_emails(company)
      approvals = DemoEmailApproval.where(company_id: company.id).includes(:created_by).order(:email).to_a
      {
        company: { id: company.id, name: company.name },
        only_listed_addresses: setting&.only_listed_addresses == true,
        switch_updated_at: setting&.updated_at&.iso8601,
        server_entry_count: DemoOutbound.allowlist.size,
        server_entries: viewer&.super_admin? ? DemoOutbound.allowlist.sort.map { |email| { email: email, has_login: logins.include?(email) } } : [],
        app_entries: approvals.map do |approval|
          { id: approval.id, email: approval.email, source: approval.source, added_at: approval.created_at.iso8601,
            added_by_name: approval.created_by&.name, has_login: logins.include?(approval.email),
            also_on_server: viewer&.super_admin? == true && DemoOutbound.allowed?(approval.email) }
        end
      }
    end
  end

  # Active or pending client and employee-app logins that can use this demo:
  # its own logins, client logins from another demo assigned to it, and
  # employee-app logins with an open link to it.
  def login_emails(company)
    logins = User.where(role: DEMO_LOGIN_ROLES, practice_company_id: nil, active: true)
    links = EmployeeAccountLink.where(company_id: company.id).where.not(user_id: nil)
      .where("employee_account_links.status IN ('invited', 'active') OR " \
        "(employee_account_links.status = 'former' AND employee_account_links.former_access_until > ?)", Time.current)
    logins.where(company_id: company.id)
      .or(logins.where(id: CompanyAssignment.active_access.where(company_id: company.id).select(:user_id)))
      .or(logins.where(id: links.select(:user_id)))
      .pluck(:email).filter_map { |email| DemoOutbound.normalize(email) }.to_set
  end

  def require_approver!(actor, company)
    raise Error, "This option is for demo companies only." unless company&.demo?
    raise Error, "Only an admin who manages users can change demo access." unless approver?(actor, company)
  end

  # The demo's switch row, created off when missing and locked for this
  # transaction, so an invite's approval and a switch change never cross.
  def lock_setting!(company)
    now = Time.current
    DemoAccessSetting.insert_all(
      [ { company_id: company.id, only_listed_addresses: false, created_at: now, updated_at: now } ],
      unique_by: :idx_demo_access_settings_company
    )
    DemoAccessSetting.lock.find_by!(company_id: company.id)
  end

  def audit!(company, actor, action, record, **metadata)
    AuditLog.record!(user: actor, organization_id: company.organization_id, company_id: company.id,
      action: action, record_type: record.class.name, record_id: record.id, subject_name: company.name,
      metadata: metadata.merge(company_id: company.id), event_category: "security")
  end

  def audit_organization!(organization, actor, action, record, **metadata)
    AuditLog.record!(user: actor, organization_id: organization.id, company_id: nil,
      action: action, record_type: record.class.name, record_id: record.id, subject_name: organization.name,
      metadata: metadata.merge(organization_id: organization.id), event_category: "security")
  end

  # Runs in the demo's own tenant scope, or the active one when it's that
  # demo or the system. Any other company's scope can't read these rows, so
  # it refuses rather than guess.
  def in_company_scope(company, &)
    context = TenantScope.current
    return TenantScope.with_company(company.id, &) if context.nil?
    return yield if context.mode == "system" || context.company_id == company.id.to_s

    raise Error, "Demo access can't be checked from another client. Switch to the demo and try again."
  end

  def in_organization_scope(organization, &)
    context = TenantScope.current
    return TenantScope.as_system(reason: "Manage demo organization approved email list", &) if context.nil?
    return yield if context.mode == "system"

    scoped_org_id = Company.where(id: context.company_id).pick(:organization_id) if context.company_id.present?
    return yield if scoped_org_id == organization.id

    raise Error, "Demo access can't be checked from another organization."
  end
end
