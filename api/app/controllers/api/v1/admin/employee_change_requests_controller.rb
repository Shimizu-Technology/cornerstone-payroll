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
            # A raise, leaving or return is refused when a warning applies now
            # that staff didn't see (seen_warnings: the keys of the ones on their screen).
            seen = people_request?(@change_request) ? Array(params[:seen_warnings]).map(&:to_s) : nil
            @change_request.apply!(actor: current_user, review_notes: params[:review_notes], effective_on: params[:effective_on],
              seen_warnings: seen, raise_plan_revision: params[:raise_plan_revision], raise_job_ids: params[:raise_job_ids])

            AuditLog.record!(
              user: current_user,
              company_id: current_company_id,
              action: "employee_change_requests#approve",
              record_type: "employee_change_requests",
              record_id: @change_request.id,
              # The date a client's raise was put on payroll from, which the
              # client's history shows when staff chose another date.
              metadata: { employee_id: @change_request.employee_id,
                          effective_on: @change_request.applied_compensation_effective_on&.iso8601,
                          wage_rates: applied_raise_jobs(@change_request).presence }.compact,
              ip_address: request.remote_ip,
              user_agent: request.user_agent
            )
          end

          result = serialize_change_request(@change_request.reload, include_payloads: true)
          result[:message] = approved_message(@change_request) if people_request?(@change_request)
          render json: { data: result }
        rescue EmployeeChangeRequest::RaisePlanChanged => e
          render json: { error: "Nothing was changed. #{e.message}", code: "raise_plan_changed", raise_plan: e.plan,
                         approval_warnings: e.warnings, approval_warnings_for: warnings_date(@change_request) }, status: :conflict
        rescue EmployeeChangeRequest::WarningsChanged => e
          render json: { error: "Nothing was changed. #{e.message}", code: "warnings_changed",
                         approval_warnings: e.warnings, approval_warnings_for: warnings_date(@change_request) }, status: :conflict
        rescue EmployeeChangeRequest::NotYet => e
          render json: { error: people_error(e), code: "not_yet", finish_on: e.finish_on }, status: :unprocessable_entity
        rescue EmployeeChangeRequest::NoLongerApplies => e
          code = e.is_a?(EmployeeChangeRequest::LifecycleChanged) ? "lifecycle_changed" : "raise_no_longer_applies"
          render json: { error: people_error(e), code: code }, status: :conflict
        rescue EmployeeStatusTransitionService::Forbidden => e
          render json: { error: people_error(e), code: "forbidden" }, status: :forbidden
        rescue EmployeeStatusTransitionService::Error => e
          code = e.is_a?(EmployeeStatusTransitionService::ApprovedRunBlocked) ? "approved_run_blocked" : "status_change_refused"
          render json: { error: people_error(e), code: code }, status: :unprocessable_entity
        rescue EmployeeCompensationChangeService::Error => e
          message = people_request?(@change_request) ? people_error(e) : e.message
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

        # Plain words for a refusal, using the Raise starts date staff typed.
        def people_error(error)
          EmployeeChangeRequestApprovalCheck.error_message(error, @change_request, effective_on: params[:effective_on])
        end

        # The date the warnings on the review page are for: the Raise starts
        # date staff typed (show and approve take it as effective_on), or the
        # date the client asked for.
        def warnings_date(change_request)
          return change_request.requested_effective_on unless change_request.raise_request?

          EmployeeChangeRequestApprovalCheck.raise_date(change_request, params[:effective_on])
        end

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
            changes = applied_raise_jobs(change_request).map do |job|
              before = ActiveSupport::NumberHelper.number_to_currency(job.fetch("from_cents").to_d / 100)
              after = ActiveSupport::NumberHelper.number_to_currency(job.fetch("to_cents").to_d / 100)
              "#{job.fetch('label')} #{before} → #{after}"
            end
            [ "#{name}'s raise is saved.", ("#{changes.join(', ')}." if changes.any?) ].compact.join(" ")
          end
        end

        def applied_raise_jobs(change_request)
          return [] unless change_request.raise_request? && change_request.approved?

          Array(change_request.direct_changes_applied.to_h["wage_rates"])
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
            payload[:original_values] = sanitize_payload(change_request.visible_original_values)
            payload[:direct_changes_applied] = sanitize_payload(change_request.direct_changes_applied)
            approval = EmployeeChangeRequestApprovalCheck.new(change_request, effective_on: params[:effective_on])
            payload[:approval_warnings] = approval.warnings
            plan = approval.raise_plan
            payload[:raise_plan] = plan.review_payload if plan && (plan.main[:id] || plan.main[:refusal] || plan.jobs.any?)
            payload[:approval_warnings_for] = warnings_date(change_request) if people_request?(change_request)
            payload[:applied_effective_on] = change_request.applied_effective_on if change_request.raise_request?
            jobs = applied_raise_jobs(change_request)
            payload[:applied_raise_jobs] = jobs if jobs.any?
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
