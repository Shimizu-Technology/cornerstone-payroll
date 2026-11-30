# frozen_string_literal: true

class SeedHrTasksJob < ApplicationJob
  self.rls_mode = :company

  def perform(company_id, module_switch_id, source_type, source_id, family_ids = {})
    HrTaskSources.seed(company_id, module_switch_id, source_type, source_id, family_ids)
  end
end
