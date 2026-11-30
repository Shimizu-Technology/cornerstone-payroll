# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Read-only admin overview of who is online, work in progress, 30-day
      # usage analytics, and deploy readiness. Restricted to super_admin,
      # org_admin, and admin via StaffRolePolicy (:view_system_activity).
      class ActivityController < BaseController
        def show
          response.headers["Cache-Control"] = "no-store"
          payload = ActivityOverview::Builder.new(
            viewer: current_user,
            exclude_self: exclude_self_param
          ).overview

          render json: payload
        end

        # Lightweight script-friendly deploy-readiness verdict endpoint.
        def deploy_readiness
          response.headers["Cache-Control"] = "no-store"
          verdict = ActivityOverview::Builder.new(
            viewer: current_user,
            exclude_self: exclude_self_param
          ).deploy_readiness

          render json: verdict
        end

        private

        def rls_system_reason
          "Read authorized organization or platform activity and deploy readiness"
        end

        def exclude_self_param
          return true unless params.key?(:exclude_self)

          ActiveModel::Type::Boolean.new.cast(params[:exclude_self])
        end
      end
    end
  end
end
