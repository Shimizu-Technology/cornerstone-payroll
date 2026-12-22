# frozen_string_literal: true

# Runs a queued bulk change to Tax returns (TaxReturnBulkRun) outside the web
# request. It fails closed like every Tax job: without a verified isolated
# runtime it reads and changes nothing. Then, in the organization's Tax
# staff scope, it claims the run (queued to running, once), checks that the
# person who asked still holds an active Tax staff grant and that the Tax
# workspace is on, and changes each return exactly as the inline path does.
#
# Progress and per-return results are written to the run's row as it goes,
# collected from the first return, and every path this worker owns ends the
# run done or failed (access ended, or an error part way). Without a verified
# isolated runtime it raises and writes nothing; the run then closes as
# stopped once it goes stale. A duplicate delivery that can't claim the run
# leaves it alone. It doesn't retry; running the change again from the list is safe (a return
# already changed reads as unchanged).
#
# The claim fences the worker: every return commits together with a
# heartbeat that lands only while the run is still running under this
# claim. If a status check closed the run as stale (TaxReturnBulkRun.close_stale!),
# the next return rolls back, the job stops, and the run keeps its stopped state.
class TaxReturnBulkUpdateJob < ApplicationJob
  queue_as :default

  PROGRESS_EVERY = 25

  def perform(organization_id, run_id)
    results = []
    claimed = false
    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    run = TenantScope.with_tax_staff(organization_id) { claim(organization_id, run_id) }
    return unless run

    claimed = true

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
  rescue RlsDatabase::IsolatedRuntimeNotReadyError => error
    # Fail closed: no read or write of any Tax table without a verified
    # runtime, not even to mark the run. A run this job had claimed is closed
    # as stopped once its heartbeat goes stale (TaxReturnBulkRun.close_stale!).
    Rails.error.report(error, handled: true, severity: :error,
      context: { event: "tax_return_bulk_update_runtime_not_ready", organization_id: organization_id, bulk_run_id: run_id })
    raise
  rescue TaxReturnBulkRun::Fenced => error
    # Closed under us (stale or already ended): stop, and leave its state alone.
    Rails.logger.info("[tax_return_bulk_update] #{error.message}; stopping")
  rescue StandardError => error
    Rails.error.report(error, handled: true, severity: :error,
      context: { event: "tax_return_bulk_update_failed", organization_id: organization_id, bulk_run_id: run_id })
    # Only the worker that claimed the run may end it. A duplicate delivery
    # that failed before claiming must not touch a run another worker owns.
    fail_run(organization_id, run_id, results) if claimed
  end

  private

  # The run, moved from queued to running in one UPDATE so two workers can't
  # both take it; nil when it's missing or already taken.
  def claim(organization_id, run_id)
    TaxReturnBulkRun.claim(TaxReturnBulkRun.for_organization(organization_id), run_id)
  end

  def process(run, user, organization, results)
    updater = TaxReturnBulkUpdate.new(organization: organization, actor: user, action: run.bulk_action,
      value: run.value, audit_context: { request_id: "bulk_run:#{run.public_id}" }, selection: run.selection,
      run_id: run.id, row_guard: -> { run.heartbeat! })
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
  rescue TaxReturnBulkRun::Fenced
    nil # Already closed: its state stands.
  rescue StandardError => error
    Rails.error.report(error, handled: true, severity: :error,
      context: { event: "tax_return_bulk_run_fail_write_failed", organization_id: organization_id, bulk_run_id: run_id })
  end
end
