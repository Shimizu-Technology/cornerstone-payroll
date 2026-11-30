# frozen_string_literal: true

module Api
  module V1
    module Admin
      class PayrollLiabilityCenterController < BaseController
        def show
          render json: { payroll_liability_center: center_payload }
        end

        def estimates
          response.headers["Cache-Control"] = "private, no-store"
          key = RemittanceEstimateReadiness::KEY
          company = current_company
          if company && !Current.view_as_grant && ModuleSwitch.on?(company, key)
            activation = CompanyModuleSwitch.open.find_by(company: company, key: key)
          end
          return head :not_found unless activation

          center = PayrollLiabilityCenterService.new(company: company, include_payments: false).call
          projection = RemittanceEstimateProjection.new(company: company, center: center,
            recipient_reviews: RemittanceEstimateReadiness.recipient_reviews(activation))
          render json: { remittance_estimates: projection.call }
        end

        def update_due_date
          period = PayPeriod.where(company_id: current_company_id).find(due_date_params.fetch(:pay_period_id))
          authority = due_date_params.fetch(:authority).to_s.strip
          raise ArgumentError, "Recipient is required" if authority.blank?
          period.with_lock do
            unless active_obligation_exists?(period, authority)
              return render json: { error: "Payroll liability was not found" }, status: :not_found
            end

            record = PayrollLiabilityObligationDueDate.find_or_initialize_by(
              pay_period: period,
              authority:
            )
            previous_due_date = record.due_date
            record.assign_attributes(
              company: current_company,
              due_date: Date.iso8601(due_date_params.fetch(:due_date)),
              updated_by: current_user
            )
            record.save!
            record_due_date_audit!(record, previous_due_date:) if record.saved_change_to_due_date?
          end

          render json: { payroll_liability_center: center_payload }
        rescue Date::Error
          render json: { error: "Due date is invalid" }, status: :unprocessable_entity
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        def require_explicit_company_access
          return super unless action_name == "estimates"

          requested = request.headers["X-Company-Id"]
          return if Current.view_as_grant || requested.nil? || current_user.nil?

          @current_company_id = authorized_explicit_company_id(requested)
          head :not_found unless @current_company_id
        end

        def due_date_params
          params.require(:payroll_liability_obligation).permit(:pay_period_id, :authority, :due_date)
        end

        def center_payload
          PayrollLiabilityCenterService.new(company: current_company).call
        end

        def active_obligation_exists?(period, authority)
          reversed_source_ids = PayrollLiabilityPosting.reversals.select(:source_posting_id)
          period.payroll_liability_postings.source_postings.where.not(id: reversed_source_ids)
            .joins(:entries)
            .where(payroll_liability_entries: { authority: })
            .exists?
        end

        def record_due_date_audit!(record, previous_due_date:)
          AuditLog.record!(
            user: current_user,
            organization_id: current_company.organization_id,
            company_id: current_company_id,
            action: "payroll_liability_obligation_due_dates#updated",
            record_type: "payroll_liability_obligation_due_dates",
            record_id: record.id,
            subject_name: "#{record.authority} due date",
            metadata: {
              changed_fields: [ "due_date" ],
              before_values: { due_date: previous_due_date&.iso8601 },
              after_values: { due_date: record.due_date.iso8601 },
              pay_period_id: record.pay_period_id
            },
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            request_id: request.request_id,
            event_category: "activity"
          )
        end
      end
    end
  end
end
