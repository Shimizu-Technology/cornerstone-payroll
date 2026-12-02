# frozen_string_literal: true

class SeedW4HireTaskJob < ApplicationJob
  queue_as :default
  retry_on StandardError, wait: :polynomially_longer, attempts: 3

  def perform(company_id, switch_id, type, source_id)
    HrTaskSources.scoped(company_id) { W4HrTasks.seed_hire!(company_id, switch_id, type, source_id) }
  end
end
