# frozen_string_literal: true

# Facts a payment row shows when expanded that are not columns on the payment,
# read once for a page of payments:
# - status: the page's status vocabulary (NonEmployeeCheckListQuery::STATUS_SQL)
# - printed_by: the staff member who first marked it printed, from the audit
#   log (mark_printed! records the actor; older batch prints have no row)
# - payer: who paid, only when recorded remittance proof names a payer
# - catch_up_history?: a catch-up (even a reversed one) recorded it, so the
#   payment is kept for that history and can't be deleted
class NonEmployeeCheckDetails
  PRINTED_ACTION = "non_employee_checks#mark_printed"
  # How long after printed_at a print request's own default log can be written.
  LEGACY_PRINT_LOG_WINDOW = 10.seconds
  PAYER_LABELS = { "cornerstone" => "Cornerstone", "client" => "Client", "other" => "Other payer" }.freeze

  def initialize(company_id:, checks:)
    @company_id = company_id
    @checks = checks
  end

  def status(check)
    statuses[check.id] || "draft"
  end

  def exposure_recorded?(check)
    check.printed_at.present? || check.prepared_at.present? || check.paid_at.present? ||
      %w[cleared replacement_needed].include?(status(check)) || packaged_numbers.include?(check.check_number)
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

  def catch_up_history?(check)
    catch_up_ids.include?(check.id)
  end

  private

  attr_reader :company_id, :checks

  def catch_up_ids
    @catch_up_ids ||= CheckCatchUp.where(company_id:, non_employee_check_id: checks.map(&:id)).distinct.pluck(:non_employee_check_id).to_set
  end

  def packaged_numbers
    @packaged_numbers ||= CheckExposureHistory.packaged_numbers(company_id:, checks:)
  end

  def statuses
    @statuses ||= NonEmployeeCheckListQuery.statuses_for(checks.map(&:id), company_id:)
  end

  # Who made the first print of each printed check, only when an audit entry
  # shows it is that first print (printed_at keeps the first print; a reprint
  # logs again and must never be credited with it):
  # - entries written since prints record their actor carry print_count, and
  #   the first print is print_count 1;
  # - older entries (the default request log) carry no count, so one counts
  #   only when it was written with the print that set printed_at.
  # Anything else, such as an unlogged batch print followed by a logged
  # reprint, reads as not recorded.
  def printers
    @printers ||= begin
      printed = checks.select(&:printed_at).index_by(&:id)
      if printed.empty?
        {}
      else
        AuditLog.where(company_id:, record_type: "non_employee_checks", action: PRINTED_ACTION, record_id: printed.keys)
          .where.not(actor_name: [ nil, "" ])
          .order(:created_at, :id)
          .pluck(:record_id, :actor_name, :created_at, :metadata)
          .each_with_object({}) do |(id, name, logged_at, metadata), names|
            names[id] ||= name if first_print_entry?(printed.fetch(id), logged_at, metadata || {})
          end
      end
    end
  end

  def first_print_entry?(check, logged_at, metadata)
    return metadata["print_count"].to_i == 1 if metadata.key?("print_count")

    logged_at.between?(check.printed_at - 1.second, check.printed_at + LEGACY_PRINT_LOG_WINDOW)
  end
end
