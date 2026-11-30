# frozen_string_literal: true

class DeactivateEmployeeCredentialsForTerminationJob < ApplicationJob
  self.rls_mode = :company
  queue_as :default
  retry_on StandardError, wait: :polynomially_longer, attempts: 5

  def perform(company_id, module_switch_id, status_event_id = nil)
    EmployeeCredentials::Manager.deactivate_for_termination_event!(
      company_id: company_id,
      module_switch_id: module_switch_id,
      status_event_id: status_event_id
    )
  end
end
