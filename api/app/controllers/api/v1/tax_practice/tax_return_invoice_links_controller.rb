# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # A return's optional Invoice Center invoice (#976). Only for an
      # organization with org.firm_ops entitled, and only for Tax staff who
      # also hold firm billing authorization (an active admin who can open the
      # finance book); otherwise a logged 403. TaxPracticeInvoiceAccess
      # decides both.
      #
      # - create drafts an invoice from the return's fees, tagged
      #   tax_practice_origin, and links it. The bill-to is a tagged recipient
      #   made from the client (or the one an earlier return of the client
      #   created), or, with invoice_recipient_id, an existing Payroll-visible
      #   recipient: that needs an active advisory_cross_service Use consent
      #   for the return, checked before the ID is looked up, so a client
      #   without consent learns nothing about the organization's customers.
      # - show reads the link; sync_payment copies the invoice's payments onto
      #   the return (amount_paid_cents, and so payment_status and paid_at);
      #   destroy unlinks, and the invoice stays tagged and hidden.
      #
      # Invoices are RLS-exempt Payroll tables, so the work runs in this
      # controller's Tax staff scope without entering a Payroll scope. Every
      # request writes tax_audit_logs only, never Payroll's audit_logs.
      class TaxReturnInvoiceLinksController < BaseController
        PURPOSE = "advisory_cross_service"
        TARGET = "firm_ops"
        BASE_FEE_ITEM = "Tax preparation"

        before_action :set_tax_return
        before_action :require_invoice_link_access!

        # GET /api/v1/tax_practice/returns/:return_id/invoice_link
        def show
          invoice = linked_invoice
          tax_audit("read", resource: @tax_return, metadata: { linked_invoice_id: invoice&.id })
          render json: { invoice_link: link_payload(invoice) }
        end

        # POST /api/v1/tax_practice/returns/:return_id/invoice_link
        # { finance_book_id, invoice_billing_profile_id, invoice_recipient_id, invoice_date, due_date } (all optional)
        def create
          TaxReturn.transaction do
            @tax_return.lock!
            if @tax_return.linked_invoice_id
              render_tax_refused(code: "invoice_already_linked", resource_type: "TaxReturn",
                error: "This return already has an invoice; unlink it first")
              next
            end
            unless @tax_return.final_fee_cents.positive?
              render_tax_refused(code: "invoice_fee_missing", resource_type: "TaxReturn",
                error: "Add the return's fee before invoicing it", metadata: { invalid_fields: %w[base_fee_cents] })
              next
            end

            # The profile first, so a refused profile never leaves a new
            # recipient behind.
            profile = billing_profile!
            next unless profile

            recipient, consent = invoice_recipient!
            next unless recipient

            invoice = build_invoice(recipient, profile)
            invoice.save!
            InvoiceEvent.record!(invoice: invoice, event_type: "draft_created", actor: current_user)
            @tax_return.update!(linked_invoice_id: invoice.id)
            TaxReturnWorkflowEvent.record_return_changes!(@tax_return, actor: current_user)
            record_tax_audit!("mutation", resource: @tax_return, metadata: {
              target: TARGET, linked_invoice_id: invoice.id, invoice_recipient_id: recipient.id,
              recipient_created: recipient.previously_new_record?, consent_id: consent&.id, purpose_key: (PURPOSE if consent),
              changed_fields: %w[linked_invoice_id]
            }.compact)
            render json: { invoice_link: link_payload(invoice) }, status: :created
          end
        rescue ActiveRecord::RecordInvalid => error
          render_tax_refused(code: "invoice_invalid", record: error.record, resource_type: "Invoice",
            error: "The invoice couldn't be created from this return")
        end

        # DELETE /api/v1/tax_practice/returns/:return_id/invoice_link
        def destroy
          TaxReturn.transaction do
            @tax_return.lock!
            previous = @tax_return.linked_invoice_id
            next unless previous

            @tax_return.update!(linked_invoice_id: nil)
            TaxReturnWorkflowEvent.record_return_changes!(@tax_return, actor: current_user)
            record_tax_audit!("mutation", resource: @tax_return, metadata: { target: TARGET, unlinked_invoice_id: previous,
              changed_fields: %w[linked_invoice_id] })
          end
          tax_audit("read", resource: @tax_return, metadata: { unchanged: true }) unless @tax_return.saved_change_to_linked_invoice_id?
          render json: { invoice_link: link_payload(nil) }
        end

        # POST /api/v1/tax_practice/returns/:return_id/invoice_link/sync_payment
        # The one-click payment sync: the return records what the invoice has
        # been paid (payments not reversed). A waived return stays waived.
        def sync_payment
          TaxReturn.transaction do
            @tax_return.lock!
            invoice = linked_invoice&.lock!
            unless invoice
              render_tax_denied(:not_found, event_category: "mutation", reason: "The return has no linked invoice",
                code: "invoice_link_missing")
              next
            end

            payments = invoice.active_payments
            @tax_return.amount_paid_cents = (invoice.amount_paid * 100).round.to_i
            @tax_return.paid_at = invoice.paid_at || payments.map(&:received_on).max&.in_time_zone
            @tax_return.save!
            changed = (@tax_return.saved_changes.keys - %w[updated_at]).sort
            TaxReturnWorkflowEvent.record_return_changes!(@tax_return, actor: current_user) if changed.any?
            record_tax_audit!("mutation", resource: @tax_return, metadata: { target: TARGET, linked_invoice_id: invoice.id,
              synced: true, changed_fields: changed })
            render json: { return: TaxReturnPayload.summary(@tax_return).merge(amount_paid_cents: @tax_return.amount_paid_cents,
              paid_at: @tax_return.paid_at&.iso8601), invoice_link: link_payload(invoice) }
          end
        rescue ActiveRecord::RecordInvalid
          render_tax_refused(code: "tax_return_invalid", record: @tax_return)
        end

        private

        def set_tax_return
          @tax_return = find_tax_record!(TaxReturn, params[:return_id])
          @tax_audit_tax_client_id = @tax_return&.tax_client_id
        end

        def require_invoice_link_access!
          unless TaxPracticeInvoiceAccess.workspace_and_firm_ops?(tax_organization.id)
            return render_tax_denied(:forbidden, reason: "org.firm_ops is not entitled", code: "firm_ops_required",
              metadata: { target: TARGET })
          end

          @finance_book = finance_book
          return if TaxPracticeInvoiceAccess.billing_authorized?(current_user, tax_organization.id, @finance_book)

          render_tax_denied(:forbidden, reason: "Firm billing authorization required", code: "firm_billing_required",
            metadata: { target: TARGET })
        end

        # The finance_book_id the client sent, the linked invoice's book, or
        # the organization's only open book the user can see.
        def finance_book
          books = FinanceBook.active.accessible_to(current_user).where(organization_id: tax_organization.id)
          id = tax_record_id(params[:finance_book_id]) || linked_invoice&.finance_book_id
          return books.find_by(id: id) if id

          books.first if books.one?
        end

        def linked_invoice
          return @linked_invoice if defined?(@linked_invoice)

          @linked_invoice = @tax_return.linked_invoice_id &&
            Invoice.find_by(id: @tax_return.linked_invoice_id, organization_id: tax_organization.id, tax_practice_origin: true)
        end

        # [recipient, consent] or a logged refusal (returns nil).
        def invoice_recipient!
          return [ tax_recipient, nil ] if params[:invoice_recipient_id].blank?

          consent = TaxReturnInformationGuard.authorize!(organization: tax_organization, tax_client: @tax_return.tax_client,
            purpose: PURPOSE, target: TARGET, tax_return: @tax_return, lock: true)
          id = tax_record_id(params[:invoice_recipient_id])
          recipient = id && InvoiceRecipient.payroll_visible.active
            .find_by(id: id, organization_id: tax_organization.id, finance_book_id: @finance_book.id)
          return [ recipient, consent ] if recipient

          render_tax_refused(code: "invoice_recipient_invalid", resource_type: "InvoiceRecipient",
            error: "Choose an active customer in this financial book", metadata: { invalid_fields: %w[invoice_recipient_id] })
          nil
        rescue TaxReturnInformationGuard::ConsentRequired
          render_tax_denied(:forbidden, event_category: "mutation", reason: "No active §7216 advisory_cross_service Use consent",
            code: "tax_consent_required", metadata: { purpose_key: PURPOSE, target: TARGET })
          nil
        end

        # The tagged recipient an earlier return of this client created in
        # this book, or a new one from the client's name and email.
        def tax_recipient
          earlier = TaxReturn.for_organization(tax_organization).where(tax_client_id: @tax_return.tax_client_id)
            .where.not(linked_invoice_id: nil).select(:linked_invoice_id)
          InvoiceRecipient.where(tax_practice_origin: true, finance_book_id: @finance_book.id, active: true,
            id: Invoice.where(id: earlier, tax_practice_origin: true).select(:invoice_recipient_id)).order(:id).last ||
            InvoiceRecipient.create!(organization_id: tax_organization.id, finance_book: @finance_book, tax_practice_origin: true,
              name: @tax_return.tax_client.display_name.presence || "Tax client #{@tax_return.tax_client_id}",
              email: @tax_return.tax_client.email, active: true)
        end

        def billing_profile!
          id = tax_record_id(params[:invoice_billing_profile_id])
          return InvoiceBillingProfile.ensure_default_for!(tax_organization, finance_book: @finance_book) unless id

          profile = InvoiceBillingProfile.active.find_by(id: id, finance_book_id: @finance_book.id)
          return profile if profile

          render_tax_refused(code: "invoice_billing_profile_invalid", resource_type: "InvoiceBillingProfile",
            error: "Choose an active billing profile in this financial book",
            metadata: { invalid_fields: %w[invoice_billing_profile_id] })
          nil
        end

        def build_invoice(recipient, profile)
          invoice_date = iso_date(params[:invoice_date]) || PayrollBusinessClock.today
          invoice = Invoice.new(organization_id: tax_organization.id, finance_book: @finance_book, invoice_recipient: recipient,
            invoice_billing_profile: profile, invoice_date: invoice_date, due_date: iso_date(params[:due_date]),
            due_date_manual: params[:due_date].present?, tax_practice_origin: true, created_by: current_user,
            updated_by: current_user)
          fees = [ [ BASE_FEE_ITEM, @tax_return.base_fee_cents.to_i ] ] +
            Array(@tax_return.fee_line_items).map { |item| [ item["label"], item["amount_cents"].to_i ] }
          fees.reject { |_label, cents| cents.zero? }.each_with_index do |(label, cents), position|
            invoice.line_items.build(line_kind: "service_fee", item_name: label.to_s.first(200), description: label.to_s,
              quantity: 1, rate: BigDecimal(cents) / 100, position: position)
          end
          if @tax_return.discount_amount_cents.to_i.positive?
            invoice.discount_type = "amount"
            invoice.discount_value = BigDecimal(@tax_return.discount_amount_cents) / 100
          end
          invoice
        end

        def iso_date(value)
          Date.iso8601(value.to_s) if value.to_s.match?(TaxPracticeRecord::ISO_DATE)
        rescue Date::Error
          nil
        end

        # IDs, statuses and amounts; the bill-to's name stays in Invoice Center.
        def link_payload(invoice)
          return { tax_return_id: @tax_return.id, linked: false } unless invoice

          {
            tax_return_id: @tax_return.id, linked: true, invoice_id: invoice.id, invoice_number: invoice.display_number,
            status: invoice.status, total: amount(invoice.total_amount), amount_paid: amount(invoice.amount_paid),
            balance_due: amount(invoice.balance_due), paid: invoice.paid?, invoice_recipient_id: invoice.invoice_recipient_id,
            recipient_tax_practice_origin: invoice.invoice_recipient.tax_practice_origin, finance_book_id: invoice.finance_book_id
          }
        end

        def amount(value)
          BigDecimal(value.to_s).to_s("F")
        end
      end
    end
  end
end
