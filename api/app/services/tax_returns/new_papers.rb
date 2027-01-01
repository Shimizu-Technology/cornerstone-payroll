# frozen_string_literal: true

module TaxReturns
  # Returns with a new paper waiting: the client sent a file in the last week
  # that no virus check has refused, and staff haven't moved or changed the
  # return since. Tax Home and the Board both ask here, so they always agree.
  module NewPapers
    # How long a paper counts as just sent, if nobody has touched the return.
    DAYS = 7

    UNTOUCHED_SQL = <<~SQL.squish.freeze
      NOT EXISTS (
        SELECT 1 FROM tax_return_workflow_events touched
        WHERE touched.tax_return_id = tax_returns.id AND touched.organization_id = tax_returns.organization_id
          AND touched.actor_type = 'staff' AND touched.occurred_at >= sent.sent_at
      )
    SQL

    module_function

    # Their IDs, in one query. among: only look at these returns.
    def return_ids(organization, among: nil)
      sent = TaxReturnDocument.for_organization(organization).live.where(upload_source: "portal", created_at: DAYS.days.ago..)
        .where.not(scan_status: DocumentsIn::BLOCKED_STATUSES).where.not(tax_return_id: nil)
      sent = sent.where(tax_return_id: among) if among
      latest = sent.group(:tax_return_id).select("tax_return_id, MAX(created_at) AS sent_at")
      TaxReturn.for_organization(organization).joins("JOIN (#{latest.to_sql}) sent ON sent.tax_return_id = tax_returns.id")
        .where("tax_returns.stage_changed_at IS NULL OR sent.sent_at > tax_returns.stage_changed_at")
        .where(UNTOUCHED_SQL).pluck(:id).to_set
    end
  end
end
