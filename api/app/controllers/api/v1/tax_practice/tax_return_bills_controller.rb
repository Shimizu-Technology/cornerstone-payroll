# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      class TaxReturnBillsController < BaseController
        PDF_HEADERS = { "Cache-Control" => "private, no-store", "X-Content-Type-Options" => "nosniff" }.freeze

        before_action :set_tax_return

        def show
          return refuse(*archived_refusal) if @tax_return.tax_client.archived?

          tax_audit("read", resource: @tax_return, metadata: { bill_preview: true })
          instructions = TaxPracticeSetting.current_for(tax_organization).payment_instructions.present?
          render json: { preview: preview.merge(payment_instructions_set: instructions) }
        end

        def create
          key = params[:request_key]
          return refuse("bill_request_key", "Open the bill again and try once more.") unless key.is_a?(String) && key.match?(TaxReturns::BillDelivery::REQUEST_KEY)

          due_on = read_due_on(params[:due_on])
          return refuse("bill_due_on", "Enter a valid pay-by date.") if due_on == :invalid

          fields = TaxReturns::BillDelivery::PLAN_FIELDS
          submitted = params.permit(*fields).to_h.symbolize_keys
          digest = TaxReturns::BillDelivery.request_digest(submitted, due_on)

          TaxReturn.transaction(requires_new: true) do
            @tax_return.lock!
            existing = TaxReturns::BillDelivery.previous_request(@tax_return, key)
            if existing
              unless existing.metadata["request_digest"] == digest
                next conflict("bill_request_conflict", "This request was already used for a different bill. Review the bill and try again.")
              end

              tax_audit("read", resource: @tax_return, metadata: { bill_request_repeated: true })
              next reply(TaxReturns::BillDelivery.notice_for_receipt(@tax_return, existing), bill: TaxReturns::Bill.for(@tax_return))
            end

            TaxReturns::BillDelivery.with_delivery_lock(@tax_return.id) do
              bill = TaxReturns::Bill.for(@tax_return)
              problem = billing_refusal(bill)
              next refuse(*problem) if problem

              plan = TaxReturns::BillDelivery.preview(@tax_return, organization: tax_organization, bill: bill)
              confirmed = plan.slice(*fields).except(:confirmation_digest)
              # A second tab may have shown the return while this copy was open.
              confirmed[:show_return] = true if plan[:method] == "portal" && submitted[:show_return] == true
              unless submitted.except(:confirmation_digest) == confirmed &&
                  ActiveSupport::SecurityUtils.secure_compare(submitted[:confirmation_digest].to_s, plan.fetch(:confirmation_digest))
                next refuse("bill_preview_changed", "The bill or how it will reach the client changed. Review it and try again.")
              end

              bill = bill.with(due_on: due_on)
              notice = TaxReturns::BillDelivery.record!(@tax_return, organization: tax_organization, bill: bill,
                plan: plan, key: key, digest: digest, actor: current_user)
              record_tax_audit!("mutation", resource: @tax_return, metadata: { bill_delivery_id: notice.id,
                method: plan[:method], status: notice.status, changed_fields: @tax_return.saved_changes.keys - %w[updated_at] })
              reply(notice, bill: bill)
            end
          end
        rescue DedicatedAdvisoryLock::Unavailable
          conflict("bill_delivery_in_progress", "An email for this bill is going out now. Wait a moment and try again.")
        rescue ActiveRecord::RecordInvalid
          refuse("bill_not_saved", "The bill couldn’t be saved.")
        rescue TaxReturns::BillPdf::RenderError
          pdf_refusal
        end

        def pdf
          return refuse(*archived_refusal) if @tax_return.tax_client.archived?
          return refuse("bill_pdf_unavailable", "Open the linked invoice for its PDF.") if @tax_return.linked_invoice_id

          message = TaxReturns::BillDelivery.detached_invoice_message(@tax_return)
          return refuse("bill_invoice_unlinked", message) if message

          purpose = params[:purpose] == "print" ? "print" : "preview"
          bytes = TaxReturns::BillPdf.new(@tax_return, organization: tax_organization).render
          tax_audit("download", resource: @tax_return, metadata: { purpose: purpose, bill_pdf: true })
          PDF_HEADERS.each { |name, value| response.headers[name] = value }
          send_data bytes, filename: TaxReturns::BillPdf::FILENAME, type: "application/pdf", disposition: "inline"
        rescue TaxReturns::BillPdf::RenderError
          pdf_refusal
        end

        private

        def set_tax_return
          @tax_return = find_tax_record!(TaxReturn, params[:return_id])
          @tax_audit_tax_client_id = @tax_return&.tax_client_id
        end

        def preview
          TaxReturns::BillDelivery.preview(@tax_return, organization: tax_organization)
        end

        def reply(notice, bill:)
          payload = {
            bill: bill.payload, bill_due_on: @tax_return.bill_due_on&.iso8601, bill_shared: @tax_return.bill_shared,
            portal_visible: @tax_return.portal_visible,
            bill_delivery: TaxReturns::BillDelivery.payload(@tax_return, notice, organization: tax_organization, bill: bill)
          }
          if notice.metadata["method"] == "print" && !@tax_return.linked_invoice_id && !@tax_return.tax_client.archived?
            pdf = TaxReturns::BillPdf.new(@tax_return, organization: tax_organization, bill: bill, created_at: notice.created_at).render
            record_tax_audit!("download", resource: @tax_return, metadata: { purpose: "print", bill_pdf: true })
            payload[:pdf_base64] = Base64.strict_encode64(pdf)
          end
          render json: payload
        end

        def billing_refusal(bill)
          if @tax_return.linked_invoice_id
            message = bill.voided? ? "Unlink the voided invoice before sending a new bill." : TaxReturns::BillDelivery::INVOICE_MESSAGE
            return [ "bill_invoice_linked", message ]
          end
          message = TaxReturns::BillDelivery.detached_invoice_message(@tax_return)
          return [ "bill_invoice_unlinked", message ] if message
          return archived_refusal if @tax_return.tax_client.archived?
          return [ "bill_nothing_owed", "There’s nothing left to bill for this return." ] unless bill.balance_cents.positive?

          nil
        end

        def archived_refusal
          [ "bill_client_archived", "Bring the client back from the archive before sending a bill." ]
        end

        def pdf_refusal
          refuse("bill_pdf_unrenderable", "The bill couldn’t be opened as a PDF. Try again.")
        end

        def conflict(code, message)
          record_tax_audit!("mutation", resource: @tax_return, outcome: "denied", http_status: 409, reason: message,
            metadata: { code: code })
          render json: { error: message, code: code }, status: :conflict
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
