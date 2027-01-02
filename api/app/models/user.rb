# frozen_string_literal: true

require "digest"

class User < ApplicationRecord
  INVITATION_STATUSES = %w[pending accepted].freeze
  # A client portal login's access: manager (everything a client can do) or
  # viewer (read-only; ClientPortalAccess refuses every write).
  CLIENT_ACCESS_LEVELS = %w[manager viewer].freeze
  PRIMARY_PLATFORM_OWNER_EMAIL = "shimizutechnology@gmail.com"

  belongs_to :organization
  # Only standalone tax_only (#970) and tax_client (#982) logins have no Payroll
  # company; the users_company_required_unless_tax_only check enforces this rule.
  belongs_to :company, optional: true
  belongs_to :practice_company, class_name: "Company", optional: true
  belongs_to :last_active_company, class_name: "Company", optional: true
  belongs_to :last_active_pay_period, class_name: "PayPeriod", optional: true
  belongs_to :invited_by, class_name: "User", optional: true
  has_many :user_daily_activities, dependent: :delete_all
  has_many :portal_document_read_receipts, dependent: :delete_all
  has_many :portal_thread_read_receipts, dependent: :delete_all
  has_many :release_note_reads, dependent: :delete_all
  has_many :approved_release_notes, class_name: "ReleaseNote", foreign_key: :approved_by_id, dependent: :restrict_with_error
  has_many :portal_notification_deliveries, dependent: :delete_all
  has_many :portal_notification_preferences, dependent: :delete_all
  has_many :portal_notification_recipients, dependent: :delete_all
  has_many :user_sessions, dependent: :destroy
  # audit_logs is append-only at the database level (WISP addendum G-8); users
  # with recorded audit history cannot be deleted (deactivate instead), while
  # unused logins with no audit rows can still be removed cleanly.
  has_many :audit_logs, dependent: :restrict_with_error
  has_many :employee_account_links, dependent: :restrict_with_error
  has_many :tax_staff_access_grants, dependent: :restrict_with_error
  has_many :company_assignments, dependent: :destroy
  has_many :assigned_companies, through: :company_assignments, source: :company
  has_many :time_tracking_delegations, dependent: :destroy
  has_many :user_printer_profile_selections, dependent: :destroy
  has_many :selected_printer_profiles, through: :user_printer_profile_selections, source: :printer_profile
  has_many :created_printer_profiles, class_name: "PrinterProfile", foreign_key: :created_by_id, dependent: :nullify
  has_many :updated_printer_profiles, class_name: "PrinterProfile", foreign_key: :updated_by_id, dependent: :nullify
  has_many :reviewed_client_documents, class_name: "ClientDocument", foreign_key: :reviewed_by_id, dependent: :restrict_with_error
  has_many :uploaded_client_documents, class_name: "ClientDocument", foreign_key: :uploaded_by_id, dependent: :nullify
  has_many :requested_employee_change_requests, class_name: "EmployeeChangeRequest", foreign_key: :requested_by_id, dependent: :nullify
  has_many :reviewed_employee_change_requests, class_name: "EmployeeChangeRequest", foreign_key: :reviewed_by_id, dependent: :nullify
  has_many :created_general_transmittals, class_name: "GeneralTransmittal", foreign_key: :created_by_id, dependent: :nullify
  has_many :updated_general_transmittals, class_name: "GeneralTransmittal", foreign_key: :updated_by_id, dependent: :nullify
  has_many :created_general_transmittal_artifacts, class_name: "GeneralTransmittalArtifact", foreign_key: :created_by_id, dependent: :nullify
  has_many :created_invoice_chat_sessions, class_name: "InvoiceChatSession", foreign_key: :created_by_id, dependent: :nullify
  has_many :updated_invoice_chat_sessions, class_name: "InvoiceChatSession", foreign_key: :updated_by_id, dependent: :nullify

  enum :role, { admin: 0, manager: 1, employee: 2, accountant: 3, client: 4, super_admin: 5, org_admin: 6, portal_employee: 7, tax_only: 8, time_supervisor: 9, tax_client: 10, website_editor: 11 }

  # E.164, as the users table's check constraint also holds. Which regions a
  # new sign-up may use is PhoneSignInRegions' call (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md).
  SIGN_IN_PHONE_PATTERN = PhoneSignInRegions::E164

  # Every login has an email except an employee-app login that signs in with
  # its phone instead (phone_sign_in?).
  validates :email, presence: true, unless: -> { phone_sign_in? || released_phone_sign_up? }
  validates :email, uniqueness: true, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_nil: true
  validates :sign_in_phone_e164, uniqueness: true, format: { with: SIGN_IN_PHONE_PATTERN }, allow_nil: true
  validate :sign_in_phone_only_for_employee_logins
  validate :email_or_sign_in_phone
  validates :name, presence: true
  validates :role, presence: true
  validates :company, presence: { message: :required }, unless: -> { tax_only? || tax_client? }
  validates :invitation_status, inclusion: { in: INVITATION_STATUSES }
  validates :client_access_level, inclusion: { in: CLIENT_ACCESS_LEVELS }
  # Why the login was last deactivated (M4-2). Only last_employee_link_closed
  # lets a rehired employee reactivate it themselves; an admin's deactivation
  # (any path that doesn't name a reason) never can.
  # phone_login_replaced: staff replaced a phone login after a number change
  # (EmployeeLinks::ReplacePhoneLogin); it never reopens.
  DEACTIVATION_REASONS = %w[last_employee_link_closed pending_sign_up_closed deactivated phone_login_replaced].freeze
  validates :deactivation_reason, inclusion: { in: DEACTIVATION_REASONS }, allow_nil: true
  validate :company_must_belong_to_organization
  validate :migration_rehearsal_company_requires_staff_role
  validate :practice_scope_is_isolated
  validate :platform_owner_requirements
  validate :platform_owner_identity_is_immutable, on: :update
  validate :demo_identity_is_fixed, on: :update

  before_validation :default_organization_from_company
  # A pasted "mailto:name@example.com" or "<name@example.com>" becomes the
  # address alone (EmailInput). Case is kept.
  before_validation { self.email = EmailInput.clean(email) if will_save_change_to_email? }
  # Only client logins have a client access level; any other role keeps the
  # default, so a later role change back to client never starts read-only.
  before_validation { self.client_access_level = "manager" unless client? }
  before_save :record_deactivation, if: :will_save_change_to_active?
  before_destroy :prevent_platform_owner_destroy
  after_update_commit :disconnect_cable_after_deactivation, if: :saved_change_to_active?

  scope :active, -> { where(active: true) }

  ACTIVITY_WRITE_INTERVAL = 5.minutes
  PRESENCE_SAME_CONTEXT_INTERVAL = 2.minutes
  PRESENCE_CONTEXT_CHANGE_INTERVAL = 15.seconds

  def presence_heartbeat_write_due?(area:, company_id: nil, pay_period_id: nil, occurred_at: Time.current)
    return true if last_active_at.blank? || last_active_area.blank?

    context_changed = last_active_area != area ||
      last_active_company_id != company_id ||
      last_active_pay_period_id != pay_period_id

    interval = context_changed ? PRESENCE_CONTEXT_CHANGE_INTERVAL : PRESENCE_SAME_CONTEXT_INTERVAL
    last_active_at < occurred_at - interval
  end

  def record_presence_heartbeat!(area:, company_id: nil, pay_period_id: nil, occurred_at: Time.current)
    return false unless presence_heartbeat_write_due?(
      area: area,
      company_id: company_id,
      pay_period_id: pay_period_id,
      occurred_at: occurred_at
    )

    same_context_cutoff = occurred_at - PRESENCE_SAME_CONTEXT_INTERVAL
    context_change_cutoff = occurred_at - PRESENCE_CONTEXT_CHANGE_INTERVAL
    updated = false

    # Atomic conditional UPDATE prevents concurrent tabs from racing the
    # throttle, and commits both presence and daily rollup in one transaction.
    transaction do
      rows = self.class.where(id: id).where(
        <<~SQL.squish,
          last_active_at IS NULL
          OR last_active_area IS NULL
          OR last_active_at < :same_cutoff
          OR (
            last_active_at < :change_cutoff
            AND (
              last_active_area IS DISTINCT FROM :area
              OR last_active_company_id IS DISTINCT FROM :company_id
              OR last_active_pay_period_id IS DISTINCT FROM :pay_period_id
            )
          )
        SQL
        same_cutoff: same_context_cutoff,
        change_cutoff: context_change_cutoff,
        area: area,
        company_id: company_id,
        pay_period_id: pay_period_id
      ).update_all(
        last_active_at: occurred_at,
        last_active_company_id: company_id,
        last_active_area: area,
        last_active_pay_period_id: pay_period_id
      )

      if rows.positive?
        UserDailyActivity.record_hit!(user: self, area: area, occurred_at: occurred_at)
        updated = true
      end
    end

    if updated
      assign_attributes(
        last_active_at: occurred_at,
        last_active_company_id: company_id,
        last_active_area: area,
        last_active_pay_period_id: pay_period_id
      )
      clear_changes_information
    end

    updated
  end

  def authenticated_activity_write_due?(session_id: nil, occurred_at: Time.current)
    session_digest = session_id.present? ? Digest::SHA256.hexdigest(session_id.to_s) : nil
    new_session = session_digest.present? && session_digest != last_session_id_digest
    activity_stale = last_active_at.blank? || last_active_at < occurred_at - ACTIVITY_WRITE_INTERVAL

    new_session || activity_stale
  end

  def record_authenticated_activity!(session_id: nil, occurred_at: Time.current)
    session_digest = session_id.present? ? Digest::SHA256.hexdigest(session_id.to_s) : nil
    new_session = session_digest.present? && session_digest != last_session_id_digest

    updates = {}
    if new_session
      updates[:last_session_id_digest] = session_digest
      updates[:last_login_at] = occurred_at
    end
    if last_active_at.blank? || last_active_at < occurred_at - ACTIVITY_WRITE_INTERVAL
      updates[:last_active_at] = occurred_at
    end

    return false if updates.empty?

    update_columns(updates)
    new_session
  end

  # An employee-app login with no email: it signs in with a text code to its
  # sign-in phone (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md).
  def phone_sign_in?
    portal_employee? && sign_in_phone_e164.present? && email.blank?
  end

  # A phone sign-up that closed before anyone signed in, whose number was
  # freed for someone else (EmployeeLinks.release_closed_phone_sign_ups!).
  def released_phone_sign_up?
    portal_employee? && !active? && clerk_id.blank? && email.blank? && sign_in_phone_e164.blank?
  end

  # The typed number as E.164 (10 digits, or 11 starting with 1, are +1), or
  # nil when it can't be one. Whether its region is allowed is separate.
  def self.normalize_sign_in_phone(raw)
    phone = TwoStepSignInReset.normalize_phone_number(raw)
    phone if phone && SIGN_IN_PHONE_PATTERN.match?(phone)
  end

  def invitation_pending?
    invitation_status == "pending"
  end

  def awaiting_clerk_binding?
    invitation_pending? && (clerk_id.blank? || clerk_id.start_with?("pending_"))
  end

  def invitation_accepted?
    invitation_status == "accepted"
  end

  def mark_invitation_accepted!
    update!(invitation_status: "accepted")
  end

  def platform_admin?
    super_admin?
  end

  def client_viewer?
    client? && client_access_level == "viewer"
  end

  # A Clerk session proves identity, but the local payroll account remains the
  # authority for access. Platform super admins retain recovery access when a
  # customer organization is inactive; every user must still be active.
  def payroll_access_allowed?(deactivate_closed_practice: true)
    if active? && practice_company_id?
      if !deactivate_closed_practice || WriteMaintenance.enabled?
        return false unless practice_portal_open?
      else
        TestWorkspace::PortalAccess.deactivate_if_closed!(self)
      end
    end
    active? && (super_admin? || organization&.active?) && (!demo_client? || demo_client_access_open?) &&
      (!demo_employee? || DemoOutbound.listed?(company, email)) && (!demo_website_editor? || DemoOutbound.listed?(company, email)) && (!demo_time_supervisor? || DemoOutbound.listed?(company, email))
  end

  # A company-scoped time supervisor login (#874) whose home company is a
  # demo: like a demo client login, it works only while its address is listed
  # for that demo (server or Demo access list).
  def demo_time_supervisor?
    time_supervisor? && company&.demo? == true
  end

  # An employee-app login whose home company is a demo (D6): it works only
  # while its address is listed for that demo (server or Demo access list).
  def demo_employee?
    portal_employee? && company&.demo? == true
  end

  # A client login whose home company is a demo (D5).
  def demo_client?
    client? && practice_company_id.nil? && company&.demo? == true
  end

  # A demo client login works only while its address is listed for its home
  # demo and it holds an explicit, unexpired grant to an active, ready demo
  # company that lists it too. Its home company is never a fallback.
  def demo_client_access_open?
    DemoOutbound.listed?(company, email) && demo_client_company_ids.any?
  end

  def organization_admin?
    super_admin? || admin? || org_admin?
  end

  def active_tax_staff_access_grant?
    TaxStaffAccessGrant.active_for_user?(self)
  end

  def staff_member?
    organization_admin? || manager? || accountant?
  end

  def governed_by_explicit_assignments?
    explicit_company_assignments? ||
      company_assignments.joins(:company).where(Company::OPERATING_SQL).exists?
  end

  def home_company_fallback_revoked?
    return true if explicit_company_assignments?
    return false if company_id.blank?
    # Preloaded assignments (any state, as the query below) answer without another query.
    return company_assignments.any? { |assignment| assignment.company_id == company_id } if association(:company_assignments).loaded?

    company_assignments.where(company_id: company_id).exists?
  end

  # Returns all companies this user can access:
  # - super admins: all companies across all organizations
  # - org admins / legacy admins: every company in their organization
  # - managers/accountants: explicitly assigned companies (or home company if home-company fallback was never revoked)
  # - clients: explicitly assigned companies only (never falls back to home company)
  # - employee-only identities and time supervisors: no staff/client company
  #   access (supervisors reach their companies only through supervisor_company_ids)
  def accessible_company_ids
    within_practice_session(@accessible_company_ids ||= begin
      if employee? || portal_employee? || tax_only? || tax_client? || time_supervisor? || website_editor?
        []
      elsif practice_company_id?
        practice_portal_open? ? [ practice_company_id ] : []
      elsif super_admin?
        Company.ids
      elsif organization_admin?
        organization_company_ids
      elsif demo_client?
        demo_client_access_open? ? effective_client_company_ids : []
      elsif client?
        effective_client_company_ids
      else
        assigned_ids = active_assigned_company_ids
        assigned_ids &= organization_company_ids

        if home_company_fallback_revoked?
          assigned_ids
        else
          assigned_ids.presence || Array(company_id)
        end
      end
    end)
  end

  # Single source of truth for effective client company grants (enforcing
  # expiry, archive timestamps, organization boundary, practice-copy readiness,
  # and demo-company readiness). Used by authorization and by activation and
  # assignment mutation guards under the user lock.
  def effective_client_company_ids(fresh: false)
    return [] unless client?
    return practice_portal_open? ? [ practice_company_id ] : [] if practice_company_id?
    return within_practice_session(fresh ? query_demo_client_company_ids : demo_client_company_ids) if demo_client?

    assigned_ids = active_assigned_company_ids(fresh: fresh) & organization_company_ids
    within_practice_session(client_company_boundary(assigned_ids))
  end

  # Practicing as this login reaches the session's company only, even if it was
  # given another after the pass was checked (PracticeSession).
  def within_practice_session(company_ids)
    session = Current.practice_session
    session && session.target_user_id == id ? company_ids & [ session.company_id ] : company_ids
  end
  private :within_practice_session

  def demo_website_editor?
    website_editor? && company&.demo? == true
  end

  def website_company_ids
    website_companies.map(&:id)
  end

  def website_companies
    assigned_website_companies.select { |target| WebsiteDomainService.company_runtime_state(target).fetch(:permitted) }
  end

  def assigned_website_companies
    return [] unless website_editor? && organization_id && payroll_access_allowed?

    Company.operating.where(id: company_assignments.active_access.select(:company_id),
      organization_id: organization_id, active: true, test_workspace_archived_at: nil, demo: demo_website_editor?)
      .order(:id).select do |target|
        !target.practice_copy? && (!target.demo? || DemoOutbound.listed?(target, email))
      end
  end

  # The companies a time supervisor may review time for (#874): explicit,
  # unexpired assignments to live companies (or, for a demo supervisor, demo
  # companies only) in their own organization, never a home-company fallback.
  # Read fresh on every call so a revoked or expired assignment takes effect on
  # the next request.
  def supervisor_company_ids
    return [] unless time_supervisor? && organization_id.present?

    company_assignments.active_access.joins(:company)
      .merge(Company.operating.where(active: true))
      .where(companies: { organization_id: organization_id, test_workspace_archived_at: nil,
                          demo: demo_time_supervisor? })
      .order(:company_id).pluck(:company_id)
      .select { |id| !demo_time_supervisor? || DemoOutbound.allowed?(email) || DemoEmailApproval.approved?(company_id: id, email: email) }
  end

  def has_effective_client_grant?
    effective_client_company_ids(fresh: true).any?
  end

  def reload(...)
    @accessible_company_ids = nil
    @demo_client_company_ids = nil
    super
  end

  def can_access_company?(cid, website: false)
    return website && assigned_website_companies.any? { |target| target.id == cid } if website_editor?
    return true if super_admin?

    accessible_company_ids.include?(cid)
  end

  def practice_portal_open?
    workspace = Company.find_by(id: practice_company_id)
    client? && company_id == practice_company_id && workspace&.sandbox? && workspace.active? &&
      workspace.test_workspace_ready? && !workspace.test_workspace_read_only? &&
      (new_record? || company_assignments.active_access.exists?(company_id: practice_company_id))
  end

  # TestWorkspace::MovePracticeLogin is the only path that may re-point a
  # practice-only login, and only after it has checked both copies.
  def allow_practice_company_move!
    @practice_company_move_allowed = true
  end

  def reset_practice_company_move!
    @practice_company_move_allowed = false
  end

  private

  # deactivated_at stays after reactivation: sessions from before it remain
  # refused (EmployeeLinks::SessionFence).
  def record_deactivation
    if active?
      self.deactivation_reason = nil
    elsif persisted?
      self.deactivated_at = ApplicationRecord.database_now unless will_save_change_to_deactivated_at?
      self.deactivation_reason = "deactivated" unless will_save_change_to_deactivation_reason?
    end
  end

  # A login signs in by email or by phone, never both: an email added to a
  # phone login would turn off its phone second-step rule (PhoneSecondFactor).
  def email_or_sign_in_phone
    return unless email.present? && sign_in_phone_e164.present?

    errors.add(:email, "can't be added to a login that signs in with a phone number")
  end

  def sign_in_phone_only_for_employee_logins
    errors.add(:sign_in_phone_e164, "is only for employee app logins") if sign_in_phone_e164.present? && !portal_employee?
  end

  def practice_scope_is_isolated
    if practice_company_id_in_database.present? && will_save_change_to_practice_company_id?
      if !@practice_company_move_allowed
        errors.add(:practice_company, "cannot be changed for a practice-only login")
      elsif practice_company_id.blank?
        errors.add(:practice_company, "must remain a practice copy")
      end
    end
    return unless practice_company_id?

    errors.add(:base, "A practice-only login must remain a client of its practice copy") unless client? && company_id == practice_company_id
    errors.add(:base, "This practice login can't be active while its practice copy is archived, expired or not ready") if active? && !practice_portal_open?
    if company_assignments.where.not(company_id: practice_company_id).exists?
      errors.add(:base, "A practice-only login cannot be assigned to another client")
    end
  end

  def disconnect_cable_after_deactivation
    PayrollAccess::RevocationDispatcher.call(self) unless active?
  end

  def platform_owner_requirements
    return unless platform_owner?

    errors.add(:email, "must remain #{PRIMARY_PLATFORM_OWNER_EMAIL}") unless email.to_s.casecmp?(PRIMARY_PLATFORM_OWNER_EMAIL)
    errors.add(:role, "must remain Super Admin") unless super_admin?
    errors.add(:active, "must remain active") unless active?
  end

  def platform_owner_identity_is_immutable
    return unless platform_owner_in_database

    errors.add(:email, "cannot be changed for the primary platform owner") if will_save_change_to_email?
    errors.add(:role, "cannot be changed for the primary platform owner") if will_save_change_to_role?
    errors.add(:active, "cannot be changed for the primary platform owner") if will_save_change_to_active?
    errors.add(:platform_owner, "cannot be removed from the primary platform owner") if will_save_change_to_platform_owner?
  end

  def prevent_platform_owner_destroy
    return unless platform_owner?

    errors.add(:base, "The primary platform owner cannot be deleted")
    throw :abort
  end

  def default_organization_from_company
    self.organization ||= company&.organization
  end

  def company_must_belong_to_organization
    return if company.blank? || organization.blank?
    return if company.organization_id == organization_id

    errors.add(:company, "must belong to the user's organization")
  end

  # A live client login never sees a demo company, whatever its assignments
  # or home company say (demo client logins: demo_client_company_ids).
  def client_company_boundary(ids)
    return ids unless client? && ids.any?

    ids - Company.demo.where(id: ids).ids
  end

  def demo_client_company_ids
    @demo_client_company_ids ||= query_demo_client_company_ids
  end

  def query_demo_client_company_ids
    company_assignments.active_access.joins(:company)
      .merge(Company.demo.active)
      .where(companies: { organization_id: organization_id, test_workspace_archived_at: nil })
      .where("companies.demo = TRUE OR companies.migration_rehearsal_status = 'ready'")
      .order(:company_id).pluck(:company_id)
      .select { |id| DemoOutbound.allowed?(email) || DemoEmailApproval.approved?(company_id: id, email: email) }
  end

  def active_assigned_company_ids(fresh: false)
    if !fresh && association(:company_assignments).loaded?
      active_assignments = company_assignments.reject(&:expired?)
      active_assignment_company_ids = active_assignments.map(&:company_id)

      if active_assignments.all? { |assignment| assignment.association(:company).loaded? }
        active_assignments.filter_map do |assignment|
          assignment.company_id unless assignment.company&.test_workspace_archived_at?
        end
      else
        archived_company_ids = Company.where(id: active_assignment_company_ids)
          .where.not(test_workspace_archived_at: nil)
          .pluck(:id)
        active_assignment_company_ids - archived_company_ids
      end
    else
      company_assignments.active_access
        .joins(:company)
        .where(companies: { test_workspace_archived_at: nil })
        .pluck(:company_id)
    end
  end

  def migration_rehearsal_company_requires_staff_role
    return if company.blank? || !company.contained? || staff_member? || (client? && practice_company_id == company_id)
    # A demo company's client and employee-app logins are its own: only
    # addresses listed for that demo (DemoAccess), never a practice login.
    # A demo time supervisor (#874) follows the same rule.
    demo_login = (client? || portal_employee? || time_supervisor? || website_editor?) && company.demo? && practice_company_id.nil?
    return if demo_login && (closing_demo_login? || DemoOutbound.listed?(company, email))

    if demo_login
      # One message per problem: an address that isn't valid says only that.
      errors.add(:email, DemoAccess::NOT_APPROVED_MESSAGE) unless errors.include?(:email)
    else
      errors.add(:company, "requires a practice-only client login or payroll staff")
    end
  end

  # Saving an existing demo login without changing who it is or turning it
  # on works even after its address left the allow-list: deactivating it, or
  # clearing a pending sign-up's invitation and nonce.
  def closing_demo_login?
    persisted? && !will_save_change_to_email? && !will_save_change_to_role? && !will_save_change_to_company_id? &&
      !will_save_change_to_clerk_id? && !(will_save_change_to_active? && active?)
  end

  # A demo client or employee-app identity stays what it is, on a demo: a
  # role edit can't turn its Clerk identity into firm staff (or a client into
  # an employee login), and its home can't move to a live client.
  def demo_identity_is_fixed
    return unless %w[client portal_employee time_supervisor website_editor].include?(role_in_database) && practice_company_id_in_database.nil? &&
      Company.find_by(id: company_id_in_database)&.demo?

    errors.add(:role, "can't be changed for this login. Create a separate login for staff access.") if will_save_change_to_role?
    errors.add(:company, "can't be changed for this login") unless company&.demo?
  end

  def organization_company_ids
    return [] unless organization

    organization.companies.ids
  end
end
