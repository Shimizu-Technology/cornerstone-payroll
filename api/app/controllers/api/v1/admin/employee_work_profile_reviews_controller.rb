# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Review and confirm many workers' work profiles at once.
      #
      # The list shows each active worker's current profile and, for anyone
      # without a confirmed one, a suggestion built from their employee record.
      # A suggestion is never saved by itself. Confirming goes through
      # EmployeeWorkProfileChangeService, row by row, inside one transaction:
      # one failing row saves nothing, and every row's error comes back.
      class EmployeeWorkProfileReviewsController < BaseController
        MAX_ROWS = 200
        STANDARD_SCHEDULE = {
          "sunday" => 0, "monday" => 8, "tuesday" => 8, "wednesday" => 8,
          "thursday" => 8, "friday" => 8, "saturday" => 0
        }.freeze

        before_action :require_manager_or_admin!, only: :confirm

        def index
          employees = Employee.where(company_id: current_company_id).active
            .includes(:department)
            .order(:last_name, :first_name, :id)
            .to_a
          profiles = EmployeeWorkProfile.where(employee_id: employees.map(&:id), ends_on: nil)
            .includes(:confirmed_by)
            .index_by(&:employee_id)
          rows = employees.map { |employee| serialize_row(employee, profiles[employee.id]) }

          render json: {
            data: {
              rows: rows,
              counts: rows.group_by { |row| row[:status] }.transform_values(&:size),
              can_confirm: StaffRolePolicy.allowed?(current_user, :manage_client_configuration, company: current_company)
            }
          }
        end

        def confirm
          rows = confirm_rows
          return if performed?

          confirmed = []
          row_errors = []
          ApplicationRecord.transaction do
            rows.sort_by { |row| row[:employee_id] }.each do |row|
              profile = confirm_row(row, row_errors)
              confirmed << [ row, profile ] if profile
            end
            raise ActiveRecord::Rollback if row_errors.any?

            confirmed.each { |row, profile| record_audit!(row, profile) }
          end

          if row_errors.any?
            render json: {
              error: "Nothing was saved. Fix the rows below and confirm again.",
              row_errors: row_errors.sort_by { |error| error[:employee_id].to_i }
            }, status: :unprocessable_entity
          else
            render json: {
              data: {
                confirmed: confirmed.map { |row, profile| { employee_id: profile.employee_id, profile: serialize_profile(profile) } }
              }
            }
          end
        end

        private

        def confirm_rows
          raw = params[:rows]
          unless raw.is_a?(Array) && raw.any?
            return render json: { error: "Choose at least one worker to confirm." }, status: :unprocessable_entity
          end
          if raw.size > MAX_ROWS
            return render json: { error: "Confirm at most #{MAX_ROWS} workers at a time." }, status: :unprocessable_entity
          end

          raw.map do |entry|
            entry = entry.is_a?(ActionController::Parameters) ? entry : ActionController::Parameters.new({})
            fields = entry[:work_profile]
            {
              employee_id: entry[:employee_id].to_s,
              attributes: fields.is_a?(ActionController::Parameters) ? fields.permit(*EmployeeWorkProfileChangeService::PERMITTED_ATTRIBUTES).to_h : nil
            }
          end
        end

        # Returns the saved profile, or nil after adding the row's error. Each
        # row runs in a savepoint so a database error in one row still lets
        # the rest be checked; the outer transaction rolls everything back.
        def confirm_row(row, row_errors)
          employee_id = row[:employee_id]
          add_error = ->(message, details = nil) { row_errors << { employee_id: employee_id.to_i, error: message, details: details }.compact }

          unless employee_id.match?(/\A[1-9]\d*\z/)
            add_error.call("This worker could not be found.")
            return nil
          end
          if duplicate_employee_ids.include?(employee_id)
            add_error.call("This worker is listed more than once.")
            return nil
          end
          employee = Employee.where(company_id: current_company_id).active.find_by(id: employee_id)
          unless employee
            add_error.call("This worker could not be found, or is no longer active.")
            return nil
          end
          if row[:attributes].blank?
            add_error.call("Work profile details are required.")
            return nil
          end

          ApplicationRecord.transaction(requires_new: true) do
            EmployeeWorkProfileChangeService.call!(employee: employee, actor: current_user, attributes: row[:attributes])
          end
        rescue EmployeeWorkProfileChangeService::Error => e
          add_error.call(e.message)
          nil
        rescue ActiveRecord::RecordInvalid => e
          add_error.call(e.record.errors.full_messages.to_sentence.presence || "Validation failed", e.record.errors.messages)
          nil
        rescue ActiveRecord::StatementInvalid => e
          Rails.logger.warn("[WorkProfileReview] Row failed for employee #{employee_id}: #{e.class}")
          add_error.call("This profile could not be saved. Check the details and try again.")
          nil
        end

        def duplicate_employee_ids
          @duplicate_employee_ids ||= Array(params[:rows]).filter_map { |entry| entry[:employee_id].to_s if entry.respond_to?(:[]) }
            .tally.select { |_id, count| count > 1 }.keys
        end

        # Each confirmed profile gets the same audit entry the single-profile
        # endpoint writes, marked as part of a bulk confirmation. Writing it
        # also stops the generic request audit from logging the batch again.
        def record_audit!(row, profile)
          AuditLog.record!(
            actor: current_audit_actor,
            company_id: current_company_id,
            action: "employee_work_profiles#create",
            record_type: "employee_work_profiles",
            record_id: profile.id,
            subject_name: profile.employee.full_name,
            metadata: {
              http_method: request.request_method,
              path: request.path,
              employee_id: profile.employee_id,
              changed_fields: row[:attributes].keys.map { |key| "work_profile.#{key}" }.sort,
              bulk_confirmation: true,
              bulk_row_count: params[:rows].size,
              response_status: 200
            },
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            request_id: request.request_id
          )
        end

        def serialize_row(employee, profile)
          status, status_reason = row_status(employee, profile)
          {
            employee_id: employee.id,
            name: employee.display_name,
            job_title: employee.job_title,
            department_name: employee.department&.name,
            employment_type: employee.employment_type,
            salary_type: employee.salary? ? employee.salary_type : nil,
            pay_rate: employee.pay_rate,
            pay_frequency: employee.pay_frequency,
            hire_date: employee.hire_date,
            status: status,
            status_reason: status_reason,
            current_profile: profile && serialize_profile(profile),
            earliest_effective_on: earliest_effective_on(employee, profile),
            suggestion: status == "confirmed" ? nil : suggestion_for(employee, profile)
          }
        end

        # Confirmed means what the hours worksheet needs: a confirmed profile
        # with a reviewed overtime status for the worker's current pay type.
        def row_status(employee, profile)
          return [ "suggested", "No work profile yet. The suggestion below comes from the employee record." ] unless profile
          unless profile.confirmed?
            return [ "needs_confirmation", "This profile was set up but never confirmed." ]
          end
          if profile.pay_basis != employee.employment_type
            return [ "needs_confirmation", "The employee record now says #{employee.employment_type}, but this profile says #{profile.pay_basis}." ]
          end
          if profile.overtime_status == "needs_review"
            return [ "needs_confirmation", "Overtime status still needs review." ]
          end

          [ "confirmed", nil ]
        end

        def earliest_effective_on(employee, profile)
          return (profile.effective_on + 1.day).iso8601 if profile

          (employee.hire_date || PayrollBusinessClock.today).iso8601
        end

        # A starting point for the reviewer, never saved on its own. It keeps
        # anything a current profile already records and fills the rest from
        # the employee's pay type. An overtime exemption is never guessed.
        def suggestion_for(employee, profile)
          pay_basis = employee.employment_type
          same_basis = profile && profile.pay_basis == pay_basis
          salary = pay_basis == "salary"
          overtime_status = if same_basis
            profile.overtime_status
          else
            salary ? "needs_review" : "nonexempt"
          end
          {
            effective_on: earliest_effective_on(employee, profile),
            pay_basis: pay_basis,
            overtime_status: overtime_status,
            exemption_category: (profile.exemption_category if same_basis),
            exemption_reason: (profile.exemption_reason if same_basis),
            standard_weekly_hours: same_basis ? profile.standard_weekly_hours : (salary ? 40 : nil),
            salary_covers_weekly_hours: (same_basis && profile.salary_covers_weekly_hours) || (salary ? 40 : nil),
            salary_coverage_reason: (profile.salary_coverage_reason if same_basis),
            daily_schedule: same_basis ? profile.daily_schedule.to_h : (salary ? STANDARD_SCHEDULE : {}),
            timekeeping_mode: same_basis ? profile.timekeeping_mode : (salary ? "schedule_with_exceptions" : "manual"),
            source: "operator_confirmed"
          }
        end

        def serialize_profile(profile)
          payload = profile.as_json(except: :notes)
          payload["notes"] = profile.notes if StaffRolePolicy.can_view_restricted_lifecycle_notes?(current_user)
          payload.merge("confirmed_by_name" => profile.confirmed_by&.name)
        end
      end
    end
  end
end
