# frozen_string_literal: true

class SeedHrTasksJob < ApplicationJob
  self.rls_mode = :company

  def perform(company_id, module_switch_id, source_type, source_id, family_ids = {}, policies_switch_id = nil)
    if family_ids.is_a?(Integer)
      policies_switch_id = family_ids
      family_ids = {}
    end
    HrTaskSources.seed(company_id, module_switch_id, source_type, source_id, family_ids, policies_switch_id: policies_switch_id)
  end
end
