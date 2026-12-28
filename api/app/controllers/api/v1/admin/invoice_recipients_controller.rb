# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Tax Practice recipients (#976) are managed from Tax Practice only, so
      # they are never listed here and a guessed ID reads as not found.
      class InvoiceRecipientsController < BaseController
        before_action :require_admin!

        before_action :set_recipient, only: [ :show, :update, :destroy ]
        before_action :refuse_inaccessible_client, only: [ :create, :update ]

        def index
          recipients = InvoiceRecipient.payroll_visible
            .where(finance_book_id: current_finance_book.id)
            .alphabetical

          recipients = recipients.active if ActiveModel::Type::Boolean.new.cast(params[:active])

          render json: {
            invoice_recipients: recipients.map { |recipient| recipient_payload(recipient) }
          }
        end

        def show
          render json: { invoice_recipient: recipient_payload(@recipient) }
        end

        def create
          recipient = InvoiceRecipient.new(recipient_attributes)
          recipient.organization_id = current_organization_id
          recipient.finance_book = current_finance_book

          if recipient.save
            render json: { invoice_recipient: recipient_payload(recipient) }, status: :created
          else
            render json: { errors: recipient.errors.full_messages }, status: :unprocessable_entity
          end
        end

        # The firm's payroll clients this person can open, with what is on
        # file for billing and the customer record already made from each:
        # the one last billed, else the newest active one (an archived one only
        # when it's the client's only record, marked removed). Nothing is saved.
        def payroll_clients
          customers = payroll_client_customers.where(company_id: billable_payroll_clients.select(:id)).to_a
          billed_at = last_billed_at(customers)
          by_company = customers.group_by(&:company_id)
          render json: {
            payroll_clients: billable_payroll_clients.map do |company|
              customer, choice, count = choose_customer(by_company[company.id], billed_at)
              {
                company_id: company.id,
                name: company.name,
                email: company.email.presence,
                address: InvoiceBillingProfile.company_address(company),
                customer: customer && recipient_payload(customer),
                customer_removed: customer ? !customer.active? : false,
                customer_choice: choice,
                customer_count: count
              }
            end
          }
        end

        # Adds the customer for one payroll client. A client that already has
        # one gets that customer back exactly as saved (an archived one is
        # brought back unchanged), so a client picked twice is one customer and
        # saved details never change quietly. New details are saved only
        # through update, after the person has seen the saved ones.
        def for_payroll_client
          company = billable_payroll_clients.find_by(id: params.require(:company_id))
          return render json: { error: "Payroll client not found" }, status: :not_found unless company

          attributes = params.fetch(:invoice_recipient, {}).permit(:name, :email, :address)
          email = attributes[:email].to_s.strip.presence

          outcome = InvoiceRecipient.transaction do
            InvoiceRecipient.connection.execute(ApplicationRecord.sanitize_sql_array(
              [ "SELECT pg_advisory_xact_lock(hashtext(?))", "invoice_recipient:#{current_finance_book.id}:#{company.id}" ]
            ))
            rows = payroll_client_customers.where(company_id: company.id).to_a
            existing, choice, count = choose_customer(rows, last_billed_at(rows))
            if existing
              restored = !existing.active?
              existing.update!(active: true) if restored
              next { recipient: existing, status: :ok, reused: true, restored: restored, customer_choice: choice, customer_count: count }
            end

            if email && !email.match?(URI::MailTo::EMAIL_REGEXP)
              next { error: "Email doesn't look like an email address" }
            end

            row = InvoiceRecipient.create!(
              organization_id: current_organization_id, finance_book: current_finance_book, company: company,
              name: attributes[:name].to_s.squish.presence || company.name, email: email,
              address: attributes[:address].to_s.strip.presence, active: true
            )
            { recipient: row, status: :created, reused: false, restored: false, customer_choice: nil, customer_count: 1 }
          end
          return render json: { errors: [ outcome[:error] ] }, status: :unprocessable_entity if outcome[:error]

          render json: { invoice_recipient: recipient_payload(outcome[:recipient]) }
            .merge(outcome.slice(:reused, :restored, :customer_choice, :customer_count)), status: outcome[:status]
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        end

        def update
          if @recipient.update(recipient_attributes)
            render json: { invoice_recipient: recipient_payload(@recipient) }
          else
            render json: { errors: @recipient.errors.full_messages }, status: :unprocessable_entity
          end
        end

        def destroy
          if @recipient.invoices.exists? || @recipient.work_hour_client_links.exists?
            @recipient.update!(active: false)
            render json: { invoice_recipient: recipient_payload(@recipient), message: "Invoice recipient archived" }
          else
            @recipient.destroy!
            render json: { message: "Invoice recipient deleted" }
          end
        end

        private

        def billable_payroll_clients
          Company.live_payroll.where(active: true, organization_id: current_organization_id,
                                     id: current_user.accessible_company_ids).order(:name, :id)
        end

        def payroll_client_customers
          InvoiceRecipient.payroll_visible.where(finance_book_id: current_finance_book.id)
        end

        # The customer used for a payroll client: among its active records
        # (or, with none active, all of them) the one last billed, else the
        # newest. Returns [customer, why ("last_billed" or "newest") when
        # there was a choice, how many there were].
        def choose_customer(rows, billed_at)
          rows = Array(rows)
          return [ nil, nil, 0 ] if rows.empty?

          pool = rows.select(&:active?).presence || rows
          billed = pool.select { |row| billed_at[row.id] }
          customer = billed.any? ? billed.max_by { |row| [ billed_at[row.id], row.id ] } : pool.max_by(&:id)
          choice = (billed.any? ? "last_billed" : "newest") if pool.size > 1
          [ customer, choice, pool.size ]
        end

        def last_billed_at(rows)
          return {} if rows.blank?

          Invoice.where(invoice_recipient_id: rows.map(&:id), archived: false).where.not(status: "draft")
                 .group(:invoice_recipient_id).maximum(:issued_at).compact
        end

        # A customer is linked only to a payroll client this person can open,
        # as in payroll_clients and for_payroll_client. A link already saved
        # is left as it is.
        def refuse_inaccessible_client
          company_id = params.dig(:invoice_recipient, :company_id).presence
          return if company_id.nil? || company_id.to_s == @recipient&.company_id.to_s

          company = Company.find_by(id: company_id, organization_id: current_organization_id)
          return if company && current_user.can_access_company?(company.id)

          render json: { error: "Payroll client not found" }, status: :unprocessable_entity
        end

        def set_recipient
          @recipient = InvoiceRecipient.payroll_visible.find_by(id: params[:id], finance_book_id: current_finance_book.id)
          return if @recipient

          render json: { error: "Invoice recipient not found" }, status: :not_found
        end

        def recipient_attributes
          params.require(:invoice_recipient).permit(
            :company_id,
            :name,
            :email,
            :address,
            :default_rate,
            :invoice_prefix,
            :payment_terms,
            :template_type,
            :notes,
            :active
          )
        end

        def recipient_payload(recipient)
          {
            id: recipient.id,
            organization_id: recipient.organization_id,
            company_id: recipient.company_id,
            name: recipient.name,
            email: recipient.email,
            address: recipient.address,
            default_rate: recipient.default_rate&.to_f,
            invoice_prefix: recipient.invoice_prefix,
            payment_terms: recipient.payment_terms,
            template_type: recipient.template_type,
            notes: recipient.notes,
            active: recipient.active,
            created_at: recipient.created_at,
            updated_at: recipient.updated_at
          }
        end
      end
    end
  end
end
