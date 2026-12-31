# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Anyone processing this client's payroll can acknowledge, review, post
      # a draft or mark paid. Each action records who did it.
      class PayrollSubmissionPeriodsController < BaseController
        include PayrollSubmissionPeriodActions

        MAX_RAISES = 500

        rescue_from ActiveRecord::RecordNotFound do |error|
          render json: { error: error.message }, status: :not_found
        end

        def acknowledge
          skip_default_audit_log!
          payroll_actions.acknowledge!(saved_period!, submission_id: params[:submission_id])
          render_period
        end

        def start_review
          skip_default_audit_log!
          payroll_actions.start_review!(saved_period!, note: params[:note])
          render_period
        end

        # Done, or not done, for a deduction or direct deposit change staff set
        # up by hand on the person's page.
        def mark_change
          skip_default_audit_log!
          payroll_actions.mark_change!(saved_period!, key: params.require(:key).to_s, done: ActiveModel::Type::Boolean.new.cast(params.require(:done).to_s))
          render_period
        end

        # The raises the client asked for on these files, with what approving
        # each one would do. starts_on: other start dates staff are trying.
        def raises
          dates = params.permit(starts_on: {}).to_h.fetch("starts_on", {}).transform_keys(&:to_i)
          render_raises(starts_on: dates)
        end

        # Each person is saved on their own, so one refusal never holds back or
        # half-saves another. The answer says what happened to each.
        def approve_raises
          skip_default_audit_log!
          choices = params.permit(raises: [ :employee_id, :key, :starts_on, :raise_plan_revision, { seen_warnings: [], raise_job_ids: [] } ])[:raises]
          if choices.blank? || choices.size > MAX_RAISES
            return render json: { error: "Choose which raises to approve." }, status: :unprocessable_entity
          end

          raises = payroll_raises
          render_raises(results: choices.map { |choice| raises.approve!(choice.to_h.symbolize_keys) })
        end

        # The client sees the reason beside the raise they sent.
        def decline_raise
          skip_default_audit_log!
          result = payroll_raises.decline!(params.permit(:employee_id, :key, :reason).to_h.symbolize_keys)
          return render json: { error: result[:message] }, status: :unprocessable_entity unless result[:ok]

          render_raises(results: [ result ])
        end

        # Staff changed this person's pay on their own page instead: done, or
        # back on the list.
        def set_up_raise
          skip_default_audit_log!
          result = payroll_raises.set_up!(params.permit(:employee_id, :key).to_h.symbolize_keys,
            done: ActiveModel::Type::Boolean.new.cast(params.require(:done).to_s))
          return render json: { error: result[:message] }, status: :unprocessable_entity unless result[:ok]

          render_raises(results: [ result ])
        end

        def mark_paid
          skip_default_audit_log!
          payroll_actions.mark_paid!(saved_period!, note: params[:note])
          render_period
        end

        # Retired manual draft route; the service returns the pay-run review recovery path.
        def drafts
          skip_default_audit_log!
          payroll_actions.create_draft!(@entry, params: params.permit(:paycheck_pdf, :direct_deposit_pdf, :note, :post, :idempotency_key))
          render_period(:created)
        end

        def post_draft
          skip_default_audit_log!
          payroll_actions.post_draft!(saved_period!, draft_id: params[:draft_id])
          render_period
        end

        # C-01 per-period overrides for Files due and Approve by, while
        # payroll.firm_ops is on. A blank date returns to the computed date.
        def firm_deadlines
          skip_default_audit_log!
          updates = {}
          updates[:files_due_on] = deadline_param(:files_due_on) if params.key?(:files_due_on)
          updates[:approval_due_on] = deadline_param(:approval_due_on) if params.key?(:approval_due_on)
          ModuleSwitch.with_open_locks(payroll_catalog_company, [ ModuleSwitch::FIRM_OPS_KEY ],
            expected_organization_id: authorized_company_organization_id) do |locked|
            revalidate_current_company_write_access!(company: locked.fetch(:company), capability: :manage_client_configuration)
            unless locked.fetch(:activations).key?(ModuleSwitch::FIRM_OPS_KEY)
              raise ModuleSwitch::Off, "Turn on Run deadlines & cycle reminders for this company first."
            end

            period = payroll_catalog.materialize!(@entry)
            period.lock!
            fresh_catalog = PayrollSubmissions::Catalog.new(company: payroll_catalog_company)
            live_pay_date = fresh_catalog.live_pay_period(fresh_catalog.resolve(period.id) || @entry)&.pay_date
            before = {
              files_due_on: period.files_due_on,
              approval_due_on: period.approval_due_on,
              pay_date: period.pay_date
            }
            # The live pay run's payday wins over the date saved when the period was offered.
            # If the payday moved earlier than an untouched saved override, clamp that stale
            # override into the live cycle so updating the other deadline still succeeds.
            if live_pay_date
              updates[:pay_date] = live_pay_date
              floor = [ period.end_date, live_pay_date ].min
              if !updates.key?(:files_due_on) && period.files_due_on && !period.files_due_on.between?(floor, live_pay_date)
                updates[:files_due_on] = period.files_due_on.clamp(floor, live_pay_date)
              end
              if !updates.key?(:approval_due_on) && period.approval_due_on && !period.approval_due_on.between?(floor, live_pay_date)
                updates[:approval_due_on] = period.approval_due_on.clamp(floor, live_pay_date)
              end
            end
            period.update!(updates) if updates.any?
            AuditLog.record!(user: current_user, company_id: period.company_id, action: "payroll_submission_period#firm_deadlines",
              record_type: "PayrollSubmissionPeriod", record_id: period.id, event_category: "configuration",
              metadata: {
                before: before,
                after: {
                  files_due_on: period.files_due_on,
                  approval_due_on: period.approval_due_on,
                  pay_date: period.pay_date
                }
              })
          end
          render_period
        rescue ModuleSwitch::Off => error
          render json: { error: error.message }, status: :unprocessable_entity
        rescue ArgumentError, Date::Error
          render json: { error: "Enter dates as YYYY-MM-DD, or leave them blank to use the computed dates." }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => error
          render json: { error: error.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
        end

        # "Start this payroll": finds or creates the one pay run for these
        # dates and links it to the client's files, so staff can use them
        # without picking them again.
        def start_payroll
          skip_default_audit_log!
          result = PayrollSubmissions::StartPayroll.new(period: saved_period!, actor: current_user, catalog: payroll_catalog,
            confirmed_pay_date: confirmed_pay_date_param,
            expected_organization_id: authorized_company_organization_id,
            recheck_access: ->(company) { revalidate_current_company_write_access!(company: company, capability: :payroll_operations) }).call
          entry = payroll_catalog.resolve(@entry.record.id)
          render json: { data: payroll_serializer.detail(entry), pay_period_id: result.pay_period.id, created: result.created },
            status: result.created ? :created : :ok
        rescue PayrollSubmissions::StartPayroll::PayDateConfirmationRequired => error
          render json: { error: error.message, code: "pay_date_confirmation_required", payday_decision: error.decision&.as_json,
            pay_date: error.pay_date.iso8601 }, status: :unprocessable_entity
        rescue PayrollSubmissions::StartPayroll::Refused => error
          render json: { error: error.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => error
          render json: { error: error.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
        end

        # Sent by the page after it was shown in the foreground, with the
        # latest client update it displayed. Later updates stay unread.
        def seen
          skip_default_audit_log!
          unless params[:foreground] == true || params[:foreground] == "true"
            return render json: { error: "A foreground display is required" }, status: :unprocessable_entity
          end

          event_id = params.require(:displayed_event_id)
          period = saved_period!
          ModuleSwitch.with_open_locks(payroll_catalog_company, [], expected_organization_id: authorized_company_organization_id) do
            period.mark_seen_through!(current_user, event_id: event_id)
          end
          head :no_content
        rescue ArgumentError, ActionController::ParameterMissing
          render json: { error: "A displayed update is required" }, status: :unprocessable_entity
        end

        private

        def payroll_raises
          period = saved_period!
          PayrollSubmissions::Raises.new(period: period, actor: current_user, pay_run: payroll_catalog.live_pay_period(@entry),
            request_context: payroll_request_context, expected_organization_id: authorized_company_organization_id,
            recheck_access: ->(company) { revalidate_current_company_write_access!(company: company, capability: :manage_client_configuration) })
        end

        def render_raises(starts_on: {}, results: nil)
          list = PayrollSubmissions::Raises.new(period: PayrollSubmissionPeriod.find(saved_period!.id), actor: current_user).list(starts_on: starts_on)
          can_decide = StaffRolePolicy.allowed?(current_user, :manage_client_configuration, company: payroll_catalog_company)
          # Who to ask, for staff who can't decide. This page is for the firm only.
          deciders = PayrollSubmissions::RaiseDeciders.for(payroll_catalog_company) if !can_decide && list[:waiting].positive?
          render json: { data: list.merge(can_decide: can_decide, deciders: deciders, results: results).compact }
        end

        def confirmed_pay_date_param
          raw = params[:confirmed_pay_date].presence
          raw && Date.iso8601(raw.to_s)
        rescue Date::Error
          raise PayrollSubmissions::StartPayroll::Refused, "Enter the confirmed pay date as YYYY-MM-DD."
        end

        def deadline_param(key)
          raw = params[key]
          return nil if raw.nil? || raw == ""
          raise ArgumentError, "invalid date" unless raw.is_a?(String) && raw.match?(/\A\d{4}-\d{2}-\d{2}\z/)

          Date.iso8601(raw)
        end
      end
    end
  end
end
