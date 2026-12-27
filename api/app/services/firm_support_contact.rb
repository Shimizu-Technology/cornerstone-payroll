# frozen_string_literal: true

# The phone number and email a firm's clients use when they have a question
# (piece 2e). A client always reads the contact of the firm that runs the
# company they have open, never their own login's home firm: one person can
# sign in to companies at two firms.
#
# Only the firm's own owner (legacy admin) or admin changes it, for their own
# firm. Platform admins manage organizations elsewhere and get no exception
# here. View As, Clerk "Sign in as" and client logins never reach the write.
module FirmSupportContact
  class Error < StandardError; end
  class Forbidden < Error; end
  class Invalid < Error; end
  # Someone else saved since the form opened; current is what is there now.
  class Conflict < Error
    attr_reader :current

    def initialize(current)
      @current = current
      super("Someone else just changed the phone number or email. Here is what is saved now; check it, then save yours again.")
    end
  end

  FIELDS = %w[support_phone support_email].freeze
  IMPERSONATION_REFUSAL = "The phone number and email clients see can't be opened or changed while signed in as someone else."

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

    # expected: the values the person's form opened with. If someone else saved
    # since, nothing is written and Conflict carries what is there now.
    def update!(organization, actor:, support_phone:, support_email:, expected:)
      Current.prevent_view_as_side_effects!
      # Clerk "Sign in as" too, not only View As: the person signed in is not
      # the firm admin whose name the change would carry.
      raise Forbidden, IMPERSONATION_REFUSAL if Current.impersonated_session?
      raise Forbidden, refusal unless allowed?(actor, organization)

      values = { "support_phone" => text!(support_phone, "Phone number"), "support_email" => text!(support_email, "Email") }
      opened_with = FIELDS.index_with { |field| comparable(field, text!(expected.fetch(field), "The value the form opened with")) }

      Organization.transaction do
        Organization.connection.execute("SET LOCAL lock_timeout = '5s'")
        locked = OrganizationLock.acquire!(organization.id, mode: "FOR NO KEY UPDATE")
        raise Forbidden, refusal unless allowed?(actor, locked)

        before = locked.slice(*FIELDS)
        raise Conflict.new(status_for(locked)) unless FIELDS.all? { |field| comparable(field, before[field]) == opened_with[field] }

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

    # Saved values are already tidied (Organization#normalize_support_contact);
    # tidy the form's the same way, so "" and nil, or a case change, match.
    def comparable(field, value)
      tidy = field == "support_phone" ? value.to_s.squish : value.to_s.strip.downcase
      tidy.presence
    end

    def text!(value, label)
      return nil if value.nil?
      raise Invalid, "#{label} must be text" unless value.is_a?(String)

      value
    end
  end
end
