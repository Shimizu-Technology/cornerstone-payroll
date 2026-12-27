# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Never on a Tax Practice invoice or recipient (#976): a Payroll-only
      # admin gets 404 for one, a Tax-cleared admin a logged 422, and
      # refuse_tax_practice_invoice_automation refuses it in PostgreSQL.
      class InvoiceSendSchedulesController < BaseController
        include TaxPracticeInvoiceGuard

        before_action :require_admin!

        def index
          rows = scoped.order(send_at: :desc, id: :desc)
          rows = rows.where(invoice_id: params[:invoice_id]) if params[:invoice_id].present?
          render json: { invoice_send_schedules: rows.map { |row| payload(row) } }
        end

        def create
          invoice = tax_visible(Invoice.find_by(id: params.require(:invoice_id), finance_book_id: current_finance_book.id))
          return render json: { error: "Invoice not found" }, status: :not_found unless invoice
          return refuse_tax_practice_automation!(invoice) if invoice.tax_practice_restricted?

          content = email_content_params
          send_now = ActiveModel::Type::Boolean.new.cast(params[:send_now])
          send_at = send_now ? Time.current : Time.iso8601(params.require(:send_at))
          schedule = Invoice.transaction do
            # The same lock the one-page "Save and send" takes, so two screens
            # never email one invoice twice at the same time. Everything about
            # the invoice is checked after it, as it is now.
            invoice.lock!
            refuse_unsendable!(invoice)
            recipients = InvoiceSendSchedule.normalize_recipients(params[:recipients].presence || invoice.invoice_recipient.email)
            refuse_active_send!(invoice)

            row = InvoiceSendSchedule.create!(
              organization: invoice.organization,
              finance_book: current_finance_book,
              invoice: invoice,
              created_by: current_user,
              recipients: recipients,
              send_at: send_at,
              rendered_subject: content[:rendered_subject],
              rendered_body: content[:rendered_body]
            )
            InvoiceEvent.record!(invoice: invoice, event_type: "email_scheduled", actor: current_user,
                                 metadata: { send_schedule_id: row.id, send_at: send_at.iso8601, recipients: recipients,
                                             subject: row.rendered_subject }.compact)
            row
          end
          if send_now
            begin
              InvoiceSendJob.perform_later(schedule.id)
            rescue StandardError => e
              # The pending schedule remains durable. The minute dispatcher will
              # pick it up when the queue is available again.
              Rails.logger.error("Immediate invoice email enqueue failed for schedule #{schedule.id}: #{e.class}: #{e.message}")
            end
          end
          render json: { invoice_send_schedule: payload(schedule) }, status: :created
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def update
          schedule = scoped.find(params[:id])
          # The invoice first, then its send, in the same order as every other
          # path (save and send, create), so two screens never deadlock.
          Invoice.transaction do
            invoice = Invoice.lock.find(schedule.invoice_id)
            schedule.lock!
            if params[:retry] == true || params[:retry] == "true"
              raise ArgumentError, "Only failed invoice emails can be retried" unless schedule.status == "failed"
              if schedule.first_claimed_at.present? && schedule.first_claimed_at <= 24.hours.ago
                raise ArgumentError, "The provider idempotency window has expired; verify delivery and create a new schedule"
              end
              refuse_unsendable!(invoice)
              refuse_active_send!(invoice, except: schedule)

              schedule.update!(status: "pending", last_error: nil)
              InvoiceEvent.record!(invoice: schedule.invoice, event_type: "email_retry_requested", actor: current_user,
                                   metadata: { send_schedule_id: schedule.id })
            elsif schedule.status != "pending"
              raise ArgumentError, "Only pending invoice emails can be cancelled or changed"
            elsif params[:cancel] == true || params[:cancel] == "true"
              schedule.update!(status: "cancelled")
              InvoiceEvent.record!(invoice: schedule.invoice, event_type: "email_schedule_cancelled", actor: current_user,
                                   metadata: { send_schedule_id: schedule.id })
            else
              raise ArgumentError, "A claimed email cannot be edited; create a new schedule" if schedule.attempts.positive?

              updates = {}
              updates[:send_at] = Time.iso8601(params[:send_at]) if params[:send_at].present?
              updates[:recipients] = InvoiceSendSchedule.normalize_recipients(params[:recipients]) if params.key?(:recipients)
              updates.merge!(email_content_params)
              schedule.update!(updates)
              if updates.present?
                InvoiceEvent.record!(invoice: schedule.invoice, event_type: "email_schedule_updated", actor: current_user,
                                     metadata: { send_schedule_id: schedule.id, send_at: schedule.send_at.iso8601,
                                                 recipients: schedule.recipients, subject: schedule.rendered_subject }.compact)
              end
            end
          end
          render json: { invoice_send_schedule: payload(schedule) }
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Scheduled email not found" }, status: :not_found
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        def scoped
          InvoiceSendSchedule.where(finance_book_id: current_finance_book.id, invoice_id: Invoice.payroll_visible.select(:id))
        end

        # The subject and message reviewed in the send panel. A blank value
        # sends the invoice's email as it stands when the send is claimed.
        def email_content_params
          content = {}
          content[:rendered_subject] = params[:subject].to_s.squish.presence if params.key?(:subject)
          content[:rendered_body] = params[:body].to_s.strip.presence if params.key?(:body)
          content
        end

        def refuse_unsendable!(invoice)
          raise ArgumentError, "Invoice #{invoice.display_number} was deleted, so it can't be emailed" if invoice.archived?
          raise ArgumentError, "Only unpaid open invoices can be scheduled for email" unless invoice.open? && invoice.balance_due.positive?
          raise ArgumentError, "An issued PDF is required" unless invoice.primary_artifact&.content_type == "application/pdf"
        end

        # One waiting email per invoice: pending, queued or sending.
        def refuse_active_send!(invoice, except: nil)
          active = InvoiceSendSchedule.where(invoice_id: invoice.id, status: %w[pending queued sending])
          active = active.where.not(id: except.id) if except
          active = active.order(:id).last
          raise ArgumentError, active_send_message(invoice, active) if active
        end

        def active_send_message(invoice, schedule)
          to = schedule.recipients.join(", ")
          if schedule.status == "pending" && schedule.send_at > Time.current
            "Invoice #{invoice.display_number} already has an email waiting to go to #{to} on " \
              "#{schedule.send_at.in_time_zone('Pacific/Guam').strftime('%b %-d at %-l:%M %p')}. Change or cancel that one instead."
          else
            "Invoice #{invoice.display_number} is already being emailed to #{to}. Wait for that email to finish before sending another."
          end
        end

        # subject/body are null until the send is claimed when the schedule
        # uses the invoice's email; after a send they are the text sent.
        def payload(row)
          row.as_json(only: %i[id organization_id invoice_id recipients send_at status attempts provider_reference
                               last_error claimed_at first_claimed_at sent_at created_at])
             .merge("subject" => row.rendered_subject, "body" => row.rendered_body, "delivery_unknown" => row.delivery_unknown?)
        end
      end
    end
  end
end
