# frozen_string_literal: true

# An address approved for one demo company (Settings → Demo access): added by
# an admin, or by a staff admin's invite while "Only allow listed addresses"
# is off. Logins and outbound email check it through DemoAccess.listed?.
class DemoEmailApproval < ApplicationRecord
  SOURCES = %w[admin_added client_invite].freeze
  FUNCTION = "payroll_demo_email_approved(bigint, text)"

  belongs_to :company
  belongs_to :created_by, class_name: "User", optional: true

  before_validation { self.email = DemoOutbound.normalize(EmailInput.clean(email)) }

  validates :email, presence: true, length: { maximum: 254 }, format: { with: URI::MailTo::EMAIL_REGEXP }
  validates :email, uniqueness: { scope: :company_id, message: "is already on this demo's list" }
  validates :source, inclusion: { in: SOURCES }
  validate :company_is_demo

  # Whether the address is on the company's list, from any tenant scope (see
  # db/migrate/support/demo_email_approval_function.rb). Fails closed.
  def self.approved?(company_id:, email:)
    address = DemoOutbound.normalize(email)
    return false if company_id.blank? || address.nil?

    # Checked first, so a missing grant answers false instead of aborting
    # the caller's transaction.
    return false unless function_executable?

    binds = [
      ActiveRecord::Relation::QueryAttribute.new("company_id", Integer(company_id), ActiveRecord::Type::Integer.new(limit: 8)),
      ActiveRecord::Relation::QueryAttribute.new("email", address, ActiveRecord::Type::String.new)
    ]
    connection.select_value("SELECT payroll_demo_email_approved($1, $2)", "Demo email approval check", binds) == true
  rescue ActiveRecord::StatementInvalid => error
    Rails.logger.warn("[DemoEmailApproval] approval check failed closed: #{error.class}")
    false
  end

  def self.function_executable?
    bind = ActiveRecord::Relation::QueryAttribute.new("function", FUNCTION, ActiveRecord::Type::String.new)
    connection.select_value("SELECT has_function_privilege(to_regprocedure($1), 'EXECUTE')", "Demo email approval function check", [ bind ]) == true
  end
  private_class_method :function_executable?

  private

  def company_is_demo
    errors.add(:company, "must be a demo company") unless company&.demo?
  end
end
