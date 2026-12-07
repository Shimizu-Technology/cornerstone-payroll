# frozen_string_literal: true

# The §7216 guard for the Payroll Invoice Center admin controllers (#976).
#
# - visible_invoices and visible_recipients apply Invoice.payroll_visible and
#   InvoiceRecipient.payroll_visible unless the actor is Tax-cleared
#   (TaxPracticeInvoiceAccess.payroll_cleared?). A Payroll-only admin who
#   guesses a tagged ID gets the same 404 as for a missing one.
# - tax_practice_record! marks a request that touches a tagged invoice or
#   recipient: Payroll's Auditable writes nothing for it (no taxpayer name,
#   email or invoice ID in audit_logs), and audit_tax_practice_access writes
#   the entry to tax_audit_logs instead, fail-closed. A read or download is
#   recorded before the response leaves (503 with the body withheld if that
#   fails); a mutation runs in one transaction with its entry, so a failed
#   audit rolls it back, and a refused or failed mutation rolls back and is
#   recorded as such.
#
# Including controllers declare around_action :audit_tax_practice_access
# after the before_action that finds the record.
module TaxPracticeInvoiceGuard
  extend ActiveSupport::Concern
  include TaxAuditable

  AUTOMATION_REFUSED = {
    error: "Tax Practice invoices use PDF download or manual delivery, not scheduled email or recurrence",
    code: "tax_practice_invoice_automation_refused"
  }.freeze

  private

  def tax_invoice_cleared?
    return @tax_invoice_cleared if defined?(@tax_invoice_cleared)

    @tax_invoice_cleared = TaxPracticeInvoiceAccess.payroll_cleared?(
      user: current_user, organization_id: current_organization_id, finance_book: current_finance_book,
      clerk_payload: @clerk_token_payload, view_as: Current.view_as_grant.present? || request.headers[ViewAsGrant::HEADER].present?
    )
  end

  def visible_invoices(relation)
    tax_invoice_cleared? ? relation : relation.payroll_visible
  end

  def visible_recipients(relation)
    tax_invoice_cleared? ? relation : relation.payroll_visible
  end

  def tax_practice_record!(record)
    restricted = record.is_a?(Invoice) ? record.tax_practice_restricted? : record&.tax_practice_origin?
    return unless restricted

    skip_default_audit_log!
    @tax_audit_organization_id = record.organization_id
    @tax_practice_record = record
  end

  def audit_tax_practice_access
    record = @tax_practice_record
    return yield unless record

    if PlatformEntitlements::FirmOperations.read_request?(controller_path: controller_path, action_name: action_name,
                                                          request_method: request.request_method)
      tax_audit(tax_practice_read_category, resource: record, metadata: tax_practice_metadata)
      return yield
    end

    ApplicationRecord.transaction(requires_new: true) do
      yield
      raise ActiveRecord::Rollback unless response.successful?

      record_tax_audit!("mutation", resource: record, http_status: response.status, metadata: tax_practice_metadata)
    end
    return if response.successful?

    record_tax_audit!("mutation", outcome: response.status >= 500 ? "error" : "denied", http_status: response.status,
      resource: record, metadata: tax_practice_metadata)
  end

  # A recurrence or scheduled email on a tagged invoice: a logged 422.
  def refuse_tax_practice_automation!(invoice)
    tax_practice_record!(invoice)
    record_tax_audit!("mutation", outcome: "denied", http_status: 422, resource: invoice,
      metadata: tax_practice_metadata.merge(code: AUTOMATION_REFUSED[:code]))
    render json: AUTOMATION_REFUSED, status: :unprocessable_entity
  end

  def tax_practice_read_category
    case action_name
    when /pdf|download|preview/ then "download"
    when "statement" then "export"
    else "read"
    end
  end

  # IDs and the Payroll surface only, never names or emails.
  def tax_practice_metadata
    { surface: "invoice_center", invoice_id: (@tax_practice_record.id if @tax_practice_record.is_a?(Invoice)) }.compact
  end
end
