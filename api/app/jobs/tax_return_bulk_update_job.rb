# frozen_string_literal: true

# Runs a queued bulk change to Tax returns (TaxReturnBulkRun) outside the web
# request. It fails closed like every Tax job: without a verified isolated
# runtime it reads and changes nothing. Then, in the organization's Tax
# staff scope, it claims the run (queued to running, once), checks that the
# person who asked still holds an active Tax staff grant and that the Tax
# workspace is on, and changes each return exactly as the inline path does.
#
# Progress and per-return results are written to the run's row as it goes,
# collected from the first return, and every path ends the run done or
# failed: access ended, an error part way, or a lost isolated runtime. It
# doesn't retry; running the change again from the list is safe (a return
# already changed reads as unchanged).
class TaxReturnBulkUpdateJob < ApplicationJob
  queue_as :default

  PROGRESS_EVERY = 25

  def perform(organization_id, run_id)
    results = []
    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    run = TenantScope.with_tax_staff(organization_id) { claim(organization_id, run_id) }
    return unless run

    # The person, the organization and their access are checked as the
    # controller checks them, before entering the Tax scope; the grant is
    # looked up uncached.
    user = User.find_by(id: run.requested_by_id)
    organization = Organization.find_by(id: organization_id)
    allowed = TaxReturnBulkUpdate.staff_allowed?(user, organization)
    TenantScope.with_tax_staff(organization_id) do
      next run.finish!(results, status: "failed", error_code: "access_ended") unless allowed

      process(run, user, organization, results)
    end
  rescue StandardError => error
    Rails.error.report(error, handled: true, severity: :error,
      context: { event: "tax_return_bulk_update_failed", organization_id: organization_id, bulk_run_id: run_id })
    fail_run(organization_id, run_id, results)
  end

  private

  # The run, moved from queued to running in one UPDATE so two workers can't
  # both take it; nil when it's missing or already taken.
  def claim(organization_id, run_id)
    claimed = TaxReturnBulkRun.for_organization(organization_id).where(id: run_id, status: "queued")
      .update_all(status: "running", started_at: Time.current, updated_at: Time.current)
    TaxReturnBulkRun.for_organization(organization_id).find_by(id: run_id) if claimed == 1
  end

  def process(run, user, organization, results)
    updater = TaxReturnBulkUpdate.new(organization: organization, actor: user, action: run.bulk_action,
      value: run.value, audit_context: { request_id: "bulk_run:#{run.public_id}" }, selection: run.selection,
      run_id: run.id)
    updater.run(run.return_ids, every: PROGRESS_EVERY, results: results) { |_processed, so_far| run.record_progress!(so_far) }
    run.finish!(results, status: "done")
  end

  # Ends the run failed with whatever finished, in a fresh Tax staff scope
  # (the one the error came from may be gone). Best effort: if even this
  # can't be written, the error above is already reported.
  def fail_run(organization_id, run_id, results)
    TenantScope.with_tax_staff(organization_id) do
      run = TaxReturnBulkRun.for_organization(organization_id).find_by(id: run_id)
      run.finish!(results, status: "failed", error_code: "stopped") if run && !run.terminal?
    end
  rescue StandardError => error
    Rails.error.report(error, handled: true, severity: :error,
      context: { event: "tax_return_bulk_run_fail_write_failed", organization_id: organization_id, bulk_run_id: run_id })
  end
end
