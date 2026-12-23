# frozen_string_literal: true

module Api
  module V1
    module Admin
      class AirePayrollCalendarsController < BaseController
        include PeriodOwnershipFenceRefusals
        include LockContentionResponses
        include ConnectedPayrollControl
        include RecentVerification
        UUID_FORMAT = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
        before_action :require_connected_payroll!, except: :show
        before_action :set_pay_period

        def show
          state = AirePayrollCalendar::Presenter.call(@pay_period)
          render json: { time_tracking_calendar: state, aire_payroll_calendar: state }
        end

        def refresh
          source = @pay_period.aire_payroll_calendar_period&.time_tracking_source || active_aire_source!
          AirePayrollCalendar::SourceState.new(source).refresh
          state = AirePayrollCalendar::Presenter.call(@pay_period.reload)
          render json: { time_tracking_calendar: state, aire_payroll_calendar: state }
        rescue AirePayrollCalendar::Publisher::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def publish
          result = AirePayrollCalendar::Publisher.new(
            pay_period: @pay_period,
            source: active_aire_source!,
            actor: current_user
          ).call
          render json: {
            aire_payroll_calendar: AirePayrollCalendar::Presenter.call(@pay_period.reload),
            created: result.created
          }, status: result.created ? :created : :ok
        rescue AirePayrollCalendar::Publisher::ConflictError => e
          render json: { error: e.message }, status: :conflict
        rescue AirePayrollCalendar::Contract::Error, AirePayrollCalendar::Publisher::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def retry_delivery
          publication = @pay_period.aire_payroll_calendar_period&.latest_publication
          return render json: { error: "Publish this pay period to time tracking first" }, status: :unprocessable_entity unless publication
          return render json: { aire_payroll_calendar: AirePayrollCalendar::Presenter.call(@pay_period) } if publication.delivered?

          blocked = nil
          delivered = false
          # NO KEY UPDATE (see AirePayrollCalendar::Delivery::ROW_LOCK): still
          # exclusive among writers, but a preview or late-hours run holding the
          # source can insert rows that reference these through.
          @pay_period.company.with_lock(AirePayrollCalendar::Delivery::ROW_LOCK) do
            revalidate_current_company_write_access!(company: @pay_period.company, capability: :manage_client_configuration)
            # A fenced publication was stopped for good; re-queueing it must fail
            # fast with 409 instead of answering 200 for a delivery that never runs.
            Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: @pay_period)
            # Re-checked under the pay period and source locks that imports,
            # late hours and corrections take, so none can slip in before this.
            @pay_period.lock!(AirePayrollCalendar::Delivery::ROW_LOCK)
            publication.aire_payroll_calendar_period.time_tracking_source.lock!(AirePayrollCalendar::Delivery::ROW_LOCK)
            publication.lock!
            # An in-flight send this waited behind may have delivered it.
            if publication.delivered?
              delivered = true
              next
            end
            blocked = publication.reopen_redelivery_blocked_reason
            if blocked
              # Never sent again: drop any scheduled retry so it ends blocked now.
              publication.stop_redelivery!(blocked)
              next
            end

            publication.update!(next_delivery_attempt_at: Time.current, delivery_enqueued_until: nil)
          end
          return render json: { aire_payroll_calendar: AirePayrollCalendar::Presenter.call(@pay_period.reload) } if delivered
          return render json: { error: blocked }, status: :conflict if blocked
          AirePayrollCalendarPublication.dispatch_one!(publication.id)
          render json: { aire_payroll_calendar: AirePayrollCalendar::Presenter.call(@pay_period.reload) }
        end

        def change_cutoff
          skip_default_audit_log!
          result = AdminOverrideService.perform!(company: @pay_period.company, subject: @pay_period, actor: current_user,
            capability: :manage_time_tracking_lock, action: "aire_cutoff_change", reason: params[:reason],
            impersonated: impersonated_session?, client_managers: true, skip_record: ->(change) { change.idempotent },
            snapshot: -> { cutoff_snapshot },
            row_lock: AirePayrollCalendar::Delivery::ROW_LOCK) do |actor, reason|
            AirePayrollCalendar::CutoffChange.new(
              pay_period: @pay_period, action: params[:lock_action], cutoff_at: params[:cutoff_at], reason: reason,
              actor: actor, request_id: params[:request_id].to_s.match?(UUID_FORMAT) ? params[:request_id] : nil
            ).call
          end
          render json: {
            aire_payroll_calendar: AirePayrollCalendar::Presenter.call(@pay_period.reload),
            idempotent: result.idempotent
          }, status: result.idempotent ? :ok : :created
        rescue AdminOverrideService::AccessDenied => e
          render json: { error: e.message }, status: :forbidden
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue AirePayrollCalendar::CutoffChange::Error => e
          render json: { error: e.message }, status: e.status
        end

        # Reopen a lock time tracking already applied (AirePayrollCalendar::LockReopen).
        def reopen_lock
          skip_default_audit_log!
          result = AdminOverrideService.perform!(company: @pay_period.company, subject: @pay_period, actor: current_user,
            capability: :manage_time_tracking_lock, action: "aire_lock_reopen", reason: params[:reason],
            impersonated: impersonated_session?, client_managers: true, skip_record: ->(reopen) { reopen.idempotent },
            snapshot: -> { cutoff_snapshot },
            row_lock: AirePayrollCalendar::Delivery::ROW_LOCK) do |actor, reason|
            AirePayrollCalendar::LockReopen.new(
              pay_period: @pay_period, cutoff_at: params[:cutoff_at], reason: reason, actor: actor,
              expected_payroll_batch_id: params[:expected_payroll_batch_id],
              request_id: params[:request_id].to_s.match?(UUID_FORMAT) ? params[:request_id] : nil
            ).call
          end
          render json: {
            aire_payroll_calendar: AirePayrollCalendar::Presenter.call(@pay_period.reload),
            idempotent: result.idempotent
          }, status: result.idempotent ? :ok : :created
        rescue AdminOverrideService::AccessDenied => e
          render json: { error: e.message }, status: :forbidden
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue AirePayrollCalendar::LockReopen::Error => e
          render json: { error: e.message }, status: e.status
        end

        private

        def cutoff_snapshot
          publication = @pay_period.reload.aire_payroll_calendar_period&.latest_publication
          { "publication_id" => publication&.id, "cutoff_at" => publication&.cutoff_at }
        end

        def set_pay_period
          @pay_period = PayPeriod.find_by!(id: params[:pay_period_id], company_id: current_company_id)
        end

        def active_aire_source!
          current_company.time_tracking_sources.active.find { |candidate| candidate.supports?(:payroll_calendar_v2) } || raise(ActiveRecord::RecordNotFound)
        rescue ActiveRecord::RecordNotFound
          raise AirePayrollCalendar::Publisher::Error, "This client does not have an active calendar-capable time tracking source"
        end
      end
    end
  end
end
