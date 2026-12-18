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
        # A client transfer committed between the organization read and the
        # lock. The transaction rolled back before any write; ask the caller to
        # refresh the client and retry. A lock-order bug is not recoverable.
        rescue_from CheckWriteLock::Error do |error|
          raise error if error.is_a?(CheckWriteLock::OutOfOrder)

          render json: { error: error.message, code: "organization_changed" }, status: :conflict
        end

        def preview
          render json: workflow.preview!(cutoff: params.require(:cutoff)), status: :created
        end

        def save_preview
          validate_raw_selections!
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

        SCALAR_FIELDS = %w[id assumed_date approve_1099 separate_instrument separate_reason pay_period_id].freeze

        # Strong parameters silently drop non-object entries and non-scalar
        # values, which would save a check with its default date instead of
        # the one submitted. Reject those shapes up front; an omitted or null
        # assumed_date still means "use the proposed date".
        def validate_raw_selections!
          raw = params[:selections]
          return unless raw.is_a?(Array)

          raw.each do |choice|
            raise CheckCatchUps::Workflow::Error, "Each selection must be an object" unless choice.is_a?(ActionController::Parameters)

            SCALAR_FIELDS.each do |field|
              value = choice[field]
              next if value.nil? || [ String, Integer, TrueClass, FalseClass ].any? { |type| value.is_a?(type) }

              raise CheckCatchUps::Workflow::Error, "Choose a valid #{field.humanize(capitalize: false)}"
            end
          end
        end

        def workflow
          skip_default_audit_log!
          CheckCatchUps::Workflow.new(company: current_company, actor: current_user)
        end
      end
    end
  end
end
