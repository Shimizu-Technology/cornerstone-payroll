# frozen_string_literal: true

module Api
  module V1
    module Admin
      class InvoicePaymentsController < BaseController
        include TaxPracticeInvoiceGuard

        before_action :require_admin!
        before_action :set_invoice
        # Declared before the member lookup so its 404 on a Tax Practice
        # invoice is recorded in tax_audit_logs too (#976).
        around_action :audit_tax_practice_access
        before_action :set_payment, only: :reverse

        def create
          payment = InvoicePaymentService.record!(
            invoice: @invoice,
            actor: current_user,
            amount: params.require(:amount),
            received_on: params.require(:received_on),
            payment_method: params.require(:payment_method),
            currency: params[:currency],
            reference_number: params[:reference_number],
            notes: params[:notes],
            request_key: params[:request_key]
          )
          repeated = !payment.previously_new_record?

          render json: {
            payment_id: payment.id,
            repeated: repeated,
            invoice: InvoicePayloadBuilder.call(@invoice.reload, detailed: true)
          }, status: repeated ? :ok : :created
        rescue InvoicePaymentService::AlreadyRecorded => e
          # With the invoice as it stands, so the page shows what was saved.
          render json: { error: e.message, code: "payment_already_recorded", payment_id: e.payment.id,
            invoice: InvoicePayloadBuilder.call(@invoice.reload, detailed: true) }, status: :conflict
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ArgumentError, Date::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def reverse
          InvoicePaymentService.reverse!(
            payment: @payment,
            actor: current_user,
            reason: params.require(:reason)
          )
          render json: { invoice: InvoicePayloadBuilder.call(@invoice.reload, detailed: true) }
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ArgumentError, ActionController::ParameterMissing => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        def set_invoice
          # A Tax Practice invoice only for a Tax-cleared actor (#976).
          @invoice = tax_visible(Invoice.find_by(id: params[:invoice_id], finance_book_id: current_finance_book.id))
          return tax_practice_record!(@invoice) if @invoice

          render json: { error: "Invoice not found" }, status: :not_found
        end

        def set_payment
          @payment = @invoice.payments.find_by(id: params[:id])
          return if @payment

          render json: { error: "Invoice payment not found" }, status: :not_found
        end
      end
    end
  end
end
