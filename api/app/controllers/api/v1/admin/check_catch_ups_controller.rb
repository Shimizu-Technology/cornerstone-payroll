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
        # A client transfer between the organization read and the lock raises
        # CheckWriteLock::OrganizationChanged after rollback; ApplicationController
        # answers with the refresh-and-retry conflict. Other lock errors are bugs.

        # GET /api/v1/admin/check_catch_ups
        # Every catch-up for the company, newest first, reversed ones included,
        # so the history keeps a reversal after a reload.
        def index
          records = CheckCatchUp.where(company: current_company).includes(:non_employee_check).order(id: :desc)
          render json: { check_catch_ups: records.map { |record| history_payload(record) } }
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
          # Same default date as the history, so the receipt shown right after
          # saving reads the same as it does after a reload.
          render json: { records: records.map { |record| record.as_json.merge("default_date" => default_date(record.non_employee_check)) } },
            status: :created
        end

        def reverse
          render json: workflow.reverse!(id: params[:id], reason: params.require(:reason))
        end

        private

        def history_payload(record)
          check = record.non_employee_check
          record.as_json(only: %i[id non_employee_check_id confirmed_by note assumed_date original_date created_at reversed_at reversal_reason])
            .merge("payment" => { "check_number" => check.check_number, "payable_to" => check.payable_to, "amount" => check.amount },
              # The date the catch-up offered by default (Selection#row): a
              # recorded date still equal to it may never have been checked.
              "default_date" => default_date(check))
        end

        def default_date(check)
          PayrollBusinessClock.date_for(check.created_at).iso8601
        end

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
