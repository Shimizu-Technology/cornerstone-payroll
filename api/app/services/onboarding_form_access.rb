# frozen_string_literal: true

# Who may take a slice 2 onboarding action (spec v5 §4, §5): add or close a
# pre-engagement contractor, cancel a request, Request a W-9 first, Engage,
# and quarantine a misdirected W-9.
#
# Everything here sits behind the company's hr.form_requests gate, for staff
# and client managers alike, so a merged build changes nothing for a company
# until Cornerstone opens it (test 20).
#
# - Staff keep today's capability for the action: payroll_operations to send
#   and manage requests (the same as sending a W-9 today),
#   manage_client_configuration to decide (Engage, quarantine).
# - Client managers go through ClientManagerPolicy: a manager (not a viewer)
#   with access and payroll access, in a direct session, with the gate open,
#   and, for Engage and quarantine, the company's own setting on. Adding,
#   closing and cancelling need no setting (§4).
#
# Services call authorize! once before their locks and again after taking the
# company lock, reading fresh both times.
module OnboardingFormAccess
  class Denied < StandardError
    attr_reader :code

    def initialize(message, code: "forbidden")
      super(message)
      @code = code
    end
  end

  class GateOff < StandardError; end

  STAFF_CAPABILITIES = {
    add_contractor: :payroll_operations,
    close_intake: :payroll_operations,
    cancel_request: :payroll_operations,
    request_w9_first: :payroll_operations,
    engage: :manage_client_configuration,
    quarantine: :manage_client_configuration
  }.freeze
  # The ClientManagerPolicy action whose company setting must be on, if any.
  CLIENT_SETTINGS = { engage: "engage_contractor", quarantine: "quarantine_w9" }.freeze
  # Any form action names the hr.form_requests gate in ClientManagerPolicy.
  GATE_ACTION = "engage_contractor"
  STAFF_DENIED = "You don't have permission to do this for this company."

  module_function

  def gate_open?(company)
    company.is_a?(Company) && !company.practice_copy? && ModuleSwitch.on?(company, ModuleSwitch::FORM_REQUESTS_KEY)
  end

  # Under the company lock: the controller's write-access recheck (fresh actor,
  # assignments, read-only workspaces) when given, then this policy again.
  def reauthorize!(actor, company, action, revalidate = nil)
    actor = revalidate.call if revalidate
    authorize!(actor, company, action)
  end

  def allowed?(actor, company, action)
    denial(actor, company, action).nil?
  end

  def authorize!(actor, company, action)
    reason = denial(actor, company, action)
    return actor unless reason
    raise GateOff, "Form requests aren't turned on for this company." if reason == :gate_off

    message = reason == :staff_denied ? STAFF_DENIED : ClientManagerPolicy.refusal_message(reason)
    raise Denied.new(message, code: reason == :staff_denied ? "forbidden" : "client_manager_#{reason}")
  end

  # nil when allowed. Reads fresh: no query cache and no operating-profile
  # cache, so a check under a lock sees the rows that lock covers.
  def denial(actor, company, action)
    action = action.to_sym
    raise ArgumentError, "Unknown onboarding action: #{action}" unless STAFF_CAPABILITIES.key?(action)

    ActiveRecord::Base.uncached do
      CompanyFeatures.without_cache do
        next :gate_off unless gate_open?(company)
        next :staff_denied if company.test_workspace_read_only? && !client_actor?(actor)
        next :impersonated if Current.view_as_grant || Current.impersonated_session?
        next staff_denial(actor, company, action) if actor.is_a?(User) && actor.staff_member?

        client_denial(actor, company, action)
      end
    end
  end

  def staff_denial(actor, company, action)
    return if actor.payroll_access_allowed? && actor.can_access_company?(company.id) &&
      StaffRolePolicy.allowed?(actor, STAFF_CAPABILITIES.fetch(action), company: company)

    :staff_denied
  end

  def client_denial(actor, company, action)
    setting = CLIENT_SETTINGS[action]
    return ClientManagerPolicy.denial_reason(actor, setting, company: company) if setting
    return :not_client_manager unless ClientManagerPolicy.client_manager?(actor, company)
    return :gate_off unless ClientManagerPolicy.gate_open?(company, GATE_ACTION)

    nil
  end

  # For showing or hiding buttons. Every write asks authorize! again.
  def permissions(actor, company)
    return STAFF_CAPABILITIES.keys.index_with { false } unless gate_open?(company)

    STAFF_CAPABILITIES.keys.index_with { |action| allowed?(actor, company, action) }
  end

  def client_actor?(actor)
    actor.is_a?(User) && actor.client?
  end
end
