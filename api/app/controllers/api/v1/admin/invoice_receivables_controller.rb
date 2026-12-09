# frozen_string_literal: true

module Api
  module V1
    module Admin
      # The summary leaves out Tax Practice invoices for everyone (#976). A
      # statement for a Tax Practice recipient, or one that lists a Tax
      # Practice invoice, is only for a Tax-cleared actor and is recorded in
      # tax_audit_logs, never Payroll's audit_logs.
      class InvoiceReceivablesController < BaseController
        include TaxPracticeInvoiceGuard

        before_action :require_admin!
        before_action :set_statement_recipient, only: :statement
        around_action :audit_tax_practice_access, only: :statement

        def show
          render json: InvoiceReceivablesSummary.new(
            finance_book: current_finance_book,
            billing_profile_id: params[:billing_profile_id],
            as_of: params[:as_of].present? ? Date.iso8601(params[:as_of]) : PayrollBusinessClock.today
          ).call
        rescue Date::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def statement
          recipient = @recipient
          scope = statement_invoices
            .includes(
              :invoice_recipient,
              :invoice_billing_profile,
              :line_items,
              :payments,
              :credit_notes,
              :artifacts,
              :deliveries,
              :created_by,
              :updated_by
            )
            .recent
          scope = scope.where(invoice_billing_profile_id: params[:billing_profile_id]) if params[:billing_profile_id].present?
          receivables = scope.reject { |invoice| invoice.draft? || invoice.voided? || invoice.uncollectible? }

          render json: {
            recipient: { id: recipient.id, name: recipient.name, email: recipient.email, address: recipient.address },
            invoices: receivables.map { |invoice| InvoicePayloadBuilder.call(invoice) },
            outstanding: receivables.sum { |invoice| invoice.balance_due }.round(2).to_f
          }
        end

        private

        def set_statement_recipient
          @recipient = tax_visible(InvoiceRecipient.find_by(id: params[:recipient_id], finance_book: current_finance_book))
          unless @recipient
            render json: { error: "Invoice recipient not found" }, status: :not_found
            return
          end

          invoices = statement_invoices
          tax_practice_record!(@recipient.tax_practice_origin? ? @recipient : (invoices.find_by(tax_practice_origin: true) if @statement_tagged))
        end

        # A Tax Practice invoice on a Payroll customer's statement only for a
        # Tax-cleared actor; the clearance check runs only when one exists.
        def statement_invoices
          @statement_invoices ||= begin
            scope = Invoice.where(finance_book: current_finance_book, invoice_recipient: @recipient)
            @statement_tagged = @recipient.tax_practice_origin? || scope.where(tax_practice_origin: true).exists?
            @statement_tagged && !tax_invoice_cleared? ? scope.payroll_visible : scope
          end
        end
      end
    end
  end
end
