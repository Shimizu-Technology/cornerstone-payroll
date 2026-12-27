# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TimekeepingAssignmentsController < BaseController
        include TimekeepingAssignmentsActions
        include SupportSessionRefusal

        # Making someone a reviewer of a group, or ending it, is their access.
        before_action :refuse_support_session!, only: %i[assign_reviewer revoke_reviewer]

        def assign_reviewer
          skip_default_audit_log!
          reviewer = service.assign_reviewer!(
            company: current_company,
            review_group_id: params[:id],
            user_id: params[:user_id],
            actor: current_user,
            authorize: write_authorizer
          )
          render json: { reviewer: reviewer }, status: :created
        end

        def revoke_reviewer
          skip_default_audit_log!
          reviewer = service.revoke_reviewer!(
            company: current_company,
            review_group_id: params[:id],
            user_id: params[:user_id],
            actor: current_user,
            authorize: write_authorizer
          )
          render json: { reviewer: reviewer }
        end
      end
    end
  end
end
