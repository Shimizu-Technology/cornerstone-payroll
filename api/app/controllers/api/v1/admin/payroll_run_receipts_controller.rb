# frozen_string_literal: true

module Api
  module V1
    module Admin
      class PayrollRunReceiptsController < BaseController
        include PdfGenerationFailureHandling

        before_action :load_pay_period_and_receipt

        def show
          response.headers["Cache-Control"] = "private, no-store"
          render json: { receipt: PayrollRunReceipts::Presenter.call(@receipt, audience: :staff) }
        end

        def pdf
          generator = PayrollRunReceipts::PdfGenerator.new(receipt: @receipt, audience: :staff)
          pdf_bytes = generator.generate
          AuditLog.record!(
            user: current_user,
            company_id: @pay_period.company_id,
            action: "payroll_run_receipt#pdf",
            record_type: "PayrollRunReceipt",
            record_id: @receipt.id,
            event_category: "document_access",
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            metadata: {
              pay_period_id: @pay_period.id,
              receipt_number: @receipt.receipt_number,
              audience: "staff",
              voided: @pay_period.voided?
            }.merge(requested_file_purpose)
          )
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["X-Content-Type-Options"] = "nosniff"
          send_data pdf_bytes,
            filename: generator.filename,
            type: "application/pdf",
            disposition: "attachment"
        end

        private

        def load_pay_period_and_receipt
          @pay_period = PayPeriod.includes(:company, :payroll_run_receipt).find_by(id: params[:id], company_id: current_company_id)
          return render json: { error: "Pay period not found" }, status: :not_found unless @pay_period

          @receipt = @pay_period.payroll_run_receipt
          render json: { error: "Commit receipt not found for this pay period" }, status: :not_found unless @receipt
        end
      end
    end
  end
end
