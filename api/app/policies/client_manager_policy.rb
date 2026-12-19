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

    # nil when allowed, otherwise one of REFUSALS' keys. Reads fresh every
    # time: no query cache and no request cache of operating profiles, so a
    # caller asking again under its locks sees the rows it locked, not a read
    # from earlier in the request.
    def denial_reason(actor, action, company:)
      ActiveRecord::Base.uncached do
        CompanyFeatures.without_cache { evaluate(actor, action.to_s, company) }
      end
    end

    def refusal_message(reason)
      REFUSALS.fetch(reason)
    end

    # A client login that can act for this company at all, before gates and
    # settings. Viewers never can.
    # Read-only: a closed practice login is refused here, not deactivated.
    def client_manager?(actor, company)
      actor.is_a?(User) && actor.client? && !actor.client_viewer? &&
        actor.organization_id.present? && actor.organization_id == company.organization_id &&
        actor.payroll_access_allowed?(deactivate_closed_practice: false) && actor.can_access_company?(company.id) &&
        !company.test_workspace_read_only?
    end

    # A practice copy never opens a gate, matching ModuleSwitch, which treats
    # every switch in a practice copy as off.
    def gate_open?(company, action)
      return false if company.practice_copy?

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

    # A client login's raw W-4 or W-9 scan download. While the company's form
    # gate is closed nothing changes (nil). Once it opens, a scan is a full
    # copy: the full_form_copy action, which refuses View As, Sign in as,
    # viewers and a client whose full-copy setting is off.
    def scan_copy_denial(actor, company)
      return unless scan_copy_gate_open?(company)

      ActiveRecord::Base.uncached do
        CompanyFeatures.without_cache { evaluate(actor, "full_form_copy", company) }
      end
    end

    # Whether a client's raw W-4 or W-9 scan counts as a full copy, read fresh.
    def scan_copy_gate_open?(company)
      return false unless company.is_a?(Company)

      ActiveRecord::Base.uncached do
        CompanyFeatures.without_cache { gate_open?(company, "full_form_copy") }
      end
    end

    # Which actions the actor may take at this company, for showing or hiding
    # buttons. Display only: every write asks #allowed? again.
    def permissions(actor, company)
      ACTIONS.index_with { |action| evaluate(actor, action, company).nil? }
    end

    private

    def evaluate(actor, action, company)
      raise ArgumentError, "Unknown client manager action: #{action}" unless ACTIONS.include?(action)
      return :not_client_manager unless company.is_a?(Company) && company.persisted? && client_manager?(actor, company)
      return :impersonated if Current.impersonated_session?
      return :gate_off unless gate_open?(company, action)
      return :setting_off unless setting_on?(company, action)

      nil
    end
  end
end
