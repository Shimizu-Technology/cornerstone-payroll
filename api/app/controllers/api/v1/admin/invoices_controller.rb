# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Lists and lookups leave out Tax Practice invoices and recipients
      # (#976) unless the actor is Tax-cleared; TaxPracticeInvoiceGuard records
      # a cleared actor's access in tax_audit_logs only.
      class InvoicesController < BaseController
        include TaxPracticeInvoiceGuard
        include InvoiceSaveAndSendActions

        MEMBER_ACTIONS = %i[
          show update destroy update_status preview_pdf generate_pdf issue download_artifact record_delivery
          correct_delivery update_email
        ].freeze

        before_action :require_admin!
        before_action :set_invoice, only: MEMBER_ACTIONS
        around_action :audit_tax_practice_access, only: MEMBER_ACTIONS

        def index
          invoices = invoice_scope.payroll_visible.recent
          invoices = invoices.where(invoice_billing_profile_id: params[:billing_profile_id]) if params[:billing_profile_id].present?
          invoices = invoices.where(invoice_recipient_id: params[:recipient_id]) if params[:recipient_id].present?
          invoices = invoices.where(origin: params[:origin]) if params[:origin].present?
          invoices = invoices.where(archived: ActiveModel::Type::Boolean.new.cast(params[:archived])) if params.key?(:archived)

          rows = invoices.map { |invoice| InvoicePayloadBuilder.call(invoice) }
          if params[:status] == "overdue"
            rows.select! do |row|
              row[:base_status] == "open" && row[:balance_due].positive? &&
                row[:due_date].present? && row[:due_date] < PayrollBusinessClock.today
            end
          elsif params[:status].present?
            rows.select! { |row| row[:status] == params[:status] }
          end

          render json: { invoices: rows }
        end

        def show
          render json: { invoice: InvoicePayloadBuilder.call(@invoice, detailed: true) }
        end

        def create
          invoice = Invoice.new(invoice_attributes)
          invoice.organization_id = current_organization_id
          invoice.finance_book = current_finance_book
          invoice.company = optional_source_company
          invoice.created_by = current_user
          invoice.updated_by = current_user
          assign_line_items!(invoice)

          Invoice.transaction do
            invoice.save!
            InvoiceEvent.record!(invoice: invoice, event_type: "draft_created", actor: current_user)
          end

          render json: { invoice: InvoicePayloadBuilder.call(invoice.reload, detailed: true) }, status: :created
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotUnique
          render json: { errors: [ "Invoice number has already been taken" ] }, status: :unprocessable_entity
        end

        def update
          Invoice.transaction do
            @invoice.lock!
            raise ArgumentError, "Issued invoice financial content is immutable" unless @invoice.draft?

            @invoice.assign_attributes(invoice_attributes)
            @invoice.company = optional_source_company if params[:invoice].key?(:company_id)
            @invoice.updated_by = current_user
            assign_line_items!(@invoice)
            @invoice.save!
            InvoiceEvent.record!(invoice: @invoice, event_type: "draft_updated", actor: current_user)
          end

          render json: { invoice: InvoicePayloadBuilder.call(@invoice.reload, detailed: true) }
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotUnique
          render json: { errors: [ "Invoice number has already been taken" ] }, status: :unprocessable_entity
        end

        def destroy
          Invoice.transaction do
            @invoice.lock!
            raise ArgumentError, "Issued invoices cannot be deleted" unless @invoice.draft?

            @invoice.update!(archived: true, archived_at: Time.current, updated_by: current_user)
            InvoiceEvent.record!(invoice: @invoice, event_type: "draft_deleted", actor: current_user)
          end

          render json: { message: "Draft invoice removed from active view" }
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def issue
          artifact = InvoiceArtifactStorageService.new.issue_native!(invoice: @invoice, actor: current_user)
          render json: {
            invoice: InvoicePayloadBuilder.call(@invoice.reload, detailed: true),
            artifact_id: artifact.id
          }
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotUnique
          render json: { errors: [ "Invoice number has already been taken" ] }, status: :unprocessable_entity
        rescue R2StorageService::UploadError, R2StorageService::DownloadError, Prawn::Errors::CannotFit => e
          Rails.logger.warn("Invoice issue failed: #{e.class}: #{e.message}")
          render json: { error: "Unable to issue and store the invoice artifact" }, status: :unprocessable_entity
        end

        def import
          invoice = build_imported_invoice
          issued_at = import_issued_at
          delivery_attributes = import_delivery_attributes
          invoice.save!
          InvoiceArtifactStorageService.new.import_original!(
            invoice: invoice,
            actor: current_user,
            file: params[:file],
            issued_at: issued_at,
            delivery_attributes: delivery_attributes
          )

          render json: { invoice: InvoicePayloadBuilder.call(invoice.reload, detailed: true) }, status: :created
        rescue ActiveRecord::RecordInvalid => e
          cleanup_uncommitted_import_draft(invoice)
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ArgumentError, Date::Error => e
          cleanup_uncommitted_import_draft(invoice)
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotUnique
          cleanup_uncommitted_import_draft(invoice)
          render json: { errors: [ "Invoice number has already been taken" ] }, status: :unprocessable_entity
        rescue R2StorageService::UploadError => e
          cleanup_uncommitted_import_draft(invoice)
          Rails.logger.warn("Invoice import failed: #{e.class}: #{e.message}")
          render json: { error: "Unable to store the imported invoice" }, status: :unprocessable_entity
        end

        def update_status
          case params.require(:status).to_s
          when "open", "generated"
            InvoiceArtifactStorageService.new.issue_native!(invoice: @invoice, actor: current_user)
          when "voided"
            @invoice.void!(actor: current_user, reason: params[:reason])
          when "uncollectible"
            @invoice.mark_uncollectible!(actor: current_user, reason: params[:reason])
          when "archived"
            @invoice.archive!(actor: current_user)
          when "restored"
            @invoice.restore!(actor: current_user)
          else
            @invoice.update_status!(params[:status], actor: current_user)
          end

          render json: { invoice: InvoicePayloadBuilder.call(@invoice.reload, detailed: true) }
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages.presence || [ e.message ] }, status: :unprocessable_entity
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotUnique
          render json: { errors: [ "Invoice number has already been taken" ] }, status: :unprocessable_entity
        rescue R2StorageService::UploadError, R2StorageService::DownloadError, Prawn::Errors::CannotFit
          render json: { error: "Unable to issue and store the invoice artifact" }, status: :unprocessable_entity
        end

        def preview_pdf
          if @invoice.draft?
            snapshot = @invoice.draft_snapshot(actor: current_user)
            generator = InvoicePdfGenerator.new(@invoice, snapshot: snapshot)
            send_data generator.generate, filename: generator.filename, type: "application/pdf", disposition: "inline"
          else
            send_primary_artifact(disposition: "inline")
          end
        rescue R2StorageService::DownloadError, Prawn::Errors::CannotFit => e
          Rails.logger.warn("Invoice PDF generation failed: #{e.class}: #{e.message}")
          render json: { error: "Unable to generate invoice PDF" }, status: :unprocessable_entity
        end

        def generate_pdf
          artifact = if @invoice.draft?
            InvoiceArtifactStorageService.new.issue_native!(invoice: @invoice, actor: current_user)
          else
            @invoice.primary_artifact
          end
          send_artifact(artifact, disposition: "attachment")
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages.presence || [ e.message ] }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotUnique
          render json: { errors: [ "Invoice number has already been taken" ] }, status: :unprocessable_entity
        rescue R2StorageService::UploadError, R2StorageService::DownloadError, Prawn::Errors::CannotFit => e
          Rails.logger.warn("Invoice PDF generation failed: #{e.class}: #{e.message}")
          render json: { error: "Unable to issue and store the invoice artifact" }, status: :unprocessable_entity
        end

        def download_artifact
          send_primary_artifact(disposition: params[:disposition] == "inline" ? "inline" : "attachment")
        end

        # The email that carries the invoice. It is delivery content, so it can
        # change after issue; the issued PDF and snapshot stay as they were.
        # A blank subject or message goes back to the default.
        def update_email
          raise ArgumentError, "A voided invoice can't be emailed" if @invoice.voided?

          Invoice.transaction do
            @invoice.lock!
            subject = params.key?(:email_subject) ? params[:email_subject].to_s.squish.presence : @invoice.email_subject
            body = params.key?(:email_body) ? params[:email_body].to_s.strip.presence : @invoice.email_body
            raise ArgumentError, "Email subject is too long (at most #{Invoice::EMAIL_SUBJECT_MAX} characters)" if subject.to_s.length > Invoice::EMAIL_SUBJECT_MAX
            raise ArgumentError, "Email message is too long (at most #{Invoice::EMAIL_BODY_MAX} characters)" if body.to_s.length > Invoice::EMAIL_BODY_MAX

            if subject != @invoice.email_subject || body != @invoice.email_body
              # Only the email columns change, so an issued invoice's
              # financial content and its validations aren't involved.
              @invoice.update_columns(email_subject: subject, email_body: body, updated_by_id: current_user&.id, updated_at: Time.current)
              InvoiceEvent.record!(invoice: @invoice, event_type: "email_updated", actor: current_user,
                                   metadata: { subject: InvoiceEmailContent.for(@invoice)[:subject],
                                               subject_customized: subject.present?, body_customized: body.present? })
            end
          end

          render json: { invoice: InvoicePayloadBuilder.call(@invoice.reload, detailed: true) }
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def record_delivery
          raise ArgumentError, "Issue the invoice before recording delivery" if @invoice.draft?

          Invoice.transaction do
            @invoice.lock!
            raise ArgumentError, "Only open invoices can record delivery" unless @invoice.open?

            artifact = @invoice.primary_artifact
            delivery = @invoice.deliveries.create!(
              organization: @invoice.organization,
              invoice_artifact: artifact,
              channel: params.require(:channel),
              recipient: params[:recipient].presence || @invoice.invoice_recipient.email,
              delivered_at: params[:delivered_at].presence || Time.current,
              provider_reference: params[:provider_reference],
              notes: params[:notes],
              recorded_by: current_user
            )
            @invoice.update!(sent_at: @invoice.sent_at || delivery.delivered_at, updated_by: current_user)
            InvoiceEvent.record!(
              invoice: @invoice,
              event_type: "delivery_recorded",
              actor: current_user,
              occurred_at: delivery.delivered_at,
              metadata: { delivery_id: delivery.id, channel: delivery.channel, recipient: delivery.recipient }
            )
          end

          render json: { invoice: InvoicePayloadBuilder.call(@invoice.reload, detailed: true) }
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def correct_delivery
          delivery = @invoice.deliveries.find(params[:delivery_id])
          corrected_time = Time.zone.rfc3339(params.require(:delivered_at))
          reason = params.require(:reason).to_s.strip
          raise ArgumentError, "Corrected delivery time is invalid" if corrected_time.blank?
          raise ArgumentError, "Explain why the delivery time changed" if reason.blank?
          raise ArgumentError, "Provider deliveries cannot be corrected manually" if @invoice.events.where(event_type: "delivery_recorded").any? { |event| event.metadata["delivery_id"].to_i == delivery.id && event.metadata["send_schedule_id"].present? }

          Invoice.transaction do
            @invoice.lock!
            delivery.lock!
            original_time = delivery.delivered_at
            raise ArgumentError, "The delivery time has not changed" if corrected_time == original_time
            delivery.update!(delivered_at: corrected_time)
            @invoice.update!(sent_at: corrected_time, updated_by: current_user) if @invoice.sent_at == original_time
            InvoiceEvent.record!(invoice: @invoice, event_type: "delivery_corrected", actor: current_user,
                                 metadata: { delivery_id: delivery.id, original_delivered_at: original_time.iso8601,
                                             corrected_delivered_at: corrected_time.iso8601, reason: reason })
          end

          render json: { invoice: InvoicePayloadBuilder.call(@invoice.reload, detailed: true) }
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ArgumentError, ActionController::ParameterMissing => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        def invoice_scope
          Invoice
            .where(finance_book_id: current_finance_book.id)
            .includes(
              :invoice_recipient, :invoice_billing_profile, :company, :line_items, :created_by, :updated_by,
              :artifacts, :events, :deliveries,
              payments: [ :recorded_by, :reversed_by ],
              credit_notes: [ :issued_by, :voided_by ]
            )
        end

        def set_invoice
          @invoice = tax_visible(invoice_scope.find_by(id: params[:id]))
          return tax_practice_record!(@invoice) if @invoice

          render json: { error: "Invoice not found" }, status: :not_found
        end

        def invoice_attributes
          raw = params.require(:invoice).permit(
            :invoice_recipient_id,
            :invoice_billing_profile_id,
            :invoice_number,
            :invoice_date,
            :due_date,
            :due_date_manual,
            :currency,
            :customer_reference,
            :service_period_start,
            :service_period_end,
            :service_period_manual,
            :notes,
            :payment_terms,
            :email_subject,
            :email_body,
            :discount_type,
            :discount_value
          )

          validate_recipient!(raw[:invoice_recipient_id]) if raw[:invoice_recipient_id].present?
          validate_billing_profile!(raw[:invoice_billing_profile_id]) if raw[:invoice_billing_profile_id].present?
          raw
        end

        # A Tax Practice recipient is never offered here (a guessed ID reads
        # as not found), and a Tax Practice invoice keeps its recipient.
        def validate_recipient!(id)
          recipient = InvoiceRecipient.payroll_visible.find_by(id: id, finance_book_id: current_finance_book.id)
          if @invoice&.tax_practice_restricted? && id.to_s != @invoice.invoice_recipient_id.to_s
            raise ArgumentError, "A Tax Practice invoice keeps its recipient"
          end
          recipient ||= @invoice.invoice_recipient if @invoice&.tax_practice_restricted?
          raise ArgumentError, "Invoice recipient not found" unless recipient
          raise ArgumentError, "Invoice recipient is archived" unless recipient.active? || @invoice&.invoice_recipient_id == recipient.id

          recipient
        end

        def validate_billing_profile!(id)
          profile = InvoiceBillingProfile.find_by(id: id, finance_book_id: current_finance_book.id)
          raise ArgumentError, "Invoice billing profile not found" unless profile
          raise ArgumentError, "Invoice billing profile is archived" unless profile.active? || @invoice&.invoice_billing_profile_id == profile.id

          profile
        end

        def optional_source_company
          company_id = params.dig(:invoice, :company_id).presence
          return nil unless company_id

          company = Company.find_by(id: company_id, organization_id: current_organization_id)
          raise ArgumentError, "Source company not found" unless company
          # Only a payroll client this person can open, as everywhere else. One
          # the draft already has is kept as it is, as for customers
          # (InvoiceRecipientsController).
          return company if @invoice&.company_id == company.id
          raise ArgumentError, "Source company not found" unless current_user.can_access_company?(company.id)

          company
        end

        def line_item_params
          Array(params.dig(:invoice, :line_items)).map do |item|
            item_hash = item.respond_to?(:to_unsafe_h) ? item.to_unsafe_h : item
            ActionController::Parameters.new(item_hash).permit(
              :id, :line_kind, :item_name, :description_template, :description, :quantity, :rate, :service_date, :position, :_destroy
            )
          end
        end

        def assign_line_items!(invoice)
          return unless params.dig(:invoice, :line_items)

          existing_by_id = invoice.line_items.index_by { |item| item.id&.to_s }
          kept_ids = []

          line_item_params.each_with_index do |attrs, index|
            if ActiveModel::Type::Boolean.new.cast(attrs[:_destroy])
              existing_by_id[attrs[:id].to_s]&.mark_for_destruction if attrs[:id].present?
              next
            end

            item = attrs[:id].present? ? existing_by_id[attrs[:id].to_s] : nil
            item ||= invoice.line_items.build
            item.assign_attributes(
              line_kind: attrs[:line_kind].presence || "service_fee",
              item_name: attrs[:item_name].to_s,
              description_template: attrs[:description_template],
              description: attrs[:description],
              quantity: attrs[:quantity].presence || 0,
              rate: attrs[:rate].presence,
              service_date: attrs[:service_date].presence,
              position: attrs[:position].presence || index
            )
            kept_ids << item.id if item.persisted?
          end

          invoice.line_items.each do |item|
            next if item.new_record? || kept_ids.include?(item.id) || item.marked_for_destruction?

            item.mark_for_destruction
          end
        end

        def build_imported_invoice
          recipient = validate_recipient!(params.require(:invoice_recipient_id))
          profile = validate_billing_profile!(params.require(:invoice_billing_profile_id))
          total = import_decimal!(params.require(:total_amount), "Invoice total")
          raise ArgumentError, "Invoice total must be greater than zero" unless total.positive?
          subtotal = import_decimal!(params[:subtotal_amount].presence || total.to_s, "Subtotal")
          discount_type = params[:discount_type].presence || "none"
          discount_value = import_decimal!(params[:discount_value].presence || "0", "Discount")
          discount = case discount_type
          when "percent" then (subtotal * discount_value / 100).round(2)
          when "amount" then discount_value
          when "none" then 0.to_d
          else raise ArgumentError, "Discount type is invalid"
          end
          raise ArgumentError, "Imported subtotal and discount must equal the invoice total" unless subtotal - discount == total

          invoice = Invoice.new(
            organization_id: current_organization_id,
            finance_book: current_finance_book,
            company: imported_source_company,
            invoice_recipient: recipient,
            invoice_billing_profile: profile,
            invoice_number: params.require(:invoice_number),
            invoice_date: Date.iso8601(params.require(:invoice_date)),
            due_date: params[:due_date].presence && Date.iso8601(params[:due_date]),
            currency: params[:currency].presence || "USD",
            customer_reference: params[:customer_reference],
            payment_terms: params[:payment_terms],
            notes: params[:notes],
            origin: "imported",
            total_amount: total,
            discount_type: discount_type,
            discount_value: discount_value,
            created_by: current_user,
            updated_by: current_user,
            source_metadata: { original_filename: params[:file]&.original_filename, gross_subtotal: subtotal.to_s("F") }
          )
          invoice.line_items.build(description: params[:description].presence || "Imported invoice", quantity: 1, rate: subtotal, position: 0)
          invoice
        end

        def import_decimal!(value, label)
          raise ArgumentError, "#{label} must be a number" unless value.is_a?(String) || value.is_a?(Numeric)

          decimal = begin
            BigDecimal(value.to_s)
          rescue ArgumentError, TypeError
            raise ArgumentError, "#{label} must be a valid amount"
          end
          raise ArgumentError, "#{label} must have at most two decimal places" unless decimal.finite? && decimal == decimal.round(2)

          decimal
        end

        def imported_source_company
          company_id = params[:company_id].presence
          return nil unless company_id

          company = Company.find_by(id: company_id, organization_id: current_organization_id)
          # Only a payroll client this person can open, as everywhere else.
          raise ArgumentError, "Source company not found" unless company && current_user.can_access_company?(company.id)

          company
        end

        def import_issued_at
          return Time.current if params[:issued_at].blank?

          Time.zone.parse(params[:issued_at]) || raise(ArgumentError, "Issued time is invalid")
        end

        def import_delivery_attributes
          return nil if params[:delivered_at].blank?

          channel = params[:delivery_channel].presence || "other"
          raise ArgumentError, "Delivery channel is invalid" unless channel.in?(InvoiceDelivery::CHANNELS)

          delivered_at = Time.zone.parse(params[:delivered_at]) || raise(ArgumentError, "Delivered time is invalid")
          {
            channel: channel,
            recipient: params[:delivery_recipient].presence,
            delivered_at: delivered_at
          }
        end

        def cleanup_uncommitted_import_draft(invoice)
          return unless invoice&.persisted?

          persisted_invoice = Invoice.find_by(id: invoice.id)
          return unless persisted_invoice&.draft?
          return if persisted_invoice.events.exists? || persisted_invoice.artifacts.exists? ||
            persisted_invoice.deliveries.exists? || persisted_invoice.payments.exists? ||
            persisted_invoice.credit_notes.exists?

          persisted_invoice.destroy!
        rescue ActiveRecord::RecordNotDestroyed, ActiveRecord::RecordInvalid => e
          Rails.logger.warn("Invoice import draft cleanup failed: #{e.class}: #{e.message}")
        end

        def send_primary_artifact(disposition:)
          send_artifact(@invoice.primary_artifact, disposition: disposition)
        end

        def send_artifact(artifact, disposition:)
          unless artifact
            render json: { error: "This legacy invoice does not have a preserved artifact" }, status: :not_found
            return
          end

          bytes = InvoiceArtifactStorageService.new.download(artifact)
          unless bytes
            render json: { error: "Invoice artifact is unavailable" }, status: :not_found
            return
          end

          send_data bytes,
            filename: artifact.filename,
            type: artifact.content_type,
            disposition: disposition
        rescue R2StorageService::DownloadError => e
          Rails.logger.warn("Invoice artifact download failed: #{e.class}: #{e.message}")
          render json: { error: "Invoice artifact is unavailable" }, status: :unprocessable_entity
        end
      end
    end
  end
end
