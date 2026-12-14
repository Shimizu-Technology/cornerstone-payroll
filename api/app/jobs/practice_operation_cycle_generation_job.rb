# frozen_string_literal: true

# Generates the day's Operations Board cycles (#977) for every active
# organization with org.tax_practice.workspace on, each in its own audited
# Tax system scope and transaction that reads and writes only that
# organization's rows. One organization's failure is reported and never stops
# the next; the job raises PartialFailure at the end, naming the failed
# organizations, so the run is retried (idempotently). It touches no Tax
# table and needs no isolated runtime while no organization has the
# workspace on; once one does, it fails closed unless
# RlsDatabase.verify_isolated_runtime! passes. Running it again the same ChST
# day creates nothing.
class PracticeOperationCycleGenerationJob < ApplicationJob
  class PartialFailure < StandardError; end

  queue_as :default

  def perform(organization_id = nil)
    organizations = Organization.active.order(:id)
    organizations = organizations.where(id: organization_id) if organization_id
    ids = organizations.pluck(:id).select { |id| workspace_on?(id) }
    return if ids.empty?

    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    date = PayrollBusinessClock.today
    failed = ids.reject { |id| generate_for(id, date) }
    raise PartialFailure, "Operations Board generation failed for organizations #{failed.join(', ')}" if failed.any?
  end

  private

  # True when the organization's run committed with no assignment failing
  # (a failed one is retried by the next, idempotent, run).
  def generate_for(organization_id, date)
    summary = ActiveRecord::Base.transaction do
      TenantScope.as_tax_system(reason: "Generate the day's Operations Board cycles", actor: self.class.name,
        organization_id: organization_id, action: "practice_operation_cycle_auto_generation",
        metadata: { run_date: date.iso8601 }) do
        PracticeOperationAutoGeneration.run!(organization_id: organization_id, date: date)
      end
    end
    PayrollTelemetry.log(:info, "practice_operation_cycles_generated", organization_id: organization_id,
      run_date: date.iso8601, created_count: summary.created_ids.size, existing_count: summary.existing_count,
      refused: summary.refused, failed_count: summary.failed_ids.size, failed_ids: summary.failed_ids.first(20))
    summary.failed_ids.empty?
  rescue StandardError => error
    Rails.error.report(error, handled: true, severity: :error,
      context: { event: "practice_operation_cycle_generation_failed", organization_id: organization_id })
    false
  end

  def workspace_on?(organization_id)
    sql = ActiveRecord::Base.sanitize_sql_array([
      "SELECT ? = ANY (active_switch_keys) FROM organization_module_runtime_state(?)",
      OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY, organization_id
    ])
    ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } == true
  end
end
