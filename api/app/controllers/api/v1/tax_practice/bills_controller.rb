# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # The bills made from Tax returns (p2.57), for the person who can bill:
      # the list Invoice Center shows beside its own. Tagged invoices
      # (tax_practice_origin) stay out of Payroll's invoice list, reports, AI
      # features and finance API on purpose (#976); this is the one list that
      # has them, behind the Tax session checks plus firm billing
      # authorization (TaxPracticeInvoiceAccess), like the invoice itself.
      #
      # GET /api/v1/tax_practice/bills: newest first, never an archived one.
      class BillsController < BaseController
        MAX_BILLS = 1_000

        before_action { response.headers["Cache-Control"] = "private, no-store" }

        def index
          unless TaxPracticeInvoiceAccess.workspace_and_firm_ops?(tax_organization.id)
            return render_tax_denied(:forbidden, reason: "org.firm_ops is not entitled", code: "firm_ops_required")
          end

          books = billable_books
          if books.empty?
            return render_tax_denied(:forbidden, reason: "Firm billing authorization required", code: "firm_billing_required")
          end

          invoices = tax_invoices(books).includes(:payments, :credit_notes, :deliveries, :invoice_recipient, :line_items)
            .order(invoice_date: :desc, id: :desc).limit(MAX_BILLS + 1).to_a
          truncated = invoices.size > MAX_BILLS
          invoices = invoices.first(MAX_BILLS)
          returns = TaxReturn.for_organization(tax_organization).where(linked_invoice_id: invoices.map(&:id))
            .includes(:tax_client).index_by(&:linked_invoice_id)
          tax_audit("read", resource_type: "Invoice", metadata: { surface: "tax_bills", result_count: invoices.size })
          render json: { bills: invoices.map { |invoice| row(invoice, returns[invoice.id], books) }, truncated: truncated }
        end

        private

        def billable_books
          FinanceBook.active.accessible_to(current_user).where(organization_id: tax_organization.id).select do |book|
            TaxPracticeInvoiceAccess.billing_authorized?(current_user, tax_organization.id, book)
          end.index_by(&:id)
        end

        def tax_invoices(books)
          scope = Invoice.visible.where(organization_id: tax_organization.id, finance_book_id: books.keys)
          scope.where(tax_practice_origin: true)
            .or(scope.where(invoice_recipient_id: InvoiceRecipient.unscoped.where(tax_practice_origin: true).select(:id)))
        end

        def row(invoice, tax_return, books)
          {
            invoice_id: invoice.id, invoice_number: invoice.display_number, finance_book_id: invoice.finance_book_id,
            finance_book_name: books.fetch(invoice.finance_book_id).name, recipient_name: invoice.invoice_recipient.name,
            status: invoice.reader_status, sent: invoice.sent?, invoice_date: invoice.invoice_date.iso8601,
            due_date: invoice.due_date&.iso8601, total: amount(invoice.total_amount), amount_paid: amount(invoice.amount_paid),
            balance_due: amount(invoice.balance_due), tax_return: (return_row(tax_return) if tax_return)
          }
        end

        def return_row(tax_return)
          {
            id: tax_return.id, tax_client_id: tax_return.tax_client_id, client_name: tax_return.tax_client.display_name,
            tax_year: tax_return.tax_year, return_type: tax_return.return_type, form_type: tax_return.display_form_type, agency_name: tax_return.display_agency,
            bill_shared: tax_return.bill_shared, portal_visible: tax_return.portal_visible
          }
        end

        def amount(value)
          BigDecimal(value.to_s).to_s("F")
        end
      end
    end
  end
end
