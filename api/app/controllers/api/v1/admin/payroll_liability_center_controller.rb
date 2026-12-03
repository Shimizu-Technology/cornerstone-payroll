# frozen_string_literal: true

module Api
  module V1
    module Admin
      class PayrollLiabilityCenterController < BaseController
        REASON_MAX_LENGTH = 500

        def show
          render json: { payroll_liability_center: center_payload }
        end

        def estimates
          response.headers["Cache-Control"] = "private, no-store"
          return head :not_found if Current.view_as_grant

          page = Integer(params.fetch(:page, "1"), exception: false)
          return head :bad_request unless page&.between?(1, 2**31 - 1)

          payload = read_estimates(page)
          return head :not_found unless payload

          render json: { remittance_estimates: payload }
        rescue ActiveRecord::QueryCanceled
          render json: { error: "Due-date estimates took too long to load. Try again.",
                         code: "remittance_estimates_timeout" }, status: :service_unavailable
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

        def due_date_context
          response.headers["Cache-Control"] = "private, no-store"
          return head :not_found if Current.view_as_grant || !ModuleSwitch.on?(current_company, RemittanceQueueQuery::SWITCH_KEY)

          period_id = Integer(params[:pay_period_id].to_s, exception: false)
          return head :bad_request unless period_id&.between?(1, 2**63 - 1) && params[:authority].is_a?(String)

          estimate = bounded_read { due_date_estimate(period_id, params[:authority]) }
          render json: { estimated_latest_on: estimate }
        rescue ActiveRecord::QueryCanceled
          render json: { error: "The due-date estimate took too long to load. Try again." }, status: :service_unavailable
        end

        private

        def read_estimates(page)
          bounded_read { estimate_payload(page) }
        end

        def bounded_read(timeout: "5s", read_only: true)
          result = nil
          ApplicationRecord.with_connection do |connection|
            connection.transaction(requires_new: true) do
              connection.execute("SET TRANSACTION READ ONLY") if read_only
              connection.execute("SET LOCAL statement_timeout = '#{timeout}'")
              result = yield
              # Roll back the local settings even when the caller already owns a transaction.
              raise ActiveRecord::Rollback
            end
          end
          result
        end

        def estimate_payload(page)
          company = current_company
          return unless company && !company.practice_copy?

          activation = CompanyModuleSwitch.open.find_by(company: company, key: RemittanceEstimateReadiness::KEY)
          return unless activation

          center = PayrollLiabilityCenterService.new(company: company).estimate_page(page: page)
          projection = RemittanceEstimateProjection.new(company: company, center: center,
            recipient_reviews: RemittanceEstimateReadiness.recipient_reviews(activation))
          projection.call.merge(center.slice(:pagination))
        end

        def require_explicit_company_access
          return super unless action_name.in?(%w[estimates due_date_context])

          requested = request.headers["X-Company-Id"]
          return if Current.view_as_grant || requested.nil? || current_user.nil?

          @current_company_id = authorized_explicit_company_id(requested)
          head :not_found unless @current_company_id
        end

        def due_date_params
          params.require(:payroll_liability_obligation).permit(:pay_period_id, :authority, :due_date, :reason, :estimate_shown_on)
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
          metadata = {
            changed_fields: [ "due_date" ],
            before_values: { due_date: previous_due_date&.iso8601 },
            after_values: { due_date: record.due_date.iso8601 },
            pay_period_id: record.pay_period_id
          }
          ModuleSwitch.with_open_or_skip(current_company, RemittanceQueueQuery::SWITCH_KEY) do |activation|
            add_estimate_metadata!(metadata, record, activation)
          end
          AuditLog.record!(
            user: current_user,
            organization_id: current_company.organization_id,
            company_id: current_company_id,
            action: "payroll_liability_obligation_due_dates#updated",
            record_type: "payroll_liability_obligation_due_dates",
            record_id: record.id,
            subject_name: "#{record.authority} due date",
            metadata:,
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            request_id: request.request_id,
            event_category: "activity"
          )
        end

        # Display-only context for the audit entry. A slow or failing estimate must never
        # block saving the due date, so it runs in its own savepoint with a short timeout.
        def add_estimate_metadata!(metadata, record, activation)
          estimate = begin
            bounded_read(timeout: "2s", read_only: false) { due_date_estimate(record.pay_period_id, record.authority) }
          rescue StandardError => error
            Rails.logger.warn("Due-date estimate unavailable for audit: #{error.class}")
            metadata.merge!(estimate_unavailable: true, module_switch_id: activation.id)
            return
          end
          return unless estimate && record.due_date > estimate

          reason = due_date_params[:reason]
          reason = reason.strip if reason.is_a?(String)
          raise ArgumentError, "Reason must be #{REASON_MAX_LENGTH} characters or fewer" if reason.present? && reason.length > REASON_MAX_LENGTH

          metadata.merge!(estimated_latest_on: estimate.iso8601, module_switch_id: activation.id)
          shown = parse_optional_date(due_date_params[:estimate_shown_on])
          metadata[:estimate_shown_on] = shown.iso8601 if shown
          metadata[:reason] = reason if reason.present?
        end

        def parse_optional_date(value)
          Date.iso8601(value) if value.is_a?(String)
        rescue Date::Error
          nil
        end

        def due_date_estimate(period_id, authority)
          activation = CompanyModuleSwitch.open.find_by(company: current_company, key: RemittanceEstimateReadiness::KEY)
          return unless activation

          center = PayrollLiabilityCenterService.new(company: current_company).estimate_obligations([ [ period_id, authority ] ])
          projection = RemittanceEstimateProjection.new(company: current_company, center:,
            recipient_reviews: RemittanceEstimateReadiness.recipient_reviews(activation))
          projection.rows.first&.fetch(:estimated_latest_on)
        end
      end
    end
  end
end
