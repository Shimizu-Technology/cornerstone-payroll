# frozen_string_literal: true

module Api
  module V1
    module Admin
      class PayrollLiabilityCenterController < BaseController
        REASON_MAX_LENGTH = 500
        TAX_DATE_RECOMPUTE_SECONDS = 5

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
            due_date = Date.iso8601(due_date_params.fetch(:due_date))
            if due_date_params.key?(:tax_date_activation_id)
              accept_tax_due_date!(record, due_date)
            else
              save_due_date!(record, due_date)
            end
          end

          render json: { payroll_liability_center: center_payload }
        rescue Date::Error
          render json: { error: "Due date is invalid" }, status: :unprocessable_entity
        rescue ModuleSwitch::Off, RemittanceTaxDepositDates::StaleProposal => e
          render json: { error: e.message }, status: :conflict
        rescue RemittanceTaxDepositDates::ProposalUnavailable => e
          render json: { error: e.message }, status: :service_unavailable
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def due_date_context
          response.headers["Cache-Control"] = "private, no-store"
          display = params[:display] == "true"
          switch_key = display ? RemittanceEstimateReadiness::KEY : RemittanceQueueQuery::SWITCH_KEY
          return head :not_found if Current.view_as_grant || !ModuleSwitch.on?(current_company, switch_key)

          period_id = Integer(params[:pay_period_id].to_s, exception: false)
          return head :bad_request unless period_id&.between?(1, 2**63 - 1) && params[:authority].is_a?(String)

          context = bounded_read do
            if display
              due_date_estimate_row(period_id, params[:authority], include_tax_date: true)&.slice(:estimated_latest_on, :tax_deposit_date) || {}
            else
              { estimated_latest_on: due_date_estimate(period_id, params[:authority]) }
            end
          end
          render json: context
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

          center = PayrollLiabilityCenterService.new(company:, include_due_date_provenance: true).estimate_page(page: page)
          projection = RemittanceEstimateProjection.new(company: company, center: center,
            recipient_reviews: RemittanceEstimateReadiness.recipient_reviews(activation))
          payload = projection.call.merge(center.slice(:pagination))
          tax_activation = RemittanceTaxDepositDates.activation_for(company)
          if tax_activation
            dates = RemittanceTaxDepositDates.new(company:, activation: tax_activation, as_of: center.fetch(:as_of))
            payload[:rows] = dates.enrich(payload.fetch(:rows), obligations: center.fetch(:obligations))
          end
          payload
        end

        def require_explicit_company_access
          return super unless action_name.in?(%w[estimates due_date_context])

          requested = request.headers["X-Company-Id"]
          return if Current.view_as_grant || requested.nil? || current_user.nil?

          @current_company_id = authorized_explicit_company_id(requested)
          head :not_found unless @current_company_id
        end

        def due_date_params
          params.require(:payroll_liability_obligation).permit(
            :pay_period_id, :authority, :due_date, :reason, :estimate_shown_on, :tax_date_activation_id
          )
        end

        def center_payload
          PayrollLiabilityCenterService.new(company: current_company, include_due_date_provenance: true).call.merge(
            remittance_estimates_enabled: remittance_estimates_enabled?,
            remittance_recording_enabled: remittance_recording_enabled?
          )
        end

        def remittance_estimates_enabled?
          !Current.view_as_grant && ModuleSwitch.on?(current_company, RemittanceEstimateReadiness::KEY)
        end

        def remittance_recording_enabled?
          return false unless current_company

          ModuleSwitch.on?(current_company, RemittanceSettlement::SWITCH_KEY) ||
            RemittanceSettlement.current.where(company_id: current_company.id).unapplied.exists?
        end

        def active_obligation_exists?(period, authority)
          reversed_source_ids = PayrollLiabilityPosting.reversals.select(:source_posting_id)
          period.payroll_liability_postings.source_postings.where.not(id: reversed_source_ids)
            .joins(:entries)
            .where(payroll_liability_entries: { authority: })
            .exists?
        end

        def accept_tax_due_date!(record, due_date)
          company = current_company
          raise ModuleSwitch::Off, "Tax deposit dates are unavailable for this company." unless company.live_payroll? && !Current.view_as_grant

          key = RemittanceTaxDepositDates::SWITCH_KEY
          ModuleSwitch.with_open_family!(company, parent_key: RemittanceEstimateReadiness::KEY, required_keys: [ key ]) do |family|
            activation = family.fetch(key)
            if activation.id.to_s != due_date_params[:tax_date_activation_id].to_s
              raise RemittanceTaxDepositDates::StaleProposal, "Reload due-date estimates before accepting this date."
            end
            if record.due_date && record.due_date != due_date
              raise RemittanceTaxDepositDates::StaleProposal, "A staff-entered due date already exists. Review it before making changes."
            end
            next if record.due_date == due_date

            proposal = recompute_tax_proposal(company, activation, record)
            unless proposal&.fetch(:status) == "deposit_due" && due_date.in?(proposal.values_at(:due_on, :firm_target_on))
              raise RemittanceTaxDepositDates::StaleProposal, "The proposed deposit date changed. Reload due-date estimates."
            end

            save_due_date!(record, due_date, tax_proposal: proposal)
          end
        end

        def recompute_tax_proposal(company, activation, record)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + TAX_DATE_RECOMPUTE_SECONDS
          proposal = bounded_read(read_only: false) do
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            raise Timeout::Error unless remaining.positive?

            Timeout.timeout(remaining) do
              center = PayrollLiabilityCenterService.new(company:).estimate_obligations([ [ record.pay_period_id, record.authority ] ])
              obligation = center.fetch(:obligations).first
              RemittanceTaxDepositDates.new(company:, activation:).proposal_for(obligation) if obligation
            end
          end
          raise Timeout::Error if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

          proposal
        rescue ActiveRecord::QueryCanceled, Timeout::Error
          raise RemittanceTaxDepositDates::ProposalUnavailable, "The tax deposit date took too long to verify. Reload and try again."
        end

        def save_due_date!(record, due_date, tax_proposal: nil)
          previous_due_date = record.due_date
          record.update!(company: current_company, due_date:, updated_by: current_user)
          record_due_date_audit!(record, previous_due_date:, tax_proposal:) if record.saved_change_to_due_date?
        end

        def record_due_date_audit!(record, previous_due_date:, tax_proposal:)
          metadata = {
            changed_fields: [ "due_date" ],
            before_values: { due_date: previous_due_date&.iso8601 },
            after_values: { due_date: record.due_date.iso8601 },
            pay_period_id: record.pay_period_id
          }
          metadata[:accepted_tax_deposit_date] = tax_proposal if tax_proposal
          ModuleSwitch.with_open_or_skip(current_company, RemittanceQueueQuery::SWITCH_KEY) do |activation|
            add_estimate_metadata!(metadata, record, activation)
          end
          AuditLog.record!(
            user: current_user,
            organization_id: current_company.organization_id,
            company_id: current_company_id,
            action: PayrollLiabilityObligationDueDate::AUDIT_UPDATE_ACTION,
            record_type: PayrollLiabilityObligationDueDate::AUDIT_RECORD_TYPE,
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
          due_date_estimate_row(period_id, authority)&.fetch(:estimated_latest_on)
        end

        def due_date_estimate_row(period_id, authority, include_tax_date: false)
          activation = CompanyModuleSwitch.open.find_by(company: current_company, key: RemittanceEstimateReadiness::KEY)
          return unless activation

          center = PayrollLiabilityCenterService.new(company: current_company).estimate_obligations([ [ period_id, authority ] ])
          projection = RemittanceEstimateProjection.new(company: current_company, center:,
            recipient_reviews: RemittanceEstimateReadiness.recipient_reviews(activation))
          row = projection.rows.first
          return row unless row && include_tax_date && authority.in?(RemittanceTaxDepositDates::AUTHORITIES)

          tax_activation = RemittanceTaxDepositDates.activation_for(current_company)
          return row unless tax_activation

          dates = RemittanceTaxDepositDates.new(company: current_company, activation: tax_activation, as_of: center.fetch(:as_of))
          row.merge(tax_deposit_date: dates.proposal_for(center.fetch(:obligations).first))
        end
      end
    end
  end
end
