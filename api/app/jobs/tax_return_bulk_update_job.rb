# frozen_string_literal: true

# Runs a bulk change to more than TaxReturnBulkUpdate::INLINE_LIMIT Tax
# returns outside the web request, reporting progress through
# TaxReturnBulkRun. It checks again that the person who asked still holds an
# active Tax staff grant and that the Tax workspace is on, then changes each
# return inside the Tax staff scope exactly as the inline path does.
#
# It doesn't retry: a failed run is marked failed with the returns already
# done listed, and running it again from the list is safe (a return already
# changed reads as unchanged).
class TaxReturnBulkUpdateJob < ApplicationJob
  queue_as :default

  def perform(organization_id, user_id, token, bulk_action, value, ids, audit_context = {}, selection = "filter")
    organization = Organization.find_by(id: organization_id)
    user = User.find_by(id: user_id)
    return unless TaxReturnBulkRun.read(organization_id, token)

    unless TaxReturnBulkUpdate.staff_allowed?(user, organization)
      return TaxReturnBulkRun.update!(organization_id, token, status: "failed", error: "access_ended",
        finished_at: Time.current.iso8601)
    end

    TaxReturnBulkRun.update!(organization_id, token, status: "running")
    results = []
    TenantScope.with_tax_staff(organization.id) do
      updater = TaxReturnBulkUpdate.new(organization: organization, actor: user, action: bulk_action, value: value,
        audit_context: audit_context, selection: selection)
      updater.run(Array(ids)) do |_processed, so_far|
        results = so_far
        TaxReturnBulkRun.update!(organization_id, token, **TaxReturnBulkRun.progress(so_far))
      end
    end
    TaxReturnBulkRun.update!(organization_id, token, status: "done", finished_at: Time.current.iso8601,
      **TaxReturnBulkRun.progress(results))
  rescue StandardError => error
    Rails.error.report(error, handled: true, severity: :error,
      context: { event: "tax_return_bulk_update_failed", organization_id: organization_id })
    TaxReturnBulkRun.update!(organization_id, token, status: "failed", error: "stopped",
      finished_at: Time.current.iso8601, **TaxReturnBulkRun.progress(results))
  end
end
