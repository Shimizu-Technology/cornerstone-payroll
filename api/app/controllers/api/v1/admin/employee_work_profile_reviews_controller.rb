# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Review and confirm many workers' work profiles at once.
      #
      # The list shows each active worker's latest profile and, for anyone
      # whose clocked hours can't be paid yet, a suggestion built from their
      # employee record (WorkProfileReviewRows). A suggestion is never saved by
      # itself. Confirming goes through EmployeeWorkProfileChangeService, row by
      # row, inside one transaction: one failing row saves nothing, and every
      # row's error comes back.
      class EmployeeWorkProfileReviewsController < BaseController
        MAX_ROWS = 200
        ROW_MODES = %w[replace confirm_existing].freeze
        STALE_MESSAGE = "Someone else changed a work profile on this page since you opened it. Nothing was saved. Refresh the page and review again."

        before_action :require_manager_or_admin!, only: :confirm

        def index
          review = WorkProfileReviewRows.for_company(company: current_company,
            employees: reviewable_employees.includes(:department).order(:last_name, :first_name, :id).to_a)
          rows = review.rows.map { |row| serialize_row(row) }

          render json: {
            data: {
              rows: rows,
              counts: rows.group_by { |row| row[:status] }.transform_values(&:size),
              can_confirm: confirm_allowed?,
              max_rows: MAX_ROWS,
              open_period_start: review.open_period_start&.iso8601,
              coverage_start: review.coverage_start.iso8601,
              go_live_effective_on: review.go_live_effective_on&.iso8601
            }
          }
        end

        def confirm
          rows = confirm_rows
          return if performed?

          confirmed = []
          row_errors = []
          stale = false
          ApplicationRecord.transaction do
            # The payroll commit lock order first (organization, then
            # company), so the usage read below can't race a commit; then
            # every worker in id order, then the user's access (Employee
            # before User), so two batches can't deadlock.
            EmployeeWorkProfileConfirmation.lock_against_payroll_commit!(current_company)
            employees = reviewable_employees.where(id: rows.filter_map { |row| row[:employee_id].to_i if valid_id?(row[:employee_id]) }.uniq)
              .order(:id).lock.to_a.index_by(&:id)
            revalidate_current_company_write_access!(company: current_company, capability: :manage_client_configuration)
            # Read once for every locked worker. Confirming a profile changes
            # neither committed payroll nor approved time, so it stays current.
            @usage = WorkProfileUsage.new(company: current_company, employee_ids: employees.keys) if rows.any? { |row| row[:mode] == "confirm_existing" }

            rows.sort_by { |row| row[:employee_id].to_i }.each do |row|
              profile, stale_row = confirm_row(row, employees, row_errors)
              stale ||= stale_row
              confirmed << [ row, profile ] if profile
            end
            raise ActiveRecord::Rollback if row_errors.any?

            confirmed.each { |row, profile| record_audit!(row, profile, rows.size) }
          end

          if stale
            render json: { error: STALE_MESSAGE, code: "stale_work_profile", row_errors: sorted(row_errors) }, status: :conflict
          elsif row_errors.any?
            render json: { error: "Nothing was saved. Fix the rows below and confirm again.", row_errors: sorted(row_errors) },
              status: :unprocessable_entity
          else
            render json: {
              data: {
                confirmed: confirmed.map { |_row, profile| { employee_id: profile.employee_id, profile: serialize_profile(profile) } }
              }
            }
          end
        end

        private

        # Active workers, without anyone still only a W-9 intake.
        def reviewable_employees
          Employee.where(company_id: current_company_id).active.not_w9_intake
        end

        # The same access the confirm request will be checked against,
        # including a practice company's own limits.
        def confirm_allowed?
          company = current_company
          return false unless company && current_user&.payroll_access_allowed?
          return false unless StaffRolePolicy.allowed?(current_user, :manage_client_configuration, company: company)
          if company.test_workspace? && !TestWorkspaceAccessPolicy.allowed?(
            user: current_user, company: company, request_method: "POST", capability: :manage_client_configuration,
            controller_path: controller_path, action_name: "confirm"
          )
            return false
          end
          return true unless company.contained?
          return false if company.test_workspace? && company.migration_rehearsal_status != "ready"

          !TestWorkspaceSafetyPolicy.blocked?(controller_path: controller_path, action_name: "confirm", request_method: "POST",
            demo: company.demo?, legacy_demo: company.legacy_demo?)
        end

        def confirm_rows
          raw = params[:rows]
          unless raw.is_a?(Array) && raw.any?
            return render json: { error: "Choose at least one worker to confirm." }, status: :unprocessable_entity
          end
          if raw.size > MAX_ROWS
            return render json: { error: "Confirm at most #{MAX_ROWS} workers at a time." }, status: :unprocessable_entity
          end

          rows = raw.map do |entry|
            entry = ActionController::Parameters.new({}) unless entry.is_a?(ActionController::Parameters)
            fields = entry[:work_profile]
            expected = entry.key?(:expected_current_profile_id) ? entry[:expected_current_profile_id] : EmployeeWorkProfileChangeService::UNCHECKED
            mode = entry[:mode].presence || "replace"
            permitted = mode == "confirm_existing" ? EmployeeWorkProfileConfirmation::PERMITTED_ATTRIBUTES : EmployeeWorkProfileChangeService::PERMITTED_ATTRIBUTES
            {
              employee_id: entry[:employee_id].to_s,
              mode: mode,
              profile_id: entry[:profile_id],
              expected_latest_profile_id: expected,
              expected_valid: expected_id_valid?(expected),
              attributes: fields.is_a?(ActionController::Parameters) ? fields.permit(*permitted).to_h : nil
            }
          end
          @duplicate_employee_ids = rows.map { |row| row[:employee_id] }.tally.select { |id, count| count > 1 && valid_id?(id) }.keys
          rows
        end

        def valid_id?(value)
          value.match?(/\A[1-9]\d*\z/)
        end

        # The page sends the worker's current profile id, or null when they
        # have none. Anything else (a list, an object, text) is a bad row.
        def expected_id_valid?(value)
          value.equal?(EmployeeWorkProfileChangeService::UNCHECKED) || value.nil? ||
            (value.is_a?(Integer) && value.positive?) || (value.is_a?(String) && valid_id?(value))
        end

        # Returns [profile, stale]. A failed row adds its error. Each row runs
        # in a savepoint so a database error in one row still lets the rest
        # be checked; the outer transaction rolls everything back.
        def confirm_row(row, employees, row_errors)
          employee_id = row[:employee_id]
          add_error = ->(message, details = nil) { row_errors << { employee_id: employee_id.to_i, error: message, details: details }.compact }

          unless valid_id?(employee_id)
            add_error.call("This row does not name a worker.")
            return [ nil, false ]
          end
          if @duplicate_employee_ids.include?(employee_id)
            add_error.call("This worker is listed more than once.")
            return [ nil, false ]
          end
          employee = employees[employee_id.to_i]
          unless employee
            add_error.call("This worker could not be found, or is no longer active.")
            return [ nil, false ]
          end
          if row[:attributes].blank?
            add_error.call("Work profile details are required.")
            return [ nil, false ]
          end
          unless row[:expected_valid]
            add_error.call("This row's current profile is not valid. Refresh the page and try again.")
            return [ nil, false ]
          end
          unless ROW_MODES.include?(row[:mode])
            add_error.call("This row's action is not valid. Refresh the page and try again.")
            return [ nil, false ]
          end

          profile = ApplicationRecord.transaction(requires_new: true) do
            if row[:mode] == "confirm_existing"
              result = EmployeeWorkProfileConfirmation.call!(
                employee: employee, actor: current_user, profile_id: row[:profile_id], attributes: row[:attributes],
                expected_latest_profile_id: row[:expected_latest_profile_id], usage: @usage
              )
              # Merged over the row's audit metadata: what actually changed,
              # as the single endpoint records it, not the submitted keys.
              row[:changes] = { changed_fields: result.changed_fields, before: result.before, after: result.after,
                notes_changed: result.notes_changed }
              result.profile
            else
              EmployeeWorkProfileChangeService.call!(
                employee: employee, actor: current_user, attributes: row[:attributes],
                expected_latest_profile_id: row[:expected_latest_profile_id]
              )
            end
          end
          [ profile, false ]
        rescue EmployeeWorkProfileChangeService::StaleProfile => e
          add_error.call(e.message)
          [ nil, true ]
        rescue EmployeeWorkProfileChangeService::Error => e
          add_error.call(e.message)
          [ nil, false ]
        rescue ActiveRecord::RecordInvalid => e
          add_error.call(e.record.errors.full_messages.to_sentence.presence || "Validation failed", e.record.errors.messages)
          [ nil, false ]
        rescue ActiveRecord::StatementInvalid => e
          Rails.logger.warn("[WorkProfileReview] Row failed for employee #{employee_id}: #{e.class}")
          add_error.call("This profile could not be saved. Check the details and try again.")
          [ nil, false ]
        end

        def sorted(row_errors)
          row_errors.sort_by { |error| error[:employee_id].to_i }
        end

        # Each confirmed profile gets the same audit entry the single-profile
        # endpoint writes, marked as part of a bulk confirmation. Writing it
        # also stops the generic request audit from logging the batch again.
        def record_audit!(row, profile, row_count)
          confirm_existing = row[:mode] == "confirm_existing"
          decision = if confirm_existing
            { confirmed_in_place: true, effective_on: profile.effective_on.iso8601 }.merge(row[:changes])
          elsif profile.mixed_rate_pay_basis || row[:attributes].key?("mixed_rate_pay_basis")
            { mixed_rate_pay_basis: profile.mixed_rate_pay_basis }
          else
            {}
          end
          AuditLog.record!(
            user: current_user,
            company_id: current_company_id,
            action: confirm_existing ? "employee_work_profiles#confirm" : "employee_work_profiles#create",
            record_type: "employee_work_profiles",
            record_id: profile.id,
            subject_name: profile.employee.full_name,
            metadata: {
              http_method: request.request_method,
              path: request.path,
              employee_id: profile.employee_id,
              changed_fields: row[:attributes].keys.map { |key| "work_profile.#{key}" }.sort,
              bulk_confirmation: true,
              bulk_row_count: row_count,
              response_status: 200
            }.merge(decision),
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            request_id: request.request_id
          )
        end

        def serialize_row(row)
          employee = row[:employee]
          {
            employee_id: employee.id,
            name: employee.display_name,
            job_title: employee.job_title,
            department_name: employee.department&.name,
            employment_type: employee.employment_type,
            salary_type: employee.salary? ? employee.salary_type : nil,
            pay_rate: employee.pay_rate,
            multiple_hourly_rates: row[:multiple_hourly_rates],
            pay_frequency: employee.pay_frequency,
            hire_date: employee.hire_date,
            status: row[:status],
            status_reason: row[:status_reason],
            fixable: row[:fixable],
            mode: row[:mode],
            profile_id: row[:profile_id],
            current_profile: row[:latest] && serialize_profile(row[:latest]),
            earliest_effective_on: row[:earliest_effective_on]&.iso8601,
            suggested_effective_on: row[:suggested_effective_on]&.iso8601,
            suggestion: row[:suggestion]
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
