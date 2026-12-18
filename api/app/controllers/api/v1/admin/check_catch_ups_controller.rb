# frozen_string_literal: true

module Api
  module V1
    module Admin
      class CheckCatchUpsController < BaseController
        rescue_from CheckCatchUps::Workflow::Error, ActiveRecord::RecordInvalid,
          PayrollLiabilityCheckAllocationService::Error, ActionController::ParameterMissing do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end
        rescue_from CheckCatchUps::Workflow::Stale do |error|
          render json: { error: error.message }, status: :conflict
        end

        def preview
          render json: workflow.preview!(cutoff: params.require(:cutoff)), status: :created
        end

        def save_preview
          choices = params.expect(selections: [ [ :id, :assumed_date, :approve_1099, :separate_instrument, :separate_reason, :pay_period_id ] ])
          render json: workflow.save!(preview_id: params.require(:preview_id), selections: choices), status: :created
        end

        def execute
          records = workflow.execute!(preview_id: params.require(:preview_id), confirmed_by: params.require(:confirmed_by), note: params.require(:note))
          render json: { records: }, status: :created
        end

        def reverse
          render json: workflow.reverse!(id: params[:id], reason: params.require(:reason))
        end

        private

        def workflow
          skip_default_audit_log!
          CheckCatchUps::Workflow.new(company: current_company, actor: current_user)
        end
      end
    end
  end
end
