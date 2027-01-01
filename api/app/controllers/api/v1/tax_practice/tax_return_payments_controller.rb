# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Payments on one Tax return (p2.57), for every Tax staff role, like the
      # rest of the return's fees. TaxReturns::PaymentLedger holds the rules.
      #
      # - index lists what was recorded (removed lines too) and "Paid before",
      #   and says where payments for this return go: on the return, or on its
      #   linked invoice.
      # - create records one and returns it as saved. The same request_key again
      #   returns the first, or 409 with it when the details no longer match.
      #   close: true also moves the return to the firm's finished stage, under
      #   the rules of any move: both are saved, or neither is.
      # - remove takes one back with a reason; the line stays in the list.
      # - paid_before corrects the amount paid before payments were listed.
      #
      # The audit log gets IDs and field names, never an amount, a receipt
      # number or a note.
      class TaxReturnPaymentsController < BaseController
        include TaxReturnWrites

        PERMITTED = %i[amount_cents received_on payment_method reference note request_key].freeze

        before_action :set_tax_return

        # GET /api/v1/tax_practice/returns/:return_id/payments
        def index
          tax_audit("read", resource: @tax_return, metadata: { payments: true, result_count: ledger.payments.size }.merge(page_refresh_metadata))
          render json: payload
        end

        # POST /api/v1/tax_practice/returns/:return_id/payments
        # { payment: { amount_cents, received_on, payment_method, reference, note, request_key },
        #   close: true, skip_client_email: true, real_skip_reason: true, expected_balance_cents }
        # The email choices are those of any move (TaxReturnWrites), and
        # client_email in the answer is what was recorded for it.
        # expected_balance_cents is what the person saw as still owed: when it
        # has changed (somebody else took the money), nothing is recorded.
        def create
          body = params[:payment]
          unless body.respond_to?(:key?)
            return render_tax_refused(code: "payment_invalid", error: "Send a payment", resource_type: "TaxReturnPayment")
          end

          recorded = change! do
            result = ledger.record(body.permit(*PERMITTED).to_h.symbolize_keys, actor: current_user,
              expected_balance: params[:expected_balance_cents])
            next result if result.is_a?(TaxReturns::PaymentLedger::Refusal)

            unless result.repeated
              record_change!(result.payment, { recorded: true, changed_fields: %w[amount_paid_cents] },
                { payment_id: result.payment.id })
            end
            refusal = (close_with!(result.payment) if closing?)
            refusal || result
          end
          return if performed?

          tax_audit("read", resource: recorded.payment, metadata: { repeated: true }) if recorded.repeated && !@closed_from
          render json: payload.merge(payment: payment_row(recorded.payment)).merge(close_payload), status: recorded.repeated ? :ok : :created
        rescue ActiveRecord::RecordNotUnique
          render_tax_refused(code: "payment_invalid", error: "This payment was already sent for another return. Reload the page.",
            resource_type: "TaxReturnPayment")
        rescue ActiveRecord::RecordInvalid, ActiveRecord::StatementInvalid => error
          raise unless closing?

          render_return_refused(@tax_return, error)
        end

        # POST /api/v1/tax_practice/returns/:return_id/payments/:id/remove { reason }
        def remove
          already = false
          removed = change! do
            already = ledger.payments.find { |payment| payment.id == tax_record_id(params[:id]) }&.removed? == true
            result = ledger.remove(tax_record_id(params[:id]), reason: params[:reason], actor: current_user)
            next result if result.is_a?(TaxReturns::PaymentLedger::Refusal) || already

            record_change!(result, removed: true, changed_fields: %w[amount_paid_cents])
            result
          end
          return if performed?

          tax_audit("read", resource: removed, metadata: { unchanged: true }) if already
          render json: payload
        end

        # PATCH /api/v1/tax_practice/returns/:return_id/payments/paid_before
        # { paid_before_cents, expected_cents }: expected_cents is the amount
        # on the person's screen, so a changed figure is refused, not replaced.
        def paid_before
          cents, expected = params.values_at(:paid_before_cents, :expected_cents)
          change! do
            refusal = ledger.correct_paid_before(cents, expected: expected)
            next refusal if refusal
            next unless @tax_return.saved_change_to_amount_paid_cents?

            record_change!(@tax_return, paid_before: true, changed_fields: %w[amount_paid_cents])
          end
          return if performed?

          tax_audit("read", resource: @tax_return, metadata: { unchanged: true }) unless @tax_return.saved_change_to_amount_paid_cents?
          render json: payload
        end

        private

        def set_tax_return
          @tax_return = find_tax_record!(TaxReturn, params[:return_id])
          @tax_audit_tax_client_id = @tax_return&.tax_client_id
        end

        def ledger
          @ledger ||= TaxReturns::PaymentLedger.new(@tax_return)
        end

        def closing?
          ActiveModel::Type::Boolean.new.cast(params[:close]) == true
        end

        # Moves the return to the firm's finished stage in the payment's own
        # transaction, under its lock. nil once it is there, or a Refusal. A
        # repeated request never closes a return that has moved since its
        # payment was saved, so one somebody opened again stays open. The
        # signature and review rules refuse it as they refuse any move.
        def close_with!(payment)
          return if @tax_return.stage&.is_terminal || moved_since?(payment)

          stage = TaxWorkflowStage.lock_finished(tax_organization)
          return refuse_close("no_finished_stage", "No finished stage is turned on, so this can't be closed. Record the payment " \
            "without closing it, or ask a Tax admin to turn one on.") unless stage

          previous_stage_id = @tax_return.tax_workflow_stage_id
          @tax_return.stage = stage
          @tax_return.save!
          unless @tax_return.notice? || (@tax_return.filed? && @tax_return.filing_status != "rejected")
            missing = @tax_return.filing_status == "rejected" ? "The last filing was rejected" : "No filing is recorded on this return"
            return refuse_close("return_not_filed", "#{missing}, so it can't be closed yet. Record the filing first, or record " \
              "the payment without closing it.")
          end

          record_return_write!(@tax_return, stage_change: true, event_metadata: { payment_id: payment.id },
            audit_metadata: { tax_return_payment_id: payment.id })
          @closed_from = { previous_stage_id: previous_stage_id, client_email: client_email_after_move(previous_stage_id) }
          nil
        end

        # A payment saved before its history entry kept its ID never asked to
        # close anything, so it can't close the return now either.
        def moved_since?(payment)
          events = @tax_return.workflow_events
          recorded = events.where(event_type: "payment_updated")
            .where("tax_return_workflow_events.metadata @> ?", { payment_id: payment.id }.to_json).minimum(:id)
          recorded.nil? || events.where(event_type: "status_changed").exists?([ "tax_return_workflow_events.id > ?", recorded ])
        end

        def refuse_close(code, error)
          TaxReturns::PaymentLedger::Refusal.new(code: code, error: error, fields: nil, payment: nil)
        end

        # Only when closing was asked for: where the return is now, and what
        # an undo or the client's email line needs.
        def close_payload
          return {} unless closing?

          closed = @tax_return.stage&.is_terminal == true
          { closed: closed, stage: TaxReturnPayload.stage_reference(@tax_return.stage) }
            .merge(@closed_from || { previous_stage_id: nil, client_email: (client_email_already_recorded if closed) })
        end

        # The block's result, with a refusal logged and rendered as 422 (409 for
        # a payment already saved) after its transaction has rolled back.
        def change!
          refusal = nil
          result = TaxReturn.transaction do
            value = yield
            if value.is_a?(TaxReturns::PaymentLedger::Refusal)
              refusal = value
              raise ActiveRecord::Rollback
            end
            value
          end
          if refusal&.payment
            # The words name the amount, so the log gets the code alone.
            record_tax_audit!("mutation", outcome: "denied", http_status: 409, resource: refusal.payment,
              reason: "A payment with this key is already saved", metadata: { code: refusal.code, tax_return_id: @tax_return.id })
            render json: { error: refusal.error, code: refusal.code, payment: payment_row(refusal.payment) }, status: :conflict
          elsif refusal
            error = refusal.code == "payment_on_invoice" && closing? ? TaxReturns::PaymentLedger::CLOSE_ON_INVOICE : refusal.error
            render_tax_refused(code: refusal.code, error: error, resource_type: "TaxReturnPayment",
              metadata: { tax_return_id: @tax_return.id, invalid_fields: refusal.fields }.compact)
          end
          result
        end

        def record_change!(resource, metadata, event_metadata = {})
          TaxReturnWorkflowEvent.record_return_changes!(@tax_return, actor: current_user, metadata: event_metadata)
          record_tax_audit!("mutation", resource: resource, metadata: metadata.merge(tax_return_id: @tax_return.id))
        end

        def payload
          on_invoice = @tax_return.linked_invoice_id.present?
          {
            payments: ledger.payments.map { |payment| payment_row(payment) },
            paid_before_cents: on_invoice ? 0 : ledger.paid_before_cents,
            recorded_cents: ledger.recorded_cents, amount_paid_cents: @tax_return.amount_paid_cents,
            final_fee_cents: @tax_return.final_fee_cents, balance_due_cents: @tax_return.balance_due_cents,
            credit_cents: @tax_return.credit_cents, bill: TaxReturns::Bill.for(@tax_return).payload, payment_status: @tax_return.payment_status,
            payment_notes: @tax_return.payment_notes, recorded_on: on_invoice ? "invoice" : "return",
            payment_instructions_set: TaxPracticeSetting.current_for(tax_organization).payment_instructions.present?
          }
        end

        def payment_row(payment)
          {
            id: payment.id, amount_cents: payment.amount_cents, received_on: payment.received_on.iso8601,
            payment_method: payment.payment_method, reference: payment.reference, note: payment.note,
            recorded_by: payment.recorded_by&.name, recorded_at: payment.created_at.iso8601,
            removed_at: payment.removed_at&.iso8601, removed_by: payment.removed_by&.name, removal_reason: payment.removal_reason
          }
        end
      end
    end
  end
end
