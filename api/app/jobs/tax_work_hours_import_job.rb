# frozen_string_literal: true

# Runs one "Refresh hours from Tax" import. Retries for slow or flaky
# responses happen inside TaxWorkHours::Client; a failed import keeps its
# plain-language reason and leaves the stored hours unchanged.
#
# If the worker running an import dies, the import stays "running" until its
# lease ends. When Solid Queue runs this job again, it waits out the lease and
# then takes the import over (WorkHourImport#claim! lets exactly one worker in).
#
# An import for an organization enforced without Firm Operations is marked
# failed without calling Tax, and stored hours stay unchanged. Runs as system:
# that check reads organization_entitlements, an RLS-protected table.
class TaxWorkHoursImportJob < ApplicationJob
  self.rls_mode = :system

  NOT_ENTITLED_MESSAGE = TaxWorkHours::Error::MESSAGES.fetch(PlatformEntitlements::FirmOperations::ERROR_CODE)

  class LeaseHeld < StandardError; end

  queue_as :default
  # A live worker kept the import the whole time: nothing for this run to do.
  retry_on LeaseHeld, wait: WorkHourImport::RUNNING_LEASE / 2, attempts: 4 do |_job, error|
    Rails.logger.info("[TaxWorkHours] #{error.message}; leaving it with that worker")
  end

  def perform(import_id)
    import = WorkHourImport.find_by(id: import_id)
    return unless import && import.status.in?(WorkHourImport::ACTIVE_STATUSES)
    return skip_not_entitled!(import) unless PlatformEntitlements::FirmOperations.permits?(import.organization)
    raise LeaseHeld, "import #{import.id} is held by another worker" if import.lease_remaining

    TaxWorkHours::Importer.call(import)
  end

  private

  # Fails the import before any fetch. A worker still holding it can't commit
  # once it is no longer running under its claim token, and Importer#replace!
  # re-checks the entitlement under the organization lock, so a revocation
  # during a fetch already in flight also fails it without saving hours.
  def skip_not_entitled!(import)
    now = Time.current
    WorkHourImport.where(id: import.id, status: WorkHourImport::ACTIVE_STATUSES)
                  .update_all(status: "failed", finished_at: now, claim_token: nil, lease_expires_at: nil,
                              error_code: PlatformEntitlements::FirmOperations::ERROR_CODE, error_message: NOT_ENTITLED_MESSAGE,
                              updated_at: now)
    Rails.logger.info("[TaxWorkHours] import #{import.id} skipped: Firm Operations is not entitled")
  end
end
