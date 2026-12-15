# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Scheduled clock handoff rehearsal and readiness gate admin API
      # (p3.17, #890). Firm admins only (`super_admin`, `org_admin`, `admin`);
      # refuses time_supervisor, manager, accountant, employee, View As, and
      # Clerk `act` impersonation with 403. Dark-gated to demo companies with
      # `timekeeping.phone_clock` and `timekeeping.cutoff_controls` ON (404
      # before any input validation or DB lookup). Every response carries
      # `Cache-Control: private, no-store`.
      class TimekeepingHandoffRehearsalsController < BaseController
        include RecentVerification

        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }

        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::HandoffRehearsal::Error, with: :render_rehearsal_error
        rescue_from Timekeeping::PeriodOwnershipFence::Error, with: :render_rehearsal_error
        rescue_from ActiveRecord::RecordInvalid do |error|
          render json: { code: "rehearsal_invalid", error: error.record.errors.full_messages.to_sentence },
            status: :unprocessable_content
        end

        before_action :forbid_view_as_and_acting!
        before_action :require_module_enabled!

        def index
          render json: Timekeeping::HandoffRehearsal::Presenter.index(company: current_company)
        end

        def show
          rehearsal = TimekeepingHandoffRehearsal.includes(:items)
            .find_by(company_id: current_company.id, id: params[:id].to_s[/\A[1-9]\d{0,18}\z/])
          unless rehearsal
            return render json: { code: "rehearsal_not_found", error: "Clock handoff rehearsal record was not found." },
              status: :not_found
          end

          render json: { rehearsal: Timekeeping::HandoffRehearsal::Presenter.show(rehearsal) }
        end

        def readiness
          evaluation = runner.readiness(native_effective_on: params[:native_effective_on])
          render json: Timekeeping::HandoffRehearsal::Presenter.evaluation(evaluation)
        end

        def evaluate
          input = body
          result = runner.evaluate!(
            request_id: input["request_id"],
            native_effective_on: input["native_effective_on"],
            reason: input["reason"],
            mode: input["mode"].presence || "readiness_check",
            shadow_differences: input["shadow_differences"]
          )
          respond_with_rehearsal(result)
        end

        def rehearse
          input = body
          include_rollback = input.key?("include_rollback") ? ActiveModel::Type::Boolean.new.cast(input["include_rollback"]) : true
          result = runner.run_end_to_end_rehearsal!(
            request_id: input["request_id"],
            native_effective_on: input["native_effective_on"],
            reason: input["reason"],
            include_rollback: include_rollback
          )
          respond_with_rehearsal(result)
        end

        def pin_drafts
          input = body
          payload = runner.pin_precreated_drafts!(
            request_id: input["request_id"],
            native_effective_on: input["native_effective_on"],
            reason: input["reason"]
          )
          render json: payload, status: :ok
        end

        private

        def body
          skip_default_audit_log!
          request.request_parameters
        end

        def runner
          Timekeeping::HandoffRehearsal::Runner.new(
            company: current_company,
            authorize: ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
          )
        end

        def respond_with_rehearsal(result)
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          rehearsal = TimekeepingHandoffRehearsal.includes(:items).find(result.rehearsal.id)
          payload = {
            rehearsal: Timekeeping::HandoffRehearsal::Presenter.show(rehearsal),
            disburses_money: false
          }
          if rehearsal.mode == "rehearsal_e2e"
            payload[:phases] = result.phases
            payload[:drill_passed] = result.drill_passed
          end
          render json: payload, status: result.replayed ? :ok : :created
        end

        def require_module_enabled!
          render_module_switched_off unless Timekeeping::HandoffRehearsal.enabled?(current_company)
        end

        def forbid_view_as_and_acting!
          return unless impersonated_session?

          render json: {
            code: "handoff_rehearsal_forbidden",
            error: "Clock handoff rehearsal and readiness controls are not available while viewing or acting as another user."
          }, status: :forbidden
        end

        def render_module_switched_off
          render json: {
            code: "module_switched_off",
            error: "Native timekeeping cutoff controls are switched off for this company."
          }, status: :not_found
        end

        def render_rehearsal_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
