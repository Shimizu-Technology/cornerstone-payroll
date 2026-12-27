# frozen_string_literal: true

# The phone number and email a firm's clients use when they have a question
# (piece 2e). A client always reads the contact of the firm that runs the
# company they have open, never their own login's home firm: one person can
# sign in to companies at two firms.
#
# Only the firm's own owner (legacy admin) or admin changes it, for their own
# firm. Platform admins manage organizations elsewhere and get no exception
# here. View As and client logins never reach the write.
module FirmSupportContact
  class Error < StandardError; end
  class Forbidden < Error; end
  class Invalid < Error; end

  FIELDS = %w[support_phone support_email].freeze

  class << self
    def allowed?(actor, organization)
      actor.present? && organization.present? &&
        StaffRolePolicy.allowed?(actor, :manage_organization) &&
        actor.payroll_access_allowed? &&
        actor.organization_id == organization.id
    end

    # What a client of this company sees.
    def for_company(company)
      organization = company.organization
      {
        firm_name: organization.name,
        company_name: company.name,
        support_phone: organization.support_phone,
        support_email: organization.support_email
      }
    end

    # What the firm's own owner or admin sees in settings.
    def status_for(organization)
      {
        organization_id: organization.id,
        organization_name: organization.name,
        support_phone: organization.support_phone,
        support_email: organization.support_email
      }
    end

    def update!(organization, actor:, support_phone:, support_email:)
      Current.prevent_view_as_side_effects!
      raise Forbidden, refusal unless allowed?(actor, organization)

      values = { "support_phone" => text!(support_phone, "Phone number"), "support_email" => text!(support_email, "Email") }

      Organization.transaction do
        locked = OrganizationLock.acquire!(organization.id, mode: "FOR NO KEY UPDATE")
        raise Forbidden, refusal unless allowed?(actor, locked)

        before = locked.slice(*FIELDS)
        locked.assign_attributes(values)
        raise ActiveRecord::RecordInvalid, locked unless locked.valid?
        return locked unless locked.changed?

        locked.save!
        AuditLog.record!(
          user: actor,
          organization_id: locked.id,
          company_id: nil,
          action: "organization_support_contact#update",
          record_type: "Organization",
          record_id: locked.id,
          subject_name: locked.name,
          event_category: "configuration",
          metadata: { "before_values" => before, "after_values" => locked.slice(*FIELDS) }
        )
        locked
      end
    end

    private

    def refusal
      "Only this firm's owner or an organization admin can change the phone number and email clients see."
    end

    def text!(value, label)
      return nil if value.nil?
      raise Invalid, "#{label} must be text" unless value.is_a?(String)

      value
    end
  end
end
