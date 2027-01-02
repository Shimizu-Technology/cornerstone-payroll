# frozen_string_literal: true

module Api
  module V1
    module Admin
      class RecordActivitiesController < BaseController
        # Company history remains readable while a copy is preparing or needs repair.
        skip_before_action :enforce_contained_company_safety!, if: -> { params[:record_type] == "companies" }

        DEFAULT_PER_PAGE = 25
        MAX_PER_PAGE = 100
        LIMITED_TECHNICAL_FIELDS = %i[actor_email ip_address request_id user_agent changes written_from].freeze

        def index
          query = RecordActivityQuery.new(
            record_type: params[:record_type],
            record_id: params[:record_id],
            company_id: current_company_id,
            include_hidden_details: ActiveModel::Type::Boolean.new.cast(params[:include_hidden_details]) == true
          )
          scope = query.call
          page = [ params.fetch(:page, 1).to_i, 1 ].max
          per_page = params.fetch(:per_page, DEFAULT_PER_PAGE).to_i.clamp(1, MAX_PER_PAGE)
          total = scope.count
          logs = scope
                       .newest_first
                       .includes(:user, :real_user, :company, :organization)
                       .offset((page - 1) * per_page)
                       .limit(per_page)
                       .to_a
          pay_period_subjects = AuditLogPresenter.preload_pay_period_subjects(logs)
          employee_names = AuditLogPresenter.preload_employee_names(logs)
          change_names = view_audit_history? ? AuditChangeList.preload_names(logs) : {}

          render json: {
            creator: RecordCreator.call(query.record),
            data: logs.map { |log| record_activity_json(log, pay_period_subjects, employee_names, change_names, run_context_id: query.record.id) },
            meta: {
              current_page: page,
              per_page: per_page,
              total_count: total,
              total_pages: (total.to_f / per_page).ceil,
              # The toggle sits above the first page; later pages skip the count.
              hidden_detail_count: (query.hidden_detail_count if page == 1)
            }.compact
          }
        rescue RecordActivityQuery::RecordNotFoundError
          render json: { error: "Record not found" }, status: :not_found
        end

        private

        def record_activity_json(log, pay_period_subjects, employee_names, change_names, run_context_id:)
          run_context_id = nil unless params[:record_type] == "pay_periods"
          payload = AuditLogSerializer.call(log, pay_period_subjects: pay_period_subjects, run_context_id: run_context_id,
            employee_names: employee_names, staff_organization_id: (current_user.organization_id if view_audit_history?), change_names: change_names)
          return payload if view_audit_history?

          metadata = payload.fetch(:metadata, {}) || {}
          payload.except(*LIMITED_TECHNICAL_FIELDS).merge(
            metadata: metadata.except("http_method", "path", :http_method, :path)
          )
        end

        def view_audit_history? = StaffRolePolicy.allowed?(current_user, :view_audit_history)
      end
    end
  end
end
