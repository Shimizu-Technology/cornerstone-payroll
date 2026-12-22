# frozen_string_literal: true

module Api
  module V1
    module Admin
      class AirePayrollCockpitsController < BaseController
        include PeriodOwnershipFenceRefusals
        include LockContentionResponses
        include ConnectedPayrollControl
        before_action :require_connected_payroll!
        before_action :set_pay_period_and_source
        before_action :disable_http_caching
        before_action :require_payment_evidence_access!, only: %i[payment_evidence create_payment_attestation retract_payment_attestation resolve_payment_attestation retry_payment_resolution]
        before_action :require_manual_reconciliation_access!, only: %i[create_manual_allocation retry_manual_allocation]

        def show
          presenter = cockpit_presenter
          period_payload = cockpit_client.payroll_cockpit_period(
            external_pay_period_id: external_pay_period_id
          )
          employees_payload = cockpit_client.payroll_cockpit_employees(
            page: bounded_page(:employee_page),
            per_page: bounded_per_page(:employee_per_page, maximum: 100),
            active: params[:active]
          )

          render json: {
            aire_payroll_cockpit: presenter.overview(
              period_payload: period_payload,
              employees_payload: employees_payload,
              command_access: command_access_payload,
              routing_options: routing_options_payload
            )
          }
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def payment_evidence
          review = payment_evidence_service.review
          review[:payment_attestations] = review[:payment_attestations].map do |hold|
            hold.merge("payment_options" => payment_resolution_service.payment_options(hold.fetch("source_user_uuid")))
          end
          render json: review.merge(
            resolution_access: @source.supports?(:payment_attestation_resolution_v1) && manual_reconciliation_allowed?,
            payment_resolutions: payment_resolution_service.history
          )
        rescue TimeTracking::Client::Error => e
          render json: { candidates: [], payment_attestations: [], resolution_access: false,
            payment_resolutions: payment_resolution_service.history, source_available: false, source_error: e.message }
        end

        def create_payment_attestation
          permitted = params.permit(:source_time_entry_id, :source_user_uuid, :command_id, :expected_version, :reason)
          result = payment_evidence_service.create!(**permitted.to_h.symbolize_keys)
          audit_payment_evidence!("payment_hold_recorded", permitted[:source_time_entry_id], permitted, result)
          render json: result, status: :created
        rescue ArgumentError, ActionController::ParameterMissing => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def retract_payment_attestation
          permitted = params.permit(:source_user_uuid, :command_id, :expected_version, :reason)
          result = payment_evidence_service.retract!(attestation_id: params[:payment_attestation_id], **permitted.to_h.symbolize_keys)
          audit_payment_evidence!("payment_hold_retracted", params[:payment_attestation_id], permitted, result)
          render json: result
        rescue ArgumentError, ActionController::ParameterMissing => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def resolve_payment_attestation
          permitted = params.permit(:source_user_uuid, :payroll_item_id, :expected_version, :reason)
          allocation = payment_resolution_service.create!(attestation_id: params[:payment_attestation_id], **permitted.to_h.symbolize_keys)
          record_command_audit!(action: "aire_payroll_cockpit#payment_report_match_saved",
            record_type: "TimeTrackingManualAllocation", record_id: allocation.id,
            command_id: allocation.payment_resolution_intent.fetch("command_id"), reason: allocation.reconciliation_note, result: {})
          render json: { payment_resolution: payment_resolution_service.present(allocation) }, status: :created
        rescue TimeTracking::PaymentAttestationResolutionService::Error, ArgumentError, ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def retry_payment_resolution
          return render json: { error: "Not found" }, status: :not_found unless @source

          allocation = TimeTrackingManualAllocation.resolution_history_for_period(@pay_period).find_by!(id: params[:manual_allocation_id],
            company_id: @pay_period.company_id, time_tracking_source_id: @source.id)
          payment_resolution_service.sync!(allocation)
          render json: { payment_resolution: payment_resolution_service.present(allocation.reload) }
        rescue TimeTracking::PaymentAttestationResolutionService::Error, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Not found" }, status: :not_found
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def manual_review
          require_aire_source!
          payload = cockpit_client(with_delegation: true).payroll_cockpit_manual_review(
            start_date: @pay_period.start_date.iso8601,
            end_date: @pay_period.end_date.iso8601,
            external_pay_period_id: @pay_period.id
          )
          receipts = TimeTracking::ManualAllocationReceiptPresenter.new(source: @source, payload: payload)
          render json: cockpit_presenter.manual_review(payload).merge(
            "source_available" => true,
            "command_access" => command_access_payload,
            "cornerstone_manual_allocations" => @pay_period.time_tracking_manual_allocations
              .includes(:employee, payroll_item: :check_events)
              .order(:id)
              .map { |allocation| manual_allocation_json(allocation, payment_evidence: receipts.call(allocation)) },
            "historical_classification_reviews" => @pay_period.time_tracking_classification_reconciliations
              .includes(:employee)
              .order(:id)
              .map { |review| historical_classification_json(review) }
          )
        rescue TimeTracking::Client::Error => e
          if @source&.active? && @source.company_id == @pay_period.company_id &&
             StaffRolePolicy.historical_reconciliation_allowed?(current_user, @pay_period.company) &&
             (e.response_status.nil? || e.response_status >= 500)
            render_saved_manual_review(e)
          elsif detached_source? && @source.company_id == @pay_period.company_id &&
             StaffRolePolicy.historical_reconciliation_allowed?(current_user, @pay_period.company)
            # p5.04: a detached source's saved history, read locally.
            render_saved_manual_review(e)
          else
            render_source_error(e)
          end
        end

        def time_entries
          payload = cockpit_client.payroll_cockpit_time_entries(
            external_pay_period_id: external_pay_period_id,
            page: bounded_page(:page),
            per_page: bounded_per_page(:per_page, maximum: 250),
            employee_id: params[:employee_id],
            approval_status: params[:approval_status]
          )
          render json: cockpit_presenter.time_entries(payload)
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def exceptions
          payload = cockpit_client.payroll_cockpit_exceptions(
            external_pay_period_id: external_pay_period_id,
            page: bounded_page(:page),
            per_page: bounded_per_page(:per_page, maximum: 250),
            leave_page: bounded_page(:leave_page),
            leave_per_page: bounded_per_page(:leave_per_page, maximum: 100)
          )
          render json: cockpit_presenter.exceptions(payload)
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def late_hours
          render json: late_hours_service.review
        rescue TimeTracking::LateHoursRunService::Error, ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def pay_late_hours
          permitted = params.permit(:command_id, :pay_date, :expected_version, cases: [ :id, :version ])
          run = late_hours_service.create!(**permitted.to_h.symbolize_keys)
          render json: { late_hours_run: late_hours_service.present(run) }, status: :created
        rescue TimeTracking::LateHoursRunService::Error, ArgumentError, ActiveRecord::RecordInvalid, PayrollGoLiveGate::BlockedError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def retry_late_hours
          run = late_hours_service.retry!(params[:late_hours_run_id])
          render json: { late_hours_run: late_hours_service.present(run) }
        rescue TimeTracking::LateHoursRunService::Error, ArgumentError, ActiveRecord::RecordInvalid, PayrollGoLiveGate::BlockedError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def cancel_late_hours
          run = late_hours_service.cancel!(params[:late_hours_run_id], reason: params.require(:reason))
          render json: { late_hours_run: late_hours_service.present(run) }
        rescue ActionController::ParameterMissing, TimeTracking::LateHoursRunService::Error, ArgumentError, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def settlement_cases
          payload = cockpit_client.payroll_cockpit_settlement_cases(
            external_pay_period_id: external_pay_period_id,
            page: bounded_page(:page),
            per_page: bounded_per_page(:per_page, maximum: 250),
            status: params[:status]
          )
          render json: cockpit_presenter.settlement_cases(payload)
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def confirm_employee_mapping
          permitted = employee_mapping_params
          source_employee = cockpit_client.payroll_cockpit_employee(
            employee_id: permitted.fetch(:source_user_id)
          ).fetch("employee")
          requested_uuid = TimeTrackingEmployeeMapping.normalize_uuid(permitted.fetch(:source_user_uuid))
          returned_uuid = TimeTrackingEmployeeMapping.normalize_uuid(source_employee["payroll_integration_id"])
          unless source_employee.fetch("id").to_s == permitted.fetch(:source_user_id).to_s && returned_uuid == requested_uuid
            return render json: {
              error: "AIRE employee identity changed. Refresh the team list before linking."
            }, status: :conflict
          end

          employee = Employee.active.find_by!(id: permitted.fetch(:employee_id), company_id: current_company_id)
          mapping = TimeTracking::EmployeeMappingService.new(
            company: @pay_period.company,
            source: @source,
            employee: employee,
            source_employee: source_employee,
            actor: current_user
          ).confirm!

          render json: {
            employee_mapping: {
              source_user_id: mapping.source_user_id,
              source_user_uuid: mapping.source_user_uuid,
              employee_id: mapping.employee_id,
              employee_name: mapping.employee.full_name,
              status: "mapped"
            }
          }
        rescue ActionController::ParameterMissing, KeyError, ArgumentError,
               ActiveRecord::RecordInvalid, TimeTrackingEmployeeMapping::IdentityConflict => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def approve_time_entry
          decision = command_params.fetch(:decision).to_s.downcase
          unless %w[approve deny].include?(decision)
            return render json: { error: "Decision must be approve or deny" }, status: :unprocessable_entity
          end

          result = cockpit_client(with_delegation: true).approve_payroll_time_entry(
            entry_id: params[:time_entry_id],
            command_id: command_params.fetch(:command_id),
            expected_version: command_params.fetch(:expected_version),
            decision: decision,
            reason: command_params.fetch(:reason)
          )
          record_command_audit!(
            action: "aire_payroll_cockpit##{decision == 'deny' ? 'time_denied' : 'time_approved'}",
            record_type: "AireTimeEntry",
            record_id: params[:time_entry_id],
            command_id: command_params[:command_id],
            reason: command_params[:reason],
            result: result
          )
          render json: result
        rescue ActionController::ParameterMissing => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def approve_time_entry_overtime
          decision = command_params.fetch(:decision).to_s.downcase
          unless %w[approve deny].include?(decision)
            return render json: { error: "Decision must be approve or deny" }, status: :unprocessable_entity
          end

          result = cockpit_client(with_delegation: true).approve_payroll_overtime(
            entry_id: params[:time_entry_id],
            command_id: command_params.fetch(:command_id),
            expected_version: command_params.fetch(:expected_version),
            decision: decision,
            reason: command_params.fetch(:reason)
          )
          record_command_audit!(
            action: "aire_payroll_cockpit##{decision == 'deny' ? 'overtime_denied' : 'overtime_approved'}",
            record_type: "AireTimeEntry",
            record_id: params[:time_entry_id],
            command_id: command_params[:command_id],
            reason: command_params[:reason],
            result: result
          )
          render json: result
        rescue ActionController::ParameterMissing => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def correct_time_entry
          attributes = correction_params.except(:command_id, :expected_version, :reason).to_h
          result = cockpit_client(with_delegation: true).correct_payroll_time_entry(
            entry_id: params[:time_entry_id],
            command_id: correction_params.fetch(:command_id),
            expected_version: correction_params.fetch(:expected_version),
            reason: correction_params.fetch(:reason),
            attributes: attributes
          )
          record_command_audit!(
            action: "aire_payroll_cockpit#time_corrected",
            record_type: "AireTimeEntry",
            record_id: params[:time_entry_id],
            command_id: correction_params[:command_id],
            reason: correction_params[:reason],
            result: result
          )
          render json: result
        rescue ActionController::ParameterMissing => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def route_settlement_case
          destination_kind = route_params.fetch(:destination_kind).to_s
          unless %w[regular not_payable].include?(destination_kind)
            return render json: {
              error: "Choose the next regular payroll or mark the case not payable"
            }, status: :unprocessable_entity
          end

          target_period = if destination_kind == "regular"
            routing_options_payload(include_fenced: true).find do |option|
              option.fetch(:external_pay_period_id) == route_params[:target_external_pay_period_id]
            end
          end
          if destination_kind == "regular" && target_period.nil?
            return render json: {
              error: "Choose an available future regular payroll"
            }, status: :unprocessable_entity
          end
          client = cockpit_client(with_delegation: true)
          # Routing owed hours into a period native timekeeping owns would hand
          # that period to the external writer (p3.16, #889). Checked after the
          # caller is authorized, so fence state is never shown to a caller who
          # may not command.
          if target_period
            Timekeeping::PeriodOwnershipFence.require_external_writable!(
              pay_period: PayPeriod.where(company_id: @pay_period.company_id).find(target_period.fetch(:pay_period_id))
            )
          end

          result = client.route_payroll_settlement_case(
            case_id: params[:settlement_case_id],
            command_id: route_params.fetch(:command_id),
            expected_version: route_params.fetch(:expected_version),
            reason: route_params.fetch(:reason),
            destination_kind: destination_kind,
            target_external_pay_period_id: target_period&.fetch(:external_pay_period_id, nil),
            action_due_on: target_period&.fetch(:pay_date, nil)
          )
          record_command_audit!(
            action: "aire_payroll_cockpit#settlement_case_routed",
            record_type: "AirePayrollSettlementCase",
            record_id: params[:settlement_case_id],
            command_id: route_params[:command_id],
            reason: route_params[:reason],
            result: result
          )
          render json: result
        rescue ActionController::ParameterMissing => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def finalize
          client = cockpit_client(with_delegation: true)
          # The external source finalizing a period claims it; refuse for a
          # period native timekeeping owns or that spans the boundary (p3.16,
          # #889), after the caller is authorized.
          Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: @pay_period)
          result = client.finalize_payroll_cockpit_period(
            external_pay_period_id: external_pay_period_id,
            command_id: command_params.fetch(:command_id),
            expected_version: command_params.fetch(:expected_version),
            reason: command_params.fetch(:reason)
          )
          record_command_audit!(
            action: "aire_payroll_cockpit#finalization_requested",
            record_type: "PayPeriod",
            record_id: @pay_period.id,
            command_id: command_params[:command_id],
            reason: command_params[:reason],
            result: result
          )
          render json: result, status: :accepted
        rescue ActionController::ParameterMissing => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def create_manual_allocation
          allocation = manual_allocation_service.create!(**manual_allocation_params.to_h.symbolize_keys)
          record_command_audit!(action: "aire_payroll_cockpit#manual_allocation_created",
            record_type: "TimeTrackingManualAllocation", record_id: allocation.id,
            command_id: allocation.commit_command_id, reason: allocation.reconciliation_note, result: {})
          render json: { manual_allocation: manual_allocation_json(allocation) }, status: :created
        rescue ActionController::ParameterMissing, ArgumentError,
               TimeTracking::ManualAllocationService::Error, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        def retry_manual_allocation
          allocation = @pay_period.time_tracking_manual_allocations.find(params[:manual_allocation_id])
          unless @source&.active? && @source.company_id == @pay_period.company_id &&
                 allocation.time_tracking_source_id == @source.id && allocation.company_id == @pay_period.company_id
            raise TimeTracking::ManualAllocationService::Error,
              "This allocation belongs to an inactive or different AIRE source. Review its original source before retrying."
          end
          manual_allocation_service.sync!(allocation)
          render json: { manual_allocation: manual_allocation_json(allocation.reload) }
        rescue TimeTracking::ManualAllocationService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue TimeTracking::Client::Error => e
          render_source_error(e)
        end

        private

        def late_hours_service
          @late_hours_service ||= TimeTracking::LateHoursRunService.new(pay_period: @pay_period, source: @source, actor: current_user)
        end

        def payment_resolution_service
          @payment_resolution_service ||= TimeTracking::PaymentAttestationResolutionService.new(
            pay_period: @pay_period, source: @source, actor: current_user)
        end

        def require_manual_reconciliation_access!
          return if StaffRolePolicy.historical_reconciliation_allowed?(current_user, @pay_period.company)

          render json: { error: "You do not have permission to reconcile manual AIRE hours for this company" }, status: :forbidden
        end

        def manual_reconciliation_allowed?
          @source&.active? && @source.company_id == @pay_period.company_id &&
            StaffRolePolicy.historical_reconciliation_allowed?(current_user, @pay_period.company) &&
            TestWorkspaceAccessPolicy.allowed?(user: current_user, company: @pay_period.company,
              request_method: "POST", capability: :manage_historical_time_reconciliation)
        end

        def manual_allocation_params
          %i[payroll_item_id source_time_entry_id source_time_entry_version source_user_uuid
             regular_hours overtime_hours original_work_date note].each { |key| params.require(key) }
          params.permit(:payroll_item_id, :source_time_entry_id, :source_time_entry_version,
                        :source_user_uuid, :regular_hours, :overtime_hours,
                        :original_work_date, :note)
        end

        def manual_allocation_service
          @manual_allocation_service ||= TimeTracking::ManualAllocationService.new(
            pay_period: @pay_period, source: @source, actor: current_user
          )
        end

        def manual_allocation_json(allocation, payment_evidence: nil)
          {
            id: allocation.id,
            pay_period_id: allocation.pay_period_id,
            payroll_item_id: allocation.payroll_item_id,
            employee_id: allocation.employee_id,
            employee_name: allocation.employee.full_name,
            source_user_uuid: allocation.source_user_uuid,
            source_time_entry_id: allocation.source_time_entry_id,
            source_time_entry_version: allocation.source_time_entry_version,
            original_work_date: allocation.original_work_date.iso8601,
            regular_hours: allocation.regular_hours.to_f,
            overtime_hours: allocation.overtime_hours.to_f,
            status: allocation.status,
            payment_cancellation_pending: allocation.payment_cancellation_intent.present?,
            payment_issue_pending: allocation.payment_issue_intent.present?,
            payment_resolution_pending: allocation.payment_resolution_pending?,
            source_payment_attestation_id: allocation.source_payment_attestation_id,
            payroll_item_check_status: allocation.payroll_item.check_status,
            payment_method: allocation.payroll_item.effective_payment_delivery_method,
            remote_allocation_id: allocation.remote_allocation_id,
            historical_classification_review_id: allocation.classification_reconciliation_id,
            last_sync_error: allocation.last_sync_error,
            last_synced_at: allocation.last_synced_at&.iso8601,
            payment_evidence: payment_evidence
          }.compact
        end

        def render_saved_manual_review(error)
          render json: {
            start_date: @pay_period.start_date.iso8601,
            end_date: @pay_period.end_date.iso8601,
            generated_at: Time.current.iso8601,
            source_available: false,
            source_error: error.message,
            command_access: { can_manage_manual_allocations: false },
            cornerstone_manual_allocations: @pay_period.time_tracking_manual_allocations
              .where(company_id: @pay_period.company_id, time_tracking_source_id: @source.id)
              .includes(:employee, payroll_item: :check_events).order(:id)
              .map { |allocation| manual_allocation_json(allocation) },
            employees: [],
            exclusions: [],
            issues: nil,
            summary: nil
          }
        end

        def historical_classification_json(review)
          {
            id: review.id,
            employee_id: review.employee_id,
            employee_name: review.employee.full_name,
            payroll_item_id: review.payroll_item_id,
            source_entry_count: review.source_entries.length,
            source_regular_hours: review.source_regular_hours.to_f,
            source_overtime_hours: review.source_overtime_hours.to_f,
            payroll_regular_hours: review.payroll_regular_hours.to_f,
            payroll_overtime_hours: review.payroll_overtime_hours.to_f,
            gross_wage_difference: review.gross_wage_difference.to_f,
            check_number: review.check_number,
            payment_effective_on: review.payment_effective_on.iso8601,
            status: review.status,
            note: review.note
          }
        end

        def disable_http_caching
          response.headers["Cache-Control"] = "no-store"
          response.headers["Pragma"] = "no-cache"
        end

        def set_pay_period_and_source
          @pay_period = PayPeriod.find_by!(id: params[:pay_period_id], company_id: current_company_id)
          @source = @pay_period.aire_payroll_calendar_period&.time_tracking_source ||
            @pay_period.company.time_tracking_sources.active.find { |candidate| candidate.supports?(:payroll_cockpit) }
        end

        def external_pay_period_id
          @pay_period.aire_payroll_calendar_period&.external_pay_period_id ||
            raise(
              TimeTracking::Client::Error.new(
                "Publish this pay period to the time source before opening its payroll cockpit",
                response_status: 422
              )
            )
        end

        def cockpit_presenter
          @cockpit_presenter ||= AirePayrollCockpit::Presenter.new(source: @source)
        end

        def cockpit_client(with_delegation: false)
          require_published_source!
          require_attached_source!
          capability = StaffRolePolicy.capability_for(controller_path: controller_path, action_name: action_name)
          if capability == :manage_client_configuration &&
            !StaffRolePolicy.allowed?(current_user, capability, company: @pay_period.company)
            raise CompanyWriteAccessChanged
          end
          delegation = current_delegation if with_delegation
          actor = current_user if with_delegation && account_link_connected?
          # Account-link resolution may wait on a remote status request. A grant
          # revoked during that request must not authorize the ensuing command.
          if capability == :manage_client_configuration &&
            !StaffRolePolicy.allowed?(current_user, capability, company: @pay_period.company)
            raise CompanyWriteAccessChanged
          end
          options = { delegation: delegation }
          options[:actor] = actor if actor
          TimeTracking::Client.new(@source, **options)
        end

        # p5.04: with the detached gate on, a retired AIRE source is never
        # called; its saved receipts and status stay in payroll history.
        def detached_source?
          gate = Timekeeping::Retirement::DetachedCheckCorrectionGate
          @source.present? && !@source.active? && gate.flag_on? && gate.enabled_for?(@pay_period.company)
        end

        def require_attached_source!
          return unless detached_source?

          raise TimeTracking::Client::Error.new(
            "The prior time source is detached. Its saved receipts and status stay in payroll history.", response_status: 409
          )
        end

        def require_published_source!
          return if @source

          raise TimeTracking::Client::Error.new(
            "Publish this pay period to the time source before opening its payroll cockpit",
            response_status: 422
          )
        end

        def require_aire_source!
          return if @source

          raise TimeTracking::Client::Error.new(
            "Connect a compatible time source before reviewing manual payroll hours",
            response_status: 422
          )
        end

        def command_access_payload
          delegation = current_delegation
          account_link_configured = account_link_connected?
          {
            can_read: @source.supports?(:payroll_cockpit),
            can_manage_manual_allocations: @source.supports?(:manual_allocations) && manual_reconciliation_allowed? &&
              (account_link_configured || delegation.present?),
            can_manage_mappings: StaffRolePolicy.allowed?(current_user, :manage_client_configuration, company: @pay_period.company),
            can_command: StaffRolePolicy.allowed?(current_user, :manage_client_configuration, company: @pay_period.company) &&
              (account_link_configured || delegation.present?),
            delegation_configured: account_link_configured || delegation.present?,
            account_link_configured: account_link_configured,
            legacy_delegation_configured: delegation.present?
          }
        end

        def account_link_connected?
          current_account_link.dig("account_link", "connected") == true
        end

        def current_account_link
          return @current_account_link if defined?(@current_account_link)

          require_attached_source!
          @current_account_link = TimeTracking::Client.new(@source, delegation: nil).payroll_account_link(
            external_actor_id: current_user.id
          )
        rescue TimeTracking::Client::Error => e
          Rails.logger.info("AIRE account-link status unavailable: #{e.message}")
          @current_account_link = {}
        end

        def current_delegation
          @current_delegation ||= @source.delegation_for(current_user)
        end

        def require_payment_evidence_access!
          return if StaffRolePolicy.historical_reconciliation_allowed?(current_user, @pay_period.company)

          render json: { error: "You do not have permission to manage payment evidence for this company" }, status: :forbidden
        end

        def payment_evidence_service
          require_aire_source!
          require_attached_source!
          @payment_evidence_service ||= TimeTracking::PaymentEvidenceHolds.new(
            pay_period: @pay_period, source: @source,
            client: TimeTracking::Client.for_payroll_actor(@source, actor: current_user)
          )
        end

        def audit_payment_evidence!(event, id, permitted, result)
          record_command_audit!(action: "aire_payroll_cockpit##{event}", record_type: "AirePaymentEvidence",
            record_id: id, command_id: permitted[:command_id], reason: permitted[:reason], result: result)
        end

        def command_params
          params.permit(:command_id, :expected_version, :decision, :reason)
        end

        def correction_params
          params.permit(
            :command_id,
            :expected_version,
            :reason,
            :work_date,
            :start_time,
            :end_time,
            :time_category_id,
            :description,
            breaks: %i[start_time end_time]
          )
        end

        def route_params
          params.permit(
            :command_id,
            :expected_version,
            :reason,
            :destination_kind,
            :target_external_pay_period_id,
            :action_due_on
          )
        end

        def employee_mapping_params
          params.permit(:source_user_id, :source_user_uuid, :employee_id)
        end

        # include_fenced: true keeps periods native timekeeping owns, so a
        # refused route can say why instead of "not available".
        def routing_options_payload(include_fenced: false)
          @source.aire_payroll_calendar_periods
            .includes(:publications, :payroll_events, :pay_period)
            .joins(:pay_period)
            .where(pay_periods: { cycle: "regular" })
            .where("pay_periods.start_date > ?", @pay_period.end_date)
            .order("pay_periods.start_date ASC, pay_periods.id ASC")
            .filter_map do |calendar_period|
              # AIRE knows the period once any version is delivered; a newer
              # change still on its way doesn't remove it as a destination.
              next unless calendar_period.publications.any?(&:delivered?)
              # A batch replaced by a lock reopen doesn't make the period locked.
              next if calendar_period.live_payroll_events.any?(&:verified?)

              pay_period = calendar_period.pay_period
              next if !include_fenced && Timekeeping::PeriodOwnershipFence.external_block(pay_period: pay_period)

              {
                external_pay_period_id: calendar_period.external_pay_period_id,
                pay_period_id: pay_period.id,
                start_date: pay_period.start_date,
                end_date: pay_period.end_date,
                pay_date: pay_period.pay_date
              }
            end
        end

        def bounded_page(key)
          [ params[key].to_i, 1 ].max
        end

        def bounded_per_page(key, maximum:)
          requested = params[key].to_i
          requested = maximum if requested <= 0
          requested.clamp(1, maximum)
        end

        def record_command_audit!(action:, record_type:, record_id:, command_id:, reason:, result:)
          local_record_id = record_id if record_id.to_s.match?(/\A[1-9]\d*\z/)
          AuditLog.record!(
            user: current_user,
            company_id: current_company_id,
            action: action,
            record_type: record_type,
            record_id: local_record_id,
            subject_name: "AIRE payroll command",
            event_category: "payroll",
            metadata: {
              command_id: command_id,
              external_record_id: local_record_id ? nil : record_id,
              reason: reason,
              replayed: result.dig("command", "replayed") == true
            }.compact
          )
        end

        def render_source_error(error)
          status = case error.response_status
          when 409 then :conflict
          when 422 then :unprocessable_entity
          when 401, 403 then :failed_dependency
          else :bad_gateway
          end
          render json: { error: error.message }, status: status
        end
      end
    end
  end
end
