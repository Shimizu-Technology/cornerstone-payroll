# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Never on a Tax Practice invoice or recipient (#976): a Payroll-only
      # admin gets 404 for one, a Tax-cleared admin a logged 422, and
      # refuse_tax_practice_invoice_automation refuses it in PostgreSQL.
      class InvoiceRecurrencesController < BaseController
        include TaxPracticeInvoiceGuard

        before_action :require_admin!

        def index
          rows = scoped.includes(source_invoice: %i[invoice_billing_profile invoice_recipient]).order(:id)
          render json: { invoice_recurrences: rows.map { |row| payload(row) } }
        end

        def create
          source = visible_invoices(Invoice).find_by(id: params.require(:source_invoice_id), finance_book_id: current_finance_book.id)
          return render json: { error: "Invoice not found" }, status: :not_found unless source
          return refuse_tax_practice_automation!(source) if source.tax_practice_restricted?
          raise ArgumentError, "Issue a native invoice before making it recurring" unless source.origin == "native" && source.open?
          raise ArgumentError, "Issued invoice has no usable template" unless InvoiceRecurrenceGenerator.usable_source?(source)

          recurrence = InvoiceRecurrence.create!(
            organization_id: current_organization_id,
            finance_book: current_finance_book,
            source_invoice: source,
            created_by: current_user,
            start_on: Date.iso8601(params.require(:start_on)),
            next_on: Date.iso8601(params.require(:start_on)),
            ends_on: params[:ends_on].presence && Date.iso8601(params[:ends_on]),
            interval_unit: params.require(:interval_unit),
            interval_count: params[:interval_count].presence || 1,
            due_after_days: params[:due_after_days].presence || 30,
            time_zone: params[:time_zone].presence || "Pacific/Guam"
          )
          render json: { invoice_recurrence: payload(recurrence) }, status: :created
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotUnique
          render json: { error: "Invoice already has an active recurrence" }, status: :unprocessable_entity
        rescue ArgumentError, Date::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def update
          recurrence = scoped.find(params[:id])
          if ActiveModel::Type::Boolean.new.cast(params.require(:active))
            recurrence.resume!
          else
            recurrence.update!(active: false)
          end
          render json: { invoice_recurrence: payload(recurrence) }
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Recurrence not found" }, status: :not_found
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotUnique
          render json: { error: "Invoice already has an active recurrence" }, status: :unprocessable_entity
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        def scoped
          InvoiceRecurrence.where(finance_book_id: current_finance_book.id, source_invoice_id: Invoice.payroll_visible.select(:id))
        end

        def payload(row)
          row.as_json(only: %i[id organization_id source_invoice_id start_on next_on ends_on interval_unit interval_count
                               occurrence_index due_after_days time_zone active created_at])
             .merge("due_terms" => InvoiceRecurrenceGenerator.recurring_terms(row.source_invoice))
        end
      end
    end
  end
end
