# frozen_string_literal: true

# What a client manager may do on onboarding forms (onboarding spec v5 §4, §5).
#
# StaffRolePolicy grants staff roles only, and stays that way. This policy
# answers for client logins: a manager may act only when every one of these
# holds, and each caller asks again under its lock when the action commits.
#
# - a client login that isn't a viewer, in the company's own organization,
#   with access to this company and payroll access allowed;
# - a direct session: no View As, no Clerk Sign in as (`act` claim);
# - the company's release gate for the action is open: the hr.form_requests
#   module switch for form actions, the client_portal.manager_app_access
#   operating-profile option for sign-up and login actions. Both are off by
#   default, so a merged build changes nothing for a real client;
# - the company's own setting for the action (default on), which staff with
#   manage_client_administration can turn off for one client.
class ClientManagerPolicy
  ACTIONS = %w[
    print_codes reset_sign_up change_login review_w4 review_w9 engage_contractor quarantine_w9 full_form_copy
  ].freeze
  APP_ACCESS_ACTIONS = %w[print_codes reset_sign_up change_login].freeze
  FORM_ACTIONS = (ACTIONS - APP_ACCESS_ACTIONS).freeze
  APP_ACCESS_OPTION = "client_portal.manager_app_access"
  SETTING_PREFIX = "client_portal.manager_actions."

  REFUSALS = {
    not_client_manager: "Only a client manager with access to this company can do this.",
    impersonated: "Exit Sign in as or View As before doing this.",
    gate_off: "This isn't turned on for this company.",
    setting_off: "This action is turned off for this company."
  }.freeze

  class << self
    def allowed?(actor, action, company:)
      denial_reason(actor, action, company: company).nil?
    end

    # nil when allowed, otherwise one of REFUSALS' keys.
    def denial_reason(actor, action, company:)
      action = action.to_s
      raise ArgumentError, "Unknown client manager action: #{action}" unless ACTIONS.include?(action)
      return :not_client_manager unless company.is_a?(Company) && company.persisted? && client_manager?(actor, company)
      return :impersonated if Current.impersonated_session?
      return :gate_off unless gate_open?(company, action)
      return :setting_off unless setting_on?(company, action)

      nil
    end

    def refusal_message(reason)
      REFUSALS.fetch(reason)
    end

    # A client login that can act for this company at all, before gates and
    # settings. Viewers never can.
    def client_manager?(actor, company)
      actor.is_a?(User) && actor.client? && !actor.client_viewer? &&
        actor.organization_id.present? && actor.organization_id == company.organization_id &&
        actor.payroll_access_allowed? && actor.can_access_company?(company.id) &&
        !company.test_workspace_read_only?
    end

    def gate_open?(company, action)
      features = CompanyFeatures.for(company)
      return false unless features.client_portal_enabled?

      if APP_ACCESS_ACTIONS.include?(action.to_s)
        features.option(APP_ACCESS_OPTION) == true
      else
        ModuleSwitch.on?(company, ModuleSwitch::FORM_REQUESTS_KEY)
      end
    end

    def setting_on?(company, action)
      CompanyFeatures.for(company).option("#{SETTING_PREFIX}#{action}") == true
    end

    # Which actions the actor may take at this company, for showing or hiding
    # buttons. Display only: every write asks #allowed? again.
    def permissions(actor, company)
      ACTIONS.index_with { |action| allowed?(actor, action, company: company) }
    end
  end
end
