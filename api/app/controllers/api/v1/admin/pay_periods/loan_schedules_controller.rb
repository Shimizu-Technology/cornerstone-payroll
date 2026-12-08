# frozen_string_literal: true

module Api
  module V1
    module Admin
      module PayPeriods
        # A payroll run's scheduled loan deductions: the run-board payload and
        # staff decisions (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §4.3, §6).
        # Reading needs payroll operations; deciding needs
        # manage_loan_schedule_exceptions (StaffRolePolicy).
        class LoanSchedulesController < BaseController
          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          before_action :forbid_view_as_write!, only: %i[create_decision revoke_decision]
          before_action :forbid_write_maintenance!, only: %i[create_decision revoke_decision]

          # GET /api/v1/admin/pay_periods/:pay_period_id/loan_schedule
          def show
            skip_default_audit_log!
            render json: { loan_schedule: board_payload }
          rescue ArgumentError => e
            render json: { error: e.message }, status: :unprocessable_content
          end

          # POST /api/v1/admin/pay_periods/:pay_period_id/loan_schedule/decisions
          # { decision:, reason:, covers: [{ employee_loan_id:, month: "2026-11-01" }] }
          def create_decision
            skip_default_audit_log!
            decision = LoanSchedules::Decisions.new(pay_period: pay_period, actor: current_user)
              .create!(decision: params[:decision], reason: params[:reason], covers: params[:covers])
            render json: { decision: decision_json(decision), loan_schedule: board_payload(reload: true) }, status: :created
          rescue LoanSchedules::Decisions::Invalid, ActiveRecord::RecordInvalid => e
            render json: { error: e.message }, status: :unprocessable_content
          rescue ModuleSwitch::Off => e
            render json: { error: e.message, code: "loan_schedules_off" }, status: :unprocessable_content
          end

          # POST /api/v1/admin/pay_periods/:pay_period_id/loan_schedule/decisions/:decision_id/revoke
          # { reason: }
          def revoke_decision
            skip_default_audit_log!
            decision = LoanSchedules::Decisions.new(pay_period: pay_period, actor: current_user)
              .revoke!(decision_id: params[:decision_id], reason: params[:reason])
            render json: { decision: decision_json(decision), loan_schedule: board_payload(reload: true) }
          rescue LoanSchedules::Decisions::Invalid, ActiveRecord::RecordInvalid => e
            render json: { error: e.message }, status: :unprocessable_content
          rescue ModuleSwitch::Off => e
            render json: { error: e.message, code: "loan_schedules_off" }, status: :unprocessable_content
          end

          private

          def pay_period
            @pay_period ||= PayPeriod.where(company_id: current_company_id).find(params[:pay_period_id])
          end

          def forbid_view_as_write!
            return unless Current.view_as_grant

            render json: {
              error: "Scheduled loan decisions cannot be made while viewing as another user.",
              code: "view_as_forbidden"
            }, status: :forbidden
          end

          def forbid_write_maintenance!
            render_write_maintenance if WriteMaintenance.enabled?
          end

          def board_payload(reload: false)
            @pay_period = nil if reload
            LoanSchedules::RunBoard.new(pay_period).payload.merge(
              can_manage: StaffRolePolicy.allowed?(current_user, :manage_loan_schedule_exceptions, company: current_company)
            )
          end

          def decision_json(decision)
            {
              id: decision.id, pay_period_id: decision.pay_period_id, decision: decision.decision, covers: decision.covers,
              reason: decision.reason, decided_by: decision.decided_by&.name, created_at: decision.created_at.iso8601,
              revoked_at: decision.revoked_at&.iso8601, revoked_by: decision.revoked_by&.name, revoke_reason: decision.revoke_reason
            }
          end
        end
      end
    end
  end
end
