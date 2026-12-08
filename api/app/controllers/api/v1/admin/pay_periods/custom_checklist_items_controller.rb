# frozen_string_literal: true

module Api
  module V1
    module Admin
      module PayPeriods
        # A committed pay run's custom close-out checklist items, completed
        # and reopened by payroll operators.
        class CustomChecklistItemsController < BaseController
          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          before_action :forbid_view_as_write!, only: %i[update]
          before_action :forbid_write_maintenance!, only: %i[update]

          # GET /api/v1/admin/pay_periods/:pay_period_id/custom_checklist_items
          def index
            skip_default_audit_log!
            render json: CloseoutChecklists::RunItemService.list(pay_period)
          end

          # PATCH /api/v1/admin/pay_periods/:pay_period_id/custom_checklist_items/:id
          def update
            skip_default_audit_log!
            item = CloseoutChecklists::RunItemService.update!(
              pay_period: pay_period,
              item_id: params[:id],
              actor: current_user,
              status: params[:status].to_s,
              proof_notes: params.key?(:proof_notes) ? params[:proof_notes] : :unchanged
            )
            render json: { item: CloseoutChecklists::RunItemService.present(item, item.pay_period) }
          rescue CloseoutChecklists::RunItemService::Forbidden => error
            render json: { error: error.message }, status: :forbidden
          rescue CloseoutChecklists::RunItemService::Invalid, ActiveRecord::RecordInvalid => error
            render json: { error: error.message }, status: :unprocessable_content
          end

          private

          def pay_period
            @pay_period ||= PayPeriod.where(company_id: current_company_id).find(params[:pay_period_id])
          end

          def forbid_view_as_write!
            return unless Current.view_as_grant

            render json: {
              error: "Checklist items cannot be changed while viewing as another user.",
              code: "view_as_forbidden"
            }, status: :forbidden
          end

          def forbid_write_maintenance!
            render_write_maintenance if WriteMaintenance.enabled?
          end
        end
      end
    end
  end
end
