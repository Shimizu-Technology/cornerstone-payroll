# frozen_string_literal: true

module PriorProviderHistory
  # Recording a client's already-paid history is ordinary payroll work: the
  # same staff who run and commit that client's payroll may do it end to end.
  # History bound to admin activation (recorded under payroll.register_import
  # or for a client with payroll in another year) also needs client
  # administration to activate or reverse, permanently.
  module Authorization
    class NotAuthorized < StandardError; end

    CAPABILITY = :payroll_operations
    ADMIN_CAPABILITY = :manage_client_administration
    ERROR_MESSAGE = "Payroll staff with access to this client are required"
    ADMIN_ERROR_MESSAGE = "Client administration access is required to activate or reverse this history: it was recorded " \
      "with Register import across tax years on, or for a client with payroll in another tax year"

    module_function

    def allowed?(actor, company, admin: false)
      return false unless actor && company

      actor.payroll_access_allowed? && actor.can_access_company?(company.id) &&
        StaffRolePolicy.allowed?(actor, CAPABILITY, company: company) &&
        (!admin || StaffRolePolicy.allowed?(actor, ADMIN_CAPABILITY, company: company))
    end

    # Call with lock: true inside the business transaction, after its row locks.
    # Return a fresh actor so attribution and policy never reuse cached grants.
    def ensure_authorized!(actor:, company_id:, lock: false, admin: false)
      if lock
        actor = User.lock.find_by(id: actor&.id)
        CompanyAssignment.where(company_id: company_id, user_id: actor&.id).lock.load
      end
      company = Company.find_by(id: company_id)
      return actor if allowed?(actor, company, admin: admin)

      raise NotAuthorized, admin && allowed?(actor, company) ? ADMIN_ERROR_MESSAGE : ERROR_MESSAGE
    end
  end
end
