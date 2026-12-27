# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Tax Practice recipients (#976) are managed from Tax Practice only, so
      # they are never listed here and a guessed ID reads as not found.
      class InvoiceRecipientsController < BaseController
        before_action :require_admin!

        before_action :set_recipient, only: [ :show, :update, :destroy ]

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
        # file for billing and the customer record already made from each.
        # Nothing is saved.
        def payroll_clients
          customers = payroll_client_customers.where(company_id: billable_payroll_clients.select(:id)).to_a
          by_company = customers.group_by(&:company_id)
          render json: {
            payroll_clients: billable_payroll_clients.map do |company|
              customer = preferred_customer(by_company[company.id])
              {
                company_id: company.id,
                name: company.name,
                email: company.email.presence,
                address: InvoiceBillingProfile.company_address(company),
                customer: customer && recipient_payload(customer)
              }
            end
          }
        end

        # Adds the customer for one payroll client, or brings back the one
        # already made from it; a client picked twice is one customer.
        def for_payroll_client
          company = billable_payroll_clients.find_by(id: params.require(:company_id))
          return render json: { error: "Payroll client not found" }, status: :not_found unless company

          attributes = params.fetch(:invoice_recipient, {}).permit(:name, :email, :address)
          email = attributes.key?(:email) ? attributes[:email].to_s.strip.presence : nil
          if email && !email.match?(URI::MailTo::EMAIL_REGEXP)
            return render json: { errors: [ "Email doesn't look like an email address" ] }, status: :unprocessable_entity
          end

          status = :ok
          recipient = InvoiceRecipient.transaction do
            InvoiceRecipient.connection.execute(ApplicationRecord.sanitize_sql_array(
              [ "SELECT pg_advisory_xact_lock(hashtext(?))", "invoice_recipient:#{current_finance_book.id}:#{company.id}" ]
            ))
            existing = preferred_customer(payroll_client_customers.where(company_id: company.id).to_a)
            row = existing || InvoiceRecipient.new(organization_id: current_organization_id, finance_book: current_finance_book, company: company)
            status = :created unless existing
            row.name = attributes[:name].to_s.squish.presence || row.name.presence || company.name
            row.email = email if attributes.key?(:email) && (email || row.new_record?)
            row.address = attributes[:address].to_s.strip.presence || row.address if attributes.key?(:address)
            row.active = true
            row.save!
            row
          end

          render json: { invoice_recipient: recipient_payload(recipient), reused: status == :ok }, status: status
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

        # An active customer first, then the oldest.
        def preferred_customer(rows)
          Array(rows).min_by { |row| [ row.active? ? 0 : 1, row.id ] }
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
