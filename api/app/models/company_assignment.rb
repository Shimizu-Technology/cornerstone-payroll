# frozen_string_literal: true

class CompanyAssignment < ApplicationRecord
  WORKSPACE_ACCESS_LEVELS = %w[operator reviewer workspace_admin].freeze

  belongs_to :user
  belongs_to :company
  belongs_to :granted_by, class_name: "User", optional: true

  validates :user_id, uniqueness: { scope: :company_id }
  validates :workspace_access_level, inclusion: { in: WORKSPACE_ACCESS_LEVELS }, allow_nil: true
  validate :company_must_belong_to_user_organization
  validate :user_cannot_be_tax_only
  validate :restricted_assignment_shape
  validate :time_supervisor_requires_phone_clock, on: :create
  validate :test_workspace_requires_staff_user
  before_validation :set_practice_client_grant
  after_create :mark_user_explicit_company_assignments
  after_create :audit_practice_client_grant
  validate :test_workspace_access_level_shape
  validate :grantor_must_belong_to_organization

  validates :client_management, inclusion: { in: [ true, false ] }
  validate :client_management_grant_shape

  scope :active_access, -> { where("expires_at IS NULL OR expires_at > ?", Time.current) }

  def expired?
    expires_at.present? && expires_at <= Time.current
  end

  private

  def set_practice_client_grant
    return unless user&.practice_company_id? && company_id == user.practice_company_id

    self.workspace_access_level = nil
    self.expires_at = company.test_workspace_expires_at
  end

  def mark_user_explicit_company_assignments
    return if company&.practice_copy? || company_id != user&.company_id

    User.where(id: user_id, explicit_company_assignments: false)
      .update_all(explicit_company_assignments: true)
  end

  def audit_practice_client_grant
    return unless user&.practice_company_id?

    AuditLog.record!(user: granted_by, actor: Current.actor || AuditActor.system_job(self.class.name),
      organization_id: company.organization_id, company_id: company.id,
      action: "test_workspace#portal_access_granted", record_type: "users", record_id: user_id,
      metadata: { practice_company_id: company.id, expires_at: expires_at }, event_category: "security")
  end

  def client_management_grant_shape
    return unless client_management?

    errors.add(:client_management, "is only available for live accountant assignments") unless user&.accountant? && company&.operating? && workspace_access_level.nil?
    return unless new_record? || will_save_change_to_client_management? || validation_context == :client_management_update

    actor = User.find_by(id: granted_by_id)
    unless actor&.organization_admin? && actor.payroll_access_allowed? && actor.id != user_id &&
      (actor.super_admin? || actor.organization_id == company&.organization_id)
      errors.add(:client_management, "must be granted by another active organization administrator")
    end
    unless user&.payroll_access_allowed? && company&.active? && company.organization&.active? && !expired?
      errors.add(:client_management, "requires an active user, client, organization and unexpired assignment")
    end
  end

  def company_must_belong_to_user_organization
    return if user.blank? || company.blank?
    return if user.organization_id.present? && user.organization_id == company.organization_id

    errors.add(:company, "must belong to the user's organization")
  end

  def user_cannot_be_tax_only
    return unless user&.tax_only? || user&.tax_client?

    errors.add(:user, "with #{user.role} role cannot be assigned to payroll companies")
  end

  # A supervisor or Website editor may be assigned only companies on its
  # own side of the demo boundary, never a practice copy.
  def restricted_assignment_shape
    return unless company && (user&.time_supervisor? || user&.website_editor?)

    errors.add(:company, "must be a live or demo company for a #{user.role.humanize.downcase}") if company.practice_copy? || !company.operating?
    errors.add(:company, "must belong to the same kind of client as the login") if company.demo? != (user.company&.demo? || false)
  end

  # Supervisor grants stay dark until the company's phone clock is on.
  def time_supervisor_requires_phone_clock
    return unless user&.time_supervisor? && company
    return if ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY)

    errors.add(:company, "needs the phone clock switched on before a time supervisor can be assigned")
  end

  def test_workspace_requires_staff_user
    return if user.blank? || company.blank?
    if user.practice_company_id?
      errors.add(:company, "must be the login’s practice copy") unless company_id == user.practice_company_id && user.client?
      return
    end
    # A client login stays on its own side: demo logins on demo companies,
    # live logins on live ones.
    if user.client? && company.demo? != (user.company&.demo? || false)
      errors.add(:company, "must belong to the same kind of client as the login")
      return
    end
    return if !company.practice_copy? || user.staff_member?

    errors.add(:company, "test workspaces are available only to payroll staff")
  end

  def test_workspace_access_level_shape
    return if company.blank?

    if user&.practice_company_id?
      errors.add(:workspace_access_level, "is unavailable to practice client logins") if workspace_access_level.present?
    elsif company.practice_copy? && workspace_access_level.blank?
      errors.add(:workspace_access_level, "is required for a test workspace")
    elsif !company.practice_copy? && workspace_access_level.present?
      errors.add(:workspace_access_level, "is only available for a test workspace")
    end
  end

  def grantor_must_belong_to_organization
    return if granted_by.blank? || company.blank?
    return if granted_by.super_admin? || granted_by.organization_id == company.organization_id

    errors.add(:granted_by, "must belong to the test workspace organization")
  end
end
