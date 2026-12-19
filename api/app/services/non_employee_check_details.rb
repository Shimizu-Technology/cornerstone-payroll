# frozen_string_literal: true

# Facts a payment row shows when expanded that are not columns on the payment,
# read once for a page of payments:
# - status: the page's status vocabulary (NonEmployeeCheckListQuery::STATUS_SQL)
# - printed_by: the staff member who first marked it printed, from the audit
#   log (mark_printed! records the actor; older batch prints have no row)
# - payer: who paid, only when recorded remittance proof names a payer
class NonEmployeeCheckDetails
  PRINTED_ACTION = "non_employee_checks#mark_printed"
  PAYER_LABELS = { "cornerstone" => "Cornerstone", "client" => "Client", "other" => "Other payer" }.freeze

  def initialize(company_id:, checks:)
    @company_id = company_id
    @checks = checks
  end

  def status(check)
    statuses[check.id] || "draft"
  end

  def printed_by(check)
    return unless check.printed_at

    printers[check.id]
  end

  def payer(check)
    application = check.remittance_settlement_applications.find { |row| row.state == "active" }
    settlement = application&.settlement
    return unless settlement&.payer_name.present?

    { kind: settlement.payer, label: PAYER_LABELS.fetch(settlement.payer, settlement.payer), name: settlement.payer_name }
  end

  private

  attr_reader :company_id, :checks

  def statuses
    @statuses ||= NonEmployeeCheckListQuery.statuses_for(checks.map(&:id))
  end

  # The earliest recorded print of each printed check: printed_at keeps its
  # first print, and a reprint logs again.
  def printers
    @printers ||= begin
      ids = checks.select(&:printed_at).map(&:id)
      if ids.empty?
        {}
      else
        AuditLog.where(company_id:, record_type: "non_employee_checks", action: PRINTED_ACTION, record_id: ids)
          .where.not(actor_name: [ nil, "" ])
          .order(:created_at, :id)
          .pluck(:record_id, :actor_name)
          .each_with_object({}) { |(id, name), names| names[id] ||= name }
      end
    end
  end
end
