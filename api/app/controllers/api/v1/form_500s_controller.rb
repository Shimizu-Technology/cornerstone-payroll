# frozen_string_literal: true

module Api
  module V1
    class Form500sController < ApplicationController
      include CompanyRlsScoped
      include ExplicitCompanyAccess
      include Auditable

      before_action :require_staff_access!
      before_action :enforce_company_access!
      before_action :set_pay_period!
      before_action :forbid_migration_rehearsal_official_action!, only: %i[save download]
      before_action :enforce_workspace_access!, only: %i[save preview download]
      # Only the PDF is recorded: who opened, saved or printed it.
      skip_after_action :write_audit_log, except: %i[preview download]

      def defaults
        render json: {
          data: form500_payload,
          saved_at: @form500_filing&.updated_at
        }
      end

      def save
        filing = Form500Filing.transaction do
          Company.lock.find(current_company_id)
          @pay_period.lock!
          @form500_filing = @pay_period.reload_form500_filing
          if @pay_period.voided?
            raise ArgumentError, "A voided payroll cannot be marked paid or filed or have its Form 500 changed; review its correction payroll"
          end
          if form500_params[:status] == "cancelled"
            raise ArgumentError, "Form 500 cancellation is recorded when payroll is rolled back"
          end
          persist_form500_filing!
        end

        render json: {
          data: filing.fields.deep_symbolize_keys,
          saved_at: filing.updated_at
        }
      rescue ActiveRecord::RecordInvalid => e
        render json: {
          error: e.record.errors.full_messages.join(", ")
        }, status: :unprocessable_entity
      rescue ArgumentError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      def preview
        send_form500_pdf(disposition: "inline", filename_prefix: "Form500_Preview")
      end

      def download
        send_form500_pdf(disposition: "attachment", filename_prefix: "Form500")
      end

      private

      def send_form500_pdf(disposition:, filename_prefix:)
        payload = render_payload
        pdf = Form500Generator.new(fields: payload, demo: current_company.demo?).generate
        suffix = if @pay_period.pay_date
          quarter = ((@pay_period.pay_date.month - 1) / 3) + 1
          "#{@pay_period.pay_date.year}_Q#{quarter}"
        end

        send_data pdf,
          filename: [ filename_prefix, current_company.name.parameterize.presence, suffix ].compact.join("_") + ".pdf",
          type: "application/pdf",
          disposition: disposition
      rescue Form500Generator::TemplateUnavailableError
        render json: { error: "Form 500 template is unavailable. Please try again or contact support." }, status: :service_unavailable
      end

      def defaults_payload
        Form500Generator.default_fields(company: current_company, pay_period: @pay_period)
      end

      def form500_payload
        merge_with_defaults(defaults_payload, saved_fields_payload)
      end

      def saved_fields_payload
        @form500_filing&.fields&.deep_symbolize_keys || {}
      end

      def render_payload
        merge_with_defaults(
          form500_payload,
          form500_params.to_h.deep_symbolize_keys.except(:pay_period_id),
          preserve_blank_strings: true
        )
      end

      def set_pay_period!
        pay_period_id = params[:pay_period_id].presence || params.dig(:form_500, :pay_period_id).presence
        unless pay_period_id.present?
          render json: { error: "pay_period_id is required" }, status: :unprocessable_entity
          return
        end

        @pay_period = PayPeriod.find_by(id: pay_period_id, company_id: current_company_id) if current_company_id
        unless @pay_period
          render json: { error: "Pay period not found" }, status: :not_found
          return
        end

        @form500_filing = @pay_period.form500_filing
      end

      def persist_form500_filing!
        filing = @form500_filing || @pay_period.build_form500_filing(company: current_company)
        filing.created_by ||= current_user
        filing.updated_by = current_user
        payload = form500_params.to_h.deep_symbolize_keys
        filing.fields = merge_with_defaults(defaults_payload, payload.except(:pay_period_id, :status, :payment_date, :payment_amount, :confirmation_number, :receipt_attached, :tracking_notes), preserve_blank_strings: true)
        filing.status = payload[:status].presence || "prepared" if payload.key?(:status)
        filing.payment_date = payload[:payment_date].presence if payload.key?(:payment_date)
        filing.payment_amount = payload[:payment_amount].presence if payload.key?(:payment_amount)
        filing.confirmation_number = payload[:confirmation_number].presence if payload.key?(:confirmation_number)
        filing.receipt_attached = ActiveModel::Type::Boolean.new.cast(payload[:receipt_attached]) unless payload[:receipt_attached].nil?
        filing.notes = payload[:tracking_notes] if payload.key?(:tracking_notes)
        filing.save!
        @form500_filing = filing
      end

      def form500_params
        params.fetch(:form_500, {}).permit(
          :pay_period_id,
          :company_name,
          :company_address_line1,
          :company_address_line2,
          :company_city,
          :company_state,
          :company_zip,
          :employer_identification_number,
          :total_taxes_dollars,
          :total_taxes_cents,
          :tax_year,
          :tax_period_quarter,
          :notes,
          :pay_date,
          :period_label,
          :income_tax_withholding_on_wages,
          :tax_withholding_30_percent,
          :corporate_estimated_tax,
          :income_tax_withholding_1099,
          :status,
          :payment_date,
          :payment_amount,
          :confirmation_number,
          :receipt_attached,
          :tracking_notes
        )
      end

      # A demo company's Form 500 follows its workspace grants: a reviewer may
      # preview and download it, and only an operator or admin may save.
      def enforce_workspace_access!
        return unless current_company&.test_workspace?

        request_method = action_name == "save" ? "POST" : "GET"
        return if TestWorkspaceAccessPolicy.allowed?(user: current_user, company: current_company, request_method: request_method,
          capability: StaffRolePolicy.capability_for(controller_path: controller_path, action_name: action_name),
          controller_path: controller_path, action_name: action_name)

        render json: { error: current_company.demo? ? Company::DEMO_ACCESS_DENIED_MESSAGE : "Your test workspace access does not allow this action" },
          status: :forbidden
      end

      def require_staff_access!
        return if current_user&.staff_member?

        render json: { error: "Access denied" }, status: :forbidden
      end

      def merge_with_defaults(defaults, overrides, preserve_blank_strings: false)
        overrides.each_with_object(defaults.deep_dup) do |(key, value), merged|
          next unless should_apply_override?(value, preserve_blank_strings:)

          merged[key] = value
        end
      end

      def should_apply_override?(value, preserve_blank_strings:)
        return true if value == false
        return preserve_blank_strings if value.is_a?(String) && value.blank?

        value.present?
      end
    end
  end
end
