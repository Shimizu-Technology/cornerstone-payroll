# frozen_string_literal: true

class SeedHrTasksJob < ApplicationJob
  self.rls_mode = :company

  def perform(company_id, module_switch_id, source_type, source_id, policies_switch_id = nil)
    HrTaskSources.seed(company_id, module_switch_id, source_type, source_id, policies_switch_id: policies_switch_id)
  end
end
