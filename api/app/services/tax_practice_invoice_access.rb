# frozen_string_literal: true

# Who may reach an Invoice Center invoice or recipient tagged
# tax_practice_origin (#976). Everyone else, including AI features, finance
# API tokens, reports and background sends, sees Invoice.payroll_visible and
# InvoiceRecipient.payroll_visible only.
#
# A Tax-cleared actor needs all of:
# - org.tax_practice.workspace on and org.firm_ops entitled for the
#   organization, read through organization_module_runtime_state (so the
#   check works in a Tax scope, which can't read organization_entitlements);
# - an active Tax staff grant for that organization, read uncached through
#   tax_staff_grant_lookup;
# - firm billing authorization: an active admin (manage_organization) who can
#   open the finance book.
#
# A Payroll admin request also needs what TaxPractice::BaseController checks
# before any Tax endpoint: the verified isolated runtime (which in production
# already demands the RLS context guard), a verified second factor, no View-As
# or impersonation, and a session neither SessionFence nor the assisted W-4
# facilitator fence has ended. It is the same bar as a Tax page's, so a bill
# made on a return always opens for the person who made it. Any error reads
# as not cleared.
module TaxPracticeInvoiceAccess
  FIRM_OPS_KEY = PlatformEntitlements::FirmOperations::MODULE_KEY
  WORKSPACE_KEY = OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY
  RUNTIME_STATE_SQL = "SELECT active_switch_keys, entitled_module_keys FROM organization_module_runtime_state(?)"

  module_function

  # The in-memory checks, then the organization's switch and entitlement
  # (one query, false for every organization without Tax Practice), and only
  # then the session fence, isolated runtime, billing rights and grant.
  def payroll_cleared?(user:, organization_id:, finance_book:, clerk_payload:, view_as:)
    return false if user.nil? || organization_id.blank? || view_as || !clerk_payload.is_a?(Hash) || clerk_payload.key?("act")
    return false unless MfaPolicy.verified_second_factor?(clerk_payload)
    return false unless workspace_and_firm_ops?(organization_id)
    return false if SharedIdentity::SessionFence.fenced?(user, clerk_payload)
    return false if W4AssistedSigning.facilitator_session_fenced?(user: user, claims: clerk_payload)

    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    billing_authorized?(user, organization_id, finance_book) &&
      TaxStaffAccessGrant.lookup_active(user_id: user.id, organization_id: organization_id).present?
  rescue RlsDatabase::IsolatedRuntimeNotReadyError, ActiveRecord::ActiveRecordError
    false
  end

  def cleared?(user:, organization_id:, finance_book:)
    workspace_and_firm_ops?(organization_id) && billing_authorized?(user, organization_id, finance_book) &&
      TaxStaffAccessGrant.lookup_active(user_id: user.id, organization_id: organization_id).present?
  end

  def workspace_and_firm_ops?(organization_id)
    sql = ActiveRecord::Base.sanitize_sql_array([ RUNTIME_STATE_SQL, Integer(organization_id) ])
    row = ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_one(sql) }
    return false unless row

    switches, modules = row.values_at("active_switch_keys", "entitled_module_keys").map { |value| pg_array(value) }
    switches.include?(WORKSPACE_KEY) && modules.include?(FIRM_OPS_KEY)
  end

  def billing_authorized?(user, organization_id, finance_book)
    user&.active? && StaffRolePolicy.allowed?(user, :manage_organization) && finance_book.present? &&
      finance_book.organization_id == organization_id.to_i && finance_book.active? &&
      (finance_book.company_id.nil? || user.can_access_company?(finance_book.company_id)) &&
      FinanceBook.accessible_to(user).exists?(id: finance_book.id)
  end

  def pg_array(value)
    value.is_a?(Array) ? value : PG::TextDecoder::Array.new.decode(value.to_s)
  end
  private_class_method :pg_array
end
