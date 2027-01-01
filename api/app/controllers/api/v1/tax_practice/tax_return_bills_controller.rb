# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      class TaxReturnBillsController < BaseController
        before_action :set_tax_return

        def show
          tax_audit("read", resource: @tax_return, metadata: { bill_preview: true })
          render json: { preview: preview }
        end

        def create
          key = params[:request_key]
          return refuse("bill_request_key", "Open the bill again and try once more.") unless key.is_a?(String) && key.match?(TaxReturns::BillDelivery::REQUEST_KEY)

          due_on = read_due_on(params[:due_on])
          return refuse("bill_due_on", "Enter a valid pay-by date.") if due_on == :invalid

          TaxReturn.transaction(requires_new: true) do
            @tax_return.lock!
            existing = TaxReturns::BillDelivery.previous_request(@tax_return, key)
            if existing
              tax_audit("read", resource: @tax_return, metadata: { bill_request_repeated: true })
              next reply(existing)
            end

            problem = billing_refusal
            next refuse(*problem) if problem

            plan = preview
            unless params.permit(:method, :skip_reason, :show_return, :balance_cents, :test_capture).to_h.symbolize_keys ==
                plan.slice(:method, :skip_reason, :show_return, :balance_cents, :test_capture)
              next refuse("bill_preview_changed", "The bill or how it will reach the client changed. Review it and try again.")
            end

            notice = TaxReturns::BillDelivery.record!(@tax_return, organization: tax_organization, due_on: due_on,
              plan: plan, key: key, actor: current_user)
            record_tax_audit!("mutation", resource: @tax_return, metadata: { bill_delivery_id: notice.id,
              method: plan[:method], status: notice.status, changed_fields: @tax_return.saved_changes.keys - %w[updated_at] })
            reply(notice)
          end
        rescue ActiveRecord::RecordInvalid
          refuse("bill_not_saved", "The bill couldn’t be saved.")
        end

        def pdf
          if @tax_return.linked_invoice_id || @tax_return.tax_client.archived? || TaxReturns::BillDelivery.detached_invoice?(@tax_return)
            return refuse("bill_pdf_unavailable", "Open the linked invoice for its PDF, or check that the client is active.")
          end

          purpose = params[:purpose] == "print" ? "print" : "preview"
          bytes = TaxReturns::BillPdf.new(@tax_return, organization: tax_organization).render
          tax_audit("download", resource: @tax_return, metadata: { purpose: purpose, bill_pdf: true })
          send_data bytes, filename: TaxReturns::BillPdf::FILENAME, type: "application/pdf", disposition: "inline"
        end

        private

        def set_tax_return
          @tax_return = find_tax_record!(TaxReturn, params[:return_id])
          @tax_audit_tax_client_id = @tax_return&.tax_client_id
        end

        def preview
          TaxReturns::BillDelivery.preview(@tax_return, organization: tax_organization)
        end

        def reply(notice)
          bill = TaxReturns::Bill.for(@tax_return)
          payload = {
            bill: bill.payload, bill_due_on: @tax_return.bill_due_on&.iso8601, bill_shared: @tax_return.bill_shared,
            portal_visible: @tax_return.portal_visible,
            bill_delivery: TaxReturns::BillDelivery.payload(@tax_return, notice, organization: tax_organization, bill: bill)
          }
          if notice.metadata["method"] == "print" && !@tax_return.linked_invoice_id
            pdf = TaxReturns::BillPdf.new(@tax_return, organization: tax_organization, bill: bill, created_at: notice.created_at).render
            record_tax_audit!("download", resource: @tax_return, metadata: { purpose: "print", bill_pdf: true })
            payload[:pdf_base64] = Base64.strict_encode64(pdf)
          end
          render json: payload
        end

        def billing_refusal
          if @tax_return.linked_invoice_id
            message = TaxReturns::Bill.for(@tax_return).voided? ? "Unlink the voided invoice before sending a new bill." : TaxReturns::BillDelivery::INVOICE_MESSAGE
            return [ "bill_invoice_linked", message ]
          end
          if TaxReturns::BillDelivery.detached_invoice?(@tax_return)
            return [ "bill_invoice_unlinked", TaxReturns::BillDelivery::DETACHED_INVOICE_MESSAGE ]
          end
          return [ "bill_client_archived", "Bring the client back from the archive before sending a bill." ] if @tax_return.tax_client.archived?
          return [ "bill_nothing_owed", "There’s nothing left to bill for this return." ] unless @tax_return.balance_due_cents.positive?

          nil
        end

        def read_due_on(value)
          return if value.nil? || value == ""
          return :invalid unless value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}\z/)

          Date.iso8601(value)
        rescue Date::Error
          :invalid
        end

        def refuse(code, message)
          render_tax_refused(code: code, resource_type: "TaxReturn", record: @tax_return, error: message)
        end
      end
    end
  end
end
