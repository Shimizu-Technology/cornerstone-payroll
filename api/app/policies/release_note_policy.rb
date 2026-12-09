# frozen_string_literal: true

# Authorization and server-side visibility policy for "What's new" release notes.
class ReleaseNotePolicy
  attr_reader :user, :company, :audience, :organization

  def self.audience_for(user)
    return nil unless user.is_a?(User) && user.payroll_access_allowed?
    return "firm_staff" if StaffRolePolicy.allowed?(user, :staff_workspace)
    return "client_portal" if user.client?

    nil
  end

  def self.organization_for(user, company: nil)
    return nil unless user.is_a?(User)
    return company&.organization || user.organization if user.super_admin?

    user.organization
  end

  def initialize(user, company: nil, organization: nil)
    @user = user
    @company = company
    @audience = self.class.audience_for(user)
    @organization = organization || self.class.organization_for(user, company: company)
  end

  def can_view_feed?
    audience.present? && organization.present?
  end

  def can_manage?
    return false unless user.is_a?(User) && user.payroll_access_allowed? && organization.present?
    return false unless StaffRolePolicy.allowed?(user, :manage_release_notes)

    user.super_admin? || user.organization_id == organization.id
  end

  def can_approve?(note = nil)
    return false unless user.is_a?(User) && user.payroll_access_allowed? && organization.present?
    return false unless StaffRolePolicy.allowed?(user, :approve_release_notes)
    return true if note.nil?

    note.is_a?(ReleaseNote) && note.organization_id == organization.id && note.client_portal?
  end

  def visible?(note)
    return false unless can_view_feed? && note.is_a?(ReleaseNote)

    visibility.visible?(note)
  end

  def can_view_screenshot?(note)
    visible?(note)
  end

  def visibility
    @visibility ||= ReleaseNotes::Visibility.new(
      user: user,
      organization: organization,
      audience: audience,
      company: company
    )
  end
end
