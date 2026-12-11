# frozen_string_literal: true

# An address approved for one immutable demo organization (organizations.demo):
# added when a staff admin types an email into an invite (org creation, Add
# Admin, edit pending org admin email, resend invite, staff/tax_only invite).
# DemoOutbound checks it through DemoOrganizationEmailApproval.approved?.
class DemoOrganizationEmailApproval < ApplicationRecord
  SOURCES = %w[admin_added org_admin_invite staff_invite tax_staff_invite].freeze
  FUNCTION = "payroll_demo_organization_email_approved(bigint, text)"

  belongs_to :organization
  belongs_to :created_by, class_name: "User", optional: true

  before_validation { self.email = DemoOutbound.normalize(EmailInput.clean(email)) }

  validates :email, presence: true, length: { maximum: 254 }, format: { with: URI::MailTo::EMAIL_REGEXP }
  validates :email, uniqueness: { scope: :organization_id, message: "is already on this demo organization's list" }
  validates :source, inclusion: { in: SOURCES }
  validate :organization_is_demo

  # Whether the address is on the demo organization's list, from any tenant
  # scope (see db/migrate/support/demo_organization_email_approval_function.rb).
  # Fails closed.
  def self.approved?(organization_id:, email:)
    address = DemoOutbound.normalize(email)
    return false if organization_id.blank? || address.nil?

    binds = [
      ActiveRecord::Relation::QueryAttribute.new("organization_id", Integer(organization_id), ActiveRecord::Type::Integer.new(limit: 8)),
      ActiveRecord::Relation::QueryAttribute.new("email", address, ActiveRecord::Type::String.new)
    ]
    transaction(requires_new: true) do
      connection.select_value("SELECT payroll_demo_organization_email_approved($1, $2)", "Demo organization email approval check", binds) == true
    end
  rescue ActiveRecord::StatementInvalid => error
    Rails.logger.warn("[DemoOrganizationEmailApproval] approval check failed closed: #{error.class}")
    false
  end

  private

  def organization_is_demo
    errors.add(:organization, "must be a demo organization") unless organization&.demo?
  end
end
