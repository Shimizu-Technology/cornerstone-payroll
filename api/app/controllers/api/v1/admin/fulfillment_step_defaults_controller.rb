# frozen_string_literal: true

module Api
  module V1
    module Admin
      # The selected company's defaults for the four post-commit fulfillment
      # steps: the effective setting and its source (company, organization or
      # platform), plus the staff who may be a step's default assignee.
      # Changes need payroll.firm_ops on and apply to future pay runs only.
      class FulfillmentStepDefaultsController < BaseController
        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
        before_action :forbid_view_as_write!, only: %i[update]
        before_action :forbid_write_maintenance!, only: %i[update]

        # GET /api/v1/admin/fulfillment_step_defaults
        def show
          skip_default_audit_log!
          render json: FulfillmentSteps::DefaultsService.status_for(current_company)
        end

        # PUT /api/v1/admin/fulfillment_step_defaults
        def update
          skip_default_audit_log!
          unless params.key?(:steps)
            return render json: { error: "Send the fulfillment step defaults as a list" }, status: :unprocessable_content
          end

          FulfillmentSteps::DefaultsService.update!(current_company, actor: current_user, steps: params[:steps])
          render json: FulfillmentSteps::DefaultsService.status_for(current_company.reload)
        rescue FulfillmentSteps::DefaultsService::Forbidden => error
          render json: { error: error.message }, status: :forbidden
        rescue FulfillmentSteps::DefaultsService::Off => error
          render json: { error: error.message, code: "firm_ops_off" }, status: :unprocessable_content
        rescue FulfillmentSteps::DefaultsService::Invalid, ActiveRecord::RecordInvalid => error
          render json: { error: error.message }, status: :unprocessable_content
        rescue ModuleSwitch::OrganizationChanged
          render json: { error: "This client moved to another organization. Reload and try again." }, status: :conflict
        end

        private

        def forbid_view_as_write!
          return unless Current.view_as_grant

          render json: {
            error: "Fulfillment step defaults cannot be changed while viewing as another user.",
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
