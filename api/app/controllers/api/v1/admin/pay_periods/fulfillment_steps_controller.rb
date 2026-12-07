# frozen_string_literal: true

module Api
  module V1
    module Admin
      module PayPeriods
        # Starts the post-commit fulfillment steps on a recently committed pay
        # run (for example one committed before payroll.firm_ops was on).
        # Repeating the request adds nothing and changes no existing step.
        class FulfillmentStepsController < BaseController
          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          before_action :forbid_view_as_write!
          before_action :forbid_write_maintenance!

          # POST /api/v1/admin/pay_periods/:pay_period_id/fulfillment_steps/initialize
          def create
            skip_default_audit_log!
            result = FulfillmentSteps::Initializer.call(pay_period: pay_period, actor: current_user)
            render json: {
              created_step_keys: result.fetch(:created_step_keys),
              steps: result.fetch(:steps).map { |step| FulfillmentSteps::Initializer.present(step, company: current_company) }
            }
          rescue FulfillmentSteps::Initializer::Forbidden => error
            render json: { error: error.message }, status: :forbidden
          rescue FulfillmentSteps::Initializer::Off => error
            render json: { error: error.message, code: "firm_ops_off" }, status: :unprocessable_content
          rescue FulfillmentSteps::Initializer::Invalid => error
            render json: { error: error.message }, status: :unprocessable_content
          rescue ModuleSwitch::OrganizationChanged
            render json: { error: "This client moved to another organization. Reload and try again." }, status: :conflict
          end

          private

          def pay_period
            @pay_period ||= PayPeriod.where(company_id: current_company_id).find(params[:pay_period_id])
          end

          def forbid_view_as_write!
            return unless Current.view_as_grant

            render json: {
              error: "Fulfillment steps cannot be changed while viewing as another user.",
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
