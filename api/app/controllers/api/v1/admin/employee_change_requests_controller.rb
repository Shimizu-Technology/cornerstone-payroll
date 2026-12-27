# frozen_string_literal: true

module Api
  module V1
    module Admin
      class EmployeeChangeRequestsController < BaseController
        SENSITIVE_PAYLOAD_KEYS = %w[ssn ssn_encrypted contractor_ein sensitive_payload_encrypted].freeze

        before_action :require_admin_or_manager!
        before_action :set_change_request, only: [ :show, :approve, :reject ]

        rescue_from EmployeeChangeRequest::Cancelled do |error|
          render json: { error: error.message }, status: :conflict
        end

        rescue_from EmployeeProfileIdentity::LinkCheckUnavailable do |error|
          render json: { error: error.message }, status: :service_unavailable
        end

        def index
          requests = EmployeeChangeRequest.for_company(current_company_id).without_w4
                                          .includes(:employee, :requested_by, :reviewed_by)
                                          .recent_first

          requests = requests.where(status: params[:status]) if params[:status].present?
          render json: { data: requests.map { |request| serialize_change_request(request) } }
        end

        def show
          render json: { data: serialize_change_request(@change_request, include_payloads: true) }
        end

        def approve
          # The decision, its portal notification and this audit record commit
          # together, so an audit failure keeps none of them.
          EmployeeChangeRequest.transaction do
            @change_request.apply!(actor: current_user, review_notes: params[:review_notes], effective_on: params[:effective_on])

            AuditLog.record!(
              user: current_user,
              company_id: current_company_id,
              action: "employee_change_requests#approve",
              record_type: "employee_change_requests",
              record_id: @change_request.id,
              metadata: { employee_id: @change_request.employee_id },
              ip_address: request.remote_ip,
              user_agent: request.user_agent
            )
          end

          result = serialize_change_request(@change_request.reload, include_payloads: true)
          result[:message] = approved_message(@change_request) if people_request?(@change_request)
          render json: { data: result }
        rescue EmployeeChangeRequest::NotYet => e
          render json: { error: EmployeeChangeRequestApprovalCheck.error_message(e, @change_request), code: "not_yet",
                         finish_on: e.finish_on }, status: :unprocessable_entity
        rescue EmployeeChangeRequest::LifecycleChanged => e
          render json: { error: EmployeeChangeRequestApprovalCheck.error_message(e, @change_request), code: "lifecycle_changed" },
            status: :conflict
        rescue EmployeeStatusTransitionService::Forbidden => e
          render json: { error: EmployeeChangeRequestApprovalCheck.error_message(e, @change_request), code: "forbidden" },
            status: :forbidden
        rescue EmployeeStatusTransitionService::Error => e
          code = e.is_a?(EmployeeStatusTransitionService::ApprovedRunBlocked) ? "approved_run_blocked" : "status_change_refused"
          render json: { error: EmployeeChangeRequestApprovalCheck.error_message(e, @change_request), code: code },
            status: :unprocessable_entity
        rescue EmployeeCompensationChangeService::Error => e
          message = people_request?(@change_request) ? EmployeeChangeRequestApprovalCheck.error_message(e, @change_request) : e.message
          code = e.is_a?(EmployeeCompensationChangeService::LockedPeriodError) ? "compensation_locked_period" : "compensation_change_invalid"
          render json: { error: message, code: code, details: { effective_on: [ message ] } }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          message = e.record.errors.full_messages.join(", ")
          if people_request?(@change_request) && !EmployeeChangeRequest.where(id: @change_request.id, status: :pending).exists?
            message = "Nothing was changed. Someone already decided this request. Refresh to see it."
          elsif people_request?(@change_request)
            message = "Nothing was changed. #{message}"
          end
          render json: { error: message }, status: :unprocessable_entity
        end

        def reject
          # The decision, its portal notification and this audit record commit
          # together, so an audit failure keeps none of them.
          EmployeeChangeRequest.transaction do
            @change_request.reject!(actor: current_user, review_notes: params[:review_notes].to_s)

            AuditLog.record!(
              user: current_user,
              company_id: current_company_id,
              action: "employee_change_requests#reject",
              record_type: "employee_change_requests",
              record_id: @change_request.id,
              metadata: { employee_id: @change_request.employee_id },
              ip_address: request.remote_ip,
              user_agent: request.user_agent
            )
          end

          render json: { data: serialize_change_request(@change_request.reload, include_payloads: true) }
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.join(", ") }, status: :unprocessable_entity
        end

        private

        def people_request?(change_request)
          change_request.lifecycle_request? || change_request.raise_request?
        end

        def people_request_kind(change_request)
          return change_request.request_kind if change_request.lifecycle_request?

          "raise" if change_request.raise_request?
        end

        def approved_message(change_request)
          name = change_request.employee.full_name
          if change_request.termination?
            "#{name} is marked as left, with #{EmployeeChangeRequestApprovalCheck.day(change_request.requested_effective_on)} as their last day."
          elsif change_request.rehire?
            "#{name} is back on payroll from #{EmployeeChangeRequestApprovalCheck.day(change_request.requested_effective_on)}."
          else
            "#{name}'s raise is saved."
          end
        end

        def set_change_request
          @change_request = EmployeeChangeRequest.without_w4.find_by(id: params[:id], company_id: current_company_id)
          return if @change_request

          render json: { error: "Change request not found" }, status: :not_found
        end

        def serialize_change_request(change_request, include_payloads: false)
          payload = {
            id: change_request.id,
            status: change_request.status,
            request_kind: change_request.request_kind,
            profile_address: change_request.profile_address?,
            note_visible_to_employee: change_request.requested_by_link_id.present?,
            employee_id: change_request.employee_id,
            employee_name: change_request.employee.full_name,
            requested_by_id: change_request.requested_by_id,
            requested_by_name: change_request.requested_by&.name,
            reviewed_by_id: change_request.reviewed_by_id,
            reviewed_by_name: change_request.reviewed_by&.name,
            request_notes: change_request.request_notes,
            review_notes: change_request.review_notes,
            created_at: change_request.created_at,
            reviewed_at: change_request.reviewed_at,
            requested_effective_on: change_request.requested_effective_on,
            people_request_kind: people_request_kind(change_request),
            finish_on: change_request.finish_on
          }

          if include_payloads
            payload[:can_review] = change_request.pending? &&
              StaffRolePolicy.allowed?(current_user, :manage_client_configuration, company: current_company) &&
              change_request.reviewable_by?(current_user)
            payload[:proposed_compensation_effective_on] = change_request.proposed_compensation_effective_on
            payload[:proposed_changes] = sanitize_payload(change_request.proposed_changes)
            payload[:original_values] = sanitize_payload(change_request.original_values)
            payload[:direct_changes_applied] = sanitize_payload(change_request.direct_changes_applied)
            payload[:approval_warnings] = EmployeeChangeRequestApprovalCheck.new(change_request).warnings
          end

          payload
        end

        def sanitize_payload(value)
          case value
          when Hash
            value.each_with_object({}) do |(key, nested_value), sanitized|
              sanitized[key] = if SENSITIVE_PAYLOAD_KEYS.include?(key.to_s)
                masked_sensitive_value(key, nested_value)
              else
                sanitize_payload(nested_value)
              end
            end
          when Array
            value.map { |nested_value| sanitize_payload(nested_value) }
          else
            value
          end
        end

        def masked_sensitive_value(key, value)
          return value if value.to_s.start_with?("***-**-", "Ending in ")

          digits = value.to_s.gsub(/\D/, "")
          return "[REDACTED]" if digits.blank?
          return "***-**-#{digits.last(4)}" if %w[ssn ssn_encrypted].include?(key.to_s)

          "Ending in #{digits.last(4)}"
        end
      end
    end
  end
end
