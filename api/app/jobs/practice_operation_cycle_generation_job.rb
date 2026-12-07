# frozen_string_literal: true

# Generates the day's Operations Board cycles (#977) for every active
# organization with org.tax_practice.workspace on, each in its own audited
# Tax system scope that reads and writes only that organization's rows. It
# touches no Tax table and needs no isolated runtime while no organization
# has the workspace on; once one does, it fails closed unless
# RlsDatabase.verify_isolated_runtime! passes. Idempotent: running it again
# the same ChST day creates nothing.
class PracticeOperationCycleGenerationJob < ApplicationJob
  queue_as :default

  def perform(organization_id = nil)
    organizations = Organization.active.order(:id)
    organizations = organizations.where(id: organization_id) if organization_id
    ids = organizations.pluck(:id).select { |id| workspace_on?(id) }
    return if ids.empty?

    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    date = PayrollBusinessClock.today
    ids.each do |id|
      summary = ActiveRecord::Base.transaction do
        TenantScope.as_tax_system(reason: "Generate the day's Operations Board cycles", actor: self.class.name,
          organization_id: id, action: "practice_operation_cycle_auto_generation", metadata: { run_date: date.iso8601 }) do
          PracticeOperationAutoGeneration.run!(organization_id: id, date: date)
        end
      end
      PayrollTelemetry.log(:info, "practice_operation_cycles_generated", organization_id: id, run_date: date.iso8601,
        created_count: summary.created_ids.size, existing_count: summary.existing_count, refused: summary.refused,
        failed_count: summary.failed_ids.size)
    end
  end

  private

  def workspace_on?(organization_id)
    sql = ActiveRecord::Base.sanitize_sql_array([
      "SELECT ? = ANY (active_switch_keys) FROM organization_module_runtime_state(?)",
      OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY, organization_id
    ])
    ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } == true
  end
end
