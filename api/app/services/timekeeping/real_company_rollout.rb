# frozen_string_literal: true

module Timekeeping
  # Which companies get the Phase 3 worker features (leave requests, cutoff
  # notices, worker statements) once the phone clock is open. A demo company
  # always does. A real company does only after an admin turns on
  # timekeeping.cutoff_controls for it, so a real company with just the phone
  # clock on (Cornerstone Tax) sees no change. Callers still check the phone
  # clock switch, the company's status and practice copies themselves.
  module RealCompanyRollout
    SWITCH_KEY = ModuleSwitch::CUTOFF_CONTROLS_KEY

    module_function

    # activations: the company's ModuleSwitch.open_activations when the caller
    # already read them, so this adds no query.
    def opted_in?(company, activations: nil)
      return true if company.demo?

      activations ? ModuleSwitch.on_among?(company, SWITCH_KEY, activations) : ModuleSwitch.on?(company, SWITCH_KEY)
    end

    # Under the caller's Company lock and open phone clock activation: a real
    # company also holds its open cutoff switch FOR SHARE (parent before
    # child, as ModuleSwitch.with_open_family does), so a switch-off waits.
    def with_opt_in!(locked_company)
      return yield if locked_company.demo?

      ModuleSwitch.with_open!(locked_company, SWITCH_KEY) { yield }
    end
  end
end
